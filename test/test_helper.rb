# frozen_string_literal: true

env_file = File.expand_path("../.env", __dir__)
if File.exist?(env_file)
  File.foreach(env_file) do |line|
    line = line.strip
    next if line.empty? || line.start_with?("#") || !line.include?("=")

    key, value = line.split("=", 2)
    ENV[key.strip] ||= value.strip
  end
end

require_relative "support/coverage"

ENV["RAILS_ENV"] = "test"

Bundler.require(:default)

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "hirefire-resource"

NULL_LOGGER = Logger.new(File::NULL)

HireFire.singleton_class.prepend(Module.new do
  def configuration
    fresh = @configuration.nil?
    super.tap do |config|
      config.logger = NULL_LOGGER if fresh && config.using_default_logger?
    end
  end
end)

HireFire::Client.prepend(Module.new do
  private

  def lookup(host, port)
    HireFire::Client::LOCAL_HOSTS.include?(host) ? super : [host]
  end
end)

require "minitest/autorun"
require "mocha/minitest"

Mocha.configure { |config| config.stubbing_non_existent_method = :prevent }
require "timecop"

Timecop.mock_process_clock = true

Process.singleton_class.prepend(Module.new do
  def clock_gettime(clock_id, *args)
    return Time.now.to_f if clock_id == Process::CLOCK_MONOTONIC && args.empty?
    super
  end
end)

class Minitest::Test
  IDENTITY_ENV = %w[
    HIREFIRE_SERVICE_NAME
    HIREFIRE_BUNNY_URL
    HIREFIRE_AMQP_URL
    DYNO
    RENDER_SERVICE_ID
    RENDER_SERVICE_NAME
    RENDER_SERVICE_TYPE
    RENDER_INSTANCE_ID
    RENDER
    RENDER_CPU_COUNT
  ].freeze

  def setup
    ENV["HIREFIRE_TOKEN"] = nil
    ENV["HIREFIRE_DATA_URL"] = nil
    ENV["HIREFIRE_VERBOSE"] = nil
    IDENTITY_ENV.each { |key| ENV[key] = nil }
    HireFire.reset
    super
  end

  def teardown
    ENV["HIREFIRE_TOKEN"] = nil
    ENV["HIREFIRE_DATA_URL"] = nil
    ENV["HIREFIRE_VERBOSE"] = nil
    IDENTITY_ENV.each { |key| ENV[key] = nil }
    HireFire.reset
    wait_for_hirefire_threads
    super
  end

  def wait_for_hirefire_threads
    200.times do
      return if Thread.list.none? { |thread| thread.name.to_s.start_with?("hirefire-") }

      sleep(0.005)
    end
    leaked = Thread.list.select { |thread| thread.name.to_s.start_with?("hirefire-") }
    flunk "Leaked HireFire threads: #{leaked.map(&:name).join(", ")}" if leaked.any? && passed?
  end

  def capture_logs(config = HireFire.configuration)
    io = StringIO.new
    config.logger = Logger.new(io)
    io
  end

  def capture_logger
    io = StringIO.new
    [Logger.new(io), io]
  end

  def log_lines(io)
    io.string.lines.map { |line| line.sub(/\A.* -- : /, "").chomp }
  end

  def wait_until(seconds = 3, message: nil, log: nil)
    (seconds / 0.005).to_i.times do
      result = yield
      return result if result

      sleep(0.005)
    end
    detail = message || "the condition was not met within #{seconds} seconds"
    detail = "#{detail}. Log:\n#{log.string}" if log
    flunk detail
  end

  def seconds_to
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  end

  def with_const(owner, name, value)
    defined = owner.const_defined?(name, false)
    if defined
      original = owner.const_get(name, false)
      owner.send(:remove_const, name)
    end
    owner.const_set(name, value)
    yield
  ensure
    owner.send(:remove_const, name) if owner.const_defined?(name, false)
    owner.const_set(name, original) if defined
  end

  def without_const(owner, name)
    defined = owner.const_defined?(name, false)
    if defined
      original = owner.const_get(name, false)
      owner.send(:remove_const, name)
    end
    yield
  ensure
    if defined
      owner.send(:remove_const, name) if owner.const_defined?(name, false)
      owner.const_set(name, original)
    end
  end

  def with_env(overrides)
    saved = overrides.keys.to_h { |key| [key.to_s, ENV[key.to_s]] }
    overrides.each { |key, value| ENV[key.to_s] = value }
    yield
  ensure
    saved&.each { |key, value| ENV[key] = value }
  end

  def with_default_external(encoding)
    original = Encoding.default_external
    verbose, $VERBOSE = $VERBOSE, nil
    Encoding.default_external = encoding
    $VERBOSE = verbose
    yield
  ensure
    $VERBOSE = nil
    Encoding.default_external = original
    $VERBOSE = verbose
  end

  def sample_plan(*entries, &live)
    HireFire::Sampler.new(HireFire.configuration).round(entries, live || -> { true })
  end

  def plan_adapter(samples = {})
    Module.new.tap do |adapter|
      adapter.extend(HireFire::Plan::Hooks)
      adapter.define_singleton_method(:library_loaded?) { true }
      samples.each do |method_name, value|
        adapter.define_singleton_method(method_name) { |*_queues, **_options| value.respond_to?(:call) ? value.call : value }
      end
      yield adapter if block_given?
    end
  end

  def with_plan_adapters(adapters, replace = false, &block)
    value = replace ? adapters : HireFire::Plan::ADAPTERS.merge(adapters)
    with_const(HireFire::Plan, :ADAPTERS, value, &block)
  end

  def assert_integer_count(value)
    assert_kind_of Integer, value
  end

  def assert_float_seconds(value)
    assert_kind_of Float, value
  end
end

require "webmock/minitest"
