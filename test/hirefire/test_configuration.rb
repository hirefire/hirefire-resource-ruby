# frozen_string_literal: true

require "test_helper"

class HireFire::ConfigurationTest < Minitest::Test
  def setup
    super
    @configuration = HireFire::Configuration.new
    @configuration.logger = NULL_LOGGER
  end

  def teardown
    @configuration&.stop_dispatcher(flush: false)
    super
  end

  def test_default_logger_points_to_stdout
    configuration = HireFire::Configuration.new
    assert_equal $stdout, configuration.logger.instance_variable_get(:@logdev).dev
  end

  def test_can_set_logger_and_updates_default_logger_flag
    configuration = HireFire::Configuration.new
    assert configuration.using_default_logger?

    custom_logger = Logger.new($stderr)
    configuration.logger = custom_logger
    assert_equal custom_logger, configuration.logger
    refute configuration.using_default_logger?
  end

  def test_defaults
    assert_equal false, @configuration.log_queue_metrics
    assert @configuration.job_queues.none?
    assert_nil @configuration.token
    assert_nil @configuration.process_name
    assert_empty @configuration.active_cpu_sources
    assert_instance_of HireFire::Dispatcher, @configuration.dispatcher
    assert_same @configuration.dispatcher, @configuration.dispatcher
    assert_instance_of HireFire::Buffer, @configuration.buffer
    assert_same @configuration.buffer, @configuration.buffer
  end

  def test_dyno_bare_web_is_case_insensitive_noop_and_warns_once
    log = capture_logs(@configuration)

    @configuration.dyno(:web)
    @configuration.dyno("Web")

    refute @configuration.rqt_enabled?
    assert_nil @configuration.process_name
    assert @configuration.job_queues.none?
    assert_equal 1, log.string.scan("config.dyno(:web) is deprecated").size
    assert_includes log.string, "You can remove"
    assert_includes log.string, "does nothing"
  end

  def test_dyno_with_a_block_configures_job_queues_and_preserves_casing
    @configuration.dyno(:Web) { 1 }
    @configuration.dyno("worker-latency") { 1.5 }
    @configuration.dyno(:"worker-size") { 2 }
    @configuration.dyno("  mailer  ") { 2.46 }

    assert_equal ["Web", "worker-latency", "worker-size", "mailer"], @configuration.job_queues.map(&:name)
    assert_equal 1, @configuration.job_queues.find_by_name("web").sample
    assert_equal 1.5, @configuration.job_queues.find_by_name("worker-latency").sample
    assert_equal 2, @configuration.job_queues.find_by_name(:"worker-size").sample
    assert_equal 2.46, @configuration.job_queues.find_by_name("mailer").sample
  end

  def test_bare_web_then_job_queue_under_web
    @configuration.dyno(:web)
    @configuration.dyno(:web) { 1 }

    assert_equal ["web"], @configuration.job_queues.map(&:name)
  end

  def test_dyno_without_block_raises_for_a_non_web_name
    error = assert_raises(HireFire::Errors::MissingSamplerError) do
      @configuration.dyno(:worker)
    end
    assert_includes error.message, "sampler"
    assert_includes error.message, "worker"
  end

  def test_dyno_rejects_extra_arguments
    assert_raises(ArgumentError) { @configuration.dyno(:web, tracking: :cpu) }
    assert_raises(ArgumentError) { @configuration.dyno(:web, :cpu) }
  end

  def test_dyno_name_validation_and_encodings
    assert_equal 'config.dyno requires a dyno name as its first argument (got "   ").',
      assert_raises(ArgumentError) { @configuration.dyno("   ") }.message
    assert_equal "config.dyno requires a dyno name as its first argument (got nil).",
      assert_raises(ArgumentError) { @configuration.dyno(nil) }.message
    assert_raises(ArgumentError) { @configuration.dyno("") }
    assert_equal 'config.dyno requires a dyno name as its first argument (got "worker\xFF").',
      assert_raises(ArgumentError) { @configuration.dyno("worker\xFF") { 1 } }.message
    assert_equal 'config.dyno requires a dyno name as its first argument (got "worker\xFF").',
      assert_raises(ArgumentError) { @configuration.dyno("worker\xFF".b) { 1 } }.message
    assert_equal "config.dyno name exceeds 128 bytes (got 129).",
      assert_raises(ArgumentError) { @configuration.dyno("w" * 129) { 1 } }.message

    @configuration.dyno("caf\xC3\xA9".b) { 1 }
    name = @configuration.job_queues.map(&:name).first
    assert_equal "caf\u{E9}", name
    assert_equal Encoding::UTF_8, name.encoding
    assert_raises(HireFire::Errors::DuplicateDynoError) do
      @configuration.dyno("caf\u{E9}".encode(Encoding::ISO_8859_1)) { 1 }
    end

    latin = HireFire::Configuration.new
    latin.dyno("caf\u{E9}".encode(Encoding::ISO_8859_1)) { 1 }
    latin_name = latin.job_queues.map(&:name).first
    assert_equal "caf\u{E9}", latin_name
    assert_equal Encoding::UTF_8, latin_name.encoding
    assert latin.job_queues.find_by_name("caf\u{E9}")
    assert_equal "config.dyno name exceeds 128 bytes (got 130).",
      assert_raises(ArgumentError) { latin.dyno(("é" * 65).encode(Encoding::ISO_8859_1)) { 1 } }.message

    latin.dyno("  worker  ".encode(Encoding::UTF_16LE)) { 2 }
    assert_equal Encoding::UTF_8, latin.job_queues.find_by_name("worker").name.encoding

    unconvertible = (+"\x81").force_encoding(Encoding::Windows_1252)
    assert_raises(ArgumentError) { latin.dyno(unconvertible) { 1 } }
  end

  def test_dyno_name_limit_counts_utf8_bytes
    accepted = "é" * 64
    too_long = "é" * 65

    @configuration.dyno(accepted) { 1 }
    assert_equal accepted, @configuration.job_queues.first.name
    assert_raises(ArgumentError) { @configuration.dyno(too_long) { 1 } }
  end

  def test_duplicate_job_queue_raises_case_insensitively
    @configuration.dyno(:worker) { 1 }
    assert_raises(HireFire::Errors::DuplicateDynoError) { @configuration.dyno(:worker) { 2 } }
    error = assert_raises(HireFire::Errors::DuplicateDynoError) { @configuration.dyno(:Worker) { 2 } }
    assert_includes error.message, "Worker"
  end

  def test_an_identity_of_exactly_the_limit_is_used_and_one_byte_more_disables_metrics_once
    log = capture_logs(@configuration)

    ENV["HIREFIRE_SERVICE_NAME"] = "x" * 128
    assert_equal "x" * 128, @configuration.process_name
    assert_empty log.string

    ENV["HIREFIRE_SERVICE_NAME"] = "x" * 129
    2.times do
      assert_nil @configuration.process_name
      assert_nil @configuration.http_source
      assert_empty @configuration.active_cpu_sources
    end
    assert_equal 1, log.string.scan("[HireFire] Process identity exceeds 128 bytes (129). Metrics under this identity are disabled until the name is shortened.").size
  end

  def test_requests_without_an_identity_warn_once_that_their_samples_are_dropped
    ENV["HIREFIRE_TOKEN"] = "token"
    log = capture_logs(@configuration)
    @configuration.dispatcher.stubs(:start).returns(false)

    2.times { @configuration.sample_request_queue_time(5) }

    assert_equal 1, log.string.scan("[HireFire] Request queue time samples dropped: process identity is unresolved. Set HIREFIRE_SERVICE_NAME or DYNO.").size
  end

  def test_the_identity_warnings_log_once_with_what_was_found
    log = capture_logs(@configuration)

    2.times { assert_empty @configuration.active_cpu_sources }
    assert_equal 1, log.string.scan("[HireFire] CPU metrics disabled: process identity is unresolved. Set HIREFIRE_SERVICE_NAME or DYNO.").size

    ENV["DYNO"] = "worker.1"
    ENV["HIREFIRE_SERVICE_NAME"] = "web"
    @configuration.active_cpu_sources
    @configuration.process_name
    assert_equal 1, log.string.scan("[HireFire] HIREFIRE_SERVICE_NAME (web) does not match the Heroku DYNO prefix (worker).").size
    assert_includes log.string, "app-wide"
  end

  def test_heroku_conflict_warning_escapes_line_breaks_and_control_characters
    log = capture_logs(@configuration)
    ENV["HIREFIRE_SERVICE_NAME"] = "web\n[HireFire] forged"
    ENV["DYNO"] = "worker\r\n\u{85}bad.1"

    @configuration.process_name

    lines = log_lines(log)
    assert_equal 1, lines.size
    assert_includes lines.first,
      '[HireFire] HIREFIRE_SERVICE_NAME (web\n[HireFire] forged) does not match the Heroku DYNO prefix (worker\r\n\x85bad).'
  end

  def test_cpu_and_http_sources_cache_until_identity_changes
    ENV["DYNO"] = "Api.1"
    cpu = @configuration.active_cpu_sources.first
    http = @configuration.http_source
    assert_equal "Api", cpu.name
    assert_equal "Api", http.name
    assert_same cpu, @configuration.active_cpu_sources.first
    assert_same http, @configuration.http_source

    ENV["DYNO"] = "api.1"
    lowercased_cpu = @configuration.active_cpu_sources.first
    lowercased_http = @configuration.http_source
    refute_same cpu, lowercased_cpu
    refute_same http, lowercased_http
    assert_equal "api", lowercased_cpu.name
    assert_equal "api", lowercased_http.name

    ENV["DYNO"] = "worker.1"
    refute_same lowercased_cpu, @configuration.active_cpu_sources.first
    refute_same lowercased_http, @configuration.http_source
    assert_equal "worker", @configuration.active_cpu_sources.first.name
    assert_equal "worker", @configuration.http_source.name
  end

  def test_rqt_enabled_follows_platform_web_role_or_traffic
    ENV["HIREFIRE_SERVICE_NAME"] = "clock"
    refute @configuration.rqt_enabled?

    ENV["HIREFIRE_SERVICE_NAME"] = "web"
    ENV["DYNO"] = "worker.1"
    refute @configuration.rqt_enabled?

    ENV.delete("HIREFIRE_SERVICE_NAME")
    ENV["DYNO"] = "web.1"
    assert @configuration.rqt_enabled?
    assert_equal "web", @configuration.process_name

    ENV.delete("DYNO")
    ENV["RENDER_SERVICE_ID"] = "srv-d5abc1def2gh3ijk4lm0"
    ENV["RENDER_SERVICE_TYPE"] = "worker"
    refute @configuration.rqt_enabled?

    ENV["RENDER_SERVICE_TYPE"] = "web"
    assert @configuration.rqt_enabled?
    assert_equal "srv-d5abc1def2gh3ijk4lm0", @configuration.process_name

    ENV.delete("RENDER_SERVICE_ID")
    ENV.delete("RENDER_SERVICE_TYPE")
    @configuration.mark_http_active!
    assert @configuration.rqt_enabled?
    assert_nil @configuration.process_name

    ENV["DYNO"] = "worker.1"
    assert_equal "worker", @configuration.process_name
  end

  def test_log_queue_metrics_warns_once_when_enabled_and_is_silent_when_false
    log = capture_logs(@configuration)

    @configuration.log_queue_metrics = false
    assert_empty log.string

    @configuration.log_queue_metrics = true
    @configuration.log_queue_metrics = true
    assert @configuration.log_queue_metrics
    assert_equal 1, log.string.scan("config.log_queue_metrics is deprecated").size
    assert_includes log.string, "HireFire Request Queue Time"
    assert_includes log.string, "HIREFIRE_TOKEN"
    assert_includes log.string, "remove this log_queue_metrics = true line"
    assert_includes log.string, "Logplex - Request Queue Time"
  end

  def test_token_resolution_override_stripping_and_utf8_cleaning
    ENV["HIREFIRE_TOKEN"] = "  from-env  "
    assert_equal "from-env", @configuration.token

    @configuration.token = "  custom-token\t"
    assert_equal "custom-token", @configuration.token

    @configuration.token = ""
    assert_nil @configuration.token

    @configuration.token = "  \t  "
    assert_nil @configuration.token

    @configuration.token = nil
    assert_equal "from-env", @configuration.token

    ["", "   "].each do |blank|
      ENV["HIREFIRE_TOKEN"] = blank
      assert_nil @configuration.token
    end

    ["tok\xFF", " tok\xFF\n".b, (+"tok\xFF").force_encoding(Encoding::US_ASCII)].each do |value|
      @configuration.token = value
      assert_equal "tok\u{FFFD}", @configuration.token
      assert_predicate @configuration.token, :valid_encoding?
    end
  end

  def test_samples_requests_reflects_token_and_one_off_state
    refute @configuration.samples_requests?

    ENV["HIREFIRE_TOKEN"] = "token"
    assert @configuration.samples_requests?

    ENV["DYNO"] = "run.1"
    refute @configuration.samples_requests?

    ENV["DYNO"] = "web.1"
    assert @configuration.samples_requests?

    ENV["RENDER_INSTANCE_ID"] = "job-d5abc1def2gh3ijk4lm0"
    refute @configuration.samples_requests?
  end

  def test_requests_are_recorded_under_the_identity_read_at_the_last_dispatcher_start
    ENV["HIREFIRE_TOKEN"] = "token"
    ENV["HIREFIRE_SERVICE_NAME"] = "first"
    @configuration.dispatcher.stubs(:start).returns(true, false, false, true, false)

    2.times { @configuration.sample_request_queue_time(5) }
    ENV["HIREFIRE_SERVICE_NAME"] = "second"
    @configuration.sample_request_queue_time(5)
    assert_equal ["first"], @configuration.buffer.flush.keys

    2.times { @configuration.sample_request_queue_time(5) }
    assert_equal ["first", "second"], @configuration.buffer.flush.keys
  end

  def test_the_token_is_read_again_when_dispatcher_starts_or_token_is_set
    ENV["HIREFIRE_TOKEN"] = "token"
    ENV["HIREFIRE_SERVICE_NAME"] = "web"
    @configuration.dispatcher.stubs(:start).returns(false, false, true, false)

    @configuration.sample_request_queue_time(5)
    ENV.delete("HIREFIRE_TOKEN")
    2.times { @configuration.sample_request_queue_time(5) }
    assert_equal 3, @configuration.buffer.flush.dig("web", "rqt").values.sum { |bucket| bucket[:count] }

    @configuration.sample_request_queue_time(5)
    assert_empty @configuration.buffer.flush

    @configuration.token = "token"
    @configuration.dispatcher.stubs(:start).returns(false)
    @configuration.sample_request_queue_time(5)
    @configuration.token = ""
    @configuration.sample_request_queue_time(5)
    assert_equal 1, @configuration.buffer.flush.dig("web", "rqt").values.sum { |bucket| bucket[:count] }
  end

  def test_stop_dispatcher_clears_cached_request_source_so_removed_token_stops_sampling
    HireFire::Dispatcher::Session.any_instance.stubs(:report)
    ENV["HIREFIRE_TOKEN"] = "token"
    ENV["DYNO"] = "web.1"

    2.times { @configuration.sample_request_queue_time(5) }
    assert @configuration.dispatcher.running?
    @configuration.stop_dispatcher(flush: false)
    ENV.delete("HIREFIRE_TOKEN")

    @configuration.sample_request_queue_time(5)

    refute @configuration.dispatcher.running?
    assert_empty @configuration.buffer.flush
  end

  def test_stop_and_external_start_refreshes_cached_request_source_identity
    HireFire::Dispatcher::Session.any_instance.stubs(:report)
    ENV["HIREFIRE_TOKEN"] = "token"
    ENV["DYNO"] = "web.1"

    2.times { @configuration.sample_request_queue_time(5) }
    @configuration.stop_dispatcher(flush: false)
    ENV["HIREFIRE_SERVICE_NAME"] = "api"
    assert @configuration.dispatcher.start

    @configuration.sample_request_queue_time(5)

    assert_equal ["api"], @configuration.buffer.flush.keys
  end

  def test_external_start_clears_cached_request_source_without_stop
    HireFire::Dispatcher::Session.any_instance.stubs(:report)
    ENV["HIREFIRE_TOKEN"] = "token"
    ENV["DYNO"] = "web.1"

    @configuration.dispatcher.stubs(:start).returns(false)
    @configuration.sample_request_queue_time(5)
    @configuration.buffer.flush
    @configuration.dispatcher.unstub(:start)

    ENV["HIREFIRE_SERVICE_NAME"] = "api"
    assert @configuration.dispatcher.start
    @configuration.sample_request_queue_time(5)

    assert_equal ["api"], @configuration.buffer.flush.keys
  end

  def test_concurrent_stop_dispatcher_during_hot_sample_does_not_resurrect_request_source
    HireFire::Dispatcher::Session.any_instance.stubs(:report)
    ENV["HIREFIRE_TOKEN"] = "token"
    ENV["DYNO"] = "web.1"

    2.times { @configuration.sample_request_queue_time(5) }
    assert @configuration.dispatcher.running?
    @configuration.buffer.flush

    in_start = Queue.new
    proceed = Queue.new
    paused = false
    @configuration.dispatcher.define_singleton_method(:start) do
      unless paused
        paused = true
        in_start << true
        proceed.pop
      end
      false
    end

    worker = Thread.new { @configuration.sample_request_queue_time(5) }
    assert in_start.pop(timeout: 2)
    @configuration.stop_dispatcher(flush: false)
    ENV.delete("HIREFIRE_TOKEN")
    proceed << true
    worker.join
    @configuration.buffer.flush

    refute @configuration.samples_requests?
    @configuration.sample_request_queue_time(5)
    assert_empty @configuration.buffer.flush
  ensure
    proceed << true if defined?(proceed)
    worker&.join
  end

  def test_concurrent_token_clear_during_cold_sample_does_not_resurrect_request_source
    ENV["DYNO"] = "web.1"
    @configuration.token = "token"

    in_start = Queue.new
    proceed = Queue.new
    paused = false
    @configuration.dispatcher.define_singleton_method(:start) do
      unless paused
        paused = true
        in_start << true
        proceed.pop
      end
      false
    end

    worker = Thread.new { @configuration.sample_request_queue_time(5) }
    assert in_start.pop(timeout: 2)
    @configuration.token = ""
    proceed << true
    worker.join
    @configuration.buffer.flush

    refute @configuration.samples_requests?
    @configuration.sample_request_queue_time(5)
    assert_empty @configuration.buffer.flush
  ensure
    proceed << true if defined?(proceed)
    worker&.join
  end

  def test_a_request_with_a_token_and_no_identity_records_nothing_and_starts_the_dispatcher
    ENV["HIREFIRE_TOKEN"] = "token"
    @configuration.dispatcher.expects(:start).twice.returns(false)

    2.times { @configuration.sample_request_queue_time(5) }

    assert_empty @configuration.buffer.flush
  end

  def test_a_request_without_a_token_records_nothing_and_starts_nothing
    ENV["DYNO"] = "web.1"
    @configuration.dispatcher.expects(:start).never

    @configuration.sample_request_queue_time(5)

    assert_empty @configuration.buffer.flush
  end

  def test_reset_after_fork_clears_request_source_requests_and_always_on_sources
    ENV["HIREFIRE_TOKEN"] = "token"
    ENV["HIREFIRE_SERVICE_NAME"] = "first"
    @configuration.dispatcher.stubs(:start).returns(false)

    cpu = @configuration.active_cpu_sources.first
    http = @configuration.http_source
    Timecop.freeze(Time.at(1000)) { @configuration.requests.start(1) }
    @configuration.sample_request_queue_time(5)

    ENV["HIREFIRE_SERVICE_NAME"] = "second"
    @configuration.reset_after_fork
    @configuration.sample_request_queue_time(5)

    assert_equal ["first", "second"], @configuration.buffer.flush.keys
    assert_nil @configuration.requests.open_until
    refute_same cpu, @configuration.active_cpu_sources.first
    refute_same http, @configuration.http_source
  end

  def test_stop_dispatcher_stops_memoized_dispatcher
    configuration = HireFire::Configuration.new
    refute configuration.dispatcher_running?
    assert_nil configuration.instance_variable_get(:@dispatcher)
    dispatcher = configuration.dispatcher
    dispatcher.expects(:stop).once
    configuration.stop_dispatcher
  end
end
