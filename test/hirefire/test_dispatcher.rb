# frozen_string_literal: true

require "test_helper"
require "timeout"

class HireFire::DispatcherTest < Minitest::Test
  def setup
    super
    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    @log = capture_logs
    @prefork_wait = HireFire::Dispatcher::Session::PREFORK_WAIT
    set_prefork_wait(0)
  end

  def teardown
    set_prefork_wait(@prefork_wait)
    super
  end

  def test_starts_and_stops_idempotently
    stub_lease
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    dispatcher = configure_web_and_workers

    refute dispatcher.running?
    assert dispatcher.start
    assert dispatcher.running?
    refute dispatcher.start
    assert dispatcher.stop
    refute dispatcher.running?
    refute dispatcher.stop
  end

  def test_a_failed_thread_spawn_leaves_the_dispatcher_retryable
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    dispatcher = configure_web_only

    Thread.stubs(:new).raises(ThreadError.new("cannot create thread"))
    refute dispatcher.start
    refute dispatcher.running?
    assert_includes @log.string, "[HireFire] Could not start dispatcher: ThreadError: cannot create thread"

    Thread.unstub(:new)
    assert dispatcher.start
    assert dispatcher.running?
    dispatcher.stop
  end

  def test_started_thread_dispatches_until_stopped_and_keeps_samples_buffered_between_runs
    bodies = capture_ingest_bodies
    dispatcher = configure_web_only

    assert dispatcher.start
    wait_until(log: @log) { bodies.any? }
    assert dispatcher.running?

    assert dispatcher.stop
    refute dispatcher.running?
    bodies.clear
    HireFire.configuration.buffer.sample("web", "rqt", 7)

    assert dispatcher.start
    wait_until(log: @log) { bodies.any? { |body| body.first["metrics"]["rqt"].value?([7.0, 1]) } }
    dispatcher.stop
  end

  def test_stop_without_flush_discards_buffer_and_posts_nothing_more
    bodies = capture_ingest_bodies
    dispatcher = configure_web_only

    Timecop.freeze(Time.at(1000)) do
      assert dispatcher.start
      wait_until(log: @log) { bodies.size == 1 }
      HireFire.configuration.buffer.sample("web", "rqt", 7)
      assert dispatcher.stop(flush: false)
    end

    assert_equal 1, bodies.size
    assert_empty HireFire.configuration.buffer.flush
    refute dispatcher.running?
  end

  def test_stop_leaves_dispatcher_retryable_when_final_flush_raises
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    dispatcher = configure_web_only
    HireFire::Dispatcher::Session.any_instance.stubs(:flush).raises("flush failed")

    assert dispatcher.start
    assert_raises(RuntimeError) { dispatcher.stop }
    HireFire::Dispatcher::Session.any_instance.unstub(:flush)

    assert dispatcher.start
    assert dispatcher.running?
    dispatcher.stop
  end

  def test_a_start_while_a_stop_is_in_progress_is_rejected_then_retryable
    dispatcher = configure_web_only
    stopper = Thread.current
    during_stop = []
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return do |_request|
      during_stop << dispatcher.start if Thread.current == stopper
      {status: 200}
    end
    assert dispatcher.start
    sleep(0.05)
    HireFire.configuration.buffer.sample("web", "rqt", 5)

    dispatcher.stop

    assert_equal [false], during_stop
    refute dispatcher.running?
    assert_empty loop_threads("hirefire-dispatch")

    assert dispatcher.start
    stop_done = Queue.new
    start_results = Queue.new
    Thread.new do
      dispatcher.stop
      stop_done << true
    end
    starters = 8.times.map { Thread.new { start_results << dispatcher.start } }
    Timeout.timeout(5) { stop_done.pop }
    starters.each(&:join)
    dispatcher.stop if dispatcher.running?
    refute dispatcher.running?
    assert dispatcher.start
    dispatcher.stop
  end

  def test_stop_does_not_wait_for_a_hung_sampler_and_hung_sampler_does_not_stall_web_dispatch
    stub_lease(granted: true)
    sampler_gate = Queue.new
    entered = Queue.new
    web_dispatched = Queue.new

    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return do |request|
      body = JSON.parse(request.body)
      web_dispatched << body if body.any? { |e| e["name"] == "web" }
      {status: 200}
    end

    ENV["DYNO"] = "web.1"
    HireFire.configuration.dyno(:worker) do
      entered << true
      sampler_gate.pop
    end
    dispatcher = HireFire.configuration.dispatcher
    HireFire.configuration.buffer.sample("web", "rqt", 5)

    assert dispatcher.start
    Timeout.timeout(3) { entered.pop }
    body = Timeout.timeout(3) { web_dispatched.pop }
    assert(body.any? { |e| e["name"] == "web" })

    seconds = seconds_to { assert dispatcher.stop }
    assert_operator seconds, :<, 1
    refute_includes @log.string, "final flush is skipped"
  ensure
    sampler_gate << 0
  end

  def test_stop_skips_final_flush_when_dispatch_hangs_and_closes_connection_when_it_finishes
    entered = Queue.new
    gate = Queue.new
    ingest = stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return do |_request|
      entered << true
      gate.pop
      {status: 200}
    end
    closes = 0
    HireFire::Client.any_instance.stubs(:close).with { closes += 1 }
    dispatcher = configure_web_only

    with_const(HireFire::Dispatcher, :JOIN_TIMEOUT, 0.05) do
      assert dispatcher.start
      Timeout.timeout(2) { entered.pop }
      seconds = seconds_to { assert dispatcher.stop }

      assert_operator seconds, :<, 1
      assert_includes @log.string, "The dispatch loop did not stop within 0.05 seconds. The final flush is skipped."
      assert_requested ingest, times: 1
      refute dispatcher.running?
      assert_equal 0, closes

      gate << true
      wait_until(log: @log) { closes == 1 }
    end
  ensure
    gate << true
  end

  def test_new_session_waits_for_stopped_or_replaced_predecessor_sampler_rounds
    stub_lease(granted: true)
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    entered = Queue.new
    release = Queue.new
    rounds = 0
    HireFire.configuration.dyno(:worker) do
      rounds += 1
      entered << true
      release.pop
      1
    end
    dispatcher = HireFire.configuration.dispatcher

    with_tick(0.01) do
      assert dispatcher.start
      Timeout.timeout(2) { entered.pop }
      assert dispatcher.stop(flush: false)
      assert dispatcher.start
      sleep(0.05)
      assert dispatcher.stop(flush: false)
      assert dispatcher.start
      sleep(0.15)
      assert_equal 1, rounds

      release << true
      Timeout.timeout(2) { entered.pop }
      assert_equal 2, rounds

      loop_threads("hirefire-dispatch").each { |thread| thread.kill.join }
      assert dispatcher.start
      sleep(0.15)
      assert_equal 2, rounds

      release << true
      Timeout.timeout(2) { entered.pop }
      assert_equal 3, rounds
      release << true
      dispatcher.stop
    end
  ensure
    5.times { release << true }
  end

  def test_rapid_restart_waits_for_retired_inflight_lease_thread_and_does_not_release_macros_under_successor
    lease_entered = Queue.new
    lease_release = Queue.new
    lease_calls = 0
    stub_request(:post, "https://data.hirefire.io/metrics/lease").to_return do |_request|
      lease_calls += 1
      if lease_calls == 1
        lease_entered << true
        lease_release.pop
      end
      {status: 200, headers: {"HireFire-Lease-Granted" => "true", "HireFire-Sample-Frequency" => "15"},
       body: {version: 1, job_queues: [{"name" => "worker", "strategy" => "jql"}]}.to_json}
    end
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    releases = 0
    HireFire::Plan.stubs(:release_macros).with { releases += 1 }
    dispatcher = configure_workers_only

    with_tick(0.01) do
      assert dispatcher.start
      Timeout.timeout(2) { lease_entered.pop }
      assert dispatcher.stop(flush: false)
      assert dispatcher.start
      sleep(0.1)
      assert_equal 1, lease_calls

      lease_release << true
      wait_until(log: @log) { lease_calls >= 2 }
      wait_until(log: @log) { loop_threads("hirefire-sample").any? }
      assert_equal 0, releases
      dispatcher.stop(flush: false)
    end
  ensure
    lease_release << true
  end

  def test_thread_orchestration_fork_safe_flags_restarts_and_exception_guard
    HireFire::Plan.stubs(:any_library_loaded?).returns(false)
    lease = stub_lease(granted: true)
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    dispatcher = configure_web_only

    with_tick(0.01) do
      assert dispatcher.start
      sleep(0.05)
      assert_empty loop_threads("hirefire-lease")

      HireFire.configuration.dyno(:worker) { 42 }
      names = %w[hirefire-dispatch hirefire-lease hirefire-sample]
      wait_until(log: @log) { names.all? { |name| loop_threads(name).any? } }
      wait_until(log: @log) { WebMock::RequestRegistry.instance.times_executed(lease.request_pattern).positive? }
      names.each { |name| assert loop_threads(name).all? { |thread| thread.thread_variable_get(:fork_safe) }, name }

      first_lease = loop_threads("hirefire-lease").first
      first_lease.kill.join
      wait_until(log: @log) { loop_threads("hirefire-lease").any? { |thread| !thread.equal?(first_lease) } }

      first_sample = loop_threads("hirefire-sample").first
      first_sample.kill.join
      wait_until(log: @log) { loop_threads("hirefire-sample").any? { |thread| !thread.equal?(first_sample) } }

      loop_threads("hirefire-dispatch").each { |thread| thread.kill.join }
      refute dispatcher.running?
      assert dispatcher.start
      assert_equal 1, loop_threads("hirefire-dispatch").size
      dispatcher.stop
    end
  end

  def test_an_exception_of_any_class_in_a_pass_is_logged_and_the_loop_goes_on
    stub_lease(granted: true)
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    sample_threads = []
    mutex = Mutex.new
    HireFire::Plan.stubs(:around_job_queue_sample).with do |*|
      mutex.synchronize { sample_threads << Thread.current }
      raise Exception, "outside every rescue" # standard:disable Lint/RaiseException
    end
    dispatcher = configure_workers_only

    with_tick(0.01) do
      assert dispatcher.start
      wait_until(log: @log) { @log.string.include?("[HireFire] Exception: outside every rescue") }
      Timecop.travel(Time.now + 20)
      wait_until(log: @log) { mutex.synchronize { sample_threads.size >= 2 } }
      wait_until(log: @log) { @log.string.scan("[HireFire] Exception: outside every rescue").size >= 2 }

      observed = mutex.synchronize { sample_threads.dup }
      assert_operator observed.size, :>=, 2
      assert_equal 1, observed.uniq.size
      assert_equal [observed.first], loop_threads("hirefire-sample")
      dispatcher.stop
    end
  ensure
    Timecop.return
  end

  def test_denied_lease_runs_no_sample_loop_and_releases_no_macros
    stub_lease
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    dispatcher = configure_workers_only
    releases = 0
    HireFire::Plan.stubs(:release_macros).with { releases += 1 }

    with_tick(0.01) do
      assert dispatcher.start
      wait_until(log: @log) { loop_threads("hirefire-lease").any? }
      sleep(0.08)

      assert_equal 1, loop_threads("hirefire-dispatch").size
      assert_equal 1, loop_threads("hirefire-lease").size
      assert_empty loop_threads("hirefire-sample")
      assert_equal 0, releases
      dispatcher.stop
    end
  end

  def test_lease_is_renewed_while_a_sample_round_is_still_running
    lease = stub_request(:post, "https://data.hirefire.io/metrics/lease").to_return(
      status: 200,
      headers: {"HireFire-Lease-Granted" => "true", "HireFire-Lease-TTL" => "5", "HireFire-Sample-Frequency" => "15"},
      body: {job_queues: [{"name" => "worker", "strategy" => "jqs"}]}.to_json
    )
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    entered = Queue.new
    gate = Queue.new
    HireFire.configuration.dyno(:worker) do
      entered << true
      gate.pop
    end
    dispatcher = HireFire.configuration.dispatcher

    with_tick(0.01) do
      assert dispatcher.start
      Timeout.timeout(2) { entered.pop }
      Timecop.travel(Time.now + 6)

      wait_until(log: @log) { WebMock::RequestRegistry.instance.times_executed(lease.request_pattern) >= 2 }
      assert_equal 1, gate.num_waiting
    ensure
      Timecop.return
      gate << 7
      dispatcher.stop
    end
  end

  def test_prefork_wait_applies_only_to_unserved_web_process_and_wakes_on_stop
    lease = stub_lease
    ingest = stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    dispatcher = configure_web_and_workers

    with_const(HireFire::Dispatcher::Session, :PREFORK_WAIT, 0.5) do
      assert dispatcher.start
      sleep(0.1)
      assert_not_requested lease
      assert_not_requested ingest
      wait_until(log: @log) { WebMock::RequestRegistry.instance.times_executed(ingest.request_pattern) > 0 }
      dispatcher.stop
    end

    WebMock.reset_executed_requests!
    with_const(HireFire::Dispatcher::Session, :PREFORK_WAIT, 5) do
      assert dispatcher.start
      seconds = seconds_to { assert dispatcher.stop(flush: false) }
      assert_operator seconds, :<, 1
      wait_until(log: @log) { loop_threads("hirefire-dispatch").empty? }
      assert_not_requested lease
      assert_not_requested ingest
    end

    HireFire.configuration.mark_http_active!
    with_const(HireFire::Dispatcher::Session, :PREFORK_WAIT, 5) do
      assert dispatcher.start
      wait_until(log: @log) { WebMock::RequestRegistry.instance.times_executed(ingest.request_pattern) > 0 }
      dispatcher.stop
    end

    HireFire.reset
    @log = capture_logs
    ENV["DYNO"] = "worker.1"
    WebMock.reset_executed_requests!
    dispatcher = configure_workers_only
    with_const(HireFire::Dispatcher::Session, :PREFORK_WAIT, 5) do
      assert dispatcher.start
      wait_until(log: @log) { WebMock::RequestRegistry.instance.times_executed(ingest.request_pattern) > 0 }
      dispatcher.stop
    end
  end

  def test_loops_pace_by_tick_and_exit_promptly_when_stopped_mid_request
    stub_lease(granted: true)
    in_request = Queue.new
    release = Queue.new
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return do |_request|
      in_request << true
      release.pop
      {status: 200}
    end
    dispatcher = configure_web_only
    HireFire.configuration.buffer.sample("web", "rqt", 5)

    with_tick(3) do
      assert dispatcher.start
      in_request.pop
      loop_thread = loop_threads("hirefire-dispatch").first
      dispatcher.stop(flush: false)
      release << true
      assert loop_thread.join(1), "the dispatch loop waited out a tick after the stop"
    end

    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    passes = 0
    checks = 0
    HireFire::Source::CPU.any_instance.stubs(:sample).with { passes += 1 }
    HireFire::Lease.any_instance.stubs(:sample_if_due).with { checks += 1 }
    dispatcher = configure_web_and_workers

    with_tick(0.05) do
      assert dispatcher.start
      wait_until(log: @log) { passes >= 1 && checks >= 1 }
      sleep(0.3)
      dispatcher.stop
    end

    assert_includes 3..20, passes
    assert_includes 3..20, checks
  end

  def test_forked_child_start_and_abandon_reset_inherited_state
    bodies = capture_ingest_bodies
    dispatcher = configure_web_only
    parent_cpu = HireFire.configuration.active_cpu_sources.first

    Timecop.freeze(Time.at(1000)) do
      assert dispatcher.start
      wait_until(log: @log) { bodies.size == 1 }
      HireFire.configuration.buffer.sample("web", "rqt", 7)

      child_pid = Process.pid + 1
      Process.stubs(:pid).returns(child_pid)
      refute dispatcher.running?
      Timecop.travel(Time.at(1030))
      assert dispatcher.start
      wait_until(log: @log) { bodies.size == 2 }
    end

    assert_equal ["1030"], bodies[1][0].dig("metrics", "rqt").keys
    refute_same parent_cpu, HireFire.configuration.active_cpu_sources.first

    dispatcher.stop(flush: false)
    child_cpu = HireFire.configuration.active_cpu_sources.first
    grandchild_pid = Process.pid + 1
    Process.stubs(:pid).returns(grandchild_pid)
    assert dispatcher.start
    grandchild_cpu = HireFire.configuration.active_cpu_sources.first
    refute_same child_cpu, grandchild_cpu

    HireFire.configuration.buffer.sample("web", "rqt", 9)
    dispatcher.abandon_inherited_state!
    refute dispatcher.running?
    refute dispatcher.stop
    assert_empty HireFire.configuration.buffer.flush
    refute_same grandchild_cpu, HireFire.configuration.active_cpu_sources.first

    bodies.clear
    HireFire.configuration.buffer.sample("web", "rqt", 11)
    assert dispatcher.start
    wait_until(log: @log) { bodies.any? { |body| body.first["metrics"]["rqt"].value?([11.0, 1]) } }
    dispatcher.stop
  end

  def test_abandon_inherited_state_logs_and_redacts_failure
    dispatcher = configure_web_only
    HireFire.configuration.buffer.stubs(:reinit_after_fork).raises(RuntimeError, "reinit boom redis://user:secret@host")

    dispatcher.abandon_inherited_state!

    assert_includes @log.string, "[HireFire] Could not abandon inherited dispatcher state: RuntimeError: reinit boom redis://***@host"
    refute_includes @log.string, "secret"
  end

  private

  def set_prefork_wait(seconds)
    HireFire::Dispatcher::Session.send(:remove_const, :PREFORK_WAIT)
    HireFire::Dispatcher::Session.const_set(:PREFORK_WAIT, seconds)
  end

  def stub_lease(granted: false)
    body = granted ? {version: 1, job_queues: [{"name" => "worker", "strategy" => "jql"}]}.to_json : ""
    stub_request(:post, "https://data.hirefire.io/metrics/lease")
      .to_return(status: 200, headers: {"HireFire-Lease-Granted" => granted.to_s, "HireFire-Sample-Frequency" => "15"}, body: body)
  end

  def capture_ingest_bodies
    bodies = []
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return do |request|
      bodies << JSON.parse(request.body)
      {status: 200}
    end
    bodies
  end

  def configure_web_only
    ENV["DYNO"] ||= "web.1"
    HireFire.configuration.dispatcher
  end

  def configure_workers_only
    HireFire.configuration.dyno(:worker) { 42 }
    HireFire.configuration.dyno(:mailer) { 18 }
    HireFire.configuration.dispatcher
  end

  def configure_web_and_workers
    ENV["DYNO"] ||= "web.1"
    configure_workers_only
  end

  def loop_threads(name)
    Thread.list.select { |thread| thread.name == name && thread.alive? }
  end

  def with_tick(seconds, &block)
    with_const(HireFire::Dispatcher::Session, :TICK, seconds, &block)
  end
end
