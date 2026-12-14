# frozen_string_literal: true

require_relative "helpers/active_record_connection"
require_relative "../plan/hooks"
require_relative "../utility"

module HireFire
  module Macro
    module SolidQueue
      extend HireFire::Macro::Utility
      extend HireFire::Macro::Helpers::ActiveRecordConnection
      extend HireFire::Plan::Hooks
      extend self

      PLAN_OPTION_SCHEMA = {
        Strategy::JQS => {
          "skip_working" => :boolean
        }.freeze
      }.freeze

      Round = Struct.new(:paused)
      private_constant :Round

      @round_mutex = Mutex.new
      @round = nil

      def library_loaded?
        !!defined?(::SolidQueue)
      end

      def plan_options(strategy, options)
        extract_plan_options(strategy, options, PLAN_OPTION_SCHEMA)
      end

      def job_queue_latency(*queues)
        with_connection(::SolidQueue::Record) do
          queues, paused, now = normalize_queues(queues, allow_empty: true), paused_queues, Time.now

          [ready_latency(queues, paused, now: now), scheduled_latency(queues, paused, now: now)].max
        end
      end

      def job_queue_size(*queues, skip_working: false)
        with_connection(::SolidQueue::Record) do
          queues, paused = normalize_queues(queues, allow_empty: true), paused_queues
          size = ready_size(queues, paused) + scheduled_size(queues, paused)

          skip_working ? size : size + claimed_size(queues)
        end
      end

      def job_queue_working(*queues)
        with_connection(::SolidQueue::Record) do
          claimed_size(normalize_queues(queues, allow_empty: true))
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

      def paused_queues
        round, cached = @round_mutex.synchronize { [@round, @round&.paused] }
        return cached unless cached.nil?

        value = ::SolidQueue::Pause.pluck(:queue_name)
        @round_mutex.synchronize { round.paused = value if @round.equal?(round) } if round
        value
      end

      def matching(relation, column, queues)
        return relation if queues.empty? || queues.include?("*")

        names, prefixes = queues.partition { |queue| !queue.end_with?("*") }
        conditions = prefixes.map do |queue|
          prefix = queue.delete_suffix("*")
          Arel::Nodes::NamedFunction.new("SUBSTR", [column, Arel::Nodes.build_quoted(1), Arel::Nodes.build_quoted(prefix.length)]).eq(prefix)
        end
        conditions.unshift(column.in(names)) if names.any?
        relation.where(conditions.reduce(:or))
      end

      def waiting(relation, queues, paused)
        relation = matching(relation, relation.klass.arel_table[:queue_name], queues)
        paused.empty? ? relation : relation.where.not(queue_name: paused)
      end

      def ready_latency(queues, paused, now:)
        [
          now - (
            waiting(::SolidQueue::ReadyExecution.all, queues, paused)
              .minimum(:created_at) || now
          ),
          0.0
        ].max
      end

      def ready_size(queues, paused)
        waiting(::SolidQueue::ReadyExecution.all, queues, paused).count
      end

      def scheduled_latency(queues, paused, now:)
        [
          now - (
            waiting(::SolidQueue::ScheduledExecution.due, queues, paused)
              .minimum(:scheduled_at) || now
          ),
          0.0
        ].max
      end

      def scheduled_size(queues, paused)
        waiting(::SolidQueue::ScheduledExecution.due, queues, paused).count
      end

      def claimed_size(queues)
        return ::SolidQueue::ClaimedExecution.count if queues.empty? || queues.include?("*")

        matching(::SolidQueue::ClaimedExecution.joins(:job), ::SolidQueue::Job.arel_table[:queue_name], queues).count
      end
    end
  end
end
