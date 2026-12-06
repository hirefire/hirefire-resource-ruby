# frozen_string_literal: true

if ENV["COVERAGE"] == "true"
  require "simplecov"

  SimpleCov.start do
    command_name ENV.fetch("COVERAGE_CELL", "tests")
    coverage_dir ENV.fetch("COVERAGE_DIR", "coverage")
    enable_coverage :branch
    merge_timeout 604_800
    cover "lib/**/*.rb"
    formatter SimpleCov::Formatter::SimpleFormatter if ENV["COVERAGE_DIR"]
  end
end
