# frozen_string_literal: true

require "test_helper"

class HireFire::PlanTest < Minitest::Test
  BUNNY_FALLBACKS = %w[AMQP_URL RABBITMQ_URL RABBITMQ_BIGWIG_URL CLOUDAMQP_URL].freeze

  def teardown
    super
    ENV.delete("HIREFIRE_BUNNY_URL")
    ENV.delete("HIREFIRE_AMQP_URL")
  end

  def test_every_planned_adapter_takes_the_strategies_and_options_the_server_sends
    size_only = %w[resque bunny]
    waiting_only = %w[bunny]
    queues_required = %w[bunny]

    assert_equal %w[sidekiq solid_queue good_job que queue_classic delayed_job resque bunny],
      HireFire::Plan::ADAPTERS.keys

    HireFire::Plan::ADAPTERS.each do |adapter, macro|
      counts_running = !waiting_only.include?(adapter)

      assert macro.supports_plan_strategy?("jqs"), adapter
      assert_equal !size_only.include?(adapter), macro.supports_plan_strategy?("jql"), adapter
      assert_equal queues_required.include?(adapter), macro.queues_required?, adapter
      assert_equal counts_running, macro.respond_to?(:job_queue_working), adapter
      assert_equal counts_running ? {skip_working: true} : {},
        macro.plan_options("jqs", {"skip_working" => true, "not_allowed" => true}), adapter
      assert_equal counts_running ? {skip_working: false} : {},
        macro.plan_options("jqs", {"skip_working" => false}), adapter
      assert_equal({}, macro.plan_options("jqs", {"skip_working" => "true"}), adapter)
      assert_equal({}, macro.plan_options("jqs", {"skip_working" => nil}), adapter)
      assert_equal({}, macro.plan_options("jqs", nil), adapter)
      assert_equal({}, macro.plan_options("jql", {"skip_working" => true}), adapter)
    end
  end

  def test_sidekiq_plan_options_allowlist_and_coerce_per_strategy
    jqs = HireFire::Macro::Sidekiq.plan_options("jqs", {
      "skip_working" => true,
      "skip_retries" => true,
      "skip_scheduled" => true,
      "max_scheduled" => 50,
      "server" => true,
      "not_allowed" => true
    })
    assert_equal({skip_working: true, skip_retries: true, skip_scheduled: true, max_scheduled: 50, server: true}, jqs)

    coerced = HireFire::Macro::Sidekiq.plan_options("jqs", {
      "skip_working" => "false",
      "server" => false,
      "max_scheduled" => "100"
    })
    assert_equal({server: false, max_scheduled: 100}, coerced)

    jql = HireFire::Macro::Sidekiq.plan_options("jql", {
      "skip_retries" => true,
      "skip_scheduled" => true,
      "skip_working" => true,
      "server" => true,
      "max_scheduled" => 10
    })
    assert_equal({skip_retries: true, skip_scheduled: true}, jql)
  end

  def test_delayed_job_plan_options_never_carry_priority_bounds
    opts = HireFire::Macro::Delayed::Job.plan_options("jqs", {
      "skip_working" => true,
      "min_priority" => 1,
      "max_priority" => 5
    })
    assert_equal({skip_working: true}, opts)
    assert_equal({}, HireFire::Macro::Delayed::Job.plan_options("jql", {"min_priority" => 1, "max_priority" => 5}))
  end

  def test_bunny_plan_connection_options_and_plan_source
    assert_equal({reuse_connection: true}, HireFire::Macro::Bunny.plan_connection_options)

    ENV["HIREFIRE_BUNNY_URL"] = ""
    ENV["HIREFIRE_AMQP_URL"] = "   "
    assert_equal({reuse_connection: true}, HireFire::Macro::Bunny.plan_connection_options)

    ENV["HIREFIRE_AMQP_URL"] = "amqp://amqp.example/vhost"
    assert_equal({reuse_connection: true, amqp_url: "amqp://amqp.example/vhost"}, HireFire::Macro::Bunny.plan_connection_options)

    ENV["HIREFIRE_BUNNY_URL"] = "amqps://user:secret@bunny.example/vhost?heartbeat=10#x"
    options = HireFire::Macro::Bunny.plan_connection_options
    assert_equal({reuse_connection: true, amqp_url: ENV["HIREFIRE_BUNNY_URL"]}, options)
    assert_equal "amqps://***@bunny.example/vhost", HireFire::Macro::Bunny.plan_source(**options)

    saved = BUNNY_FALLBACKS.to_h { |key| [key, ENV.delete(key)] }
    ENV["CLOUDAMQP_URL"] = "amqps://user:secret@cloud.example/vhost"
    assert_equal "amqps://***@cloud.example/vhost", HireFire::Macro::Bunny.plan_source(reuse_connection: true)

    ENV.delete("CLOUDAMQP_URL")
    assert_equal "amqp://***@localhost:5672", HireFire::Macro::Bunny.plan_source(reuse_connection: true)
  ensure
    saved&.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  def test_a_hook_that_raises_is_logged_with_a_name_that_cannot_break_the_line
    bad = stub_macro { |m| m.define_singleton_method(:before_sample_job_queues) { raise "before boom" } }
    log = StringIO.new

    with_plan_adapters({"ba\u{85}d" => bad}, true) do
      HireFire::Plan.around_job_queue_sample(Logger.new(log)) { :ok }
    end

    assert_includes log.string, '[HireFire] before_sample_job_queues for "ba\x85d" raised RuntimeError: before boom'
  end

  def test_around_job_queue_sample_rescues_raising_before_hook_and_still_runs_body_and_after
    events = []
    bad = stub_macro do |m|
      m.define_singleton_method(:before_sample_job_queues) { raise "before boom" }
      m.define_singleton_method(:after_sample_job_queues) { |_token| events << :bad_after }
    end
    good = stub_macro do |m|
      m.define_singleton_method(:before_sample_job_queues) do
        events << :good_before
        :tok
      end
      m.define_singleton_method(:after_sample_job_queues) { |token| events << [:good_after, token] }
    end
    log = StringIO.new

    result = with_plan_adapters({"bad" => bad, "good" => good}, true) do
      HireFire::Plan.around_job_queue_sample(Logger.new(log)) do
        events << :body
        :ok
      end
    end

    assert_equal :ok, result
    assert_equal [:good_before, :body, [:good_after, :tok]], events
    assert_includes log.string, %([HireFire] before_sample_job_queues for "bad" raised RuntimeError: before boom)
  end

  def test_around_job_queue_sample_rescues_raising_after_hook_and_still_runs_other_afters
    events = []
    bad = stub_macro do |m|
      m.define_singleton_method(:before_sample_job_queues) { :bad }
      m.define_singleton_method(:after_sample_job_queues) { |_token| raise "after boom" }
    end
    good = stub_macro do |m|
      m.define_singleton_method(:before_sample_job_queues) { :good }
      m.define_singleton_method(:after_sample_job_queues) { |token| events << token }
    end
    log = StringIO.new

    result = with_plan_adapters({"bad" => bad, "good" => good}, true) do
      HireFire::Plan.around_job_queue_sample(Logger.new(log)) { :ok }
    end

    assert_equal :ok, result
    assert_equal [:good], events
    assert_includes log.string, %([HireFire] after_sample_job_queues for "bad" raised RuntimeError: after boom)
  end

  def test_reinit_macros_after_fork_notifies_every_adapter_and_logs_failures
    called = []
    bad = stub_macro { |m| m.define_singleton_method(:reinit_after_fork) { raise "reinit boom" } }
    good = stub_macro { |m| m.define_singleton_method(:reinit_after_fork) { called << :good } }
    other = stub_macro { |m| m.define_singleton_method(:reinit_after_fork) { called << :other } }
    log = StringIO.new

    with_plan_adapters({"bad" => bad, "good" => good, "other" => other}, true) do
      HireFire::Plan.reinit_macros_after_fork(Logger.new(log))
    end

    assert_equal [:good, :other], called
    assert_includes log.string, %([HireFire] reinit_after_fork for "bad" raised RuntimeError: reinit boom)
  end

  def test_release_macros_reaches_every_adapter_and_logs_the_one_that_raises
    released = []
    bad = stub_macro { |m| m.define_singleton_method(:release) { raise "release boom" } }
    good = stub_macro { |m| m.define_singleton_method(:release) { released << :good } }
    log = StringIO.new

    with_plan_adapters({"bad" => bad, "good" => good}, true) do
      HireFire::Plan.release_macros(Logger.new(log))
    end

    assert_equal [:good], released
    assert_includes log.string, %([HireFire] release for "bad" raised RuntimeError: release boom)
  end

  private

  def stub_macro
    Module.new.tap do |mod|
      mod.extend(HireFire::Plan::Hooks)
      mod.define_singleton_method(:library_loaded?) { true }
      yield mod
    end
  end
end
