# frozen_string_literal: true

require "logger"

module HireFire
  class Configuration
    attr_reader :job_queues, :log_queue_metrics, :logger, :once

    def initialize
      @job_queues = Source::JobQueues.new
      @once = Log::Once.new(self)
      @buffer = nil
      @requests = nil
      @dispatcher = nil
      @logger = Logger.new($stdout)
      @default_logger = true
      @token = nil
      @log_queue_metrics = false
      @mutex = Mutex.new
      @always_on_cpu = nil
      @always_on_http = nil
      @request_source = nil
      @request_source_generation = 0
      @http_active = false
    end

    def token=(value)
      @token = value
      reset_request_source
    end

    def logger=(value)
      @logger = value
      @default_logger = false
    end

    def using_default_logger?
      @default_logger
    end

    def log_queue_metrics=(value)
      @log_queue_metrics = !!value
      warn_log_queue_metrics_once if @log_queue_metrics
    end

    def token
      @token.nil? ? Env["HIREFIRE_TOKEN"] : Env.clean(@token)
    end

    def dyno(name, &sampler)
      name = coerce_name!(name)

      if sampler
        register(name, &sampler)
        return
      end

      if name.casecmp?("web")
        warn_bare_web_dyno_once
        return
      end

      raise Errors::MissingSamplerError,
        "config.dyno(#{name.inspect}) could not be resolved: it needs a sampler block " \
        "(job-queue metrics). Request queue time is always-on via platform web role or " \
        "middleware traffic. CPU is always-on when process identity resolves. " \
        "Bare config.dyno(:web) is a no-op and can be removed."
    end

    def buffer
      @buffer || ForkGuard.synchronize(@mutex) { @buffer ||= Buffer.new }
    end

    def dispatcher
      @dispatcher || ForkGuard.synchronize(@mutex) { @dispatcher ||= Dispatcher.new(self) }
    end

    def requests
      @requests || @mutex.synchronize { @requests ||= Requests.new }
    end

    def stop_dispatcher(flush: true)
      @dispatcher&.stop(flush: flush)
    end

    def dispatcher_running?
      !!@dispatcher&.running?
    end

    def dispatcher_live?
      !!@dispatcher&.live?
    end

    def dispatcher_active_for_fork?
      !!@dispatcher&.active_for_fork?
    end

    def http_name
      soft_identity
    end

    def mark_http_active!
      @http_active = true
    end

    def rqt_enabled?
      @http_active || HireFire::Identity.platform_http_role?
    end

    def http_source
      name = http_name
      if name.nil?
        warn_rqt_unresolved_once
        return nil
      end

      if @always_on_http.nil? || @always_on_http.name != name
        @always_on_http = Source::HTTP.new(name, buffer)
      end
      @always_on_http
    end

    def reset_request_source
      ForkGuard.synchronize(@mutex) do
        @request_source = nil
        @request_source_generation += 1
      end
    end

    def samples_requests?
      !@request_source.nil? || (!token.nil? && !Identity.one_off?)
    end

    def sample_request_queue_time(value)
      source = @request_source
      if source.nil?
        generation = @mutex.synchronize { @request_source_generation }
        return if token.nil? || Identity.one_off?

        mark_http_active!
        source = http_source
        source&.sample(value)
        if dispatcher.start
          reset_request_source
        elsif !source.nil?
          @mutex.synchronize { @request_source = source if @request_source_generation == generation }
        end
      else
        source.sample(value)
        reset_request_source if dispatcher.start
      end
    end

    def active_cpu_sources
      identity = soft_identity
      if identity.nil?
        warn_cpu_unresolved_once
        return []
      end

      if @always_on_cpu.nil? || @always_on_cpu.name != identity
        @always_on_cpu = Source::CPU.new(identity, buffer)
      end
      [@always_on_cpu]
    end

    def reset_after_fork
      @mutex = Mutex.new
      @requests&.reinit_after_fork
      @always_on_cpu = nil
      @always_on_http = nil
      reset_request_source
    end

    def prefork_web_handoff?
      !@http_active && HireFire::Identity.platform_http_role?
    end

    def warn_plain_http_data_url_once(host)
      @once.log(:warn, :plain_http_data_url) do
        "[HireFire] HIREFIRE_DATA_URL uses http, so the HireFire token " \
        "is sent to #{host} in clear text. Use an https URL."
      end
    end

    private

    def coerce_name!(given)
      name = utf8_name(given.to_s)
      if name.empty?
        raise ArgumentError,
          "config.dyno requires a dyno name as its first argument (got #{given.inspect})."
      end

      if name.bytesize > Identity::MAX_NAME_BYTES
        raise ArgumentError,
          "config.dyno name exceeds #{Identity::MAX_NAME_BYTES} bytes (got #{name.bytesize})."
      end

      name
    end

    def utf8_name(name)
      name = name.dup.force_encoding(Encoding::UTF_8) if name.encoding == Encoding::BINARY
      return "" unless name.valid_encoding?

      name = name.encode(Encoding::UTF_8) unless name.encoding == Encoding::UTF_8
      name.strip
    rescue EncodingError
      ""
    end

    def register(name, &sampler)
      if @job_queues.find_by_name(name)
        raise Errors::DuplicateDynoError,
          "Duplicate declaration for #{name.inspect}. Each dyno name takes one sampler."
      end

      @job_queues << Source::JobQueue.new(name, &sampler)
    end

    def soft_identity
      warn_heroku_conflict_once
      name = HireFire::Identity.resolve
      return if name.nil?
      return name if name.bytesize <= Identity::MAX_NAME_BYTES

      warn_identity_name_too_long_once(name)
      nil
    end

    def warn_identity_name_too_long_once(name)
      @once.log(:error, :identity_name_too_long) do
        "[HireFire] Process identity exceeds #{Identity::MAX_NAME_BYTES} bytes " \
        "(#{name.bytesize}). Metrics under this identity are disabled until the name is shortened."
      end
    end

    def warn_bare_web_dyno_once
      @once.log(:warn, :bare_web_dyno) do
        "[HireFire] config.dyno(:web) is deprecated. It does nothing. " \
        "Request queue time is sampled automatically from HTTP traffic. You can remove this " \
        "line. Leaving it does not break anything."
      end
    end

    def warn_log_queue_metrics_once
      @once.log(:warn, :log_queue_metrics) do
        "[HireFire] config.log_queue_metrics is deprecated. Stdout " \
        "[hirefire:router] lines still emit while this flag is set. Switch to HireFire " \
        "Request Queue Time: install hirefire-resource 2.0.0 or newer, remove this " \
        "log_queue_metrics = true line, in the HireFire UI change Logplex - Request Queue " \
        "Time to HireFire - Request Queue Time, and set HIREFIRE_TOKEN in the Heroku env."
      end
    end

    def warn_rqt_unresolved_once
      @once.log(:warn, :rqt_unresolved) do
        "[HireFire] Request queue time samples dropped: process identity " \
        "is unresolved. Set HIREFIRE_SERVICE_NAME or DYNO."
      end
    end

    def warn_heroku_conflict_once
      return unless HireFire::Identity.heroku_conflict?

      @once.log(:warn, :heroku_conflict) do
        "[HireFire] HIREFIRE_SERVICE_NAME (#{Log.one_line(HireFire::Identity.explicit)}) does not " \
        "match the Heroku DYNO prefix (#{Log.one_line(HireFire::Identity.heroku_dyno)}). Heroku config vars " \
        "are app-wide, so this makes every dyno identify as the same name. Set it inline per " \
        "process in the Procfile, or unset it to use automatic detection."
      end
    end

    def warn_cpu_unresolved_once
      @once.log(:warn, :cpu_unresolved) do
        "[HireFire] CPU metrics disabled: process identity is unresolved. " \
        "Set HIREFIRE_SERVICE_NAME or DYNO."
      end
    end
  end
end
