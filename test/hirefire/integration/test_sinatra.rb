# frozen_string_literal: true

require "test_helper"
require "sinatra/base"
require "rack/mock"

module HireFire
  module Integration
    class SinatraTest < Minitest::Test
      class Application < Sinatra::Base
        set :environment, :test

        get "/" do
          "Hello"
        end
      end

      APP = Rack::Builder.new do
        use HireFire::Middleware
        run Application
      end.to_app

      def app
        APP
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

      def test_pass_through_without_token_does_not_sample
        ENV["DYNO"] = "web.1"

        Timecop.freeze(Time.at(1_700_000_001)) do
          response = Rack::MockRequest.new(app).get("/", "HTTP_X_REQUEST_START" => "1700000000000")
          assert_equal 200, response.status
          assert_empty HireFire.configuration.buffer.flush
        end
      end
    end
  end
end
