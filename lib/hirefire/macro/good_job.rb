# frozen_string_literal: true

require_relative "helpers/active_record_connection"
require_relative "../plan/hooks"
require_relative "../utility"
require_relative "deprecated/good_job"

module HireFire
  module Macro
    module GoodJob
      extend HireFire::Macro::Deprecated::GoodJob
      extend HireFire::Macro::Utility
      extend HireFire::Macro::Helpers::ActiveRecordConnection
      extend HireFire::Plan::Hooks
      extend self

      PLAN_OPTION_SCHEMA = {
        Strategy::JQS => {
          "skip_working" => :boolean
        }.freeze
      }.freeze

      SKIP_LOCKED_CLAIM = "lock_type = 1 AND locked_by_id IS NOT NULL"
      NO_SKIP_LOCKED_CLAIM = "lock_type IS DISTINCT FROM 1 OR locked_by_id IS NULL"
      DISCARDED_ENUM = 5
      Round = Struct.new(:paused)
      private_constant :DISCARDED_ENUM, :Round

      @round_mutex = Mutex.new
      @round = nil

      def library_loaded?
        !!defined?(::GoodJob)
      end

      def plan_options(strategy, options)
        extract_plan_options(strategy, options, PLAN_OPTION_SCHEMA)
      end

      def job_queue_latency(*queues)
        with_connection(good_job_class) do
          due_at, paused = Arel.sql("COALESCE(scheduled_at, created_at)"), paused?
          oldest = [ready_jobs(queues, paused:), interrupted_jobs(queues, paused:)].filter_map { |jobs| jobs.minimum(due_at) }.min
          oldest ? [Time.now - oldest, 0.0].max : 0.0
        end
      end

      def job_queue_size(*queues, skip_working: false)
        with_connection(good_job_class) do
          paused = paused?
          waiting = ready_jobs(queues, paused:).count

          if skip_working
            waiting + interrupted_jobs(queues, paused:).count
          elsif paused
            waiting + interrupted_jobs(queues, paused:).count + working_jobs(queues).count
          else
            waiting + started_jobs(queues).count
          end
        end
      end

      def job_queue_working(*queues)
        with_connection(good_job_class) do
          working_jobs(queues).count
        end
      end

      def before_sample_job_queues
        @round_mutex.synchronize { @round = Round.new }
      end

      def after_sample_job_queues(token = nil)
        @round_mutex.synchronize do
          @round = nil if token.nil? || @round.equal?(token)
        end
      end

      def reinit_after_fork
        @round_mutex = Mutex.new
        @round = nil
      end

      private

      def unfinished_jobs(queues)
        queues = normalize_queues(queues, allow_empty: true)
        query = good_job_class.where(finished_at: nil)
        queues.any? ? query.where(queue_name: queues) : query
      end

      def waiting_jobs(queues, paused:)
        paused ? unfinished_jobs(queues).exclude_paused : unfinished_jobs(queues)
      end

      def paused?
        return false unless pauses_supported? && ::GoodJob.configuration.enable_pauses

        round, cached = @round_mutex.synchronize { [@round, @round&.paused] }
        return cached unless cached.nil?

        value = any_paused?
        @round_mutex.synchronize { round.paused = value if @round.equal?(round) } if round
        value
      end

      def pauses_supported?
        ::GoodJob.configuration.respond_to?(:enable_pauses) && good_job_class.respond_to?(:exclude_paused)
      end

      def any_paused?
        ::GoodJob::Setting.paused.values.any?(&:present?)
      end

      def ready_jobs(queues, paused:)
        query = waiting_jobs(queues, paused:).where(performed_at: nil)
        query = query.where.not(error_event: DISCARDED_ENUM).or(query.where(error_event: nil)) if error_event_supported?
        query.where("scheduled_at <= ?", Time.now).or(query.where(scheduled_at: nil))
      end

      def started_jobs(queues)
        unfinished_jobs(queues).where.not(performed_at: nil)
      end

      def working_jobs(queues)
        started = started_jobs(queues)
        return started.advisory_locked unless lock_type_supported?

        started.advisory_locked.or(started.advisory_unlocked.where(SKIP_LOCKED_CLAIM))
      end

      def interrupted_jobs(queues, paused:)
        unlocked = waiting_jobs(queues, paused:).where.not(performed_at: nil).advisory_unlocked
        lock_type_supported? ? unlocked.where(NO_SKIP_LOCKED_CLAIM) : unlocked
      end

      def good_job_class
        (::GoodJob::VERSION.to_i >= 4) ? ::GoodJob::Job : ::GoodJob::Execution
      end

      def error_event_supported?
        good_job_class.column_names.include?("error_event")
      end

      def lock_type_supported?
        good_job_class.column_names.include?("lock_type")
      end
    end
  end
end
