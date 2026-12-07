# frozen_string_literal: true

require_relative "boot"

require "active_job/railtie"
require "mongoid"
require "delayed_job"

class RailsDelayedJobMongoid3Application < Rails::Application
  config.load_defaults 8.0
  config.root = File.expand_path("../..", __FILE__)
  config.eager_load = false
  config.active_job.queue_adapter = :delayed_job
end
