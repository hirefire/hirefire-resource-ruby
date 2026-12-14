# frozen_string_literal: true

module HireFire
  module Macro
    module Helpers
      module ActiveRecordConnection
        private

        def with_connection(model = nil)
          model ||= ::ActiveRecord::Base if defined?(::ActiveRecord::Base)
          return yield(nil) unless model.respond_to?(:connection_pool)

          pool = model.connection_pool
          if prevent_permanent_checkout?(pool)
            pool.with_connection(prevent_permanent_checkout: true) { |connection| yield connection }
          else
            pool.with_connection { |connection| yield connection }
          end
        end

        def prevent_permanent_checkout?(pool)
          pool.method(:with_connection).parameters.any? do |type, name|
            type == :keyrest || (type == :key && name == :prevent_permanent_checkout)
          end
        end
      end
    end
  end
end
