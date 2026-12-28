# frozen_string_literal: true

require "test_helper"
require "rails"
require "action_controller/railtie"
require "rack/mock"
require "support/child_process"

module HireFire
  module Integration
    class RailsTest < Minitest::Test
      include ChildProcess

      class Application < Rails::Application
        config.load_defaults "#{Rails::VERSION::MAJOR}.#{Rails::VERSION::MINOR}"
        config.eager_load = false
        config.secret_key_base = "test_secret_key_base"
        config.logger = Logger.new(File::NULL)
        config.hosts.clear
      end

      Application.initialize!
      Application.routes.draw do
        get "/", to: ->(_env) { [200, {}, ["Hello"]] }
      end

      BOOT_RESULT = <<~'RUBY'
        "#{started ? "started" : "not started"} with #{HireFire.configuration.logger.equal?(::Rails.logger) ? "the Rails logger" : "its own logger"}"
      RUBY

      def app
        Application
      end

      def test_railtie_inserts_middleware_at_the_front_of_the_stack
        assert_equal HireFire::Middleware, app.middleware.first.klass
      end

      def test_railtie_is_loaded_for_boot_on_token
        assert defined?(HireFire::Railtie)
        assert HireFire::Railtie < ::Rails::Railtie
      end

      def test_collects_web_sample_through_a_real_request
        HireFire::Dispatcher.any_instance.stubs(:start)
        ENV["HIREFIRE_TOKEN"] = "SOME_TOKEN"
        ENV["DYNO"] = "web.1"
        HireFire.boot

        Timecop.freeze(Time.at(1_700_000_001)) do
          response = Rack::MockRequest.new(app).get("/", "HTTP_X_REQUEST_START" => "1700000000000")
          assert_equal 200, response.status
          assert_equal "Hello", response.body
          assert_equal({1_700_000_001 => {sum: 1000.0, count: 1}}, HireFire.configuration.buffer.flush.dig("web", "rqt"))
        end
      end

      def test_railtie_boots_and_takes_the_rails_logger_in_a_web_dyno
        assert_equal "started with the Rails logger", railtie_boot("DYNO" => "web.1")
      end

      def test_railtie_keeps_a_logger_the_application_set
        own = "HireFire.configuration.logger = Logger.new(File::NULL)"

        assert_equal "started with its own logger", railtie_boot({"DYNO" => "web.1"}, "", own)
      end

      def test_railtie_keeps_the_default_logger_when_rails_has_none
        no_logger = "ActiveSupport.on_load(:after_initialize) { Rails.logger = nil }"
        logger = "[HireFire.configuration.logger.class, HireFire.configuration.using_default_logger?].join(\" \")"

        assert_equal "Logger true", railtie_boot({"DYNO" => "web.1"}, no_logger, "", logger)
      end

      def test_railtie_names_its_initializer
        assert_includes HireFire::Railtie.initializers.map(&:name), "hirefire.insert_middleware"
      end

      def test_railtie_boots_in_a_worker_dyno
        assert_equal "started with the Rails logger", railtie_boot("DYNO" => "worker.2")
      end

      def test_railtie_boots_under_an_explicit_service_name
        assert_equal "started with the Rails logger", railtie_boot("HIREFIRE_SERVICE_NAME" => "worker")
      end

      def test_railtie_does_not_boot_without_a_token
        assert_equal "not started with the Rails logger", railtie_boot("DYNO" => "web.1", "HIREFIRE_TOKEN" => nil)
      end

      def test_railtie_does_not_boot_in_a_process_the_platform_does_not_identify
        assert_equal "not started with the Rails logger", railtie_boot({})
      end

      def test_railtie_does_not_boot_in_a_one_off_dyno
        assert_equal "not started with the Rails logger", railtie_boot("DYNO" => "run.4821")
        assert_equal "not started with the Rails logger", railtie_boot("DYNO" => "release.7310")
      end

      def test_railtie_boots_in_an_instance_of_a_render_service_and_not_in_its_build
        service = {"RENDER_SERVICE_ID" => "srv-d5abc1def2gh3ijk4lm0", "RENDER_SERVICE_TYPE" => "web"}

        assert_equal "started with the Rails logger", railtie_boot(service.merge("RENDER_INSTANCE_ID" => "srv-d5abc1def2gh3ijk4lm0-7c9d8f6b5-xk2lp"))
        assert_equal "not started with the Rails logger", railtie_boot(service.merge("RENDER_INSTANCE_ID" => "bld-d5abc1def2gh3ijk4lm0"))
      end

      def test_railtie_does_not_boot_in_a_console
        assert_equal "not started with the Rails logger", railtie_boot({"DYNO" => "web.1"}, "module Rails; class Console; end; end")
      end

      def test_a_request_is_measured_once_when_the_application_also_mounts_the_middleware
        mount = "RailtieBootApp.config.middleware.use HireFire::Middleware"
        request = <<~RUBY
          require "rack/mock"
          RailtieBootApp.routes.draw { get "/", to: ->(_env) { [200, {}, ["Hello"]] } }
          Rack::MockRequest.new(RailtieBootApp).get("/", "HTTP_X_REQUEST_START" => (Time.now.to_f * 1000).to_i.to_s)
          HireFire.configuration.buffer.flush.dig("web", "rqt").values.sum { |bucket| bucket[:count] }
        RUBY

        assert_equal "1", railtie_boot({"DYNO" => "web.1"}, "", "", "begin; #{request}; end")
        assert_equal "1", railtie_boot({"DYNO" => "web.1"}, "", mount, "begin; #{request}; end")
      end

      def test_an_explicit_configure_starts_in_a_console_and_not_in_a_one_off_dyno
        configure = "Rails.application.config.after_initialize { HireFire.configure { |config| config.dyno(:worker) { 1 } } }"

        assert_equal "started with the Rails logger", railtie_boot({"DYNO" => "web.1"}, "module Rails; class Console; end; end", configure)
        assert_equal "not started with the Rails logger", railtie_boot({"DYNO" => "run.4821"}, "", configure)
      end

      def test_pass_through_without_token_does_not_sample
        ENV["DYNO"] = "web.1"

        Timecop.freeze(Time.at(1_700_000_001)) do
          response = Rack::MockRequest.new(app).get("/", "HTTP_X_REQUEST_START" => "1700000000000")
          assert_equal 200, response.status
          assert_empty HireFire.configuration.buffer.flush
        end
      end

      private

      def railtie_boot(identity, before_load = "", before_initialize = "", result = BOOT_RESULT)
        defaults = "#{Rails::VERSION::MAJOR}.#{Rails::VERSION::MINOR}"

        ruby_child(<<~RUBY, {"HIREFIRE_TOKEN" => "railtie-auto-boot-token"}.merge(identity))
          require "rails"
          require "action_controller/railtie"
          #{before_load}
          require "hirefire-resource"
          require "logger"

          started = false
          HireFire::Dispatcher.class_eval do
            define_method(:start) { started = true }
          end

          class RailtieBootApp < Rails::Application
            config.load_defaults #{defaults.inspect}
            config.eager_load = false
            config.secret_key_base = "test_secret_key_base_for_railtie_boot"
            config.logger = Logger.new(File::NULL)
            config.hosts.clear
          end

          #{before_initialize}
          RailtieBootApp.initialize!
          (#{result}).to_s
        RUBY
      end
    end
  end
end
