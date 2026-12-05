# frozen_string_literal: true

module HireFire
  class Requests
    def self.capacity(env)
      return 1 if env["rack.multithread"] == false

      config = env["puma.config"]
      threads = config.options[:max_threads] if config.respond_to?(:options)
      threads if threads.is_a?(Integer) && threads.positive?
    rescue
      nil
    end

    def initialize
      @mutex = Mutex.new
      @running = 0
      @most = 0
      @capacity = nil
      @open_second = nil
    end

    def start(capacity)
      @mutex.synchronize do
        @capacity = capacity
        @running += 1
        @most = @running if @running > @most
        @open_second = Time.now.to_i
      end
    end

    def finish
      @mutex.synchronize do
        @running -= 1 if @running.positive?
        @open_second = Time.now.to_i
      end
    end

    def open_until
      @mutex.synchronize { @open_second if full? }
    end

    def reinit_after_fork
      @mutex = Mutex.new
      @running = 0
      @most = 0
      @capacity = nil
      @open_second = nil
    end

    private

    def full?
      !@capacity.nil? && @most <= @capacity && @running >= @capacity
    end
  end
end
