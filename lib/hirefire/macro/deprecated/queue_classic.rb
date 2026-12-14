# frozen_string_literal: true

module HireFire
  module Macro
    module Deprecated
      module QC
        def queue(queue = "default", **options)
          job_queue_size(queue, **options)
        end
      end
    end
  end
end
