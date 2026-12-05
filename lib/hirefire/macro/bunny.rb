# frozen_string_literal: true

require_relative "../plan/hooks"
require_relative "../plan/size_only"
require_relative "../utility"
require_relative "deprecated/bunny"

module HireFire
  module Macro
    module Bunny
      extend HireFire::Macro::Deprecated::Bunny
      extend HireFire::Macro::Utility
      extend HireFire::Plan::Hooks
      extend HireFire::Plan::SizeOnly
      extend HireFire::Errors::JobQueueLatencyUnsupported
      extend self

      # Takes what Bunny reports about a connection from its reader thread,
      # and keeps none of it: the macro asks a connection whether it is open
      # before every sample. Without it, Bunny 2 raises a lost connection
      # into the thread that opened it, at whatever that thread does then.
      # It goes to Bunny beside SAMPLE_CONNECTION_OPTIONS, which holds values.
      module SessionErrors
        extend self

        def raise(*)
        end

        def all
          []
        end

        def any?
          false
        end

        def clear
        end

        def raise_first!
        end
      end
      private_constant :SessionErrors

      # The macro replaces a connection that is no longer open, so Bunny
      # recovers none: not after a network failure, and not after a close
      # that the broker sent, which Bunny recovers from by a setting of
      # its own.
      SAMPLE_CONNECTION_OPTIONS = {
        connection_timeout: 5,
        continuation_timeout: 5_000,
        read_timeout: 5,
        write_timeout: 5,
        automatically_recover: false,
        recover_from_connection_close: false
      }.freeze

      @connection_mutex = Mutex.new

      def library_loaded?
        !!defined?(::Bunny)
      end

      def plan_connection_options
        options = {reuse_connection: true}
        url = Env["HIREFIRE_BUNNY_URL"] || Env["HIREFIRE_AMQP_URL"]
        options[:amqp_url] = url if url
        options
      end

      def plan_source(amqp_url: nil, **)
        Log.address(resolve_amqp_url(amqp_url))
      end

      def reinit_after_fork
        @connection_mutex = Mutex.new
        @reused_connection = nil
        @reused_url = nil
      end

      def release
        @connection_mutex.synchronize { close_reused_connection }
      end

      def queues_required?
        true
      end

      def job_queue_size(*queues, amqp_url: nil, connection: nil, reuse_connection: false)
        require "bunny"

        queues = normalize_queues(queues, allow_empty: false)

        if connection.nil? && reuse_connection
          connection = reused_connection(amqp_url)
          owned_connection = false
        else
          owned_connection = connection.nil?
          connection ||= acquire_connection(amqp_url)
        end
        channel = nil

        begin
          queues.sum do |name|
            channel ||= connection.create_channel
            channel.queue(name, passive: true).message_count
          rescue ::Bunny::NotFound => error
            raise unless missing_queue?(error)
            warn_missing_queue_once(name)
            channel = nil
            0
          end
        rescue
          discard_reused_connection(connection)
          raise
        ensure
          close_channel(channel)
          close_connection(connection) if owned_connection
        end
      end

      private

      def missing_queue?(error)
        error.message.include?("no queue ")
      end

      def warn_missing_queue_once(name)
        HireFire.configuration.once.log(:warn, :missing_queue, name) do
          "[HireFire] RabbitMQ queue #{Log.quote(name)} does not exist. It counts as 0 messages."
        end
      end

      def close_channel(channel)
        channel&.close
      rescue ::Bunny::Exception, Timeout::Error
        nil
      end

      def close_connection(connection)
        connection&.close
      rescue ::Bunny::Exception, Timeout::Error
        nil
      end

      def acquire_connection(amqp_url)
        session = nil
        session = ::Bunny.new(
          resolve_amqp_url(amqp_url),
          SAMPLE_CONNECTION_OPTIONS.merge(session_error_handler: SessionErrors)
        )
        session.start
        session
      rescue
        close_connection(session)
        raise
      end

      def resolve_amqp_url(amqp_url)
        amqp_url ||
          Env["AMQP_URL"] ||
          Env["RABBITMQ_URL"] ||
          Env["RABBITMQ_BIGWIG_URL"] ||
          Env["CLOUDAMQP_URL"] ||
          "amqp://guest:guest@localhost:5672"
      end

      def reused_connection(amqp_url)
        url = resolve_amqp_url(amqp_url)
        @connection_mutex.synchronize do
          if @reused_url == url && connection_open?(@reused_connection)
            return @reused_connection
          end

          close_reused_connection
          session = acquire_connection(url)
          @reused_url = url
          @reused_connection = session
        end
      end

      def discard_reused_connection(connection)
        @connection_mutex.synchronize do
          close_reused_connection if @reused_connection.equal?(connection)
        end
      end

      def close_reused_connection
        close_connection(@reused_connection)
        @reused_connection = nil
        @reused_url = nil
      end

      def connection_open?(connection)
        connection.open?
      rescue ::Bunny::Exception
        false
      end
    end
  end
end
