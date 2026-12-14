# frozen_string_literal: true

module HireFire
  module Macro
    module Deprecated
      module GoodJob
        def queue(*queues, **options)
          job_queue_size(*queues, **options)
        end
      end
    end
  end
end
