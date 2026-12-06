# frozen_string_literal: true

require "test_helper"
require "rack/mock"

class HireFire::MiddlewareTest < Minitest::Test
  def log
    @log ||= StringIO.new
  end

  def setup
    super
    @app = proc { |_| [200, {}, ["Hello"]] }
    @middleware = HireFire::Middleware.new(@app)
    @request = Rack::MockRequest.new(@middleware)
  end

  def test_pass_through_without_HIREFIRE_TOKEN
    HireFire.configure do |config|
      config.dyno(:web)
    end

    response = @request.get("/")
    assert_equal 200, response.status
    assert_equal "Hello", response.body
  end

  def test_pass_through_without_configuration
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"

    response = @request.get("/")
    assert_equal 200, response.status
    assert_equal "Hello", response.body
  end

  def test_collects_web_sample
    ENV["DYNO"] = "web.1"
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"

    HireFire.configure do |config|
      config.dyno(:web)
    end

    HireFire.configuration.dispatcher.stubs(:start)

    Timecop.freeze Time.at(1_700_000_001) do
      request = Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000000000")
      status, headers, body = @middleware.call(request)

      assert_equal 200, status
      assert_equal({}, headers)
      assert_equal ["Hello"], body.enum_for(:each).to_a
      data = HireFire.configuration.buffer.flush
      assert_equal({1_700_000_001 => {sum: 1000.0, count: 1}}, data.dig("web", "rqt"))
    end
  end

  def test_reads_x_queue_start_when_request_start_is_absent
    ENV["DYNO"] = "web.1"
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    HireFire::Dispatcher.any_instance.stubs(:start)

    HireFire.configure do |config|
      config.dyno(:web)
    end

    Timecop.freeze Time.at(1_700_000_001) do
      request = Rack::MockRequest.env_for("/", "HTTP_X_QUEUE_START" => "1700000000000")
      @middleware.call(request)

      assert_equal({1_700_000_001 => {sum: 1000.0, count: 1}}, HireFire.configuration.buffer.flush.dig("web", "rqt"))
    end
  end

  def test_prefers_x_request_start_over_x_queue_start
    ENV["DYNO"] = "web.1"
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    HireFire::Dispatcher.any_instance.stubs(:start)

    HireFire.configure do |config|
      config.dyno(:web)
    end

    Timecop.freeze Time.at(1_700_000_001) do
      request = Rack::MockRequest.env_for("/",
        "HTTP_X_REQUEST_START" => "1700000000000",
        "HTTP_X_QUEUE_START" => "1699999996000")
      @middleware.call(request)

      assert_equal({1_700_000_001 => {sum: 1000.0, count: 1}}, HireFire.configuration.buffer.flush.dig("web", "rqt"))
    end
  end

  def test_falls_back_to_x_queue_start_when_request_start_is_blank
    ENV["DYNO"] = "web.1"
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    HireFire::Dispatcher.any_instance.stubs(:start)

    HireFire.configure do |config|
      config.dyno(:web)
    end

    Timecop.freeze Time.at(1_700_000_001) do
      request = Rack::MockRequest.env_for("/",
        "HTTP_X_REQUEST_START" => "",
        "HTTP_X_QUEUE_START" => "1700000000000")
      @middleware.call(request)

      assert_equal({1_700_000_001 => {sum: 1000.0, count: 1}}, HireFire.configuration.buffer.flush.dig("web", "rqt"))
    end
  end

  def test_falls_back_to_x_queue_start_when_request_start_is_whitespace
    ENV["DYNO"] = "web.1"
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    HireFire::Dispatcher.any_instance.stubs(:start)

    HireFire.configure do |config|
      config.dyno(:web)
    end

    Timecop.freeze Time.at(1_700_000_001) do
      request = Rack::MockRequest.env_for("/",
        "HTTP_X_REQUEST_START" => "  \t  ",
        "HTTP_X_QUEUE_START" => "1700000000000")
      @middleware.call(request)

      assert_equal({1_700_000_001 => {sum: 1000.0, count: 1}}, HireFire.configuration.buffer.flush.dig("web", "rqt"))
    end
  end

  def test_starts_dispatcher_on_web_request
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"

    HireFire.configure do |config|
      config.dyno(:web)
    end

    HireFire.configuration.dispatcher.expects(:start).once

    Timecop.freeze Time.at(1_700_000_001) do
      request = Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000000000")
      @middleware.call(request)
    end
  end

  def test_ignores_non_finite_request_start_headers
    ENV["HIREFIRE_TOKEN"] = "test-token"
    ENV["DYNO"] = "web.1"

    ["NaN", "Infinity", "t=Infinity", "1e500"].each do |value|
      HireFire.reset
      ENV["HIREFIRE_TOKEN"] = "test-token"
      ENV["DYNO"] = "web.1"
      app = ->(_env) { [200, {}, ["ok"]] }
      middleware = HireFire::Middleware.new(app)
      HireFire.configuration.logger = Logger.new(log)
      middleware.call({"HTTP_X_REQUEST_START" => value})
      assert_empty HireFire.configuration.buffer.flush, "expected no sample for #{value.inspect}"
      refute_includes log.string, "Middleware error", "expected no error for #{value.inspect}"
    end
  end

  def test_a_start_at_exactly_a_unit_threshold_reads_as_the_smaller_unit
    ENV["HIREFIRE_TOKEN"] = "test-token"
    ENV["DYNO"] = "web.1"
    HireFire.configuration.dispatcher.stubs(:start)

    %w[100000000000 100000000000000 100000000000000000].each do |value|
      @middleware.call(Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => value))

      assert_equal [{sum: 60000.0, count: 1}], HireFire.configuration.buffer.flush.dig("web", "rqt").values, "expected #{value} to read as a time long past"
    end
  end

  def test_the_middleware_marks_the_request_it_measured
    env = Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000000000")

    @middleware.call(env)

    assert_equal true, env["hirefire.measured"]
  end

  def test_a_request_holds_its_slot_while_the_app_runs_it
    open_untils = []
    app = proc do |_|
      open_untils << HireFire.configuration.requests.open_until
      [200, {}, ["ok"]]
    end

    _, _, body = Timecop.freeze(Time.at(1000)) { HireFire::Middleware.new(app).call(single_threaded_env) }
    body.close

    assert_equal [1000], open_untils
    assert_nil HireFire.configuration.requests.open_until
  end

  def test_a_request_holds_its_slot_until_the_server_closes_its_body
    _, _, body = Timecop.freeze(Time.at(1000)) { @middleware.call(single_threaded_env) }

    assert_equal 1000, HireFire.configuration.requests.open_until
    assert_equal ["Hello"], body.enum_for(:each).to_a
    assert_equal 1000, HireFire.configuration.requests.open_until

    body.close

    assert_nil HireFire.configuration.requests.open_until
  end

  def test_the_body_of_the_app_is_closed_before_its_slot_is_freed
    open_untils = []
    inner = ["ok"]
    inner.define_singleton_method(:close) { open_untils << HireFire.configuration.requests.open_until }
    app = proc { |_| [200, {}, inner] }

    _, _, body = Timecop.freeze(Time.at(1000)) { HireFire::Middleware.new(app).call(single_threaded_env) }
    body.close

    assert_equal [1000], open_untils
    assert_nil HireFire.configuration.requests.open_until
  end

  def test_a_body_closed_twice_frees_one_slot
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
  end

  def test_a_body_read_as_an_array_frees_its_slot_when_rack_3_reads_it_and_when_rack_2_closes_it
    _, _, body = Timecop.freeze(Time.at(1000)) { @middleware.call(single_threaded_env) }

    assert_equal ["Hello"], body.to_ary
    if Gem::Version.new(Rack.release) < Gem::Version.new("3")
      assert_equal 1000, HireFire.configuration.requests.open_until
      body.close
    end

    assert_nil HireFire.configuration.requests.open_until
  end

  def test_a_streaming_body_is_still_called_by_the_server
    written = []
    stream = Object.new
    stream.define_singleton_method(:write) { |chunk| written << chunk }
    app = proc { |_| [200, {}, proc { |io| io.write("chunk") }] }

    _, _, body = HireFire::Middleware.new(app).call(single_threaded_env)
    body.call(stream)
    body.close

    assert_equal ["chunk"], written
    assert_nil HireFire.configuration.requests.open_until
  end

  def test_a_body_that_names_a_file_still_names_it
    file = ["ok"]
    file.define_singleton_method(:to_path) { "/tmp/file" }
    app = proc { |_| [200, {}, file] }

    _, _, body = HireFire::Middleware.new(app).call(single_threaded_env)

    assert_equal "/tmp/file", body.to_path
  end

  def test_a_request_whose_app_throws_frees_its_slot
    app = proc { |_| throw :halt }

    catch(:halt) { HireFire::Middleware.new(app).call(single_threaded_env) }

    assert_nil HireFire.configuration.requests.open_until
  end

  def test_a_response_that_is_no_array_of_three_is_passed_on_and_frees_its_slot_at_once
    [Rack::Response.new(["ok"]), [200, {}]].each do |response|
      app = proc { |_| response }

      assert_same response, HireFire::Middleware.new(app).call(single_threaded_env)
      assert_nil HireFire.configuration.requests.open_until
    end
  end

  def test_a_request_without_rack_frees_its_slot_when_the_app_returns
    proxy = ::Rack::BodyProxy
    ::Rack.send(:remove_const, :BodyProxy)

    response = @middleware.call(single_threaded_env)

    assert_equal [200, {}, ["Hello"]], response
    assert_nil HireFire.configuration.requests.open_until
  ensure
    ::Rack.const_set(:BodyProxy, proxy) unless defined?(::Rack::BodyProxy)
  end

  def test_a_request_whose_app_raises_frees_its_slot
    app = proc { |_| raise ArgumentError, "boom" }

    assert_raises(ArgumentError) { HireFire::Middleware.new(app).call(single_threaded_env) }

    assert_nil HireFire.configuration.requests.open_until
  end

  def test_a_request_that_passes_two_instances_holds_one_slot
    open_untils = []
    app = proc do |_|
      open_untils << HireFire.configuration.requests.open_until
      [200, {}, ["ok"]]
    end

    Timecop.freeze(Time.at(1000)) do
      HireFire::Middleware.new(HireFire::Middleware.new(app)).call(single_threaded_env)
    end

    assert_equal [1000], open_untils
  end

  def test_a_request_of_a_threaded_server_of_unknown_size_never_holds_its_process
    open_untils = []
    app = proc do |_|
      open_untils << HireFire.configuration.requests.open_until
      [200, {}, ["ok"]]
    end

    HireFire::Middleware.new(app).call(Rack::MockRequest.env_for("/", "rack.multithread" => true))

    assert_equal [nil], open_untils
  end

  def single_threaded_env
    Rack::MockRequest.env_for("/", "rack.multithread" => false)
  end

  def two_thread_env
    puma = Struct.new(:options).new({max_threads: 2})
    Rack::MockRequest.env_for("/", "rack.multithread" => true, "puma.config" => puma)
  end

  def test_does_not_start_dispatcher_without_token
    HireFire.configure do |config|
      config.dyno(:web)
    end

    HireFire::Dispatcher.any_instance.expects(:start).never

    request = Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => 0)
    @middleware.call(request)
  end

  def test_a_request_that_passes_two_instances_is_measured_and_printed_once
    ENV["DYNO"] = "web.1"
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    HireFire.configure { |config| config.log_queue_metrics = true }
    HireFire.configuration.dispatcher.stubs(:start)
    twice = Rack::MockRequest.new(HireFire::Middleware.new(@middleware))

    Timecop.freeze Time.at(1_700_000_001) do
      out, = capture_io { twice.get("/", "HTTP_X_REQUEST_START" => "1700000000000") }

      assert_equal ["[hirefire:router] queue=1000ms"], out.lines.map(&:chomp)
      assert_equal({1_700_000_001 => {sum: 1000.0, count: 1}}, HireFire.configuration.buffer.flush.dig("web", "rqt"))
    end
  end

  def test_two_requests_through_one_instance_are_each_measured
    ENV["DYNO"] = "web.1"
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    HireFire.configuration.dispatcher.stubs(:start)

    Timecop.freeze Time.at(1_700_000_001) do
      2.times { @request.get("/", "HTTP_X_REQUEST_START" => "1700000000000") }

      assert_equal({1_700_000_001 => {sum: 2000.0, count: 2}}, HireFire.configuration.buffer.flush.dig("web", "rqt"))
    end
  end

  def test_pass_through_without_log_queue_metrics
    output = capture do
      Timecop.freeze Time.at(1) do
        request = Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => 0)
        @middleware.call(request)
      end
    end

    assert_empty output
  end

  def test_log_queue_metrics_emits_router_line_without_token
    ENV.delete("HIREFIRE_TOKEN")
    HireFire.configure do |config|
      config.token = nil
      config.log_queue_metrics = true
    end

    output = capture do
      Timecop.freeze Time.at(1_700_000_001) do
        request = Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000000000")
        @middleware.call(request)
      end
    end

    assert_includes output, "[hirefire:router] queue=1000ms"
  end

  def test_log_queue_metrics_false_does_not_emit_router_line
    ENV.delete("HIREFIRE_TOKEN")
    HireFire.configure do |config|
      config.token = nil
      config.log_queue_metrics = false
    end

    output = capture do
      Timecop.freeze Time.at(1_700_000_001) do
        request = Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000000000")
        @middleware.call(request)
      end
    end

    refute_includes output, "[hirefire:router]"
  end

  def test_normalizes_every_precision_variant_to_the_same_queue_time
    ENV["DYNO"] = "web.1"
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    HireFire::Dispatcher.any_instance.stubs(:start)

    HireFire.configure do |config|
      config.dyno(:web)
    end

    {
      seconds: "t=1700000000.250",
      milliseconds: "1700000000250",
      microseconds: "1700000000250000",
      nanoseconds: "1700000000250000000"
    }.each do |unit, header|
      Timecop.freeze Time.at(1_700_000_001) do
        request = Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => header)
        @middleware.call(request)

        assert_equal({1_700_000_001 => {sum: 750.0, count: 1}}, HireFire.configuration.buffer.flush.dig("web", "rqt"),
          "#{unit} variant should normalize to 750ms")
      end
    end
  end

  def test_clamps_a_future_microsecond_start_to_zero
    ENV["DYNO"] = "web.1"
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    HireFire::Dispatcher.any_instance.stubs(:start)

    HireFire.configure do |config|
      config.dyno(:web)
    end

    Timecop.freeze Time.at(1_700_000_001) do
      request = Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000005000000")
      @middleware.call(request)

      assert_equal({1_700_000_001 => {sum: 0.0, count: 1}}, HireFire.configuration.buffer.flush.dig("web", "rqt"))
    end
  end

  def test_counts_an_over_the_limit_nanosecond_start_as_the_limit
    ENV["DYNO"] = "web.1"
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    HireFire::Dispatcher.any_instance.stubs(:start)

    HireFire.configure do |config|
      config.dyno(:web)
    end

    Timecop.freeze Time.at(1_700_000_000) do
      request = Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1699999000000000000")
      @middleware.call(request)

      assert_equal({1_700_000_000 => {sum: 60000.0, count: 1}}, HireFire.configuration.buffer.flush.dig("web", "rqt"))
    end
  end

  def test_ignores_unparseable_request_start
    ENV["DYNO"] = "web.1"
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    HireFire::Dispatcher.any_instance.stubs(:start)

    HireFire.configure do |config|
      config.dyno(:web)
    end

    request = Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "garbage")
    @middleware.call(request)

    assert_nil HireFire.configuration.buffer.flush.dig("web", "rqt")
  end

  def test_ignores_implausible_request_start
    ENV["DYNO"] = "web.1"
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    HireFire::Dispatcher.any_instance.stubs(:start)

    HireFire.configure do |config|
      config.dyno(:web)
    end

    request = Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "t=0.05")
    @middleware.call(request)

    assert_nil HireFire.configuration.buffer.flush.dig("web", "rqt")
  end

  def test_lower_guard_boundary_accepts_1e9_and_rejects_below
    ENV["DYNO"] = "web.1"
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    HireFire::Dispatcher.any_instance.stubs(:start)

    HireFire.configure do |config|
      config.dyno(:web)
    end

    Timecop.freeze Time.at(1_000_000_001) do
      request = Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1000000000")
      @middleware.call(request)
      assert_equal({1_000_000_001 => {sum: 1000.0, count: 1}}, HireFire.configuration.buffer.flush.dig("web", "rqt"))

      request = Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "999999999")
      @middleware.call(request)
      assert_nil HireFire.configuration.buffer.flush.dig("web", "rqt")
    end
  end

  def test_clamps_a_future_request_start_to_zero
    ENV["DYNO"] = "web.1"
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    HireFire::Dispatcher.any_instance.stubs(:start)

    HireFire.configure do |config|
      config.dyno(:web)
    end

    Timecop.freeze Time.at(1_700_000_001) do
      request = Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000005000")
      @middleware.call(request)

      assert_equal({1_700_000_001 => {sum: 0.0, count: 1}}, HireFire.configuration.buffer.flush.dig("web", "rqt"))
    end
  end

  def test_cap_boundary_keeps_exactly_the_limit_and_counts_one_over_as_the_limit
    ENV["DYNO"] = "web.1"
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    HireFire::Dispatcher.any_instance.stubs(:start)

    HireFire.configure do |config|
      config.dyno(:web)
    end

    Timecop.freeze Time.at(1_700_000_000) do
      request = Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1699999940000")
      @middleware.call(request)
      assert_equal({1_700_000_000 => {sum: 60000.0, count: 1}}, HireFire.configuration.buffer.flush.dig("web", "rqt"))

      request = Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1699999939999")
      @middleware.call(request)
      assert_equal({1_700_000_000 => {sum: 60000.0, count: 1}}, HireFire.configuration.buffer.flush.dig("web", "rqt"))
    end
  end

  def test_proxy_folded_request_start_uses_the_leading_timestamp
    ENV["DYNO"] = "web.1"
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    HireFire::Dispatcher.any_instance.stubs(:start)

    HireFire.configure do |config|
      config.dyno(:web)
    end

    Timecop.freeze Time.at(1_700_000_001) do
      request = Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000000250, 1700000000999")
      @middleware.call(request)

      assert_equal({1_700_000_001 => {sum: 750.0, count: 1}}, HireFire.configuration.buffer.flush.dig("web", "rqt"))
    end
  end

  def test_t_prefix_milliseconds_normalizes
    ENV["DYNO"] = "web.1"
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    HireFire::Dispatcher.any_instance.stubs(:start)

    HireFire.configure do |config|
      config.dyno(:web)
    end

    Timecop.freeze Time.at(1_700_000_001) do
      request = Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "t=1700000000250")
      @middleware.call(request)

      assert_equal({1_700_000_001 => {sum: 750.0, count: 1}}, HireFire.configuration.buffer.flush.dig("web", "rqt"))
    end
  end

  def test_rounds_exact_half_up
    ENV["DYNO"] = "web.1"
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    HireFire::Dispatcher.any_instance.stubs(:start)

    HireFire.configure do |config|
      config.dyno(:web)
    end

    Timecop.freeze Time.at(1_700_000_001) do
      request = Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000000000.5")
      @middleware.call(request)

      assert_equal({1_700_000_001 => {sum: 999.0, count: 1}}, HireFire.configuration.buffer.flush.dig("web", "rqt"))
    end
  end

  def test_rounds_a_fractional_millisecond_remainder
    ENV["DYNO"] = "web.1"
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    HireFire::Dispatcher.any_instance.stubs(:start)

    HireFire.configure do |config|
      config.dyno(:web)
    end

    Timecop.freeze Time.at(1_700_000_001) do
      request = Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "t=1700000000.2506")
      @middleware.call(request)

      assert_equal({1_700_000_001 => {sum: 749.0, count: 1}}, HireFire.configuration.buffer.flush.dig("web", "rqt"))
    end
  end

  def test_rounds_a_fractional_nanosecond_remainder
    ENV["DYNO"] = "web.1"
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    HireFire::Dispatcher.any_instance.stubs(:start)

    HireFire.configure do |config|
      config.dyno(:web)
    end

    Timecop.freeze Time.at(1_700_000_001) do
      request = Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000000250600000")
      @middleware.call(request)

      assert_equal({1_700_000_001 => {sum: 749.0, count: 1}}, HireFire.configuration.buffer.flush.dig("web", "rqt"))
    end
  end

  def test_drops_a_negative_request_start
    ENV["DYNO"] = "web.1"
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    HireFire::Dispatcher.any_instance.stubs(:start)

    HireFire.configure do |config|
      config.dyno(:web)
    end

    request = Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "-1700000000250")
    @middleware.call(request)

    assert_nil HireFire.configuration.buffer.flush.dig("web", "rqt")
  end

  def test_info_path_is_passed_through_to_the_app
    ENV["DYNO"] = "web.1"
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    HireFire::Dispatcher.any_instance.stubs(:start)

    HireFire.configure do |config|
      config.dyno(:web)
    end

    request = Rack::MockRequest.env_for("/hirefire/SOME_TOKEN/info")
    status, _headers, body = @middleware.call(request)

    assert_equal 200, status
    assert_equal ["Hello"], body.enum_for(:each).to_a
    assert_nil HireFire.configuration.buffer.flush.dig("web", "rqt")
  end

  def test_no_request_start_header_is_a_noop
    ENV["DYNO"] = "web.1"
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    HireFire::Dispatcher.any_instance.stubs(:start)

    HireFire.configure do |config|
      config.dyno(:web)
    end

    response = @request.get("/")
    assert_equal 200, response.status
    assert_nil HireFire.configuration.buffer.flush.dig("web", "rqt")
  end

  def test_always_on_samples_without_a_http_source
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    ENV["DYNO"] = "web.1"
    HireFire::Dispatcher.any_instance.stubs(:start)

    Timecop.freeze Time.at(1_700_000_001) do
      request = Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000000000")
      @middleware.call(request)

      assert_equal({1_700_000_001 => {sum: 1000.0, count: 1}}, HireFire.configuration.buffer.flush.dig("web", "rqt"))
    end
  end

  def test_does_not_sample_without_identity_or_explicit_http_name
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    HireFire::Dispatcher.any_instance.stubs(:start)

    Timecop.freeze Time.at(1_700_000_001) do
      request = Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000000000")
      @middleware.call(request)

      assert_empty HireFire.configuration.buffer.flush
    end
  end

  def test_does_not_sample_without_a_token
    ENV["DYNO"] = "web.1"
    HireFire.configure do |config|
      config.dyno(:web)
    end

    Timecop.freeze Time.at(1_700_000_001) do
      request = Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000000000")
      @middleware.call(request)

      assert_empty HireFire.configuration.buffer.flush
    end
  end

  def test_a_request_in_a_one_off_dyno_is_not_measured_and_starts_nothing
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    HireFire.configure do |config|
      config.dyno(:web)
    end
    HireFire::Dispatcher.any_instance.expects(:start).never

    Timecop.freeze Time.at(1_700_000_001) do
      %w[run.4821 release.7310].each do |dyno|
        ENV["DYNO"] = dyno
        request = Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000000000")
        @middleware.call(request)
      end
    end

    assert_empty HireFire.configuration.buffer.flush
    refute HireFire.configuration.rqt_enabled?
  end

  def test_an_internal_failure_does_not_break_the_request
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"

    HireFire.configure do |config|
      config.dyno(:web)
    end
    HireFire.configuration.logger = Logger.new(log)

    HireFire.configuration.dispatcher.stubs(:start).raises(ThreadError.new("cannot create thread"))

    Timecop.freeze Time.at(1_700_000_001) do
      request = Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000000000")
      status, _headers, body = @middleware.call(request)

      assert_equal 200, status
      assert_equal ["Hello"], body.enum_for(:each).to_a
    end

    assert_includes log.string, "Middleware error"
  end

  def test_an_internal_failure_whose_message_cannot_be_read_does_not_break_the_request
    ENV["DYNO"] = "web.1"
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    HireFire.configuration.logger = Logger.new(log)
    HireFire.configuration.dispatcher.stubs(:start)
    unreadable = Class.new(StandardError) do
      def message = raise("no message")
    end
    HireFire::Source::HTTP.any_instance.stubs(:sample).raises(unreadable)

    Timecop.freeze Time.at(1_700_000_001) do
      status, = @middleware.call(Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000000000"))

      assert_equal 200, status
    end
    assert_includes log.string, "[HireFire] Middleware error: an error that cannot be shown ("
  end

  def test_a_repeating_internal_failure_is_logged_once_per_error_class_and_names_the_class
    ENV["DYNO"] = "web.1"
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    HireFire.configuration.logger = Logger.new(log)
    HireFire.configuration.dispatcher.stubs(:start)

    Timecop.freeze Time.at(1_700_000_001) do
      HireFire::Source::HTTP.any_instance.stubs(:sample).raises(StandardError, "sample boom")
      3.times { @middleware.call(Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000000000")) }
      HireFire::Source::HTTP.any_instance.stubs(:sample).raises(ArgumentError, "other boom")
      2.times { @middleware.call(Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000000000")) }
    end

    assert_equal ["Middleware error: StandardError: sample boom", "Middleware error: ArgumentError: other boom"],
      log.string.scan(/Middleware error: \w+: [a-z ]+/)
  end

  def test_a_raising_http_source_sample_does_not_start_the_dispatcher
    ENV["DYNO"] = "web.1"
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    HireFire.configuration.logger = Logger.new(log)

    HireFire::Source::HTTP.any_instance.stubs(:sample).raises(StandardError, "sample boom")
    HireFire.configuration.dispatcher.expects(:start).never

    Timecop.freeze Time.at(1_700_000_001) do
      request = Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000000000")
      status, _headers, body = @middleware.call(request)

      assert_equal 200, status
      assert_equal ["Hello"], body.enum_for(:each).to_a
    end

    refute HireFire.configuration.dispatcher.running?
    assert_includes log.string, "Middleware error"
  end

  def test_a_raising_logger_does_not_break_the_request
    ENV["DYNO"] = "web.1"
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    HireFire::Dispatcher.any_instance.stubs(:start)

    HireFire.configure do |config|
      config.dyno(:web)
    end

    raising_logger = Object.new
    def raising_logger.info(*)
    end

    def raising_logger.error(*)
      raise "logger blew up"
    end
    HireFire.configuration.logger = raising_logger

    HireFire::Source::HTTP.any_instance.stubs(:sample).raises("sampling blew up")

    Timecop.freeze Time.at(1_700_000_001) do
      request = Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000000000")
      status, _headers, body = @middleware.call(request)

      assert_equal 200, status
      assert_equal ["Hello"], body.enum_for(:each).to_a
    end
  end

  def test_an_error_raised_by_the_host_app_still_propagates
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    HireFire::Dispatcher.any_instance.stubs(:start)

    HireFire.configure do |config|
      config.dyno(:web)
    end

    middleware = HireFire::Middleware.new(proc { |_| raise "boom from the app" })

    Timecop.freeze Time.at(1_700_000_001) do
      request = Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000000000")
      error = assert_raises(RuntimeError) { middleware.call(request) }
      assert_equal "boom from the app", error.message
    end
  end

  def test_marks_http_active_for_tokened_request_without_platform_web_role
    ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
    ENV["HIREFIRE_SERVICE_NAME"] = "api"
    HireFire::Dispatcher.any_instance.stubs(:start)
    HireFire.boot

    refute HireFire.configuration.rqt_enabled?

    Timecop.freeze Time.at(1_700_000_001) do
      request = Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000000000")
      @middleware.call(request)
    end

    assert HireFire.configuration.rqt_enabled?
    assert_equal({1_700_000_001 => {sum: 1000.0, count: 1}}, HireFire.configuration.buffer.flush.dig("api", "rqt"))
  end

  def test_does_not_mark_http_active_without_token
    ENV["HIREFIRE_SERVICE_NAME"] = "api"
    HireFire.boot

    request = Rack::MockRequest.env_for("/", "HTTP_X_REQUEST_START" => "1700000000000")
    @middleware.call(request)

    refute HireFire.configuration.rqt_enabled?
    assert_empty HireFire.configuration.buffer.flush
  end
end
