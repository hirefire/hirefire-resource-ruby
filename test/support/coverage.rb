# frozen_string_literal: true

if ENV["COVERAGE"] == "true"
  require "simplecov"

  SimpleCov.start do
    command_name ENV.fetch("COVERAGE_CELL", "tests")
    enable_coverage :branch
    merge_timeout 604_800
    cover "lib/**/*.rb"
  end
end
