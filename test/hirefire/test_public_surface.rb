# frozen_string_literal: true

require "test_helper"
require "support/child_process"

class HireFire::PublicSurfaceTest < Minitest::Test
  include ChildProcess

  def test_clean_require_exposes_public_api_without_removed_1x_constants_or_threads
    result = ruby_child(<<~'RUBY', {"HIREFIRE_TOKEN" => "token", "DYNO" => "web.1"})
      require "hirefire-resource"

      errors = %i[
        MissingQueueError
        JobQueueLatencyUnsupportedError
        SampleIncompleteError
        RequestError
        MissingSamplerError
        DuplicateDynoError
      ]
      macros = %i[Bunny Delayed GoodJob QC Que Resque Sidekiq SolidQueue]
      removed = [
        [HireFire, :Web],
        [HireFire, :Worker],
        [HireFire, :Utility],
        [HireFire::Macro::Helpers, :GoodJob],
        [HireFire::Macro::Bunny, :ConnectionError],
        [HireFire::Configuration, :LogQueueMetricsUnsupportedError]
      ]

      checks = {
        resource_alias: HireFire::Resource.equal?(HireFire),
        version_valid: HireFire::VERSION.match?(/\A\d+\.\d+\.\d+(?:\.rc\d+)?\z/),
        configuration: defined?(HireFire::Configuration) == "constant",
        middleware: defined?(HireFire::Middleware) == "constant",
        errors: errors.all? { |name| HireFire::Errors.const_defined?(name, false) },
        macros: macros.all? { |name| HireFire::Macro.const_defined?(name, false) },
        removed_absent: removed.none? { |mod, name| mod.const_defined?(name, false) },
        no_threads: Thread.list.none? { |thread| thread.name.to_s.start_with?("hirefire-") },
        unconfigured: HireFire.instance_variable_get(:@configuration).nil?
      }

      checks.select { |_key, ok| !ok }.keys.join(",")
    RUBY

    assert_equal "", result
  end
end
