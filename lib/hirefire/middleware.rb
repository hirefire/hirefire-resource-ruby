# frozen_string_literal: true

module HireFire
  class Middleware
    REQUEST_QUEUE_TIME_LIMIT = 60_000
    MEASURED = "hirefire.measured"

    def initialize(app)
      @app = app
    end

    def call(env)
      return @app.call(env) if env[MEASURED]

      configuration = HireFire.configuration
      sampling = configuration.samples_requests?
      return @app.call(env) unless sampling || configuration.log_queue_metrics

      env[MEASURED] = true
      unless sampling
        process_request_queue_time(env, configuration, sampling: false)
        return @app.call(env)
      end

      requests = configuration.requests
      requests.start(Requests.capacity(env))
      held = false
      begin
        process_request_queue_time(env, configuration, sampling: true)
        response = @app.call(env)
        return response unless held_until_closed?(response)

        status, headers, body = response
        proxied = [status, headers, ::Rack::BodyProxy.new(body) { requests.finish }]
        held = true
        proxied
      ensure
        requests.finish unless held
      end
    end

    private

    def held_until_closed?(response)
      defined?(::Rack::BodyProxy) && response.is_a?(Array) && response.size == 3 &&
        response[0].to_i != -1 && !response[2].nil?
    end

    def process_request_queue_time(env, configuration, sampling:)
      request_start = present_header(env["HTTP_X_REQUEST_START"]) ||
        present_header(env["HTTP_X_QUEUE_START"])
      request_queue_time = calculate_request_queue_time(request_start)
      return unless request_queue_time

      log_request_queue_time(request_queue_time, configuration) if configuration.log_queue_metrics
      configuration.sample_request_queue_time(request_queue_time) if sampling
    rescue => e
      log_middleware_error(configuration, e)
    end

    def log_request_queue_time(request_queue_time, configuration)
      puts "[hirefire:router] queue=#{request_queue_time}ms"
    rescue => e
      log_middleware_error(configuration, e)
    end

    def log_middleware_error(configuration, error)
      configuration.once.log(:error, :middleware_error, error.class) do
        "[HireFire] Middleware error: #{Log.format_error(error)}"
      end
    end

    def present_header(value)
      return if value.nil?

      stripped = value.to_s.strip
      stripped unless stripped.empty?
    end

    def calculate_request_queue_time(timestamp)
      value = timestamp.to_s.delete_prefix("t=").to_f
      return unless value.finite?
      return if value < 1e9

      milliseconds = if value < 1e11
        value * 1000
      elsif value < 1e14
        value
      elsif value < 1e17
        value / 1000
      else
        value / 1_000_000
      end

      ((Time.now.to_f * 1000).to_i - milliseconds.round).clamp(0, REQUEST_QUEUE_TIME_LIMIT)
    end
  end
end
