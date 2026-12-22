# frozen_string_literal: true

require "test_helper"
require "rack/mock"

class HireFire::MiddlewareTest < Minitest::Test
  def setup
    super
    @app = proc { |_| [200, {}, ["Hello"]] }
    @middleware = HireFire::Middleware.new(@app)
    @request = Rack::MockRequest.new(@middleware)
  end

  def test_pass_through_without_token_skips_header_parsing_and_does_not_sample_or_start
    ENV["HIREFIRE_SERVICE_NAME"] = "api"
    HireFire::Dispatcher.any_instance.expects(:start).never
    @middleware.expects(:present_header).never

    Timecop.freeze(Time.at(1_700_000_001)) do
      response = @request.get("/", "HTTP_X_REQUEST_START" => "1700000000000")
      assert_equal 200, response.status
      assert_equal "Hello", response.body
    end

    assert_empty HireFire.configuration.buffer.flush
    refute HireFire.configuration.rqt_enabled?
  end

  def test_collects_web_sample_and_prefers_x_request_start_over_x_queue_start
    enable_web_sampling

    Timecop.freeze(Time.at(1_700_000_001)) do
      status, headers, body = @middleware.call(Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000000000"))
      assert_equal 200, status
      assert_equal({}, headers)
      assert_equal ["Hello"], body.enum_for(:each).to_a
      assert_equal({1_700_000_001 => {sum: 1000.0, count: 1}}, HireFire.configuration.buffer.flush.dig("web", "rqt"))

      [
        {"HTTP_X_QUEUE_START" => "1700000000000"},
        {"HTTP_X_REQUEST_START" => "1700000000000", "HTTP_X_QUEUE_START" => "1699999996000"},
        {"HTTP_X_REQUEST_START" => "", "HTTP_X_QUEUE_START" => "1700000000000"},
        {"HTTP_X_REQUEST_START" => "  \t  ", "HTTP_X_QUEUE_START" => "1700000000000"}
      ].each do |header_env|
        @middleware.call(Rack::MockRequest.env_for("/", header_env))
        assert_equal({1_700_000_001 => {sum: 1000.0, count: 1}}, HireFire.configuration.buffer.flush.dig("web", "rqt"), header_env.inspect)
      end
    end
  end

  def test_starts_dispatcher_on_web_request_and_marks_http_active
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    ENV["HIREFIRE_SERVICE_NAME"] = "api"
    HireFire.configuration.dispatcher.expects(:start).once
    refute HireFire.configuration.rqt_enabled?

    Timecop.freeze(Time.at(1_700_000_001)) do
      @middleware.call(Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000000000"))
    end

    assert HireFire.configuration.rqt_enabled?
    assert_equal({1_700_000_001 => {sum: 1000.0, count: 1}}, HireFire.configuration.buffer.flush.dig("api", "rqt"))
  end

  def test_normalizes_precision_units_prefixes_rounding_and_folded_headers
    enable_web_sampling

    Timecop.freeze(Time.at(1_700_000_001)) do
      {
        "t=1700000000.250" => 750.0,
        "1700000000250" => 750.0,
        "t=1700000000250" => 750.0,
        "1700000000250000" => 750.0,
        "1700000000250000000" => 750.0,
        "1700000000250, 1700000000999" => 750.0,
        "1700000000000.5" => 999.0,
        "t=1700000000.2506" => 749.0,
        "1700000000250600000" => 749.0,
        "1700000005000" => 0.0,
        "1700000005000000" => 0.0
      }.each do |header, expected|
        @middleware.call(Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => header))
        assert_equal({1_700_000_001 => {sum: expected, count: 1}}, HireFire.configuration.buffer.flush.dig("web", "rqt"), header)
      end
    end
  end

  def test_unit_thresholds_lower_guard_and_upper_cap
    enable_web_sampling

    Timecop.freeze(Time.at(1_000_000_001)) do
      @middleware.call(Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1000000000"))
      assert_equal({1_000_000_001 => {sum: 1000.0, count: 1}}, HireFire.configuration.buffer.flush.dig("web", "rqt"))

      @middleware.call(Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "999999999"))
      assert_nil HireFire.configuration.buffer.flush.dig("web", "rqt")
    end

    Timecop.freeze(Time.at(1_700_000_000)) do
      %w[1699999940000 1699999939999 1699999000000000000 100000000000 100000000000000 100000000000000000].each do |header|
        @middleware.call(Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => header))
        assert_equal({1_700_000_000 => {sum: 60000.0, count: 1}}, HireFire.configuration.buffer.flush.dig("web", "rqt"), header)
      end
    end
  end

  def test_ignores_missing_unparseable_negative_and_non_finite_headers
    enable_web_sampling
    log = capture_logs

    [nil, "garbage", "t=0.05", "-1700000000250", "NaN", "Infinity", "t=Infinity", "1e500"].each do |value|
      env = value ? Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => value) : Rack::MockRequest.env_for("/")
      @middleware.call(env)
      assert_empty HireFire.configuration.buffer.flush, "expected no sample for #{value.inspect}"
    end
    refute_includes log.string, "Middleware error"
  end

  def test_info_path_passes_through_and_unresolved_or_one_off_do_not_sample
    enable_web_sampling
    status, _headers, body = @middleware.call(Rack::MockRequest.env_for("/hirefire/SOME_TOKEN/info"))
    assert_equal 200, status
    assert_equal ["Hello"], body.enum_for(:each).to_a

    HireFire.reset
    ENV.delete("DYNO")
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    HireFire::Dispatcher.any_instance.stubs(:start)
    Timecop.freeze(Time.at(1_700_000_001)) do
      @middleware.call(Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000000000"))
      assert_empty HireFire.configuration.buffer.flush
    end

    HireFire.reset
    ENV.delete("DYNO")
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    HireFire::Dispatcher.any_instance.expects(:start).never
    Timecop.freeze(Time.at(1_700_000_001)) do
      %w[run.4821 release.7310].each do |dyno|
        ENV["DYNO"] = dyno
        @middleware.call(Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000000000"))
      end
    end
    assert_empty HireFire.configuration.buffer.flush
    refute HireFire.configuration.rqt_enabled?
  end

  def test_marks_measured_measures_once_across_two_instances_and_each_request_separately
    enable_web_sampling
    HireFire.configure { |config| config.log_queue_metrics = true }
    twice = Rack::MockRequest.new(HireFire::Middleware.new(@middleware))

    Timecop.freeze(Time.at(1_700_000_001)) do
      env = Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000000000")
      out, = capture_io { HireFire::Middleware.new(@middleware).call(env) }
      assert_equal true, env["hirefire.measured"]
      assert_equal ["[hirefire:router] queue=1000ms"], out.lines.map(&:chomp)
      assert_equal({1_700_000_001 => {sum: 1000.0, count: 1}}, HireFire.configuration.buffer.flush.dig("web", "rqt"))

      capture_io { 2.times { twice.get("/", "HTTP_X_REQUEST_START" => "1700000000000") } }
      assert_equal({1_700_000_001 => {sum: 2000.0, count: 2}}, HireFire.configuration.buffer.flush.dig("web", "rqt"))
    end
  end

  def test_log_queue_metrics_emits_router_line_only_when_enabled
    Timecop.freeze(Time.at(1_700_000_001)) do
      output, = capture_io { @middleware.call(Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000000000")) }
      assert_empty output

      HireFire.configure { |config| config.log_queue_metrics = true }
      output, = capture_io { @middleware.call(Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000000000")) }
      assert_includes output, "[hirefire:router] queue=1000ms"
    end
  end

  def test_inactive_middleware_skips_slot_tracking_body_proxy_and_measured_flag
    open_untils = []
    expected = [200, {}, ["Hello"]]
    app = proc do |_|
      open_untils << HireFire.configuration.instance_variable_get(:@requests)&.open_until
      expected
    end
    middleware = HireFire::Middleware.new(app)

    Timecop.freeze(Time.at(1_700_000_001)) do
      env = single_threaded_env.merge("HTTP_X_REQUEST_START" => "1700000000000")
      result = middleware.call(env)
      assert_same expected, result
      refute env.key?(HireFire::Middleware::MEASURED)
      assert_equal [nil], open_untils
      assert_nil HireFire.configuration.instance_variable_get(:@requests)

      ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
      ENV["DYNO"] = "run.4821"
      open_untils.clear
      one_off_env = single_threaded_env.merge("HTTP_X_REQUEST_START" => "1700000000000")
      one_off_result = middleware.call(one_off_env)
      assert_same expected, one_off_result
      refute one_off_env.key?(HireFire::Middleware::MEASURED)
      assert_equal [nil], open_untils
      assert_nil HireFire.configuration.instance_variable_get(:@requests)

      HireFire.reset
      ENV.delete("HIREFIRE_TOKEN")
      ENV.delete("DYNO")
      HireFire.configure { |config| config.log_queue_metrics = true }
      open_untils.clear
      log_env = single_threaded_env.merge("HTTP_X_REQUEST_START" => "1700000000000")
      nested = HireFire::Middleware.new(middleware)
      result = nil
      output, = capture_io { result = nested.call(log_env) }
      assert_same expected, result
      assert_equal true, log_env[HireFire::Middleware::MEASURED]
      assert_equal ["[hirefire:router] queue=1000ms"], output.lines.map(&:chomp)
      assert_equal [nil], open_untils
      assert_nil HireFire.configuration.instance_variable_get(:@requests)
    end
  end

  def test_slot_tracking_during_app_body_streaming_to_ary_double_close_and_to_path
    enable_web_sampling
    open_untils = []
    inner = ["ok"]
    inner.define_singleton_method(:close) { open_untils << HireFire.configuration.requests.open_until }
    inner.define_singleton_method(:to_path) { "/tmp/file" }
    app = proc do |_|
      open_untils << HireFire.configuration.requests.open_until
      [200, {}, inner]
    end

    _, _, body = Timecop.freeze(Time.at(1000)) { HireFire::Middleware.new(app).call(single_threaded_env) }
    assert_equal "/tmp/file", body.to_path
    assert_equal 1000, HireFire.configuration.requests.open_until
    assert_equal ["ok"], body.enum_for(:each).to_a
    body.close
    assert_equal [1000, 1000], open_untils
    assert_nil HireFire.configuration.requests.open_until

    _, _, arr_body = Timecop.freeze(Time.at(1000)) { @middleware.call(single_threaded_env) }
    assert_equal ["Hello"], arr_body.to_ary
    if Gem::Version.new(Rack.release) < Gem::Version.new("3")
      assert_equal 1000, HireFire.configuration.requests.open_until
      arr_body.close
    end
    assert_nil HireFire.configuration.requests.open_until

    written = []
    stream = Object.new
    stream.define_singleton_method(:write) { |chunk| written << chunk }
    _, _, stream_body = HireFire::Middleware.new(proc { |_| [200, {}, proc { |io| io.write("chunk") }] }).call(single_threaded_env)
    stream_body.call(stream)
    stream_body.close
    assert_equal ["chunk"], written
    assert_nil HireFire.configuration.requests.open_until
  end

  def test_slot_tracking_double_close_nested_middleware_and_unknown_capacity
    enable_web_sampling
    _, _, first = @middleware.call(two_thread_env)
    @middleware.call(two_thread_env)
    first.close
    first.close

    open_untils = []
    app = proc do |_|
      open_untils << HireFire.configuration.requests.open_until
      [200, {}, ["ok"]]
    end
    Timecop.freeze(Time.at(1000)) { HireFire::Middleware.new(app).call(two_thread_env) }
    assert_equal [1000], open_untils

    HireFire.reset
    open_untils.clear
    Timecop.freeze(Time.at(1000)) { HireFire::Middleware.new(HireFire::Middleware.new(app)).call(single_threaded_env) }
    assert_equal [1000], open_untils

    HireFire.reset
    open_untils.clear
    HireFire::Middleware.new(app).call(Rack::MockRequest.env_for("/", "rack.multithread" => true))
    assert_equal [nil], open_untils
  end

  def test_slot_released_on_throw_raise_non_rack_tuple_or_missing_body_proxy
    enable_web_sampling
    catch(:halt) { HireFire::Middleware.new(proc { |_| throw :halt }).call(single_threaded_env) }
    assert_nil HireFire.configuration.requests.open_until

    assert_raises(ArgumentError) { HireFire::Middleware.new(proc { |_| raise ArgumentError, "boom" }).call(single_threaded_env) }
    assert_nil HireFire.configuration.requests.open_until

    [Rack::Response.new(["ok"]), [200, {}], [-1, {}, []], ["-1", {}, []], [200, {}, nil]].each do |response|
      result = HireFire::Middleware.new(proc { |_| response }).call(single_threaded_env)
      assert_same response, result
      refute_instance_of Rack::BodyProxy, result[2] if result.is_a?(Array)
      assert_nil HireFire.configuration.requests.open_until
    end

    without_const(::Rack, :BodyProxy) do
      assert_equal [200, {}, ["Hello"]], @middleware.call(single_threaded_env)
      assert_nil HireFire.configuration.requests.open_until
    end
  end

  def test_internal_failures_do_not_break_requests_and_log_once_per_error_class
    enable_web_sampling
    log = capture_logs

    Timecop.freeze(Time.at(1_700_000_001)) do
      HireFire::Source::HTTP.any_instance.stubs(:sample).raises(StandardError, "sample boom")
      HireFire.configuration.dispatcher.expects(:start).never
      3.times do
        status, _headers, body = @middleware.call(Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000000000"))
        assert_equal 200, status
        assert_equal ["Hello"], body.enum_for(:each).to_a
      end

      HireFire::Source::HTTP.any_instance.stubs(:sample).raises(ArgumentError, "other boom")
      2.times { @middleware.call(Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000000000")) }

      unreadable = Class.new(StandardError) { def message = raise("no message") }
      HireFire::Source::HTTP.any_instance.stubs(:sample).raises(unreadable)
      assert_equal 200, @middleware.call(Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000000000")).first
    end

    assert_equal ["Middleware error: StandardError: sample boom", "Middleware error: ArgumentError: other boom"],
      log.string.scan(/Middleware error: \w+: [a-z ]+/)
    assert_includes log.string, "[HireFire] Middleware error: an error that cannot be shown ("
  end

  def test_failing_stdout_does_not_skip_request_queue_time_sampling_and_logs_once
    ENV["DYNO"] = "web.1"
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    HireFire.configure { |config| config.log_queue_metrics = true }
    HireFire.configuration.dispatcher.expects(:start).twice
    log = capture_logs
    broken_stdout = Object.new
    broken_stdout.define_singleton_method(:write) { |*| raise IOError, "closed stream" }
    broken_stdout.define_singleton_method(:puts) { |*| raise IOError, "closed stream" }

    Timecop.freeze(Time.at(1_700_000_001)) do
      2.times do
        original_stdout = $stdout
        status, _headers, body = begin
          $stdout = broken_stdout
          @middleware.call(Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000000000"))
        ensure
          $stdout = original_stdout
        end
        assert_equal 200, status
        assert_equal ["Hello"], body.enum_for(:each).to_a
      end
      assert_equal({1_700_000_001 => {sum: 2000.0, count: 2}}, HireFire.configuration.buffer.flush.dig("web", "rqt"))
    end

    assert HireFire.configuration.rqt_enabled?
    assert_equal 1, log.string.scan("[HireFire] Middleware error: IOError: closed stream").size
  end

  def test_raising_logger_does_not_break_request_and_app_errors_propagate
    enable_web_sampling
    raising_logger = Object.new
    raising_logger.define_singleton_method(:info) { |*| }
    raising_logger.define_singleton_method(:error) { |*| raise "logger blew up" }
    HireFire.configuration.logger = raising_logger
    HireFire::Source::HTTP.any_instance.stubs(:sample).raises("sampling blew up")

    Timecop.freeze(Time.at(1_700_000_001)) do
      status, _headers, body = @middleware.call(Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000000000"))
      assert_equal 200, status
      assert_equal ["Hello"], body.enum_for(:each).to_a

      middleware = HireFire::Middleware.new(proc { |_| raise "boom from the app" })
      error = assert_raises(RuntimeError) { middleware.call(Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000000000")) }
      assert_equal "boom from the app", error.message
    end
  end

  private

  def enable_web_sampling(dyno: "web.1")
    ENV["DYNO"] = dyno if dyno
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    HireFire::Dispatcher.any_instance.stubs(:start)
  end

  def single_threaded_env
    Rack::MockRequest.env_for("/", "rack.multithread" => false)
  end

  def two_thread_env
    puma = Struct.new(:options).new({max_threads: 2})
    Rack::MockRequest.env_for("/", "rack.multithread" => true, "puma.config" => puma)
  end
end
