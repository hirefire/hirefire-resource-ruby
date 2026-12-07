# frozen_string_literal: true

require "bundler/gem_tasks"
require "standard/rake"

FAMILY_TEST_FILES = {
  "bunny" => [
    "macro/test_bunny.rb"
  ],
  "delayed_job_active_record" => [
    "macro/test_delayed_job.rb"
  ],
  "delayed_job_mongoid" => [
    "macro/test_delayed_job.rb"
  ],
  "good_job" => [
    "macro/test_good_job.rb"
  ],
  "hanami" => [
    "integration/test_hanami.rb"
  ],
  "que" => [
    "macro/test_que.rb"
  ],
  "queue_classic" => [
    "macro/test_queue_classic.rb"
  ],
  "rack" => [
    "test_middleware.rb"
  ],
  "rails" => [
    "integration/test_rails.rb"
  ],
  "resque" => [
    "macro/test_resque.rb"
  ],
  "sidekiq" => [
    "macro/test_sidekiq.rb",
    "macro/sidekiq/test_due_cache.rb"
  ],
  "sinatra" => [
    "integration/test_sinatra.rb"
  ],
  "solid_queue" => [
    "macro/test_solid_queue.rb"
  ]
}.freeze

def appraisal_names
  File.read(File.expand_path("Appraisals", __dir__))
    .scan(/appraise\s+"([^"]+)"/)
    .flatten
end

def family_for(appraisal_name)
  return "default" if appraisal_name == "default"

  family = FAMILY_TEST_FILES.keys
    .select { |key| appraisal_name == key || appraisal_name.start_with?("#{key}_") }
    .max_by(&:length)
  raise "No test-file family for appraisal #{appraisal_name.inspect}" unless family

  family
end

def default_test_files
  claimed = FAMILY_TEST_FILES.values.flatten
  Dir.glob("**/test_*.rb", base: File.expand_path("test/hirefire", __dir__))
    .reject { |file| claimed.include?(file) }
    .sort
end

def test_files_for(appraisal_name)
  family = family_for(appraisal_name)
  return default_test_files if family == "default"

  FAMILY_TEST_FILES.fetch(family)
end

namespace :test do
  appraisal_names.each do |task_name|
    desc "Run tests for #{task_name}"
    task task_name do
      coverage = (ENV["COVERAGE"] == "false") ? "false" : "true"
      puts "\n\n# Running #{task_name} tests\n\n"
      paths = test_files_for(task_name).map { |file| File.expand_path("test/hirefire/#{file}") }
      env = {"COVERAGE" => coverage, "COVERAGE_CELL" => task_name}
      ok = system(env, "bundle", "exec", "appraisal", task_name, "ruby", "-Ilib:test", "-e", "ARGV.each { |file| require file }", *paths)
      exit(1) unless ok
    end
  end
end

desc "Run tests for all libraries and versions using Appraisal"
task :test do
  ENV["COVERAGE"] = "false"
  appraisal_names.each do |task_name|
    Rake::Task["test:#{task_name}"].invoke
  end
end

COVERAGE_FLOOR = {"line" => 98.0, "branch" => 95.0}.freeze

desc "Run tests for all libraries and versions with line and branch coverage, merged over all of them"
task :coverage do
  require "json"

  rm_rf "coverage"
  ENV["COVERAGE"] = "true"
  appraisal_names.each do |task_name|
    Rake::Task["test:#{task_name}"].invoke
  end

  result = JSON.parse(File.read("coverage/.last_run.json")).fetch("result")
  puts "\nCoverage of lib over all appraisals: #{result["line"]}% of lines, #{result["branch"]}% of branches (coverage/index.html)"
  below = COVERAGE_FLOOR.select { |kind, floor| result.fetch(kind) < floor }
  abort "Coverage is below the floor: #{below.map { |kind, floor| "#{kind} #{result[kind]}% < #{floor}%" }.join(", ")}" if below.any?
end

desc "Run checks: standard"
task check: ["standard"]

desc "Run formatters: standard:fix"
task format: ["standard:fix"]

task default: %i[test standard]
