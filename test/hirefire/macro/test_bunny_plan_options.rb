# frozen_string_literal: true

require "test_helper"

class HireFire::Macro::BunnyPlanOptionsTest < Minitest::Test
  FALLBACKS = %w[AMQP_URL RABBITMQ_URL RABBITMQ_BIGWIG_URL CLOUDAMQP_URL].freeze

  def teardown
    super
    ENV.delete("HIREFIRE_BUNNY_URL")
    ENV.delete("HIREFIRE_AMQP_URL")
  end

  def test_plan_connection_options_empty_without_env
    assert_equal({reuse_connection: true}, HireFire::Macro::Bunny.plan_connection_options)
  end

  def test_plan_connection_options_prefer_hirefire_bunny_url
    ENV["HIREFIRE_AMQP_URL"] = "amqp://amqp.example/vhost"
    ENV["HIREFIRE_BUNNY_URL"] = "amqp://bunny.example/vhost"

    assert_equal(
      {reuse_connection: true, amqp_url: "amqp://bunny.example/vhost"},
      HireFire::Macro::Bunny.plan_connection_options
    )
  end

  def test_plan_connection_options_falls_back_to_hirefire_amqp_url
    ENV["HIREFIRE_AMQP_URL"] = "amqp://amqp.example/vhost"

    assert_equal(
      {reuse_connection: true, amqp_url: "amqp://amqp.example/vhost"},
      HireFire::Macro::Bunny.plan_connection_options
    )
  end

  def test_plan_options_default_empty
    assert_equal({}, HireFire::Macro::Bunny.plan_options("jqs", {"x" => 1}))
  end

  def test_plan_connection_options_ignore_blank_hirefire_urls
    ENV["HIREFIRE_BUNNY_URL"] = ""
    ENV["HIREFIRE_AMQP_URL"] = "   "
    assert_equal({reuse_connection: true}, HireFire::Macro::Bunny.plan_connection_options)
  end

  def test_plan_source_names_the_broker_of_a_plan_sample_without_its_credentials
    ENV["HIREFIRE_BUNNY_URL"] = "amqps://user:secret@bunny.example/vhost?heartbeat=10#x"
    options = HireFire::Macro::Bunny.plan_options("jqs", {}).merge(HireFire::Macro::Bunny.plan_connection_options)

    assert_equal "amqps://***@bunny.example/vhost", HireFire::Macro::Bunny.plan_source(**options)
  end

  def test_plan_source_names_the_fallback_that_a_sample_reads
    saved = FALLBACKS.to_h { |key| [key, ENV.delete(key)] }
    ENV["CLOUDAMQP_URL"] = "amqps://user:secret@cloud.example/vhost"

    assert_equal "amqps://***@cloud.example/vhost", HireFire::Macro::Bunny.plan_source(reuse_connection: true)
    ENV.delete("CLOUDAMQP_URL")
    assert_equal "amqp://***@localhost:5672", HireFire::Macro::Bunny.plan_source(reuse_connection: true)
  ensure
    saved.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end
end
