# frozen_string_literal: true

require "test_helper"
require "support/active_record_database"
require "support/child_process"

require_relative "../../env/rails_queue_classic_4/config/environment"

class HireFire::Macro::QCTest < Minitest::Test
  include ActiveRecordDatabase
  include ChildProcess

  LATENCY_DELTA = 2

  def setup
    super
    prepare_database
  end

  def test_library_loaded_is_true_when_queue_classic_gem_is_loaded
    assert HireFire::Macro::QC.library_loaded?
    assert HireFire::Plan.any_library_loaded?
  end

  def test_job_queue_latency_without_jobs
    latency = HireFire::Macro::QC.job_queue_latency
    assert_float_seconds latency
    assert_equal 0, latency
  end

  def test_job_queue_latency_with_jobs
    QC::Queue.new("default").enqueue_at(1.minute.ago.to_i, "BasicJob.perform")
    QC::Queue.new("default").enqueue("BasicJob.perform")
    QC::Queue.new("mailer").enqueue_at(2.minutes.ago.to_i, "BasicJob.perform")
    latency = HireFire::Macro::QC.job_queue_latency
    assert_float_seconds latency
    assert_in_delta 120, latency, LATENCY_DELTA
    assert_in_delta 60, HireFire::Macro::QC.job_queue_latency(:default), LATENCY_DELTA
    assert_in_delta 120, HireFire::Macro::QC.job_queue_latency(:default, :mailer), LATENCY_DELTA
  end

  def test_without_active_record_the_macro_reads_through_the_queue_classic_connection
    QC::Queue.new("default").enqueue_at(1.minute.ago.to_i, "BasicJob.perform")
    QC::Queue.new("mailer").enqueue_at(2.minutes.ago.to_i, "BasicJob.perform")
    QC::Queue.new("mailer").enqueue_at(3.minutes.ago.to_i, "BasicJob.perform")
    QC::Queue.new("mailer").enqueue_at(1.minute.from_now.to_i, "BasicJob.perform")
    ActiveRecord::Base.connection.execute(
      "UPDATE #{::QC.table_name} SET locked_at = now(), locked_by = pg_backend_pid() WHERE scheduled_at < now() - interval '150 seconds'"
    )

    active_record, sizes, working, latencies = without_active_record(<<~RUBY)
      macro = HireFire::Macro::QC
      [
        defined?(ActiveRecord).inspect,
        [macro.job_queue_size, macro.job_queue_size(:default), macro.job_queue_size(:default, :mailer), macro.job_queue_size(skip_working: true), macro.job_queue_size(:mailer, skip_working: true)],
        [macro.job_queue_working, macro.job_queue_working(:default), macro.job_queue_working(:default, :mailer)],
        [macro.job_queue_latency, macro.job_queue_latency(:default), macro.job_queue_latency(:default, :mailer), macro.job_queue_latency(:none)]
      ]
    RUBY

    assert_equal "nil", active_record
    assert_equal [3, 1, 3, 2, 1], sizes
    assert_equal [1, 0, 1], working
    assert_equal 4, latencies.size
    [120, 60, 120].zip(latencies.first(3)) { |expected, latency| assert_in_delta expected, latency, LATENCY_DELTA }
    assert_equal 0.0, latencies.last
  end

  def test_with_a_database_of_its_own_the_macro_reads_through_the_queue_classic_connection
    QC::Queue.new("default").enqueue_at(1.minute.ago.to_i, "BasicJob.perform")
    QC::Queue.new("mailer").enqueue_at(2.minutes.ago.to_i, "BasicJob.perform")
    shared = ::QC.default_conn_adapter
    with_a_database_of_its_own do
      ::QC.default_conn_adapter = nil
      ActiveRecord::Base.expects(:connection_pool).never

      macro = HireFire::Macro::QC
      assert_equal [2, 1], [macro.job_queue_size, macro.job_queue_size(:mailer)]
      assert_equal 0, macro.job_queue_working
      assert_in_delta 120, macro.job_queue_latency, LATENCY_DELTA
    end
  ensure
    HireFire::Macro::QC.release
    ::QC.default_conn_adapter = shared
  end

  def test_release_closes_the_connection_that_the_macro_opened_in_a_thread_without_an_adapter
    with_a_database_of_its_own do
      before = own_connections
      during = slot = nil
      Thread.new do
        HireFire::Macro::QC.job_queue_size
        during = own_connections
        slot = Thread.current[:qc_conn_adapter]
        HireFire::Macro::QC.release
      end.join

      assert_equal before + 1, during
      assert_equal before, settled_own_connections(before)
      assert_nil slot
    end
  end

  def test_a_sample_after_a_release_in_the_same_thread_opens_a_new_connection
    QC::Queue.new("default").enqueue("BasicJob.perform")

    with_a_database_of_its_own do
      sizes = Thread.new do
        first = HireFire::Macro::QC.job_queue_size
        HireFire::Macro::QC.release
        [first, HireFire::Macro::QC.job_queue_size]
      ensure
        HireFire::Macro::QC.release
      end.value

      assert_equal [1, 1], sizes
    end
  end

  def test_a_sample_that_cannot_connect_keeps_no_adapter_for_release_to_close
    with_a_database_of_its_own do
      attempts = 0
      kept = :unread
      PG.stubs(:connect).with { attempts += 1 }.raises(PG::ConnectionBad, "connection refused")
      Thread.new do
        assert_raises(PG::ConnectionBad) { HireFire::Macro::QC.job_queue_size }
        kept = Thread.current[:hirefire_queue_classic_adapter]
        HireFire::Macro::QC.release
      end.join

      assert_nil kept
      assert_equal 1, attempts
    end
  end

  def test_release_leaves_the_adapter_that_a_thread_had_before_the_macro
    with_a_database_of_its_own do
      before = own_connections
      during = after = answer = nil
      Thread.new do
        own = ::QC.default_conn_adapter
        own.execute("SELECT 1")
        HireFire::Macro::QC.job_queue_size
        during = own_connections
        HireFire::Macro::QC.release
        answer = ::QC.default_conn_adapter.equal?(own) && own.execute("SELECT 7 AS answer")["answer"].to_i
        after = own_connections
      ensure
        own&.disconnect
      end.join

      assert_equal before + 1, during
      assert_equal 7, answer
      assert_equal before + 1, after
      assert_equal before, settled_own_connections(before)
    end
  end

  def test_the_macro_closes_its_own_connection_once_the_thread_has_an_adapter
    with_a_database_of_its_own do
      before = own_connections
      both = one = size = nil
      Thread.new do
        HireFire::Macro::QC.job_queue_size
        own = ::QC.default_conn_adapter
        own.execute("SELECT 1")
        both = own_connections
        size = HireFire::Macro::QC.job_queue_size
        one = settled_own_connections(before + 1)
      ensure
        own&.disconnect
      end.join

      assert_equal before + 2, both
      assert_equal 0, size
      assert_equal before + 1, one
      assert_equal before, settled_own_connections(before)
    end
  end

  def test_reinit_after_fork_drops_the_macro_adapter_without_disconnecting
    with_a_database_of_its_own do
      inherited = replacement = answer = cleared = nil
      Thread.new do
        HireFire::Macro::QC.job_queue_size
        inherited = Thread.current[:hirefire_queue_classic_adapter]
        HireFire::Macro::QC.reinit_after_fork
        cleared = Thread.current[:hirefire_queue_classic_adapter]
        answer = inherited.execute("SELECT 7 AS answer")["answer"].to_i
        HireFire::Macro::QC.job_queue_size
        replacement = Thread.current[:hirefire_queue_classic_adapter]
      ensure
        HireFire::Macro::QC.release
        inherited&.disconnect
      end.join

      refute_nil inherited
      assert_nil cleared
      assert_equal 7, answer
      refute_nil replacement
      refute_same inherited, replacement
    end
  end

  def test_plan_reinit_macros_after_fork_drops_the_queue_classic_adapter_without_disconnecting
    adapter = mock("qc_adapter")
    adapter.expects(:disconnect).never

    cleared = :unread
    Thread.new do
      Thread.current[:hirefire_queue_classic_adapter] = adapter
      HireFire::Plan.reinit_macros_after_fork(NULL_LOGGER)
      cleared = Thread.current[:hirefire_queue_classic_adapter]
    ensure
      Thread.current[:hirefire_queue_classic_adapter] = nil
    end.join

    assert_nil cleared
  end

  def test_job_queue_latency_with_scheduled_job
    QC::Queue.new("default").enqueue_at(1.minute.from_now.to_i, "BasicJob.perform")
    QC::Queue.new("mailer").enqueue_at(1.minute.ago.to_i, "BasicJob.perform")
    assert_in_delta 60, HireFire::Macro::QC.job_queue_latency, LATENCY_DELTA
    assert_equal 0.0, HireFire::Macro::QC.job_queue_latency(:default)
    assert_in_delta 60, HireFire::Macro::QC.job_queue_latency(:mailer), LATENCY_DELTA
  end

  def test_job_queue_latency_excludes_locked_jobs
    queue = QC::Queue.new("default")
    queue.enqueue_at(1.minute.ago.to_i, "BasicJob.perform")
    locked = queue.lock
    refute_nil locked
    assert_equal 1, queue.count_ready

    assert_equal 0, HireFire::Macro::QC.job_queue_latency
    assert_equal 0, HireFire::Macro::QC.job_queue_latency(:default)
  end

  def test_job_queue_latency_ignores_locked_when_unlocked_due_exists
    default = QC::Queue.new("default")
    default.enqueue_at(3.minutes.ago.to_i, "BasicJob.perform")
    locked = default.lock
    refute_nil locked
    assert_equal 1, default.count_ready
    QC::Queue.new("mailer").enqueue_at(1.minute.ago.to_i, "BasicJob.perform")

    assert_in_delta 60, HireFire::Macro::QC.job_queue_latency, LATENCY_DELTA
    assert_equal 0, HireFire::Macro::QC.job_queue_latency(:default)
    assert_in_delta 60, HireFire::Macro::QC.job_queue_latency(:mailer), LATENCY_DELTA
  end

  def test_job_queue_size_without_jobs
    size = HireFire::Macro::QC.job_queue_size
    assert_integer_count size
    assert_equal 0, size
    assert_equal 0, HireFire::Macro::QC.job_queue_size(:default)
  end

  def test_job_queue_size_with_jobs
    QC::Queue.new("default").enqueue("BasicJob.perform")
    QC::Queue.new("mailer").enqueue("BasicJob.perform")
    size = HireFire::Macro::QC.job_queue_size
    assert_integer_count size
    assert_equal 2, size
    assert_equal 1, HireFire::Macro::QC.job_queue_size(:default)
    assert_equal 2, HireFire::Macro::QC.job_queue_size(:default, :mailer)
  end

  def test_job_queue_size_with_scheduled_jobs
    QC::Queue.new("default").enqueue_at(1.minute.ago, "BasicJob.perform")
    QC::Queue.new("default").enqueue_at(1.minute.from_now, "BasicJob.perform")
    assert_equal 1, HireFire::Macro::QC.job_queue_size
  end

  def test_job_queue_size_counts_locked_jobs_by_default
    queue = QC::Queue.new("default")
    queue.enqueue("BasicJob.perform")
    locked = queue.lock
    refute_nil locked
    assert_equal 1, queue.count_ready

    assert_equal 1, HireFire::Macro::QC.job_queue_size
    assert_equal 1, HireFire::Macro::QC.job_queue_size(:default)
    assert_equal 1, HireFire::Macro::QC.job_queue_size(skip_working: false)
    assert_equal 1, HireFire::Macro::QC.job_queue_size(skip_working: nil)
  end

  def test_job_queue_size_skip_working_leaves_locked_jobs_out
    queue = QC::Queue.new("default")
    queue.enqueue("BasicJob.perform")
    refute_nil queue.lock

    assert_equal 0, HireFire::Macro::QC.job_queue_size(skip_working: true)
    assert_equal 0, HireFire::Macro::QC.job_queue_size(:default, skip_working: true)
  end

  def test_job_queue_size_with_waiting_due_future_running_and_locked_future_jobs
    QC::Queue.new("default").enqueue("BasicJob.perform")
    QC::Queue.new("mailer").enqueue_at(1.minute.ago.to_i, "BasicJob.perform")
    QC::Queue.new("default").enqueue_at(1.minute.from_now.to_i, "BasicJob.perform")
    other = QC::Queue.new("other")
    other.enqueue("BasicJob.perform")
    refute_nil other.lock
    other.enqueue_at(1.minute.from_now.to_i, "BasicJob.perform")
    other.conn_adapter.execute(
      "UPDATE #{::QC.table_name} SET locked_at = now(), locked_by = pg_backend_pid() WHERE q_name = 'other' AND scheduled_at > now()"
    )

    assert_equal 3, HireFire::Macro::QC.job_queue_size
    assert_equal 1, HireFire::Macro::QC.job_queue_size(:default)
    assert_equal 1, HireFire::Macro::QC.job_queue_size(:mailer)
    assert_equal 1, HireFire::Macro::QC.job_queue_size(:other)
    assert_equal 2, HireFire::Macro::QC.job_queue_size(:default, :mailer)

    assert_equal 2, HireFire::Macro::QC.job_queue_size(skip_working: true)
    assert_equal 1, HireFire::Macro::QC.job_queue_size(:default, skip_working: true)
    assert_equal 1, HireFire::Macro::QC.job_queue_size(:mailer, skip_working: true)
    assert_equal 0, HireFire::Macro::QC.job_queue_size(:other, skip_working: true)
    assert_equal 2, HireFire::Macro::QC.job_queue_size(:default, :mailer, skip_working: true)

    assert_equal 2, HireFire::Macro::QC.job_queue_working(:other)
  end

  def test_job_queue_size_with_comma_in_queue_name
    QC::Queue.new("a,b").enqueue("BasicJob.perform")
    assert_equal 1, HireFire::Macro::QC.job_queue_size(:"a,b")
  end

  def test_job_queue_latency_with_comma_in_queue_name
    QC::Queue.new("a,b").enqueue_at(1.minute.ago.to_i, "BasicJob.perform")
    assert_in_delta 60, HireFire::Macro::QC.job_queue_latency(:"a,b"), LATENCY_DELTA
  end

  def test_deprecated_queue_method_samples_the_default_queue_without_an_argument
    QC::Queue.new("default").enqueue("BasicJob.perform")
    QC::Queue.new("mailer").enqueue("BasicJob.perform")
    QC::Queue.new("mailer").enqueue("BasicJob.perform")

    assert_equal 1, HireFire::Macro::QC.queue
    assert_equal HireFire::Macro::QC.job_queue_size(:default), HireFire::Macro::QC.queue
    assert_equal 2, HireFire::Macro::QC.queue(:mailer)
    assert_equal HireFire::Macro::QC.job_queue_size(:mailer), HireFire::Macro::QC.queue("mailer")
  end

  def test_deprecated_queue_method_counts_locked_and_excludes_future
    queue = QC::Queue.new("default")
    queue.enqueue("BasicJob.perform")
    queue.enqueue_at(1.minute.from_now.to_i, "BasicJob.perform")
    queue.enqueue("BasicJob.perform")
    locked = queue.lock
    refute_nil locked
    assert_equal 2, queue.count_ready

    assert_equal 2, HireFire::Macro::QC.queue
    assert_equal 1, HireFire::Macro::QC.queue(skip_working: true)
    assert_equal 1, HireFire::Macro::QC.queue(:default, skip_working: true)
    assert_raises(ArgumentError) { HireFire::Macro::QC.queue(unknown: true) }
  end

  def test_job_queue_working_idle_is_zero
    working = HireFire::Macro::QC.job_queue_working
    assert_integer_count working
    assert_equal 0, working
    assert_equal 0, HireFire::Macro::QC.job_queue_working(:default)
  end

  def test_job_queue_working_counts_in_flight_and_filters_queues
    default = QC::Queue.new("default")
    mailer = QC::Queue.new("mailer")
    default.enqueue("BasicJob.perform")
    mailer.enqueue("BasicJob.perform")
    refute_nil default.lock
    refute_nil mailer.lock

    working = HireFire::Macro::QC.job_queue_working
    assert_integer_count working
    assert_equal 2, working
    assert_equal 1, HireFire::Macro::QC.job_queue_working(:default)
    assert_equal 1, HireFire::Macro::QC.job_queue_working(:mailer)
    assert_equal 0, HireFire::Macro::QC.job_queue_working(:critical)
    assert_equal 2, HireFire::Macro::QC.job_queue_working(:default, :mailer)
  end

  def test_job_queue_working_excludes_unlocked
    QC::Queue.new("default").enqueue("BasicJob.perform")
    other = QC::Queue.new("other")
    other.enqueue("BasicJob.perform")
    refute_nil other.lock

    assert_equal 1, HireFire::Macro::QC.job_queue_working
    assert_equal 0, HireFire::Macro::QC.job_queue_working(:default)
    assert_equal 1, HireFire::Macro::QC.job_queue_working(:other)
    assert_equal 1, HireFire::Macro::QC.job_queue_size(:default)
    assert_equal 1, HireFire::Macro::QC.job_queue_size(:other)
    assert_equal 0, HireFire::Macro::QC.job_queue_size(:other, skip_working: true)
  end

  def test_a_job_locked_by_a_backend_that_no_longer_exists_counts_as_waiting
    QC::Queue.new("default").enqueue_at(1.minute.ago.to_i, "BasicJob.perform")
    ActiveRecord::Base.connection.execute("UPDATE #{::QC.table_name} SET locked_at = now(), locked_by = 2000000000")

    assert_equal 0, HireFire::Macro::QC.job_queue_working
    assert_equal 0, HireFire::Macro::QC.job_queue_working(:default)
    assert_equal 1, HireFire::Macro::QC.job_queue_size(skip_working: true)
    assert_equal 1, HireFire::Macro::QC.job_queue_size
    assert_in_delta 60, HireFire::Macro::QC.job_queue_latency, LATENCY_DELTA
  end

  def test_a_locked_job_that_names_no_backend_counts_as_waiting
    QC::Queue.new("default").enqueue_at(1.minute.ago.to_i, "BasicJob.perform")
    ActiveRecord::Base.connection.execute("UPDATE #{::QC.table_name} SET locked_at = now(), locked_by = NULL")

    assert_equal 0, HireFire::Macro::QC.job_queue_working
    assert_equal 1, HireFire::Macro::QC.job_queue_size(skip_working: true)
    assert_in_delta 60, HireFire::Macro::QC.job_queue_latency, LATENCY_DELTA
  end

  def test_job_queue_size_releases_the_active_record_connection
    pool = ActiveRecord::Base.connection_pool
    pool.release_connection
    before = pool.stat[:busy]
    started = Queue.new
    release = Queue.new
    leaked = nil
    holder = Thread.new do
      HireFire::Macro::QC.job_queue_size
      leaked = pool.active_connection?
    ensure
      started << true
      release.pop
    end
    started.pop
    busy = pool.stat[:busy]
    release << true
    holder.value

    assert_equal before, busy
    refute leaked
  ensure
    release << true
    holder&.join
  end

  private

  def with_a_database_of_its_own(&block)
    with_env({"QC_RAILS_DATABASE" => "false", "QC_DATABASE_URL" => database_url}, &block)
  end

  def own_connections
    ActiveRecord::Base.connection_pool.with_connection do |connection|
      connection.select_value(
        "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND application_name = #{connection.quote(::QC.app_name)}"
      ).to_i
    end
  end

  def settled_own_connections(expected)
    wait_until(2) { own_connections == expected }
    expected
  end

  def database_url
    database = Rails.configuration.database_configuration[Rails.env]
    "postgres://#{database["username"]}:#{database["password"]}@#{database["host"]}:#{database["port"]}/#{database["database"]}"
  end

  def without_active_record(code)
    ruby_child(<<~RUBY, "DATABASE_URL" => database_url)
      require "queue_classic"
      require "hirefire-resource"
      #{code}
    RUBY
  end

  def prepare_database
    prepare_active_record_database
    QC::Queue.new("default").conn_adapter.execute("DELETE FROM #{::QC.table_name}")
  end
end
