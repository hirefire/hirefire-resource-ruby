# frozen_string_literal: true

module HireFire
  class Dispatcher
    RQT_BACKFILL_LIMIT = 60
    PAYLOAD_SIZE_LIMIT = 131_072
    METRIC_VALUE_LIMIT = 1e15
    DEFAULT_DISPATCH_FREQUENCY = 1
    MAX_DISPATCH_FREQUENCY = 30
    BACKOFF_DOUBLINGS = 5
    FAILURE_LOG_INTERVAL = 60
    SAMPLE_ROUND_LIMIT = 60
    JOIN_TIMEOUT = 5
    TICK = 1
    PREFORK_WAIT = 1

    def initialize(configuration)
      @configuration = configuration
      @mutex = Mutex.new
      @session = nil
      @retired = nil
      @pid = nil
      @stopping = false
    end

    def start
      return false if healthy?

      @mutex.synchronize do
        forked = @pid && @pid != Process.pid
        @stopping = false if forked
        return false if @stopping || healthy?

        @session&.halt
        reset_after_fork if forked
        @configuration.reset_request_source
        @session = Session.new(@configuration, after: @session || @retired).start
        @retired = nil
        @pid = Process.pid
      end

      Log.safe(logger, :info, "[HireFire] Starting dispatcher.")

      true
    rescue => e
      Log.safe(logger, :error, "[HireFire] Could not start dispatcher: #{Log.format_error(e)}")
      false
    end

    def stop(flush: true)
      session = @mutex.synchronize do
        return false unless @session&.live?

        @stopping = true
        @retired = @session
        @configuration.reset_request_source
        @session.tap { @session = nil }
      end

      begin
        session.halt(handoff: flush)
        if !flush
          @configuration.buffer.discard
        elsif session.join(JOIN_TIMEOUT)
          session.flush
          session.close
        else
          session.abandon
          Log.safe(logger, :warn, "[HireFire] The dispatch loop did not stop within " \
            "#{JOIN_TIMEOUT} seconds. The final flush is skipped.")
        end

        Log.safe(logger, :info, "[HireFire] Dispatcher stopped.")

        true
      ensure
        @mutex.synchronize do
          @configuration.reset_request_source
          @stopping = false
        end
      end
    end

    def running?
      @mutex.synchronize { healthy? }
    end

    def abandon_inherited_state!
      @mutex.synchronize do
        @session&.halt
        @session = nil
        @retired = nil
        @pid = nil
        @stopping = false
      end
      reset_after_fork
    rescue => e
      Log.safe(logger, :error, "[HireFire] Could not abandon inherited dispatcher state: #{Log.format_error(e)}")
    end

    private

    def healthy?
      @pid == Process.pid && !!@session&.alive?
    end

    def reset_after_fork
      @configuration.buffer.reinit_after_fork
      Plan.reinit_macros_after_fork(logger)
      @configuration.reset_after_fork
    end

    def logger
      @configuration.logger
    end
  end
end
