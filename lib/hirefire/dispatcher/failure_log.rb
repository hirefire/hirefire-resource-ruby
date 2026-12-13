# frozen_string_literal: true

module HireFire
  class Dispatcher
    class FailureLog
      INTERVAL = 60

      attr_reader :count

      def initialize(label, configuration)
        @label = label
        @configuration = configuration
        @count = 0
        @logged_at = nil
      end

      def failed(error)
        record("#{@label} error: #{Log.format_error(error)}")
      end

      def record(message)
        @count += 1
        now = Clock.monotonic
        return if @logged_at && now - @logged_at < INTERVAL

        @logged_at = now
        attempts = " (#{@count} failed attempts in a row)" if @count > 1
        log(:error, "#{message}#{attempts}")
      end

      def recovered
        log(:info, "#{@label} recovered after #{@count} failed attempts.") if @count > 1
        reset
      end

      def reset
        @count = 0
        @logged_at = nil
      end

      private

      def log(level, message)
        Log.safe(@configuration.logger, level, "[HireFire] #{message}")
      end
    end
  end
end
