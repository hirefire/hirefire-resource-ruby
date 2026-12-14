# frozen_string_literal: true

module HireFire
  class Dispatcher
    JOIN_TIMEOUT = 5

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

      ForkGuard.synchronize(@mutex) do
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
      session = ForkGuard.synchronize(@mutex) do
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
        ForkGuard.synchronize(@mutex) do
          @configuration.reset_request_source
          @stopping = false
        end
      end
    end

    def running?
      ForkGuard.synchronize(@mutex) { healthy? }
    end

    def live?
      ForkGuard.synchronize(@mutex) { !!@session&.live? }
    end

    def active_for_fork?
      ForkGuard.synchronize(@mutex) { !!@session&.live? || @stopping }
    end

    def abandon_inherited_state!
      ForkGuard.synchronize(@mutex) do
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
