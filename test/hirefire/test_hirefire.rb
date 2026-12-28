# frozen_string_literal: true

require "test_helper"
require "fileutils"
require "timeout"
require "tmpdir"
require "support/child_process"
require "support/fake_server"

class HireFireTest < Minitest::Test
  include ChildProcess

  def test_version
    assert Gem::Version.correct?(HireFire::VERSION)
  end

  def test_configure_yields_configuration
    yielded = nil
    returned = HireFire.configure { |config| yielded = config }
    assert_same HireFire.configuration, yielded
    assert_same HireFire.configuration, returned
  end

  def test_two_threads_that_ask_for_the_configuration_at_once_get_the_same_one
    HireFire.instance_variable_set(:@configuration, nil)
    calls = 0
    entered = Queue.new
    release = Queue.new
    create = HireFire::Configuration.method(:new)
    HireFire::Configuration.define_singleton_method(:new) do
      if (calls += 1) == 1
        entered << true
        release.pop
      end
      create.call
    end

    first = Thread.new { HireFire.configuration }
    entered.pop
    second = Thread.new { HireFire.configuration }
    sleep(0.05)
    release << true

    assert_same first.value, second.value
  ensure
    HireFire::Configuration.singleton_class.send(:remove_method, :new)
  end

  def test_configure_yields_configuration_backwards_compatible
    yielded = nil
    returned = HireFire::Resource.configure { |config| yielded = config }
    assert_same HireFire::Resource.configuration, yielded
    assert_same HireFire::Resource.configuration, returned
  end

  def test_configure_starts_dispatcher_when_token_is_set
    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    HireFire::Dispatcher.any_instance.expects(:start).once

    HireFire.configure { |config| config.dyno(:worker) { 1 } }
  end

  def test_configure_token_assignment_starts_dispatcher
    HireFire::Dispatcher.any_instance.expects(:start).once

    HireFire.configure do |config|
      config.token = "inline-token-value"
    end

    assert_equal "inline-token-value", HireFire.configuration.token
  end

  def test_configure_does_not_start_dispatcher_without_valid_token
    HireFire::Dispatcher.any_instance.expects(:start).never

    HireFire.configure { |_| }

    ENV["HIREFIRE_TOKEN"] = ""
    HireFire.configure { |_| }

    ENV["HIREFIRE_TOKEN"] = "from-env"
    HireFire.configure { |config| config.token = "" }
  end

  def test_boot_is_configure_with_empty_block
    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    HireFire::Dispatcher.any_instance.expects(:start).once

    config = HireFire.boot
    assert_equal config, HireFire.configuration
    assert config.job_queues.none?
  end

  def test_boot_without_token_does_not_start_dispatcher
    HireFire::Dispatcher.any_instance.expects(:start).never

    HireFire.boot
  end

  def test_a_sampler_configured_after_boot_is_sampled_once_the_lease_is_granted
    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    HireFire::Plan.stubs(:any_library_loaded?).returns(false)
    bodies = []
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return do |request|
      bodies << JSON.parse(request.body)
      {status: 200}
    end
    stub_request(:post, "https://data.hirefire.io/metrics/lease")
      .to_return(status: 200, headers: {
        "HireFire-Lease-Granted" => "true",
        "HireFire-Sample-Frequency" => "15"
      }, body: {version: 1, job_queues: [{name: "worker", strategy: "jql", adapter: nil, queues: [], options: {}}]}.to_json)
    with_tick(0.01) do
      HireFire.boot
      assert HireFire.configuration.dispatcher.running?
      HireFire.configure do |config|
        config.dyno(:worker) { 42 }
      end

      wait_until { bodies.any? }
      assert_equal 42, bodies.dig(0, 0, "metrics", "jql")&.values&.first
      assert_equal "worker", bodies.dig(0, 0, "name")
    end
  end

  def test_boot_returns_for_a_name_variable_that_is_not_valid_utf8
    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    HireFire::Dispatcher.any_instance.stubs(:start)

    {"HIREFIRE_SERVICE_NAME" => "web\xFF", "DYNO" => "web\xFF.1", "RENDER_SERVICE_ID" => "web\xFF"}.each do |key, value|
      ENV[key] = value

      assert_equal "web\uFFFD", HireFire::Identity.resolve
      HireFire.boot
      ENV[key] = nil
    end
  end

  def test_configure_returns_for_a_token_set_in_code_that_is_not_valid_utf8
    ENV["DYNO"] = "web.1"
    HireFire::Dispatcher.any_instance.stubs(:start)

    HireFire.configure { |config| config.token = "tok\xFF" }

    assert_equal "tok\u{FFFD}", HireFire.configuration.token
  end

  def test_boot_returns_for_a_token_variable_that_is_not_valid_utf8
    ENV["HIREFIRE_TOKEN"] = "token\xFF"
    ENV["DYNO"] = "web.1"
    HireFire::Dispatcher.any_instance.stubs(:start)

    HireFire.boot
    HireFire.configure { |config| config.dyno(:worker) { 1 } }

    assert_equal "token\uFFFD", HireFire.configuration.token
  end

  def test_configure_does_not_start_the_dispatcher_in_a_one_off_dyno
    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    HireFire::Dispatcher.any_instance.expects(:start).never

    %w[run.4821 release.7310 RUN.1].each do |dyno|
      ENV["DYNO"] = dyno
      HireFire.configure { |config| config.dyno(dyno) { 1 } }
      HireFire.boot
    end
  end

  def test_configure_does_not_start_the_dispatcher_in_a_one_off_process_of_a_render_service
    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    ENV["RENDER_SERVICE_ID"] = "srv-d5abc1def2gh3ijk4lm0"
    ENV["RENDER_SERVICE_TYPE"] = "web"
    HireFire::Dispatcher.any_instance.expects(:start).once

    %w[job-d5abc1def2gh3ijk4lm0 bld-d5abc1def2gh3ijk4lm0 dce-d5abc1def2gh3ijk4lm0].each do |instance|
      ENV["RENDER_INSTANCE_ID"] = instance
      HireFire.configure { |config| config.dyno(instance) { 1 } }
      HireFire.boot
    end

    ENV["RENDER_INSTANCE_ID"] = "srv-d5abc1def2gh3ijk4lm0-7c9d8f6b5-xk2lp"
    HireFire.boot
  end

  def test_configure_does_not_start_in_a_one_off_dyno_that_carries_an_app_wide_service_name
    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    ENV["HIREFIRE_SERVICE_NAME"] = "web"
    ENV["DYNO"] = "run.4821"
    HireFire::Dispatcher.any_instance.expects(:start).never

    HireFire.boot
  end

  def test_configure_starts_the_dispatcher_in_every_other_dyno
    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    HireFire::Dispatcher.any_instance.expects(:start).times(4)

    %w[web.1 worker.3 scheduler.5512 runner.1].each do |dyno|
      ENV["DYNO"] = dyno
      HireFire.boot
    end
  end

  def test_reset_stops_dispatcher_and_replaces_configuration
    configuration = HireFire.configuration
    configuration.dispatcher.expects(:stop).once

    HireFire.reset

    assert_nil HireFire.instance_variable_get(:@configuration)
    refute_same configuration, HireFire.configuration
  end

  def test_reset_when_unconfigured_does_not_allocate_configuration_and_clears_handoff_watch
    HireFire.instance_variable_set(:@handoff_watch, Object.new)
    HireFire::Configuration.expects(:new).never

    HireFire.reset

    assert_nil HireFire.instance_variable_get(:@configuration)
    assert_nil HireFire.instance_variable_get(:@handoff_watch)
  end

  def test_after_fork_in_child_starts_when_token_present
    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    ENV["DYNO"] = "web.1"
    activate_dispatcher_session
    HireFire::Dispatcher.any_instance.expects(:start).once

    HireFire.after_fork_in_child
  end

  def test_after_fork_in_child_web_without_token_abandons_inherited_state
    ENV["DYNO"] = "web.1"
    activate_dispatcher_session
    assert HireFire.configuration.prefork_web_handoff?
    HireFire::Dispatcher.any_instance.expects(:start).never
    HireFire::Dispatcher.any_instance.expects(:abandon_inherited_state!).once

    HireFire.after_fork_in_child
  end

  def test_after_fork_in_child_one_off_dyno_abandons_inherited_state
    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    ENV["DYNO"] = "run.1"
    ENV["RENDER_SERVICE_TYPE"] = "web"
    activate_dispatcher_session
    assert HireFire.configuration.prefork_web_handoff?
    assert HireFire::Identity.one_off?
    HireFire::Dispatcher.any_instance.expects(:start).never
    HireFire::Dispatcher.any_instance.expects(:abandon_inherited_state!).once

    HireFire.after_fork_in_child
  end

  def test_after_fork_in_child_job_only_abandons_inherited_state
    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    ENV["DYNO"] = "worker.1"
    activate_dispatcher_session
    refute HireFire.configuration.prefork_web_handoff?
    HireFire::Dispatcher.any_instance.expects(:start).never
    HireFire::Dispatcher.any_instance.expects(:abandon_inherited_state!).once

    HireFire.after_fork_in_child
  end

  def test_after_fork_in_child_logs_start_failure
    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    ENV["DYNO"] = "web.1"
    log = capture_logs
    activate_dispatcher_session
    HireFire::Dispatcher.any_instance.stubs(:start).raises(RuntimeError, "spawn failed")

    HireFire.after_fork_in_child

    assert_includes log.string, "[HireFire] After-fork restart failed: RuntimeError: spawn failed"
  end

  def test_after_daemonizing_the_dispatcher_starts_again_when_it_ran_before
    HireFire::Dispatcher.any_instance.expects(:start).once

    HireFire.after_daemon(true)
  end

  def test_after_daemonizing_does_not_start_the_dispatcher_when_it_was_not_running
    HireFire::Dispatcher.any_instance.expects(:start).never

    HireFire.after_daemon(false)
  end

  def test_a_failed_start_after_daemonizing_is_logged_and_does_not_raise
    log = capture_logs
    HireFire::Dispatcher.any_instance.stubs(:start).raises(RuntimeError, "spawn failed")

    HireFire.after_daemon(true)

    assert_includes log.string, "[HireFire] After-daemon restart failed: RuntimeError: spawn failed"
  end

  def test_daemon_hook_avoids_eager_configuration_and_abandons_state_when_configured
    target = Object.new
    target.define_singleton_method(:daemon) { |*_args| 0 }
    target.singleton_class.prepend(HireFire.const_get(:ForkHook))

    HireFire::Configuration.expects(:new).never
    HireFire::Dispatcher.expects(:new).never
    assert_equal 0, target.daemon(true, true)
    assert_nil HireFire.instance_variable_get(:@configuration)

    HireFire::Configuration.unstub(:new)
    HireFire::Dispatcher.unstub(:new)
    HireFire.configuration.buffer.sample("worker", "jqs", 5)
    HireFire::Dispatcher.any_instance.expects(:start).never
    assert_equal 0, target.daemon(true, true)
    assert_empty HireFire.configuration.buffer.flush
  end

  def test_a_failure_while_a_parent_waits_for_its_children_is_logged_and_a_later_fork_is_watched_again
    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    ENV["DYNO"] = "web.1"
    log = capture_logs
    activate_dispatcher_session
    Process.stubs(:kill).raises(RuntimeError, "kill boom")

    with_tick(0.01) do
      HireFire.after_fork_in_parent(4_000_000)
      wait_until { log.string.include?("[HireFire] After-fork resume failed: RuntimeError: kill boom") }
      wait_until { Thread.list.none? { |thread| thread.name == "hirefire-handoff" } }

      Process.stubs(:kill).raises(Errno::ESRCH)
      HireFire::Dispatcher.any_instance.expects(:start).once
      HireFire.after_fork_in_parent(4_000_001)
      wait_until { Thread.list.none? { |thread| thread.name == "hirefire-handoff" } }
    end
  end

  def test_daemonizing_ends_the_wait_for_the_children_of_the_process_it_replaced
    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    ENV["DYNO"] = "web.1"
    activate_dispatcher_session
    Process.stubs(:kill).raises(Errno::EPERM)
    HireFire::Dispatcher.any_instance.expects(:start).never

    with_tick(0.01) do
      HireFire.after_fork_in_parent(4_000_000)
      assert_equal 1, Thread.list.count { |thread| thread.name == "hirefire-handoff" }

      HireFire.after_daemon(false)
      wait_until { Thread.list.none? { |thread| thread.name == "hirefire-handoff" } }
    end
  end

  def test_a_web_parent_without_a_token_does_not_watch_its_children
    ENV["DYNO"] = "web.1"
    activate_dispatcher_session
    Process.stubs(:kill).raises(Errno::EPERM)

    with_tick(0.01) do
      HireFire.after_fork_in_parent(4_000_000)

      assert_empty Thread.list.select { |thread| thread.name == "hirefire-handoff" }
    ensure
      HireFire.reset
      wait_until { Thread.list.none? { |thread| thread.name == "hirefire-handoff" } }
    end
  end

  def test_the_watch_for_the_children_is_marked_fork_safe_as_the_loop_threads_are
    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    ENV["DYNO"] = "web.1"
    activate_dispatcher_session
    Process.stubs(:kill).raises(Errno::EPERM)
    HireFire::Dispatcher.any_instance.expects(:start).never

    with_tick(0.01) do
      HireFire.after_fork_in_parent(4_000_000)
      watch = Thread.list.find { |thread| thread.name == "hirefire-handoff" }

      assert watch.thread_variable_get(:fork_safe)
    ensure
      HireFire.reset
      wait_until { Thread.list.none? { |thread| thread.name == "hirefire-handoff" } }
    end
  end

  def test_a_child_this_process_may_not_signal_counts_as_alive
    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    ENV["DYNO"] = "web.1"
    activate_dispatcher_session
    Process.stubs(:kill).raises(Errno::EPERM)
    HireFire::Dispatcher.any_instance.expects(:start).never

    with_tick(0.01) do
      HireFire.after_fork_in_parent(4_000_000)
      sleep(0.1)

      assert_equal 1, Thread.list.count { |thread| thread.name == "hirefire-handoff" }
      HireFire.reset
      wait_until { Thread.list.none? { |thread| thread.name == "hirefire-handoff" } }
    end
  end

  def test_reset_fences_an_earlier_handoff_watch_from_interfering_with_a_later_one
    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    ENV["DYNO"] = "web.1"
    activate_dispatcher_session
    Process.stubs(:kill).raises(Errno::EPERM)
    HireFire::Dispatcher.any_instance.expects(:start).never
    entered = Queue.new
    release = Queue.new
    first = true
    HireFire.define_singleton_method(:sleep) do |seconds|
      if first
        first = false
        entered << true
        release.pop
      else
        Kernel.sleep(seconds)
      end
    end

    with_tick(0.01) do
      HireFire.after_fork_in_parent(4_000_000)
      old_watch = HireFire.instance_variable_get(:@handoff_watch)
      Timeout.timeout(5) { entered.pop }

      HireFire.reset
      activate_dispatcher_session
      HireFire.after_fork_in_parent(4_000_001)
      new_watch = HireFire.instance_variable_get(:@handoff_watch)
      refute_same old_watch, new_watch

      release << true
      assert old_watch.join(5), "stale handoff watch did not exit"
      assert_same new_watch, HireFire.instance_variable_get(:@handoff_watch)
      assert_equal [4_000_001], HireFire.instance_variable_get(:@handoffs)
    ensure
      release << true
      HireFire.reset
      wait_until { Thread.list.none? { |thread| thread.name == "hirefire-handoff" } }
      HireFire.singleton_class.send(:remove_method, :sleep) if HireFire.singleton_class.method_defined?(:sleep, false)
    end
  end

  def test_reset_fences_handoff_watch_before_stopping_dispatcher_so_it_cannot_leak_a_started_dispatcher
    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    ENV["DYNO"] = "web.1"
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    stub_request(:post, "https://data.hirefire.io/metrics/lease")
      .to_return(status: 200, headers: {"HireFire-Lease-Granted" => "false"})

    Process.stubs(:kill).raises(Errno::EPERM)
    entered = Queue.new
    release = Queue.new
    first = true
    HireFire.define_singleton_method(:sleep) do |seconds|
      if first
        first = false
        entered << true
        release.pop
      else
        Kernel.sleep(seconds)
      end
    end

    with_tick(0.01) do
      old_config = HireFire.configuration
      activate_dispatcher_session(old_config)
      HireFire.after_fork_in_parent(4_000_000)
      watch = HireFire.instance_variable_get(:@handoff_watch)
      Timeout.timeout(5) { entered.pop }

      Process.stubs(:kill).raises(Errno::ESRCH)
      old_config.define_singleton_method(:stop_dispatcher) do |flush: true|
        super(flush: flush)
        release << true
        watch.join(5)
      end

      HireFire.reset

      assert watch.join(5), "handoff watch did not exit"
      refute old_config.dispatcher.running?,
        "reset allowed handoff watch to start a leaked dispatcher on the old configuration"
    ensure
      release << true
      old_config&.dispatcher&.stop(flush: false)
      HireFire.reset
      wait_until { Thread.list.none? { |thread| thread.name == "hirefire-handoff" } }
      HireFire.singleton_class.send(:remove_method, :sleep) if HireFire.singleton_class.method_defined?(:sleep, false)
    end
  end

  def test_a_child_forked_while_its_parent_is_stopping_can_start_its_own_dispatcher
    skip "Process.fork unavailable" unless Process.respond_to?(:fork)
    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    ENV["DYNO"] = "worker.1"
    in_request = Queue.new
    release = Queue.new
    stub_request(:post, "https://data.hirefire.io/metrics/lease")
      .to_return(status: 200, headers: {"HireFire-Lease-Granted" => "false"})
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return do |_request|
      in_request << true
      release.pop
      {status: 200}
    end
    HireFire.configuration.buffer.sample("worker", "jqs", 1)
    HireFire.boot
    Timeout.timeout(5) { in_request.pop }
    stopper = Thread.new { HireFire.configuration.stop_dispatcher }
    wait_until { HireFire.configuration.dispatcher.instance_variable_get(:@stopping) }

    read_io, write_io = IO.pipe
    pid = Process.fork do
      read_io.close
      write_io.write(HireFire.configuration.dispatcher.start ? "started" : "refused")
      write_io.close
      exit!(0)
    end
    write_io.close
    answer = Timeout.timeout(5) { read_io.read }
    Process.wait(pid)
    pid = nil

    assert_equal "started", answer
  ensure
    read_io&.close unless read_io&.closed?
    write_io&.close unless write_io&.closed?
    reap_child(pid)
    5.times { release << true } if release
    stopper&.join(5)
  end

  def test_a_web_child_forked_while_its_parent_is_stopping_can_start_its_own_dispatcher
    skip "Process.fork unavailable" unless Process.respond_to?(:fork)
    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    ENV["DYNO"] = "web.1"
    in_request = Queue.new
    release = Queue.new
    stub_request(:post, "https://data.hirefire.io/metrics/lease")
      .to_return(status: 200, headers: {"HireFire-Lease-Granted" => "false"})
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return do |_request|
      in_request << true
      release.pop
      {status: 200}
    end

    with_tick(0.01) do
      HireFire.boot
      Timeout.timeout(5) { in_request.pop }
      stopper = Thread.new { HireFire.configuration.stop_dispatcher }
      wait_until { HireFire.configuration.dispatcher.instance_variable_get(:@stopping) }

      read_io, write_io = IO.pipe
      pid = Process.fork do
        read_io.close
        write_io.write(HireFire.configuration.dispatcher.running? ? "started" : "refused")
        write_io.close
        exit!(0)
      end
      write_io.close
      answer = Timeout.timeout(5) { read_io.read }
      Process.wait(pid)
      pid = nil

      assert_equal "started", answer
    ensure
      read_io&.close unless read_io&.closed?
      write_io&.close unless write_io&.closed?
      reap_child(pid)
      5.times { release << true }
      stopper&.join(5)
      HireFire.reset
      wait_until { Thread.list.none? { |thread| thread.name == "hirefire-handoff" } }
    end
  end

  def test_a_forked_child_does_not_keep_waiting_for_the_children_its_parent_waited_for
    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    ENV["DYNO"] = "web.1"
    activate_dispatcher_session
    Process.stubs(:kill).raises(Errno::EPERM)
    HireFire::Dispatcher.any_instance.stubs(:start)

    with_tick(0.01) do
      HireFire.after_fork_in_parent(4_000_000)
      assert_equal 1, Thread.list.count { |thread| thread.name == "hirefire-handoff" }

      HireFire.after_fork_in_child
      wait_until { Thread.list.none? { |thread| thread.name == "hirefire-handoff" } }
    end
  end

  def test_after_fork_in_parent_stops_without_flush
    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    ENV["DYNO"] = "web.1"
    flush_args = []
    config = HireFire.configuration
    activate_dispatcher_session(config)
    config.define_singleton_method(:stop_dispatcher) do |flush: true|
      flush_args << flush
    end

    with_tick(0.01) do
      HireFire.after_fork_in_parent(Process.pid)

      assert_equal [false], flush_args
    ensure
      HireFire.reset
      wait_until { Thread.list.none? { |thread| thread.name == "hirefire-handoff" } }
    end
  end

  def test_after_fork_in_parent_is_noop_for_job_only_process
    ENV["DYNO"] = "worker.1"
    activate_dispatcher_session
    refute HireFire.configuration.prefork_web_handoff?

    called = false
    HireFire.configuration.define_singleton_method(:stop_dispatcher) do |**_|
      called = true
    end

    HireFire.after_fork_in_parent(Process.pid)
    refute called, "job-only parent must not stop_dispatcher on fork"
  end

  def test_after_fork_in_parent_is_noop_for_one_off_dyno
    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    ENV["DYNO"] = "run.1"
    ENV["RENDER_SERVICE_TYPE"] = "web"
    activate_dispatcher_session
    assert HireFire.configuration.prefork_web_handoff?
    assert HireFire::Identity.one_off?
    Process.stubs(:kill).raises(Errno::EPERM)

    called = false
    HireFire.configuration.define_singleton_method(:stop_dispatcher) do |**_|
      called = true
    end

    with_tick(0.01) do
      HireFire.after_fork_in_parent(4_000_000)

      refute called, "one-off parent must not stop_dispatcher on fork"
      assert_nil HireFire.instance_variable_get(:@handoff_watch)
      assert_empty Thread.list.select { |thread| thread.name == "hirefire-handoff" }
    ensure
      HireFire.reset
      wait_until { Thread.list.none? { |thread| thread.name == "hirefire-handoff" } }
    end
  end

  def test_after_fork_in_parent_does_not_reallocate_configuration_or_watch_after_concurrent_reset
    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    ENV["DYNO"] = "web.1"
    Process.stubs(:kill).raises(Errno::EPERM)
    activate_dispatcher_session
    checked = false

    HireFire.define_singleton_method(:forked_for_a_job?) do
      checked = true
      HireFire.reset
      HireFire::Configuration.expects(:new).never
      false
    end

    with_tick(0.01) do
      HireFire.after_fork_in_parent(4_000_000)

      assert checked
      assert_nil HireFire.instance_variable_get(:@configuration)
      assert_nil HireFire.instance_variable_get(:@handoff_watch)
      assert_empty Thread.list.select { |thread| thread.name == "hirefire-handoff" }
    ensure
      HireFire.singleton_class.send(:remove_method, :forked_for_a_job?) if HireFire.singleton_class.method_defined?(:forked_for_a_job?, false)
      HireFire.reset
      wait_until { Thread.list.none? { |thread| thread.name == "hirefire-handoff" } }
    end
  end

  def test_after_fork_in_parent_rechecks_handoff_eligibility_under_handoff_lock
    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    ENV["DYNO"] = "web.1"
    Process.stubs(:kill).raises(Errno::EPERM)
    config = HireFire.configuration
    activate_dispatcher_session(config)
    called = false
    checked = false
    config.define_singleton_method(:stop_dispatcher) { |**_| called = true }

    HireFire.define_singleton_method(:forked_for_a_job?) do
      checked = true
      config.mark_http_active!
      false
    end

    with_tick(0.01) do
      HireFire.after_fork_in_parent(4_000_000)

      assert checked
      refute called, "parent must not stop_dispatcher after HTTP became active before acquiring HANDOFF_LOCK"
      assert_nil HireFire.instance_variable_get(:@handoff_watch)
      assert_empty Thread.list.select { |thread| thread.name == "hirefire-handoff" }
    ensure
      HireFire.singleton_class.send(:remove_method, :forked_for_a_job?) if HireFire.singleton_class.method_defined?(:forked_for_a_job?, false)
      HireFire.reset
      wait_until { Thread.list.none? { |thread| thread.name == "hirefire-handoff" } }
    end
  end

  def test_after_fork_in_parent_logs_stop_failure
    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    ENV["DYNO"] = "web.1"
    log = capture_logs
    activate_dispatcher_session
    HireFire.configuration.define_singleton_method(:stop_dispatcher) do |flush: true|
      raise "kaboom"
    end

    HireFire.after_fork_in_parent(Process.pid)

    assert_includes log.string, "[HireFire] After-fork parent stop failed: RuntimeError: kaboom"
    assert_nil HireFire.instance_variable_get(:@handoffs)
  ensure
    HireFire.instance_variable_set(:@configuration, nil)
  end

  def test_installing_the_fork_hooks_again_leaves_one_hook
    HireFire.install_fork_hooks!
    HireFire.install_fork_hooks!

    assert_equal 1, Process.singleton_class.ancestors.count { |ancestor| ancestor.name == "HireFire::ForkHook" }
  end

  def test_fork_hooks_are_not_installed_where_the_platform_cannot_fork
    Process.stubs(:respond_to?).returns(true)
    Process.stubs(:respond_to?).with(:_fork).returns(false)
    Process.singleton_class.expects(:prepend).never

    HireFire.install_fork_hooks!
  end

  def test_real_fork_restarts_child_and_stops_parent
    skip "Process.fork unavailable" unless Process.respond_to?(:fork)
    skip "Process._fork unavailable" unless Process.respond_to?(:_fork)

    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    ENV["DYNO"] = "web.1"
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    stub_request(:post, "https://data.hirefire.io/metrics/lease")
      .to_return(status: 200, headers: {"HireFire-Lease-Granted" => "false"})

    with_tick(0.01) do
      HireFire.boot
      assert HireFire.configuration.dispatcher.running?

      read_io, write_io = IO.pipe
      hold, release = IO.pipe
      pid = Process.fork do
        read_io.close
        release.close
        begin
          running = HireFire.configuration.dispatcher.running?
          write_io.write(running ? "running" : "stopped")
          write_io.close
          hold.read
        ensure
          write_io.close unless write_io.closed?
          hold.close unless hold.closed?
          exit!(0)
        end
      end
      write_io.close
      hold.close
      status = Timeout.timeout(5) { read_io.read }

      assert_equal "running", status
      refute HireFire.configuration.dispatcher.running?,
        "prefork parent must stop after fork so it does not claim empty web liveness"
    ensure
      read_io&.close unless read_io&.closed?
      write_io&.close unless write_io&.closed?
      hold&.close unless hold&.closed?
      release&.close unless release&.closed?
      reap_child(pid)
      HireFire.reset
      wait_until { Thread.list.none? { |thread| thread.name == "hirefire-handoff" } }
    end
  end

  def test_real_fork_keeps_job_only_parent_running
    skip "Process.fork unavailable" unless Process.respond_to?(:fork)
    skip "Process._fork unavailable" unless Process.respond_to?(:_fork)

    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    ENV["DYNO"] = "worker.1"
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    stub_request(:post, "https://data.hirefire.io/metrics/lease")
      .to_return(status: 200, headers: {"HireFire-Lease-Granted" => "false"})

    HireFire.boot
    assert HireFire.configuration.dispatcher.running?
    HireFire.configuration.buffer.sample("worker", "jql", 9)

    read_io, write_io = IO.pipe
    pid = Process.fork do
      read_io.close
      begin
        dispatcher = HireFire.configuration.dispatcher
        running = dispatcher.running?
        buffer_empty = HireFire.configuration.buffer.flush.empty?
        dispatcher.stop
        write_io.write([running ? "running" : "stopped", buffer_empty ? "empty" : "full"].join(","))
      ensure
        write_io.close
        exit!(0)
      end
    end
    write_io.close
    status = Timeout.timeout(5) { read_io.read }
    Process.wait(pid)
    pid = nil

    assert_equal "stopped,empty", status
    assert HireFire.configuration.dispatcher.running?,
      "fork-per-job parent must keep reporting after Process._fork"
  ensure
    read_io&.close unless read_io&.closed?
    write_io&.close unless write_io&.closed?
    reap_child(pid)
  end

  def test_at_exit_stops_the_dispatcher
    skip "Process.fork unavailable" unless Process.respond_to?(:fork)

    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    stub_request(:post, "https://data.hirefire.io/metrics/lease")
      .to_return(status: 200, headers: {"HireFire-Lease-Granted" => "false"})

    read_io, write_io = IO.pipe
    pid = Process.fork do
      read_io.close
      begin
        HireFire.reset
        HireFire.boot
        unless HireFire.configuration.dispatcher.running?
          write_io.write("not_started")
          write_io.close
          exit!(1)
        end

        config = HireFire.configuration
        config.define_singleton_method(:stop_dispatcher) do
          was_running = dispatcher.running?
          dispatcher.stop
          write_io.write(was_running ? "stopped_from_running" : "already_stopped")
          write_io.close
        end
      rescue => e
        write_io.write("error:#{e.class}:#{e.message}")
        write_io.close
        exit!(1)
      end
      exit(0)
    end
    write_io.close
    status = Timeout.timeout(5) { read_io.read }
    Process.wait(pid)
    pid = nil

    assert_equal "stopped_from_running", status
  ensure
    read_io&.close unless read_io&.closed?
    write_io&.close unless write_io&.closed?
    reap_child(pid)
  end

  def test_a_fork_that_resque_makes_for_a_job_is_no_handover
    skip "Process.fork unavailable" unless Process.respond_to?(:fork)
    boot_web_process
    session = HireFire.configuration.dispatcher.instance_variable_get(:@session)

    status = in_a_job_fork { HireFire.configuration.dispatcher.running? ? "running" : "stopped" }

    assert_equal "stopped", status
    assert HireFire.configuration.dispatcher.running?
    assert_same session, HireFire.configuration.dispatcher.instance_variable_get(:@session)
    assert Thread.list.none? { |thread| thread.name == "hirefire-handoff" }
  end

  def test_a_fork_far_below_the_frame_of_resque_is_still_no_handover
    skip "Process.fork unavailable" unless Process.respond_to?(:fork)
    boot_web_process

    status = in_a_job_fork(depth: 64) { HireFire.configuration.dispatcher.running? ? "running" : "stopped" }

    assert_equal "stopped", status
    assert HireFire.configuration.dispatcher.running?
  end

  def test_a_fork_from_a_file_of_another_name_below_resque_is_still_a_handover
    skip "Process.fork unavailable" unless Process.respond_to?(:fork)
    boot_web_process
    session = HireFire.configuration.dispatcher.instance_variable_get(:@session)

    with_tick(0.01) do
      status = in_a_job_fork(file: "lib/resque/pool.rb") do
        HireFire.configuration.dispatcher.running? ? "running" : "stopped"
      end

      assert_equal "running", status
      refute_same session, HireFire.configuration.dispatcher.instance_variable_get(:@session)
    ensure
      HireFire.reset
      wait_until { Thread.list.none? { |thread| thread.name == "hirefire-handoff" } }
    end
  end

  def test_a_web_process_that_forks_a_helper_reports_again_once_the_helper_is_gone
    skip "Process.fork unavailable" unless Process.respond_to?(:fork)
    boot_web_process

    with_tick(0.01) do
      pid = Process.fork { exit!(0) }
      Process.wait(pid)
      pid = nil

      wait_until { HireFire.configuration.dispatcher.running? }
      wait_until { Thread.list.none? { |thread| thread.name == "hirefire-handoff" } }
    ensure
      reap_child(pid)
      HireFire.reset
      wait_until { Thread.list.none? { |thread| thread.name == "hirefire-handoff" } }
    end
  end

  def test_a_web_process_that_handed_over_stays_stopped_while_its_child_lives
    skip "Process.fork unavailable" unless Process.respond_to?(:fork)
    boot_web_process

    with_tick(0.01) do
      hold, release = IO.pipe
      pids = Array.new(2) do
        Process.fork do
          release.close
          hold.read
          exit!(0)
        end
      end
      hold.close
      sleep(0.1)
      refute HireFire.configuration.dispatcher.running?

      release.close
      pids.each { |pid| Process.wait(pid) }
      pids = []
      wait_until { HireFire.configuration.dispatcher.running? }
    ensure
      hold&.close unless hold&.closed?
      release&.close unless release&.closed?
      Array(pids).each { |pid| reap_child(pid) }
      HireFire.reset
      wait_until { Thread.list.none? { |thread| thread.name == "hirefire-handoff" } }
    end
  end

  def test_multi_worker_prefork_starts_every_child_and_keeps_parent_stopped_until_all_exit
    skip "Process.fork unavailable" unless Process.respond_to?(:fork)
    boot_web_process

    with_tick(0.01) do
      hold1, release1 = IO.pipe
      hold2, release2 = IO.pipe
      read1, write1 = IO.pipe
      read2, write2 = IO.pipe

      pid1 = Process.fork do
        read1.close
        release1.close
        hold2.close
        release2.close
        read2.close
        write2.close
        begin
          write1.write(HireFire.configuration.dispatcher.running? ? "running" : "stopped")
          write1.close
          hold1.read
        ensure
          write1.close unless write1.closed?
          hold1.close unless hold1.closed?
          exit!(0)
        end
      end
      write1.close
      hold1.close
      assert_equal "running", Timeout.timeout(5) { read1.read }
      refute HireFire.configuration.dispatcher.running?

      pid2 = Process.fork do
        read2.close
        release2.close
        read1.close
        release1.close
        begin
          write2.write(HireFire.configuration.dispatcher.running? ? "running" : "stopped")
          write2.close
          hold2.read
        ensure
          write2.close unless write2.closed?
          hold2.close unless hold2.closed?
          exit!(0)
        end
      end
      write2.close
      hold2.close
      assert_equal "running", Timeout.timeout(5) { read2.read }
      refute HireFire.configuration.dispatcher.running?

      release1.close
      Process.wait(pid1)
      pid1 = nil
      sleep(0.05)
      refute HireFire.configuration.dispatcher.running?, "parent resumed while worker 2 was still alive"

      release2.close
      Process.wait(pid2)
      pid2 = nil
      wait_until { HireFire.configuration.dispatcher.running? }
      wait_until { Thread.list.none? { |thread| thread.name == "hirefire-handoff" } }
    ensure
      [hold1, release1, hold2, release2, read1, write1, read2, write2].each do |io|
        io&.close unless io&.closed?
      end
      reap_child(pid1)
      reap_child(pid2)
      HireFire.reset
      wait_until { Thread.list.none? { |thread| thread.name == "hirefire-handoff" } }
    end
  end

  def test_unbooted_web_process_fork_does_not_allocate_configuration_or_start_dispatcher
    skip "Process.fork unavailable" unless Process.respond_to?(:fork)
    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    ENV["RENDER_SERVICE_TYPE"] = "web"
    ENV["RENDER_SERVICE_ID"] = "srv-d5abc1def2gh3ijk4lm0"
    assert_nil HireFire.instance_variable_get(:@configuration)

    read_io, write_io = IO.pipe
    pid = Process.fork do
      read_io.close
      begin
        config = HireFire.instance_variable_get(:@configuration)
        write_io.write(config.nil? ? "unallocated" : "allocated:#{config.dispatcher_running?}")
      ensure
        write_io.close
        exit!(0)
      end
    end
    write_io.close
    child_state = Timeout.timeout(5) { read_io.read }
    Process.wait(pid)
    pid = nil

    assert_equal "unallocated", child_state
    assert_nil HireFire.instance_variable_get(:@configuration)
    assert_empty Thread.list.select { |thread| thread.name == "hirefire-handoff" }
  ensure
    read_io&.close unless read_io&.closed?
    write_io&.close unless write_io&.closed?
    reap_child(pid)
    HireFire.reset
    wait_until { Thread.list.none? { |thread| thread.name == "hirefire-handoff" } }
  end

  def test_configured_but_unbooted_web_process_fork_does_not_start_dispatcher_or_handoff
    skip "Process.fork unavailable" unless Process.respond_to?(:fork)
    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    ENV["RENDER_SERVICE_TYPE"] = "web"
    ENV["RENDER_SERVICE_ID"] = "srv-d5abc1def2gh3ijk4lm0"
    HireFire.configuration.logger = Logger.new(StringIO.new)
    refute HireFire.configuration.dispatcher_running?

    read_io, write_io = IO.pipe
    pid = Process.fork do
      read_io.close
      begin
        write_io.write(HireFire.configuration.dispatcher_running? ? "running" : "stopped")
      ensure
        write_io.close
        exit!(0)
      end
    end
    write_io.close
    child_state = Timeout.timeout(5) { read_io.read }
    Process.wait(pid)
    pid = nil

    assert_equal "stopped", child_state
    refute HireFire.configuration.dispatcher_running?
    assert_empty Thread.list.select { |thread| thread.name == "hirefire-handoff" }
  ensure
    read_io&.close unless read_io&.closed?
    write_io&.close unless write_io&.closed?
    reap_child(pid)
    HireFire.reset
    wait_until { Thread.list.none? { |thread| thread.name == "hirefire-handoff" } }
  end

  def test_fork_after_reset_does_not_resurrect_dispatcher_or_handoff
    skip "Process.fork unavailable" unless Process.respond_to?(:fork)
    boot_web_process
    HireFire.reset
    assert_nil HireFire.instance_variable_get(:@configuration)

    read_io, write_io = IO.pipe
    pid = Process.fork do
      read_io.close
      begin
        config = HireFire.instance_variable_get(:@configuration)
        write_io.write(config.nil? ? "unallocated" : "allocated:#{config.dispatcher_running?}")
      ensure
        write_io.close
        exit!(0)
      end
    end
    write_io.close
    child_state = Timeout.timeout(5) { read_io.read }
    Process.wait(pid)
    pid = nil

    assert_equal "unallocated", child_state
    assert_nil HireFire.instance_variable_get(:@configuration)
    assert_empty Thread.list.select { |thread| thread.name == "hirefire-handoff" }
  ensure
    read_io&.close unless read_io&.closed?
    write_io&.close unless write_io&.closed?
    reap_child(pid)
    HireFire.reset
    wait_until { Thread.list.none? { |thread| thread.name == "hirefire-handoff" } }
  end

  def test_fork_after_stop_dispatcher_does_not_resurrect_dispatcher_or_handoff
    skip "Process.fork unavailable" unless Process.respond_to?(:fork)
    boot_web_process
    HireFire.configuration.stop_dispatcher
    refute HireFire.configuration.dispatcher_running?

    read_io, write_io = IO.pipe
    pid = Process.fork do
      read_io.close
      begin
        write_io.write(HireFire.configuration.dispatcher_running? ? "running" : "stopped")
      ensure
        write_io.close
        exit!(0)
      end
    end
    write_io.close
    child_state = Timeout.timeout(5) { read_io.read }
    Process.wait(pid)
    pid = nil

    assert_equal "stopped", child_state
    refute HireFire.configuration.dispatcher_running?
    assert_empty Thread.list.select { |thread| thread.name == "hirefire-handoff" }
  ensure
    read_io&.close unless read_io&.closed?
    write_io&.close unless write_io&.closed?
    reap_child(pid)
    HireFire.reset
    wait_until { Thread.list.none? { |thread| thread.name == "hirefire-handoff" } }
  end

  def test_the_wait_for_the_children_pauses_one_tick_between_two_looks
    skip "Process.fork unavailable" unless Process.respond_to?(:fork)
    boot_web_process

    with_tick(0.01) do
      sleeps = Queue.new
      HireFire.define_singleton_method(:sleep) do |seconds|
        sleeps << seconds
        Kernel.sleep(seconds)
      end
      hold, release = IO.pipe
      pid = Process.fork do
        release.close
        hold.read
        exit!(0)
      end
      hold.close

      assert_equal 0.01, Timeout.timeout(5) { sleeps.pop }
      release.close
      Process.wait(pid)
      pid = nil
      wait_until { HireFire.configuration.dispatcher.running? }
    ensure
      hold&.close unless hold&.closed?
      release&.close unless release&.closed?
      reap_child(pid)
      HireFire.reset
      wait_until { Thread.list.none? { |thread| thread.name == "hirefire-handoff" } }
      HireFire.singleton_class.send(:remove_method, :sleep) if HireFire.singleton_class.method_defined?(:sleep, false)
    end
  end

  def test_a_web_process_that_has_served_a_request_keeps_reporting_when_it_forks_and_its_child_reports_nothing
    skip "Process.fork unavailable" unless Process.respond_to?(:fork)
    boot_web_process
    HireFire::Middleware.new(->(_env) { [200, {}, []] }).call("HTTP_X_REQUEST_START" => "t=#{Time.now.to_f}")

    read_io, write_io = IO.pipe
    pid = Process.fork do
      read_io.close
      write_io.write(HireFire.configuration.dispatcher.running? ? "running" : "stopped")
      write_io.close
      exit!(0)
    end
    write_io.close
    child = Timeout.timeout(5) { read_io.read }
    Process.wait(pid)
    pid = nil

    assert_equal "stopped", child
    assert HireFire.configuration.dispatcher.running?
    assert_empty Thread.list.select { |thread| thread.name == "hirefire-handoff" }
  ensure
    read_io&.close unless read_io&.closed?
    write_io&.close unless write_io&.closed?
    reap_child(pid)
  end

  def test_a_reset_after_a_handover_is_not_undone_when_the_child_is_gone
    skip "Process.fork unavailable" unless Process.respond_to?(:fork)
    boot_web_process

    with_tick(0.01) do
      HireFire::Log.stubs(:safe)
      HireFire::Log.expects(:safe).with(anything, :error, includes("After-fork resume failed")).never
      pid = Process.fork { exit!(0) }
      HireFire.reset
      Process.wait(pid)
      pid = nil

      wait_until { Thread.list.none? { |thread| thread.name == "hirefire-handoff" } }
      refute HireFire.configuration.dispatcher.running?
    ensure
      reap_child(pid)
      HireFire.reset
      wait_until { Thread.list.none? { |thread| thread.name == "hirefire-handoff" } }
    end
  end

  def test_a_parent_that_started_again_on_its_own_is_left_alone
    skip "Process.fork unavailable" unless Process.respond_to?(:fork)
    boot_web_process

    with_tick(0.01) do
      hold, release = IO.pipe
      pid = Process.fork do
        release.close
        hold.read
        exit!(0)
      end
      hold.close
      refute HireFire.configuration.dispatcher.running?
      HireFire::Dispatcher.any_instance.expects(:start).once.returns(true)
      HireFire::Dispatcher.any_instance.stubs(:running?).returns(true)

      HireFire.configuration.dispatcher.start
      wait_until { Thread.list.none? { |thread| thread.name == "hirefire-handoff" } }
    ensure
      hold&.close unless hold&.closed?
      release&.close unless release&.closed?
      reap_child(pid)
      HireFire.reset
      wait_until { Thread.list.none? { |thread| thread.name == "hirefire-handoff" } }
    end
  end

  def test_a_handover_applies_only_to_a_platform_web_process_that_has_not_served_a_request
    ENV["DYNO"] = "worker.1"
    refute HireFire.configuration.prefork_web_handoff?

    ENV["DYNO"] = "web.1"
    assert HireFire.configuration.prefork_web_handoff?

    HireFire.configuration.mark_http_active!
    refute HireFire.configuration.prefork_web_handoff?

    ENV["DYNO"] = nil
    refute HireFire.configuration.prefork_web_handoff?
  end

  def test_fork_inside_a_signal_handler_succeeds_when_unconfigured_and_when_booted
    skip "Process.fork unavailable" unless Process.respond_to?(:fork)

    unconfigured = ruby_child(<<~'RUBY')
      require "hirefire-resource"
      read_io, write_io = IO.pipe
      done = false
      pid = nil
      parent_error = nil
      Signal.trap("USR2") do
        begin
          pid = Process.fork do
            read_io.close
            write_io.write("child_ok")
            write_io.close
            exit!(0)
          end
        rescue => e
          parent_error = "#{e.class}: #{e.message}"
        ensure
          done = true
        end
      end
      Process.kill("USR2", Process.pid)
      sleep(0.005) until done
      write_io.close
      child_output = read_io.read
      read_io.close
      exit_status = pid ? Process.wait2(pid).last.exitstatus : nil
      {"parent_error" => parent_error, "pid" => pid, "child_output" => child_output, "exit_status" => exit_status}
    RUBY

    assert_nil unconfigured["parent_error"]
    assert_kind_of Integer, unconfigured["pid"]
    assert_operator unconfigured["pid"], :>, 0
    assert_equal "child_ok", unconfigured["child_output"]
    assert_equal 0, unconfigured["exit_status"]

    server = FakeServer.new do |request|
      if request.path == "/metrics/lease"
        {status: 200, headers: {"HireFire-Lease-Granted" => "false"}}
      else
        {status: 200}
      end
    end
    begin
      booted_web = ruby_child(<<~'RUBY', {"HIREFIRE_TOKEN" => "test-token", "HIREFIRE_DATA_URL" => server.url, "DYNO" => "web.1"})
        require "hirefire-resource"
        HireFire.configuration.logger = Logger.new(File::NULL)
        HireFire.boot
        read_io, write_io = IO.pipe
        hold, release = IO.pipe
        done = false
        pid = nil
        parent_error = nil
        Signal.trap("USR2") do
          begin
            pid = Process.fork do
              read_io.close
              release.close
              write_io.write(HireFire.configuration.dispatcher.running? ? "running" : "stopped")
              write_io.close
              hold.read
              hold.close
              exit!(0)
            end
          rescue => e
            parent_error = "#{e.class}: #{e.message}"
          ensure
            done = true
          end
        end
        Process.kill("USR2", Process.pid)
        sleep(0.005) until done
        write_io.close
        hold.close
        child_output = read_io.read
        read_io.close
        parent_running = HireFire.configuration.dispatcher.running?
        release.close
        exit_status = pid ? Process.wait2(pid).last.exitstatus : nil
        HireFire.reset
        {
          "parent_error" => parent_error,
          "pid" => pid,
          "child_output" => child_output,
          "parent_running" => parent_running,
          "exit_status" => exit_status
        }
      RUBY

      assert_nil booted_web["parent_error"]
      assert_kind_of Integer, booted_web["pid"]
      assert_operator booted_web["pid"], :>, 0
      assert_equal "running", booted_web["child_output"]
      assert_equal false, booted_web["parent_running"]
      assert_equal 0, booted_web["exit_status"]

      booted_worker = ruby_child(<<~'RUBY', {"HIREFIRE_TOKEN" => "test-token", "HIREFIRE_DATA_URL" => server.url, "DYNO" => "worker.1"})
        require "hirefire-resource"
        HireFire.configuration.logger = Logger.new(File::NULL)
        HireFire.boot
        read_io, write_io = IO.pipe
        done = false
        pid = nil
        parent_error = nil
        Signal.trap("USR2") do
          begin
            pid = Process.fork do
              read_io.close
              write_io.write(HireFire.configuration.dispatcher.running? ? "running" : "stopped")
              write_io.close
              exit!(0)
            end
          rescue => e
            parent_error = "#{e.class}: #{e.message}"
          ensure
            done = true
          end
        end
        Process.kill("USR2", Process.pid)
        sleep(0.005) until done
        write_io.close
        child_output = read_io.read
        read_io.close
        parent_running = HireFire.configuration.dispatcher.running?
        exit_status = pid ? Process.wait2(pid).last.exitstatus : nil
        HireFire.reset
        {
          "parent_error" => parent_error,
          "pid" => pid,
          "child_output" => child_output,
          "parent_running" => parent_running,
          "exit_status" => exit_status
        }
      RUBY

      assert_nil booted_worker["parent_error"]
      assert_kind_of Integer, booted_worker["pid"]
      assert_operator booted_worker["pid"], :>, 0
      assert_equal "stopped", booted_worker["child_output"]
      assert_equal true, booted_worker["parent_running"]
      assert_equal 0, booted_worker["exit_status"]
    ensure
      server.stop
    end
  end

  def test_daemon_inside_a_signal_handler_succeeds_when_unconfigured_and_when_booted
    skip "Process.fork unavailable" unless Process.respond_to?(:fork)

    unconfigured = ruby_child(<<~'RUBY')
      require "hirefire-resource"
      read_io, write_io = IO.pipe
      pid = Process.fork do
        read_io.close
        done = false
        Signal.trap("USR2") do
          begin
            result = Process.daemon(true, true)
            write_io.write("ok:#{result}:#{HireFire.instance_variable_get(:@configuration).nil?}")
          rescue => e
            write_io.write("err:#{e.class}:#{e.message}")
          ensure
            write_io.close unless write_io.closed?
            done = true
          end
        end
        Process.kill("USR2", Process.pid)
        sleep(0.005) until done
        exit!(0)
      end
      write_io.close
      output = read_io.read
      read_io.close
      Process.wait(pid)
      output
    RUBY

    assert_equal "ok:0:true", unconfigured

    server = FakeServer.new do |request|
      if request.path == "/metrics/lease"
        {status: 200, headers: {"HireFire-Lease-Granted" => "false"}}
      else
        {status: 200}
      end
    end
    begin
      booted = ruby_child(<<~'RUBY', {"HIREFIRE_TOKEN" => "test-token", "HIREFIRE_DATA_URL" => server.url, "DYNO" => "web.1"})
        require "hirefire-resource"
        HireFire.configuration.logger = Logger.new(File::NULL)
        read_io, write_io = IO.pipe
        pid = Process.fork do
          read_io.close
          HireFire.boot
          done = false
          outcome = nil
          Signal.trap("USR2") do
            begin
              result = Process.daemon(true, true)
              running = HireFire.configuration.dispatcher.running?
              outcome = "ok:#{result}:#{running}"
            rescue => e
              outcome = "err:#{e.class}:#{e.message}"
            ensure
              done = true
            end
          end
          Process.kill("USR2", Process.pid)
          sleep(0.005) until done
          HireFire.reset
          write_io.write(outcome)
          write_io.close
          exit!(0)
        end
        write_io.close
        output = read_io.read
        read_io.close
        Process.wait(pid)
        output
      RUBY

      assert_equal "ok:0:true", booted
    ensure
      server.stop
    end
  end

  def test_fork_and_daemon_hooks_tolerate_trap_context_thread_errors_and_nil_config_failures
    handoff_lock = HireFire.const_get(:HANDOFF_LOCK)
    config_lock = HireFire.const_get(:CONFIGURATION_LOCK)
    trap_error = ThreadError.new("can't be called from trap context")

    handoff_lock.stubs(:synchronize).raises(trap_error)
    config_lock.stubs(:synchronize).raises(trap_error)

    assert_nil HireFire.after_fork_in_child
    assert_nil HireFire.after_fork_in_parent(4_000_000)
    assert_nil HireFire.after_daemon(false)
    assert_nil HireFire.instance_variable_get(:@configuration)

    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    ENV["DYNO"] = "web.1"
    config = HireFire::Configuration.new
    config.logger = NULL_LOGGER
    HireFire.instance_variable_set(:@configuration, config)
    session = activate_dispatcher_session(config)
    dispatcher = config.dispatcher
    dispatcher.instance_variable_get(:@mutex).stubs(:synchronize).raises(trap_error)
    session.instance_variable_get(:@mutex).stubs(:synchronize).raises(trap_error)
    config.instance_variable_get(:@mutex).stubs(:synchronize).raises(trap_error)
    config.buffer.instance_variable_get(:@mutex).stubs(:synchronize).raises(trap_error)
    session.stubs(:alive?).returns(true)

    target = Object.new
    target.define_singleton_method(:daemon) { |*_args| 0 }
    target.singleton_class.prepend(HireFire.const_get(:ForkHook))
    dispatcher.expects(:start).once.returns(true)
    assert_equal 0, target.daemon(true, true)

    dispatcher.unstub(:start)
    dispatcher.expects(:start).once.returns(true)
    HireFire.after_fork_in_child

    dispatcher.unstub(:start)
    Process.stubs(:kill).raises(Errno::EPERM)
    with_tick(0.01) do
      HireFire.after_fork_in_parent(4_000_000)
      assert_equal [4_000_000], HireFire.instance_variable_get(:@handoffs)
    ensure
      handoff_lock.unstub(:synchronize)
      config_lock.unstub(:synchronize)
      dispatcher.instance_variable_get(:@mutex).unstub(:synchronize)
      session.instance_variable_get(:@mutex).unstub(:synchronize)
      config.instance_variable_get(:@mutex).unstub(:synchronize)
      config.buffer.instance_variable_get(:@mutex).unstub(:synchronize)
      HireFire.reset
      wait_until { Thread.list.none? { |thread| thread.name == "hirefire-handoff" } }
    end

    HireFire.instance_variable_set(:@configuration, nil)
    handoff_lock.stubs(:synchronize).raises(RuntimeError, "lock boom")
    config_lock.stubs(:synchronize).raises(RuntimeError, "lock boom")
    HireFire::Configuration.expects(:new).never

    assert_nil HireFire.after_fork_in_child
    assert_nil HireFire.after_fork_in_parent(4_000_000)
    assert_nil HireFire.after_daemon(false)
    assert_nil HireFire.after_daemon(true)
  ensure
    handoff_lock&.unstub(:synchronize)
    config_lock&.unstub(:synchronize)
  end

  private

  def activate_dispatcher_session(config = HireFire.configuration)
    dispatcher = config.dispatcher
    session = HireFire::Dispatcher::Session.new(config)
    session.define_singleton_method(:join) { |_timeout| true }
    session.define_singleton_method(:flush) { nil }
    dispatcher.instance_variable_set(:@session, session)
    dispatcher.instance_variable_set(:@pid, Process.pid)
    session
  end

  def boot_web_process
    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    ENV["DYNO"] = "web.1"
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    stub_request(:post, "https://data.hirefire.io/metrics/lease")
      .to_return(status: 200, headers: {"HireFire-Lease-Granted" => "false"})
    HireFire.boot
    assert HireFire.configuration.dispatcher.running?
  end

  def in_a_job_fork(file: "lib/resque/worker.rb", depth: 0)
    Dir.mktmpdir do |directory|
      path = File.join(directory, file)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, "HireFireTestForker = ->(forker) { forker.call }\n")
      load(path)
      read_io, write_io = IO.pipe
      child = proc do
        read_io.close
        write_io.write(yield)
      ensure
        write_io.close
        exit!(0)
      end
      pid = HireFireTestForker.call(-> { fork_below(depth, &child) })
      write_io.close
      status = Timeout.timeout(5) { read_io.read }
      Process.wait(pid)
      pid = nil
      status
    ensure
      read_io&.close unless read_io&.closed?
      write_io&.close unless write_io&.closed?
      reap_child(pid)
      Object.send(:remove_const, :HireFireTestForker) if defined?(HireFireTestForker)
    end
  end

  def reap_child(pid)
    return unless pid

    begin
      Process.kill("KILL", pid)
    rescue Errno::ESRCH
      nil
    end
    Process.wait(pid)
  rescue Errno::ECHILD
    nil
  end

  def fork_below(depth, &child)
    depth.zero? ? fork(&child) : fork_below(depth - 1, &child)
  end

  def with_tick(seconds, &block)
    with_const(HireFire::Dispatcher::Session, :TICK, seconds, &block)
  end
end
