# frozen_string_literal: true

require "test_helper"

class HireFire::LeaseTest < Minitest::Test
  LEASE_URL = "https://data.hirefire.io/metrics/lease"

  def setup
    super
    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    @log = capture_logs
  end

  def test_defaults_and_process_id
    assert_match(/\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/, lease.process_id)
    assert_equal lease.process_id, lease.process_id
    refute lease.granted?
    assert_equal false, lease.trace?
    assert_equal [], lease.job_queues
    assert_equal 15, lease.sample_frequency
  end

  def test_grant_and_deny_and_process_id_header
    process_id = Timecop.freeze(Time.at(1000)) { lease.process_id }
    req = stub_request(:post, LEASE_URL)
      .with(headers: {"HireFire-Process-ID" => process_id})
      .to_return(
        {status: 200, headers: {"HireFire-Lease-Granted" => "true", "HireFire-Sample-Frequency" => "15"},
         body: {version: 1, trace: true, job_queues: [{"name" => "worker", "strategy" => "jql"}]}.to_json},
        {status: 200, headers: {"HireFire-Lease-Granted" => "false", "HireFire-Sample-Frequency" => "15"},
         body: {trace: true, job_queues: [{"name" => "worker", "strategy" => "jql"}]}.to_json}
      )

    assert_equal :ok, request_at(0)
    assert_nil request_at(1)
    assert_requested req, times: 1
    assert lease.granted?
    assert lease.trace?
    assert_equal 1, lease.job_queues.size

    assert_equal :ok, request_at(15) { flunk "a denied response must not ask" }
    refute lease.granted?
    assert_equal false, lease.trace?
    assert_empty lease.job_queues
    assert_equal process_id, lease.process_id
    assert_empty @log.string
  end

  def test_grants_only_on_literal_true
    stub_lease_response(granted: "1")
    lease.request_if_due(hold: ->(_) { true })
    refute lease.granted?
  end

  def test_unauthorized_revokes_grant_clears_plan_and_trace_and_ignores_headers
    stub_request(:post, LEASE_URL).to_return(
      {status: 200, headers: {"HireFire-Lease-Granted" => "true", "HireFire-Lease-TTL" => "5", "HireFire-Sample-Frequency" => "15"},
       body: {version: 1, trace: true, job_queues: [{"name" => "worker", "strategy" => "jql"}]}.to_json},
      {status: 401, headers: {"HireFire-Sample-Frequency" => "99", "HireFire-Lease-TTL" => "99"}}
    )

    assert_equal :ok, request_at(0)
    assert lease.granted?
    assert lease.trace?
    refute_empty lease.job_queues

    assert_equal :unauthorized, request_at(5)
    refute lease.granted?
    assert_equal false, lease.trace?
    assert_empty lease.job_queues
    assert_equal 15, lease.sample_frequency
  end

  def test_transport_and_server_errors_revoke_grant_and_wait_full_ttl
    stub_lease_response(granted: true, body: {version: 1, job_queues: [{"name" => "worker", "strategy" => "jql"}]}.to_json)
    request_at(0)
    assert lease.granted?

    stub_request(:post, LEASE_URL).to_timeout
    assert_raises(HireFire::Errors::RequestError) { request_at(15) }
    refute lease.granted?
    assert_empty lease.job_queues

    request_at(16)
    assert_requested(:post, LEASE_URL, times: 2)

    stub_lease_response(granted: nil, freq: nil, status: 500)
    error = assert_raises(HireFire::Errors::RequestError) { request_at(30) }
    assert_equal "Lease request failed with 500 status.", error.message
  end

  def test_ttl_header_clamping_persistence_and_invalid_values
    stub_request(:post, LEASE_URL).to_return(
      {status: 200, headers: {"HireFire-Lease-Granted" => "true", "HireFire-Lease-TTL" => "30"}},
      {status: 200, headers: {"HireFire-Lease-Granted" => "true"}}
    )
    request_at(0)
    request_at(29)
    assert_requested(:post, LEASE_URL, times: 1)
    request_at(30)
    request_at(59)
    assert_requested(:post, LEASE_URL, times: 2)
    request_at(60)
    assert_requested(:post, LEASE_URL, times: 3)

    @lease = nil
    WebMock.reset_executed_requests!
    stub_lease_response(granted: true, freq: nil, ttl: 1)
    request_at(0)
    request_at(4)
    assert_requested(:post, LEASE_URL, times: 1)
    request_at(5)
    assert_requested(:post, LEASE_URL, times: 2)

    @lease = nil
    WebMock.reset_executed_requests!
    stub_lease_response(granted: true, freq: nil, ttl: 99_999)
    request_at(0)
    request_at(HireFire::Lease::TTL_BOUNDS.end - 1)
    assert_requested(:post, LEASE_URL, times: 1)
    request_at(HireFire::Lease::TTL_BOUNDS.end)
    assert_requested(:post, LEASE_URL, times: 2)

    ["0", "-5", "abc", "3abc", "1.5", ""].each do |value|
      @lease = nil
      WebMock.reset_executed_requests!
      stub_lease_response(granted: true, freq: nil, ttl: value)
      request_at(0)
      request_at(14)
      assert_requested(:post, LEASE_URL, times: 1)
      request_at(15)
      assert_requested(:post, LEASE_URL, times: 2)
    end
  end

  def test_sample_frequency_header_clamping_and_invalid_values
    stub_lease_response(granted: true, freq: " 30 ")
    lease.request_if_due(hold: ->(_) { true })
    assert_equal 30, lease.sample_frequency

    @lease = nil
    stub_lease_response(granted: true, freq: "99999")
    lease.request_if_due(hold: ->(_) { true })
    assert_equal HireFire::Lease::SAMPLE_FREQUENCY_BOUNDS.end, lease.sample_frequency

    ["0", "-5", "soon", "3abc", "1.5", "1_000", "", nil].each do |value|
      @lease = nil
      stub_lease_response(granted: true, freq: value)
      lease.request_if_due(hold: ->(_) { true })
      assert_equal 15, lease.sample_frequency, "a sample frequency of #{value.inspect} was applied"
      assert lease.granted?
    end
  end

  def test_hold_false_drops_grant_rotates_process_id_and_applies_drop_backoff
    entry = {"name" => "worker", "strategy" => "jql", "adapter" => "sidekiq", "queues" => ["default"], "options" => {}}
    stub_lease_response(granted: true, ttl: 5, body: {version: 1, job_queues: [entry]}.to_json)
    received = nil
    original_process_id = Timecop.freeze(Time.at(1000)) { lease.process_id }

    request_at(0) do |queues|
      received = queues
      false
    end

    assert_equal ["worker"], received.map { |q| q["name"] }
    refute lease.granted?
    assert_empty lease.job_queues
    refute_equal original_process_id, lease.process_id

    request_at(59) { false }
    assert_requested(:post, LEASE_URL, times: 1)

    request_at(60) { true }
    assert_requested(:post, LEASE_URL, times: 2)
    assert lease.granted?

    request_at(65) { false }
    refute lease.granted?
    assert_empty lease.job_queues
  end

  def test_drop_wait_is_three_times_a_large_ttl_and_denied_uses_plain_ttl
    stub_lease_response(granted: true, ttl: 30)
    request_at(0) { false }
    request_at(89) { false }
    assert_requested(:post, LEASE_URL, times: 1)
    request_at(90) { false }
    assert_requested(:post, LEASE_URL, times: 2)

    @lease = nil
    WebMock.reset_executed_requests!
    stub_lease_response(granted: false, ttl: 5)
    request_at(0) { false }
    request_at(5) { false }
    assert_requested(:post, LEASE_URL, times: 2)
  end

  def test_sample_if_due_cadence_frequency_decrease_failure_and_regrant
    granted_60 = {status: 200, headers: {"HireFire-Lease-Granted" => "true", "HireFire-Sample-Frequency" => "60", "HireFire-Lease-TTL" => "5"}}
    granted_2 = {status: 200, headers: {"HireFire-Lease-Granted" => "true", "HireFire-Sample-Frequency" => "2", "HireFire-Lease-TTL" => "5"}}
    denied = {status: 200, headers: {"HireFire-Lease-Granted" => "false", "HireFire-Sample-Frequency" => "60", "HireFire-Lease-TTL" => "5"}}
    stub_request(:post, LEASE_URL).to_return(granted_60, granted_2, denied, granted_60)

    refute sampled_at?(0)

    request_at(0)
    assert sampled_at?(0)
    refute sampled_at?(4)

    request_at(5)
    assert_equal 2, lease.sample_frequency
    refute sampled_at?(6)
    assert_raises(RuntimeError) { Timecop.freeze(Time.at(1007)) { lease.sample_if_due { raise "boom" } } }
    refute sampled_at?(8)
    assert sampled_at?(9)

    request_at(10)
    refute lease.granted?
    refute sampled_at?(10)

    request_at(15)
    assert lease.granted?
    assert sampled_at?(15)
  end

  def test_demote_clears_grant_and_discards_inflight_response
    target = lease
    stub_request(:post, LEASE_URL).to_return do |_request|
      target.demote!
      {
        status: 200,
        headers: {"HireFire-Lease-Granted" => "true", "HireFire-Sample-Frequency" => "30", "HireFire-Lease-TTL" => "120"},
        body: {version: 1, job_queues: [{"name" => "worker", "strategy" => "jql"}]}.to_json
      }
    end

    assert_nil target.request_if_due(hold: ->(_) { true })
    refute target.granted?
    assert_empty target.job_queues
    assert_equal 15, target.sample_frequency

    stub_lease_response(granted: true, body: {version: 1, job_queues: [{"name" => "worker", "strategy" => "jql"}]}.to_json)
    target.request_if_due(hold: ->(_) { true })
    assert target.granted?

    target.demote!
    refute target.granted?
    assert_empty target.job_queues
  end

  def test_demote_discards_inflight_request_error_and_preserves_newer_grant
    target = lease
    entered = Queue.new
    release = Queue.new
    calls = 0
    stub_request(:post, LEASE_URL).to_return do |_request|
      calls += 1
      if calls == 1
        entered << true
        release.pop
        raise Errno::ECONNRESET
      end
      {
        status: 200,
        headers: {"HireFire-Lease-Granted" => "true", "HireFire-Lease-TTL" => "5", "HireFire-Sample-Frequency" => "15"},
        body: {version: 1, job_queues: [{"name" => "worker", "strategy" => "jql"}]}.to_json
      }
    end

    stale = Thread.new { target.request_if_due(hold: ->(_) { true }) }
    Timeout.timeout(5) { entered.pop }
    target.demote!
    assert_equal :ok, target.request_if_due(hold: ->(_) { true })
    assert target.granted?

    release << true
    assert_nil Timeout.timeout(5) { stale.value }
    assert target.granted?
    assert_equal ["worker"], target.job_queues.map { |entry| entry["name"] }
  ensure
    release << true
    stale&.join(1)
  end

  def test_demote_discards_inflight_unauthorized_response
    target = lease
    stub_request(:post, LEASE_URL).to_return do |_request|
      target.demote!
      {status: 401}
    end

    assert_nil target.request_if_due(hold: ->(_) { true })
    refute target.granted?
  end

  def test_grant_body_parsing_normalization_and_trace
    stub_lease_response(granted: true, body: "")
    lease.request_if_due(hold: ->(_) { true })
    assert lease.granted?
    assert_equal false, lease.trace?
    assert_empty lease.job_queues
    assert_empty @log.string

    @lease = nil
    longest = "a" * HireFire::Identity::MAX_NAME_BYTES
    stub_lease_response(granted: true, body: {
      version: 1,
      trace: "true",
      job_queues: [
        {"name" => "  worker-latency  ", "strategy" => "  jql  ", "adapter" => "  sidekiq  ", "queues" => ["default"]},
        {"name" => " worker ", "strategy" => "jqs"},
        {"name" => longest, "strategy" => "jql", "adapter" => nil}
      ]
    }.to_json)
    lease.request_if_due(hold: ->(_) { true })

    refute lease.trace?
    assert_equal [
      {"name" => "worker-latency", "strategy" => "jql", "adapter" => "sidekiq", "queues" => ["default"]},
      {"name" => "worker", "strategy" => "jqs"},
      {"name" => longest, "strategy" => "jql", "adapter" => ""}
    ], lease.job_queues
  end

  def test_malformed_grant_bodies_grant_without_plan_and_log_reason
    stub_lease_response(granted: true, body: {trace: true, job_queues: "worker"}.to_json)
    lease.request_if_due(hold: ->(_) { true })
    assert lease.granted?
    assert_equal true, lease.trace?
    assert_empty lease.job_queues
    assert_includes @log.string, "[HireFire] Lease grant body job_queues was not an array. Plan ignored."

    {"not-json{" => "not valid JSON", "[1, 2]" => "not a JSON object", '"string"' => "not a JSON object", {job_queues: {}}.to_json => "not an array"}.each do |body, expected|
      @lease = nil
      @log = capture_logs
      stub_lease_response(granted: true, body: body)
      lease.request_if_due(hold: ->(_) { true })
      assert lease.granted?, body
      assert_equal false, lease.trace?, body
      assert_empty lease.job_queues, body
      assert_includes @log.string, expected, body
    end
  end

  def test_invalid_utf8_grant_bodies_are_ignored_and_valid_multibyte_utf8_is_parsed
    [
      %({"job_queues":[{"name":"bad\xFF","strategy":"jql"}]}).b,
      %({"trace":true,"job_queues":[{"name":"worker","strategy":"jql","options":{"k":"bad\xFF"}}]}).b,
      %({"job_queues":[{"name":"bad\xE9","strategy":"jql"}]})
    ].each do |body|
      @lease = nil
      @log = capture_logs
      stub_lease_response(granted: true, body: body)
      lease.request_if_due(hold: ->(_) { true })

      assert lease.granted?
      assert_equal false, lease.trace?
      assert_empty lease.job_queues
      assert_includes @log.string, "[HireFire] Lease grant body was not valid JSON. Plan ignored."
    end

    @lease = nil
    @log = capture_logs
    multibyte = {version: 1, job_queues: [{"name" => "café", "strategy" => "jql", "options" => {"label" => "日本語"}}]}.to_json
    stub_lease_response(granted: true, body: multibyte.b)
    lease.request_if_due(hold: ->(_) { true })

    assert lease.granted?
    assert_equal [{"name" => "café", "strategy" => "jql", "options" => {"label" => "日本語"}}], lease.job_queues
    assert_equal Encoding::UTF_8, lease.job_queues.first["name"].encoding
    assert_empty @log.string

    @lease = nil
    @log = capture_logs
    utf8_response = HireFire::Client::Response.new(200, {"HireFire-Lease-Granted" => "true"}, multibyte.dup.freeze)
    lease.instance_variable_get(:@client).stubs(:request_lease).returns(utf8_response)
    lease.request_if_due(hold: ->(_) { true })

    assert lease.granted?
    assert_equal [{"name" => "café", "strategy" => "jql", "options" => {"label" => "日本語"}}], lease.job_queues
    assert_empty @log.string
  end

  def test_nil_and_non_string_grant_bodies_are_handled_safely
    nil_response = HireFire::Client::Response.new(204, {"HireFire-Lease-Granted" => "true"}, nil)
    lease.instance_variable_get(:@client).stubs(:request_lease).returns(nil_response)
    assert_equal :ok, lease.request_if_due(hold: ->(_) { true })

    assert lease.granted?
    assert_equal false, lease.trace?
    assert_empty lease.job_queues
    assert_empty @log.string

    [123, {"job_queues" => []}, []].each do |body|
      @lease = nil
      @log = capture_logs
      response = HireFire::Client::Response.new(200, {"HireFire-Lease-Granted" => "true"}, body)
      lease.instance_variable_get(:@client).stubs(:request_lease).returns(response)
      assert_equal :ok, lease.request_if_due(hold: ->(_) { true })

      assert lease.granted?, body.inspect
      assert_equal false, lease.trace?, body.inspect
      assert_empty lease.job_queues, body.inspect
      assert_includes @log.string, "[HireFire] Lease grant body was not valid JSON. Plan ignored.", body.inspect
    end
  end

  def test_oversized_and_exact_limit_grant_bodies
    oversized = "x" * (HireFire::Client::MAX_BODY_BYTES + 1)
    stub_lease_response(granted: true, freq: 30, body: oversized)
    error = assert_raises(HireFire::Errors::RequestError) { lease.request_if_due(hold: ->(_) { true }) }
    assert_equal "Response body exceeded #{HireFire::Client::MAX_BODY_BYTES} bytes (status 200).", error.message
    refute lease.granted?
    assert_equal 15, lease.sample_frequency

    @lease = nil
    body = {version: 1, job_queues: [{"name" => "worker", "strategy" => "jql", "adapter" => nil, "queues" => [], "options" => {}}]}.to_json
    body += " " * (HireFire::Client::MAX_BODY_BYTES - body.bytesize)
    stub_lease_response(granted: true, body: body)
    lease.request_if_due(hold: ->(_) { true })
    assert_equal ["worker"], lease.job_queues.map { |entry| entry["name"] }
    assert_empty @log.string
  end

  def test_plan_entry_limits_truncation_and_invalid_skip_counts
    entries = HireFire::Lease::MAX_JOB_QUEUES.times.map do |i|
      {"name" => "background_worker_#{i}", "strategy" => "jqs", "adapter" => "sidekiq", "queues" => ["critical_#{i}", "default_#{i}", "low_priority_#{i}"], "options" => {"skip_working" => true}}
    end
    stub_lease_response(granted: true, body: {version: 1, job_queues: entries}.to_json)
    lease.request_if_due(hold: ->(_) { true })
    assert_equal entries, lease.job_queues
    assert_empty @log.string

    @lease = nil
    over = Array.new(HireFire::Lease::MAX_JOB_QUEUES + 1) { |i| {"name" => "w#{i}", "strategy" => "jql"} }
    over.insert(3, "not-a-hash", {"name" => "", "strategy" => "jql"})
    stub_lease_response(granted: true, body: {job_queues: over}.to_json)
    lease.request_if_due(hold: ->(_) { true })
    assert_equal HireFire::Lease::MAX_JOB_QUEUES, lease.job_queues.size
    assert_includes @log.string, "Lease plan truncated to 256 job queue entries (2 invalid also skipped).\n"

    @lease = nil
    @log = capture_logs
    exact_with_one_bad = Array.new(HireFire::Lease::MAX_JOB_QUEUES) { |i| {"name" => "w#{i}", "strategy" => "jql"} } + ["not-a-hash"]
    stub_lease_response(granted: true, body: {job_queues: exact_with_one_bad}.to_json)
    lease.request_if_due(hold: ->(_) { true })
    assert_equal HireFire::Lease::MAX_JOB_QUEUES, lease.job_queues.size
    assert_includes @log.string, "Lease plan skipped 1 invalid job queue entry.\n"
    refute_includes @log.string, "truncated"
  end

  def test_skips_invalid_entries_of_every_shape
    long_name = "a" * (HireFire::Identity::MAX_NAME_BYTES + 1)
    stub_lease_response(granted: true, body: {
      job_queues: [
        5, [1], "worker", nil,
        {"name" => "", "strategy" => "jql"},
        {"name" => nil, "strategy" => "jql"},
        {"name" => "ok", "strategy" => ""},
        {"name" => "ok", "strategy" => nil},
        {"name" => long_name, "strategy" => "jql"},
        {"name" => "worker", "strategy" => "jql"}
      ]
    }.to_json)

    lease.request_if_due(hold: ->(_) { true })

    assert_equal ["worker"], lease.job_queues.map { |entry| entry["name"] }
    assert_includes @log.string, "[HireFire] Lease plan skipped 9 invalid job queue entries."
  end

  def test_a_plan_problem_at_every_response_is_logged_once_a_minute_and_once_on_recovery
    bodies = Array.new(13, "{not json") + [JSON.generate("job_queues" => [1]), JSON.generate("job_queues" => [])]
    stub_request(:post, LEASE_URL).to_return do |_request|
      {status: 200, headers: {"HireFire-Lease-Granted" => "true", "HireFire-Lease-TTL" => "5"}, body: bodies.shift}
    end
    Timecop.freeze(Time.at(1000)) { lease }

    (0..55).step(5) { |seconds| request_at(seconds) }
    assert_equal ["[HireFire] Lease grant body was not valid JSON. Plan ignored."], log_lines(@log)

    request_at(60)
    assert_includes @log.string, "Lease grant body was not valid JSON. Plan ignored. (13 failed attempts in a row)\n"

    request_at(65)
    refute_includes @log.string, "Lease plan skipped"
    refute_includes @log.string, "recovered"

    request_at(70)
    assert_equal 1, @log.string.scan("Lease plan recovered after 14 failed attempts.\n").size
  end

  def test_expiry_paces_off_monotonic_clock_and_close_closes_client
    stub_lease_response(granted: true, ttl: 30)
    HireFire::Clock.stubs(:monotonic).returns(5000.0)
    lease.request_if_due(hold: ->(_) { true })

    HireFire::Clock.stubs(:monotonic).returns(5029.0)
    Timecop.freeze(Time.now + 3600) { lease.request_if_due(hold: ->(_) { true }) }
    assert_requested(:post, LEASE_URL, times: 1)

    HireFire::Clock.stubs(:monotonic).returns(5030.0)
    Timecop.freeze(Time.now - 3600) { lease.request_if_due(hold: ->(_) { true }) }
    assert_requested(:post, LEASE_URL, times: 2)

    HireFire::Client.any_instance.expects(:close).once
    lease.close
  end

  def test_forked_child_does_not_sample_and_reissues_identity_on_request
    stub_lease_response(granted: true, ttl: 60)

    Timecop.freeze(Time.at(1000)) do
      sampled_lease = HireFire::Lease.new(HireFire.configuration)
      requested_lease = HireFire::Lease.new(HireFire.configuration)
      sampled_lease.request_if_due(hold: ->(_) { true })
      requested_lease.request_if_due(hold: ->(_) { true })
      assert sampled_lease.granted?
      assert requested_lease.granted?
      original_sampled_id = sampled_lease.process_id
      original_requested_id = requested_lease.process_id

      WebMock.reset_executed_requests!
      child_pid = Process.pid + 1
      Process.stubs(:pid).returns(child_pid)

      sampled_lease.sample_if_due { flunk "the child sampled under the grant of its parent" }
      refute sampled_lease.granted?
      refute_equal original_sampled_id, sampled_lease.process_id

      2.times { requested_lease.request_if_due(hold: ->(_) { true }) }
      refute_equal original_requested_id, requested_lease.process_id
      assert_requested(:post, LEASE_URL, times: 1)
      assert_requested(:post, LEASE_URL, headers: {"HireFire-Process-ID" => requested_lease.process_id}, times: 1)
    end
  end

  private

  def lease
    @lease ||= HireFire::Lease.new(HireFire.configuration)
  end

  def stub_lease_response(granted: false, freq: "15", ttl: nil, body: "", status: 200)
    headers = {}
    headers["HireFire-Lease-Granted"] = granted.to_s unless granted.nil?
    headers["HireFire-Sample-Frequency"] = freq.to_s unless freq.nil?
    headers["HireFire-Lease-TTL"] = ttl.to_s unless ttl.nil?
    stub_request(:post, LEASE_URL).to_return(status: status, headers: headers, body: body)
  end

  def request_at(seconds, &hold)
    hold ||= ->(_) { true }
    Timecop.freeze(Time.at(1000 + seconds)) { lease.request_if_due(hold: hold) }
  end

  def sampled_at?(seconds)
    sampled = false
    Timecop.freeze(Time.at(1000 + seconds)) { lease.sample_if_due { sampled = true } }
    sampled
  end
end
