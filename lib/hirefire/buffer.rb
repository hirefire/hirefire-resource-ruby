# frozen_string_literal: true

module HireFire
  class Buffer
    SAMPLE_COUNT_LIMIT = 1_000_000
    EMPTY_BUCKET = {sum: 0.0, count: 0}.freeze

    def initialize(ttl: 60)
      @metrics = {}
      @mutex = Mutex.new
      @ttl = ttl
    end

    def sample(name, strategy, value)
      return unless value.is_a?(Numeric) && value.finite?

      timestamp = Time.now.to_i
      strategy = strategy.to_s
      @mutex.synchronize do
        series = series_for(name, strategy)
        prune(series, timestamp)
        if Strategy.rqt?(strategy)
          bucket = series[timestamp] ||= {sum: 0.0, count: 0}
          return if bucket[:count] >= SAMPLE_COUNT_LIMIT

          bucket[:sum] += value
          bucket[:count] += 1
        else
          series[timestamp] = value
        end
      end
    end

    def flush
      @mutex.synchronize do
        metrics = @metrics
        @metrics = {}
        metrics
      end
    end

    def discard
      ForkGuard.synchronize(@mutex) { @metrics = {} }
    end

    def reinit_after_fork
      @mutex = Mutex.new
      @metrics = {}
    end

    def repopulate(name, strategy, data)
      strategy = strategy.to_s
      return unless Strategy.rqt?(strategy)

      now = Time.now.to_i
      @mutex.synchronize do
        series = nil
        data.each do |timestamp, bucket|
          next if timestamp < now - @ttl

          next if bucket[:count].zero?

          series ||= series_for(name, strategy)
          existing = series[timestamp] || EMPTY_BUCKET
          series[timestamp] = clamp_rqt_bucket(existing[:sum] + bucket[:sum], existing[:count] + bucket[:count])
        end
        prune(series, now) if series
      end
    end

    private

    def clamp_rqt_bucket(sum, count)
      if count > SAMPLE_COUNT_LIMIT
        mean = sum / count
        {sum: mean * SAMPLE_COUNT_LIMIT, count: SAMPLE_COUNT_LIMIT}
      else
        {sum: sum, count: count}
      end
    end

    def series_for(name, strategy)
      @metrics[name] ||= {}
      @metrics[name][strategy] ||= {}
    end

    def prune(buckets, now)
      return if buckets.size <= @ttl + 5

      cutoff = now - @ttl
      buckets.delete_if { |timestamp, _| timestamp < cutoff }
    end
  end
end
