# frozen_string_literal: true

require "test_helper"

class HireFire::Dispatcher::SessionTest < Minitest::Test
  def setup
    super
    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    @log = capture_logs
  end

  def test_dispatches_web_worker_cpu_and_wrk_metrics_and_logs_verbose
    ENV["HIREFIRE_VERBOSE"] = "1"
    ENV["DYNO"] = "web.1"
    HireFire::Source::CPU::Usage.stubs(:available_cpus).returns(1.0)
    HireFire::Source::CPU::Usage.stubs(:reading).returns([0.0, :cgroup_v2], [0.5, :cgroup_v2])
    stub_lease(granted: true)
    bodies = capture_ingest_bodies
    configure_workers_only

    Timecop.freeze(Time.at(1000)) { session.report }
    Timecop.freeze(Time.at(1001)) do
      HireFire.configuration.buffer.sample("web", "rqt", 10)
      HireFire.configuration.buffer.sample("web", "rqt", 20)
      HireFire.configuration.buffer.sample("web", "rqt", 30)
      HireFire.configuration.buffer.sample("worker", "jqs", 12)
      HireFire.configuration.buffer.sample("worker", "wrk", 3)
      job_queue_pass
      session.report
    end

    web = bodies.last.find { |e| e["name"] == "web" }
    worker = bodies.last.find { |e| e["name"] == "worker" }
    assert_equal({"1001" => [20.0, 3]}, web.dig("metrics", "rqt"))
    assert_equal({"1001" => 50.0}, web.dig("metrics", "cpu"))
    assert_equal 12, worker.dig("metrics", "jqs", "1001")
    assert_equal 3, worker.dig("metrics", "wrk", "1001")
    assert_equal 42, worker.dig("metrics", "jql", "1001")
    assert_includes @log.string, "Dispatching metrics"
    assert_includes @log.string, "sample_job_queues wave_ms="
  end

  def test_verbose_dispatching_metrics_log_escapes_unicode_line_separators
    ENV["HIREFIRE_VERBOSE"] = "1"
    capture_ingest_bodies

    Timecop.freeze(Time.at(1001)) do
      HireFire.configuration.buffer.sample("wor\u2028\u2029\u0085ker", "jqs", 5)
      session.report
    end

    dispatch_lines = log_lines(@log).select { |line| line.include?("Dispatching metrics:") }
    assert_equal 1, dispatch_lines.size
    line = dispatch_lines.first
    refute_includes line, "\u2028"
    refute_includes line, "\u2029"
    refute_includes line, "\u0085"
    assert_includes line, 'wor\u2028\u2029\x85ker'
  end

  def test_no_dispatch_when_nothing_configured_and_report_never_runs_job_samplers
    sampled = false
    HireFire.configuration.dyno(:worker) { sampled = true }
    session.report
    assert_not_requested(:post, "https://data.hirefire.io/metrics/ingest")
    assert_not_requested(:post, "https://data.hirefire.io/metrics/lease")
    refute sampled
  end

  def test_rqt_liveness_claim_backfill_cap_busy_slots_and_failure_reclaim
    ENV["DYNO"] = "web.1"
    bodies = capture_ingest_bodies

    Timecop.freeze(Time.at(1000)) { session.report }
    assert_equal({"1000" => []}, bodies[0][0].dig("metrics", "rqt"))

    Timecop.freeze(Time.at(1003)) do
      HireFire.configuration.buffer.sample("web", "rqt", 5)
      session.report
    end
    assert_equal({"1001" => [], "1002" => [], "1003" => [5.0, 1]}, bodies[1][0].dig("metrics", "rqt"))

    Timecop.freeze(Time.at(1004)) { HireFire.configuration.requests.start(1) }
    Timecop.freeze(Time.at(1007)) { session.report }
    assert_equal({"1004" => []}, bodies[2][0].dig("metrics", "rqt"))

    Timecop.freeze(Time.at(1009)) do
      HireFire.configuration.requests.finish
      session.report
    end
    assert_equal %w[1005 1006 1007 1008 1009], bodies[3][0].dig("metrics", "rqt").keys

    Timecop.freeze(Time.at(1150)) { session.report }
    keys = bodies[4][0].dig("metrics", "rqt").keys.map(&:to_i)
    assert_equal 1150 - HireFire::Dispatcher::Payload::RQT_BACKFILL_LIMIT, keys.min
    assert_equal 1150, keys.max
  end

  def test_non_web_and_unresolved_identity_do_not_heartbeat_but_deliver_real_samples
    bodies = capture_ingest_bodies
    Timecop.freeze(Time.at(1000)) { session.report }
    assert_empty bodies

    ENV["DYNO"] = "worker.1"
    Timecop.freeze(Time.at(1000)) { session.report }
    assert_empty bodies

    Timecop.freeze(Time.at(1001)) do
      HireFire.configuration.buffer.sample("web", "rqt", 12)
      session.report
    end
    assert_equal({"1001" => [12.0, 1]}, bodies[0][0].dig("metrics", "rqt"))
  end

  def test_unauthorized_and_413_advance_watermark_without_repopulating_or_backing_off
    ENV["DYNO"] = "web.1"
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 401)
    Timecop.freeze(Time.at(1000)) do
      HireFire.configuration.buffer.sample("web", "rqt", 7)
      session.report
    end
    assert_nil HireFire.configuration.buffer.flush.dig("web", "rqt")
    assert_equal %w[1001 1002], seconds_claimed_at(1002)
    refute_includes @log.string, "Dispatch error"

    stub_request(:post, "https://data.hirefire.io/metrics/ingest")
      .to_return(status: 413, body: '{"error":"payload too large"}')
    Timecop.freeze(Time.at(1003)) do
      HireFire.configuration.buffer.sample("web", "rqt", 9)
      session.report
    end
    assert_nil HireFire.configuration.buffer.flush.dig("web", "rqt")
    assert_equal %w[1004 1005], seconds_claimed_at(1005)
    assert_includes @log.string, "Dropped metrics payload"

    @session = nil
    attempts = []
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return do |_request|
      attempts << Time.now.to_i
      {status: attempts.size.odd? ? 401 : 413}
    end
    (2000..2004).each { |second| Timecop.freeze(Time.at(second)) { session.report } }
    assert_equal [2000, 2001, 2002, 2003, 2004], attempts
  end

  def test_unauthorized_does_not_log_recovery_for_dispatch_failures_or_payload_drops
    ENV["DYNO"] = "web.1"
    attempts = []
    statuses = [500, 500, 401, 200]
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return do |_request|
      attempts << Time.now.to_i
      {status: statuses.shift || 200}
    end
    (1000..1007).each { |second| Timecop.freeze(Time.at(second)) { session.report } }

    assert_equal [1000, 1002, 1006, 1007], attempts
    refute_includes @log.string, "Dispatch recovered"

    @session = nil
    @log = capture_logs
    statuses = [413, 413, 401, 200]
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return do |_request|
      {status: statuses.shift || 200}
    end
    (2000..2002).each { |second| Timecop.freeze(Time.at(second)) { session.report } }
    refute_includes @log.string, "Metrics payload recovered"

    Timecop.freeze(Time.at(2003)) { session.report }
    assert_equal 1, @log.string.scan("Metrics payload recovered after 2 failed attempts.").size

    @session = nil
    @log = capture_logs
    statuses = [500, 500, 413]
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return do |_request|
      {status: statuses.shift || 200}
    end
    (3000..3006).each { |second| Timecop.freeze(Time.at(second)) { session.report } }
    assert_equal 1, @log.string.scan("Dispatch recovered after 2 failed attempts.").size
  end

  def test_dispatch_failure_repopulates_only_rqt_and_reclaims_seconds_on_next_success
    ENV["DYNO"] = "web.1"
    HireFire::Source::CPU::Usage.stubs(:available_cpus).returns(1.0)
    HireFire::Source::CPU::Usage.stubs(:reading).returns([0.0, :cgroup_v2], [0.5, :cgroup_v2])
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 500)

    Timecop.freeze(Time.at(1000)) { session.report }
    Timecop.freeze(Time.at(1002)) do
      HireFire.configuration.buffer.sample("web", "rqt", 7)
      HireFire.configuration.buffer.sample("worker", "jql", 3)
      session.report
    end

    flushed = HireFire.configuration.buffer.flush
    assert_equal({sum: 7.0, count: 1}, flushed.dig("web", "rqt", 1002))
    assert_nil flushed.dig("web", "cpu")
    assert_nil flushed.dig("worker", "jql")

    @session = nil
    bodies = []
    calls = 0
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return do |request|
      calls += 1
      bodies << JSON.parse(request.body)
      {status: (calls == 2) ? 500 : 200}
    end
    Timecop.freeze(Time.at(2000)) { session.report }
    Timecop.freeze(Time.at(2003)) { session.report }
    Timecop.freeze(Time.at(2005)) { session.report }
    assert_equal %w[2001 2002 2003 2004 2005], bodies[2][0].dig("metrics", "rqt").keys.sort
  end

  def test_halt_flush_and_abandon_behavior
    ENV["DYNO"] = "web.1"
    ingest = stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    HireFire.configuration.buffer.sample("web", "rqt", 10)
    session.halt
    session.report
    assert_not_requested ingest
    assert HireFire.configuration.buffer.flush.dig("web", "rqt")

    @session = nil
    bodies = []
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return do |request|
      bodies << JSON.parse(request.body)
      session.halt(handoff: true)
      {status: (bodies.size == 1) ? 500 : 200}
    end
    Timecop.freeze(Time.at(1000)) do
      HireFire.configuration.buffer.sample("web", "rqt", 10)
      session.report
      session.flush
    end
    assert_equal({"1000" => [10.0, 1]}, bodies[1][0].dig("metrics", "rqt"))

    @session = nil
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return do |_request|
      session.halt
      {status: 500}
    end
    Timecop.freeze(Time.at(1000)) do
      HireFire.configuration.buffer.sample("web", "rqt", 10)
      session.report
    end
    assert_empty HireFire.configuration.buffer.flush

    @session = nil
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    closes = 0
    session.instance_variable_get(:@client).stubs(:close).with { closes += 1 }
    session.start
    session.halt(handoff: true)
    assert session.join(2)
    assert_equal 0, closes
    session.abandon
    assert_equal 1, closes
  end

  def test_dispatch_frequency_header_clamping_monotonic_pacing_and_401_413_headers
    ENV["DYNO"] = "web.1"
    stub_request(:post, "https://data.hirefire.io/metrics/ingest")
      .to_return(status: 200, headers: {"HireFire-Dispatch-Frequency" => "5"})
    [1000, 1002, 1004, 1005].each { |second| Timecop.freeze(Time.at(second)) { session.report } }
    assert_requested(:post, "https://data.hirefire.io/metrics/ingest", times: 2)

    @session = nil
    WebMock.reset_executed_requests!
    stub_request(:post, "https://data.hirefire.io/metrics/ingest")
      .to_return(status: 200, headers: {"HireFire-Dispatch-Frequency" => "999"})
    Timecop.freeze(Time.at(1000)) { session.report }
    Timecop.freeze(Time.at(1000 + HireFire::Dispatcher::Session::MAX_DISPATCH_FREQUENCY - 1)) { session.report }
    assert_requested(:post, "https://data.hirefire.io/metrics/ingest", times: 1)
    Timecop.freeze(Time.at(1000 + HireFire::Dispatcher::Session::MAX_DISPATCH_FREQUENCY)) { session.report }
    assert_requested(:post, "https://data.hirefire.io/metrics/ingest", times: 2)

    %w[0 nonsense].each do |bad|
      @session = nil
      WebMock.reset_executed_requests!
      stub_request(:post, "https://data.hirefire.io/metrics/ingest")
        .to_return(status: 200, headers: {"HireFire-Dispatch-Frequency" => bad})
      Timecop.freeze(Time.at(1000)) { session.report }
      Timecop.freeze(Time.at(1001)) { session.report }
      assert_requested(:post, "https://data.hirefire.io/metrics/ingest", times: 2)
    end

    @session = nil
    bodies = capture_ingest_bodies
    Timecop.freeze(Time.at(1000)) do
      HireFire::Clock.stubs(:monotonic).returns(500.0)
      session.report
      HireFire::Clock.stubs(:monotonic).returns(500.9)
      session.report
      assert_equal 1, bodies.size
      HireFire::Clock.stubs(:monotonic).returns(501.0)
      session.report
    end
    HireFire::Clock.unstub(:monotonic)
    assert_equal 2, bodies.size

    [401, 413].each do |status|
      @session = nil
      attempts = []
      stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return do |_request|
        attempts << Time.now.to_i
        {status: status, headers: {"HireFire-Dispatch-Frequency" => "10"}}
      end
      (1000..1025).each { |second| Timecop.freeze(Time.at(second)) { session.report } }
      assert_equal [1000, 1010, 1020], attempts
    end
  end

  def test_exponential_backoff_recovery_and_server_frequency_base
    ENV["DYNO"] = "web.1"
    attempts = []
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return do |_request|
      attempts << Time.now.to_i
      {status: 500}
    end
    (1000..1125).each { |second| Timecop.freeze(Time.at(second)) { session.report } }
    assert_equal [1000, 1002, 1006, 1014, 1030, 1060, 1090, 1120], attempts

    @session = nil
    attempts.clear
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return do |_request|
      attempts << Time.now.to_i
      {status: (attempts.size <= 3) ? 500 : 200}
    end
    (1000..1017).each { |second| Timecop.freeze(Time.at(second)) { session.report } }
    assert_equal [1000, 1002, 1006, 1014, 1015, 1016, 1017], attempts
    assert_equal 1, @log.string.scan("Dispatch recovered after 3 failed attempts.").size

    @session = nil
    attempts.clear
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return do |_request|
      attempts << Time.now.to_i
      (attempts.size == 1) ? {status: 200, headers: {"HireFire-Dispatch-Frequency" => "5"}} : {status: 503}
    end
    (1000..1070).each { |second| Timecop.freeze(Time.at(second)) { session.report } }
    assert_equal [1000, 1005, 1015, 1035, 1065], attempts
  end

  def test_dispatch_survives_invalid_utf8_network_errors_and_buffer_flush_errors
    ENV["DYNO"] = "web.1"
    attempts = []
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return do |_request|
      attempts << Time.now.to_i
      raise SocketError, "getaddrinfo: \xE9chec"
    end
    (1000..1020).each { |second| Timecop.freeze(Time.at(second)) { session.report } }
    assert_equal [1000, 1002, 1006, 1014], attempts
    assert_includes @log.string, "Network error (SocketError: getaddrinfo: \uFFFDchec).\n"

    HireFire.configuration.buffer.stubs(:flush).raises(RuntimeError.new("boom"))
    Timecop.freeze(Time.at(2000)) { session.report }
    assert_includes @log.string, "Dispatch error: RuntimeError: boom"
  end

  def test_oversized_payload_limit_drop_and_watermark_advance
    ENV["DYNO"] = "web.1"
    limit = HireFire::Dispatcher::Session::PAYLOAD_SIZE_LIMIT
    ingest = stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)

    Timecop.freeze(Time.at(1000)) do
      HireFire.configuration.buffer.sample("web", "rqt", 1)
      JSON.stubs(:generate).returns("e" * limit)
      session.report
    end
    assert_requested ingest, times: 1
    refute_includes @log.string, "Dropped metrics payload"

    Timecop.freeze(Time.at(1010)) do
      HireFire.configuration.buffer.sample("web", "rqt", 1)
      JSON.stubs(:generate).returns("o" * (limit + 1))
      session.report
    end
    assert_requested ingest, times: 1
    assert_includes @log.string, "#{limit + 1} bytes exceeds the #{limit}-byte limit"
    JSON.unstub(:generate)

    assert_equal %w[1011 1012], seconds_claimed_at(1012)
  end

  def test_sample_trace_attachment_stripping_413_clear_and_concurrent_round
    limit = HireFire::Dispatcher::Session::PAYLOAD_SIZE_LIMIT
    stub_lease(granted: true, trace: true)
    bodies = []
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return do |request|
      bodies << request.body
      {status: 200}
    end
    configure_workers_only

    job_queue_pass
    session.report
    parsed = JSON.parse(bodies.last)
    assert parsed.first.key?("sample_trace")
    assert_equal 2, parsed.first["sample_trace"]["ops"].size
    assert_equal [nil, nil], parsed.first["sample_trace"]["ops"].map { |op| op["adapter"] }
    parsed.drop(1).each { |entry| refute entry.key?("sample_trace") }

    send_with_pad = lambda do |pad|
      HireFire::Sampler.any_instance.stubs(:round).returns({"wave_ms" => 1.0, "ops" => [], "pad" => "x" * pad})
      run = HireFire::Dispatcher::Session.new(HireFire.configuration)
      run.renew
      run.sample
      HireFire.configuration.buffer.sample("worker", "jql", 1)
      run.report
      bodies.last
    end

    Timecop.freeze(Time.at(1000)) do
      base = send_with_pad.call(0).bytesize
      exact = send_with_pad.call(limit - base)
      over = send_with_pad.call(limit - base + 1)
      assert_equal limit, exact.bytesize
      assert_includes exact, "sample_trace"
      refute_includes over, "sample_trace"
      assert_equal %([{"name":"worker","metrics":{"jql":{"1000":1}}}]), over
    end

    HireFire::Sampler.any_instance.unstub(:round)
    @session = nil
    bodies.clear
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return do |request|
      bodies << request.body
      {status: (bodies.size == 1) ? 413 : 200}
    end
    Timecop.freeze(Time.at(2000)) do
      job_queue_pass
      session.report
    end
    Timecop.freeze(Time.at(2002)) do
      HireFire.configuration.buffer.sample("worker", "jql", 2)
      session.report
    end
    assert_includes bodies[0], "sample_trace"
    refute_includes bodies[1], "sample_trace"

    @session = nil
    bodies.clear
    in_request = Queue.new
    release = Queue.new
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return do |request|
      bodies << request.body
      if bodies.size == 1
        in_request << true
        release.pop
      end
      {status: 200}
    end
    now = HireFire::Clock.monotonic
    job_queue_pass
    dispatch = Thread.new { session.report }
    in_request.pop
    HireFire::Clock.stubs(:monotonic).returns(now + 100)
    job_queue_pass
    release << true
    dispatch.join
    HireFire::Clock.stubs(:monotonic).returns(now + 200)
    session.report
    assert_includes bodies[0], "sample_trace"
    assert_includes bodies[1], "sample_trace"
  end

  def test_sample_trace_handles_overflow_floats_deep_nesting_and_unencodable_trace_fallback
    deep = "#{"{\"a\":" * 96}1#{"}" * 96}"
    lease_body = %({"version":1,"trace":true,"job_queues":[{"name":"worker","strategy":"jql","adapter":null,"queues":[],"options":{"x":1e1000,"deep":#{deep}}}]})
    stub_request(:post, "https://data.hirefire.io/metrics/lease")
      .to_return(status: 200, headers: {"HireFire-Lease-Granted" => "true", "HireFire-Sample-Frequency" => "15"}, body: lease_body)
    bodies = capture_ingest_bodies
    HireFire.configuration.dyno(:worker) { 42 }

    Timecop.freeze(Time.at(1000)) do
      job_queue_pass
      session.report
    end

    assert_equal 1, bodies.size
    assert_equal 42, bodies[0].first.dig("metrics", "jql", "1000")
    assert_nil bodies[0].first.dig("sample_trace", "ops", 0, "options", "x")
    refute_includes @log.string, "Dispatch error"

    nested = 98.times.reduce(1) { |acc, _| {"a" => acc} }
    [
      {"wave_ms" => 1.0, "ops" => [{"options" => {"bad" => Float::INFINITY}}]},
      {"wave_ms" => 1.0, "ops" => [{"options" => nested}]}
    ].each_with_index do |poison_trace, index|
      @session = nil
      bodies.clear
      stub_lease(granted: true, trace: true)
      HireFire::Sampler.any_instance.stubs(:round).returns(poison_trace)

      Timecop.freeze(Time.at(2000 + index * 10)) do
        job_queue_pass
        HireFire.configuration.buffer.sample("worker", "jql", 7)
        session.report
      end

      assert_equal 1, bodies.size
      assert_equal 7, bodies[0].first.dig("metrics", "jql").values.first
      refute bodies[0].first.key?("sample_trace")
      assert_nil session.instance_variable_get(:@pending_sample_trace)
    end
    HireFire::Sampler.any_instance.unstub(:round)

    @session = nil
    JSON.stubs(:generate).raises(JSON::GeneratorError, "cannot encode")
    HireFire.configuration.buffer.sample("worker", "jql", 9)
    session.report
    assert_includes @log.string, "Dispatch error: JSON::GeneratorError: cannot encode"
  end

  def test_out_of_range_values_omitted_and_logged_escaped_once
    ENV["DYNO"] = "web.1"
    bodies = capture_ingest_bodies
    limit = HireFire::Dispatcher::Payload::METRIC_VALUE_LIMIT

    Timecop.freeze(Time.at(1000)) { session.report }
    Timecop.freeze(Time.at(1001)) do
      HireFire.configuration.buffer.sample("web", "rqt", limit * 4)
      HireFire.configuration.buffer.sample("wor\u{85}ker", "jqs", limit * 2)
    end
    Timecop.freeze(Time.at(1002)) do
      HireFire.configuration.buffer.sample("web", "rqt", 8)
      HireFire.configuration.buffer.sample("worker", "jqs", limit)
      session.report
    end
    Timecop.freeze(Time.at(1003)) do
      HireFire.configuration.buffer.sample("web", "rqt", limit * 4)
      HireFire.configuration.buffer.sample("wor\u{85}ker", "jqs", limit * 2)
      HireFire.configuration.buffer.sample("worker", "jqs", 5)
      session.report
    end

    web = bodies[1].find { |e| e["name"] == "web" }
    worker = bodies[1].find { |e| e["name"] == "worker" }
    assert_equal({"1002" => [8.0, 1]}, web.dig("metrics", "rqt"))
    assert_equal({"1002" => limit}, worker.dig("metrics", "jqs"))
    assert_nil bodies[2].find { |e| e["name"] == "web" }&.dig("metrics", "rqt")
    assert_nil bodies[2].find { |e| e["name"] == "wor\u{85}ker" }
    assert_equal({"1003" => 5}, bodies[2].find { |e| e["name"] == "worker" }.dig("metrics", "jqs"))
    assert_equal 1, @log.string.scan('Omitting rqt seconds of "web": a value is out of range.').size
    assert_equal 1, @log.string.scan('Omitting jqs seconds of "wor\x85ker": a value is out of range.').size
  end

  def test_seven_sample_waves_of_full_plan_ship_in_one_payload
    sizes = []
    bodies = []
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return do |request|
      sizes << request.body.bytesize
      bodies << JSON.parse(request.body)
      {status: 200}
    end
    buffer = HireFire.configuration.buffer
    names = HireFire::Lease::MAX_JOB_QUEUES.times.map { |i| format("worker_%03d", i).ljust(HireFire::Identity::MAX_NAME_BYTES, "x") }

    [1000, 1005, 1010, 1015, 1020, 1025, 1030].each do |second|
      Timecop.freeze(Time.at(second)) do
        names.each do |name|
          buffer.sample(name, "jqs", 1234)
          buffer.sample(name, "wrk", 12)
        end
      end
    end
    Timecop.freeze(Time.at(1030)) { session.report }

    assert_equal 1, bodies.size
    assert_equal names, bodies[0].map { |entry| entry["name"] }
    assert_operator sizes[0], :>, 65_536
    refute_includes @log.string, "Dropped metrics payload"
  end

  def test_lease_hold_drop_and_plan_adapter_integration
    with_plan_adapters("sidekiq" => plan_adapter(job_queue_latency: 4.2)) do
      stub_lease(granted: true, job_queues: [
        {"name" => "worker", "strategy" => "jql", "adapter" => "sidekiq", "queues" => ["default"], "options" => {}}
      ])
      bodies = capture_ingest_bodies

      job_queue_pass
      session.report
      assert_equal 4.2, bodies[0].find { |e| e["name"] == "worker" }.dig("metrics", "jql").values.first
    end

    @session = nil
    ENV["DYNO"] = "web.1"
    ids = []
    stub_request(:post, "https://data.hirefire.io/metrics/lease").to_return do |request|
      ids << request.headers["Hirefire-Process-Id"]
      {status: 200, headers: {"HireFire-Lease-Granted" => "true", "HireFire-Lease-TTL" => "5"},
       body: {job_queues: [{"name" => "worker", "strategy" => "jql", "adapter" => "nope"}]}.to_json}
    end
    bodies = capture_ingest_bodies
    HireFire.configuration.buffer.sample("web", "rqt", 8)

    Timecop.freeze(Time.at(1000)) { job_queue_pass }
    Timecop.freeze(Time.at(1060)) { session.renew }
    Timecop.freeze(Time.at(1060)) { session.report }

    assert_equal 2, ids.uniq.size
    assert_includes @log.string, "Lease grant dropped"
    assert(bodies[0].any? { |e| e["name"] == "web" })
  end

  def test_lease_errors_unauthorized_and_failure_log_wiring
    stub_request(:post, "https://data.hirefire.io/metrics/lease").to_return(status: 401)
    configure_workers_only
    job_queue_pass
    session.report
    assert_not_requested(:post, "https://data.hirefire.io/metrics/ingest")
    refute_match(/\b401\b/, @log.string)

    @session = nil
    calls = 0
    stub_request(:post, "https://data.hirefire.io/metrics/lease").to_return do |_request|
      calls += 1
      {status: (calls <= 2) ? 500 : 200, headers: {"HireFire-Lease-Granted" => "false"}}
    end
    (1000..1050).each { |second| Timecop.freeze(Time.at(second)) { session.renew } }
    assert_equal 1, @log.string.scan("Lease request error").size
    assert_equal 1, @log.string.scan("Lease request recovered after 2 failed attempts.").size

    @session = nil
    @log = capture_logs
    statuses = [500, 500, 401, 200]
    stub_request(:post, "https://data.hirefire.io/metrics/lease").to_return do |_request|
      {status: statuses.shift || 200, headers: {"HireFire-Lease-Granted" => "false"}}
    end
    [2000, 2015, 2030, 2045].each { |second| Timecop.freeze(Time.at(second)) { session.renew } }
    assert_equal 1, @log.string.scan("Lease request error").size
    refute_includes @log.string, "Lease request recovered"

    @session = nil
    @log = capture_logs
    statuses = [500, 401, 500]
    stub_request(:post, "https://data.hirefire.io/metrics/lease").to_return do |_request|
      {status: statuses.shift || 200, headers: {"HireFire-Lease-Granted" => "false"}}
    end
    [3000, 3015, 3030].each { |second| Timecop.freeze(Time.at(second)) { session.renew } }
    assert_equal 2, @log.string.scan("Lease request error").size
    refute_includes @log.string, "failed attempts in a row"
  end

  def test_halted_session_stops_sampling_mid_round_and_overdue_round_releases_lease
    stub_lease(granted: true, trace: true)
    bodies = capture_ingest_bodies
    ENV["DYNO"] = "web.1"
    sampled = []
    HireFire.configuration.dyno(:worker) do
      sampled << :worker
      session.halt(handoff: true)
      42
    end
    HireFire.configuration.dyno(:mailer) { sampled << :mailer }

    job_queue_pass
    session.flush
    assert_equal [:worker], sampled
    refute bodies[0].first.key?("sample_trace")
    refute bodies[0].any? { |row| row.dig("metrics", "jql") }

    HireFire.reset
    @log = capture_logs
    WebMock.reset_executed_requests!
    @session = nil
    bodies = capture_ingest_bodies
    lease = stub_lease(granted: true, trace: true)
    HireFire.configuration.dyno(:worker) do
      Timecop.freeze(Time.now + HireFire::Dispatcher::Session::SAMPLE_ROUND_LIMIT + 1)
      3.times { session.renew }
      42
    end
    HireFire.configuration.dyno(:mailer) { flunk "an entry was sampled after the lease was given up" }

    Timecop.freeze(Time.at(1000)) do
      job_queue_pass
      assert_requested lease, times: 1
      assert_equal 1, @log.string.scan("A job queue sample round has run for more than 60 seconds.").size
      assert_empty HireFire.configuration.buffer.flush
      session.renew
      assert_requested lease, times: 2
      HireFire.configuration.buffer.sample("worker", "jqs", 1)
      session.report
      refute bodies.last.first.key?("sample_trace")
    end

    HireFire.reset
    @log = capture_logs
    @session = nil
    stub_lease(granted: true)
    bodies = capture_ingest_bodies
    HireFire.configuration.dyno(:worker) do
      Timecop.freeze(Time.now + HireFire::Dispatcher::Session::SAMPLE_ROUND_LIMIT)
      session.renew
      42
    end
    Timecop.freeze(Time.at(2000)) do
      job_queue_pass
      session.report
    end
    assert_equal 42, bodies[0].find { |e| e["name"] == "worker" }.dig("metrics", "jql").values.first
  end

  def test_cpu_failures_log_recover_and_guard_non_standard_errors
    first = stub
    first.stubs(:sample).raises(RuntimeError, "first down").then.raises(RuntimeError, "first down").then.returns(nil)
    second = stub
    second.stubs(:sample).raises(RuntimeError, "second down").then.raises(RuntimeError, "second down").then.returns(nil)
    third = mock
    third.expects(:sample).times(3)
    HireFire.configuration.stubs(:active_cpu_sources).returns([first, second, third])
    capture_ingest_bodies

    3.times { session.report }
    assert_equal [
      "[HireFire] CPU sample error: RuntimeError: first down",
      "[HireFire] CPU sample recovered after 2 failed attempts."
    ], log_lines(@log)

    @session = nil
    @log = capture_logs
    broken = stub
    broken.stubs(:sample).raises(NotImplementedError, "no clock")
    HireFire.configuration.stubs(:active_cpu_sources).returns([broken])
    bodies = capture_ingest_bodies
    HireFire.configuration.buffer.sample("worker", :jqs, 3)

    session.report
    assert_equal ["[HireFire] NotImplementedError: no clock"], log_lines(@log)
    assert_equal 1, bodies.size
  end

  private

  def session
    @session ||= HireFire::Dispatcher::Session.new(HireFire.configuration)
  end

  def job_queue_pass
    session.renew
    session.sample
  end

  def configure_workers_only
    HireFire.configuration.dyno(:worker) { 42 }
    HireFire.configuration.dyno(:mailer) { 18 }
  end

  def stub_lease(granted: false, job_queues: nil, trace: false)
    body = if job_queues
      payload = {version: 1, job_queues: job_queues}
      payload[:trace] = true if trace
      payload.to_json
    elsif granted
      payload = {version: 1, job_queues: [
        {"name" => "worker", "strategy" => "jql", "adapter" => nil, "queues" => [], "options" => {}},
        {"name" => "mailer", "strategy" => "jql", "adapter" => nil, "queues" => [], "options" => {}}
      ]}
      payload[:trace] = true if trace
      payload.to_json
    else
      ""
    end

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

  def seconds_claimed_at(time)
    bodies = capture_ingest_bodies
    Timecop.freeze(Time.at(time)) { session.report }
    bodies.last.first.dig("metrics", "rqt").keys
  end
end
