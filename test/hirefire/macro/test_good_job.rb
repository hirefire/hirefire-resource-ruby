# frozen_string_literal: true

require "test_helper"
require "support/active_record_database"
require "support/own_pool"
require "good_job/version"

major_version = Gem::Version.new(::GoodJob::VERSION).segments[0]
require_relative "../../env/rails_good_job_#{major_version}/config/environment"

class HireFire::Macro::GoodJobTest < Minitest::Test
  include ActiveRecordDatabase
  include OwnPool

  LATENCY_DELTA = 2
  PAUSE_READ = /\ASELECT "good_job_settings"\./
  RETRIED_ENUM = 3
  DISCARDED_ENUM = 5

  def setup
    super
    prepare_database
  end

  def test_library_loaded_is_true_when_good_job_gem_is_loaded
    assert HireFire::Macro::GoodJob.library_loaded?
    assert HireFire::Plan.any_library_loaded?
  end

  def test_job_queue_latency_without_jobs
    latency = HireFire::Macro::GoodJob.job_queue_latency
    assert_float_seconds latency
    assert_equal 0, latency
  end

  def test_job_queue_latency_clamps_future_created_at_to_zero
    job_id = BasicJob.perform_later.job_id
    good_job_class.where(active_job_id: job_id).update_all(
      scheduled_at: nil,
      created_at: 1.minute.from_now,
      performed_at: nil,
      finished_at: nil
    )
    assert_equal 0.0, HireFire::Macro::GoodJob.job_queue_latency
  end

  def test_job_queue_latency_with_jobs
    BasicJob.perform_later
    Timecop.freeze(1.minute.ago) { BasicJob.set(queue: :mailer).perform_later }
    latency = HireFire::Macro::GoodJob.job_queue_latency
    assert_float_seconds latency
    assert_in_delta 60, latency, LATENCY_DELTA
    assert_in_delta 0, HireFire::Macro::GoodJob.job_queue_latency(:default), LATENCY_DELTA
    assert_in_delta 60, HireFire::Macro::GoodJob.job_queue_latency(:default, :mailer), LATENCY_DELTA
  end

  def test_job_queue_latency_with_scheduled_job
    BasicJob.set(wait_until: 1.minute.from_now).perform_later
    BasicJob.set(queue: :mailer, wait_until: 1.minute.ago).perform_later
    assert_in_delta 60, HireFire::Macro::GoodJob.job_queue_latency, LATENCY_DELTA
    assert_equal 0.0, HireFire::Macro::GoodJob.job_queue_latency(:default)
    assert_in_delta 60, HireFire::Macro::GoodJob.job_queue_latency(:mailer), LATENCY_DELTA
  end

  def test_job_queue_latency_prefers_oldest_by_coalesced_timestamp
    old_id = BasicJob.perform_later.job_id
    good_job_class.where(active_job_id: old_id).update_all(scheduled_at: nil, created_at: 10.minutes.ago)

    new_id = BasicJob.perform_later.job_id
    good_job_class.where(active_job_id: new_id).update_all(scheduled_at: 1.minute.ago, created_at: 1.minute.ago)

    assert_in_delta 600, HireFire::Macro::GoodJob.job_queue_latency, LATENCY_DELTA
  end

  def test_job_queue_latency_excludes_running_jobs
    job_id = Timecop.freeze(1.minute.ago) { BasicJob.perform_later.job_id }
    mark_running(job_id, at: 1.minute.ago)
    assert_equal 0, HireFire::Macro::GoodJob.job_queue_latency
  end

  def test_job_queue_latency_excludes_finished_before_perform_without_discard_event
    job_id = Timecop.freeze(2.minutes.ago) { BasicJob.perform_later.job_id }
    mark_finished_before_perform(job_id, finished_at: 1.minute.ago, scheduled_at: 2.minutes.ago)
    assert_equal 0, HireFire::Macro::GoodJob.job_queue_latency
  end

  def test_job_queue_latency_with_discarded_jobs
    skip "GoodJob #{::GoodJob::VERSION} does not support error events" unless error_event_supported?
    job_id = Timecop.freeze(1.minute.ago) { BasicJob.perform_later.job_id }
    mark_discarded(job_id, at: 1.minute.ago)
    assert_equal 0.0, HireFire::Macro::GoodJob.job_queue_latency
  end

  def test_job_queue_latency_with_retried_jobs
    skip "GoodJob #{::GoodJob::VERSION} does not support error events" unless error_event_supported?
    job_id = Timecop.freeze(1.minute.ago) { BasicJob.perform_later.job_id }
    good_job_class.where(active_job_id: job_id).update_all(
      performed_at: nil,
      finished_at: nil,
      scheduled_at: 1.minute.ago,
      error_event: RETRIED_ENUM
    )
    assert_in_delta 60, HireFire::Macro::GoodJob.job_queue_latency, LATENCY_DELTA
    mark_running(job_id, at: Time.now)
    assert_equal 0, HireFire::Macro::GoodJob.job_queue_latency
  end

  def test_job_queue_size_without_jobs
    size = HireFire::Macro::GoodJob.job_queue_size
    assert_integer_count size
    assert_equal 0, size
  end

  def test_job_queue_size_with_jobs
    BasicJob.perform_later
    BasicJob.set(queue: :mailer).perform_later
    size = HireFire::Macro::GoodJob.job_queue_size
    assert_integer_count size
    assert_equal 2, size
    assert_equal 1, HireFire::Macro::GoodJob.job_queue_size(:default)
    assert_equal 2, HireFire::Macro::GoodJob.job_queue_size(:default, :mailer)
  end

  def test_job_queue_size_with_scheduled_jobs
    BasicJob.set(wait_until: 1.minute.ago).perform_later
    BasicJob.set(wait_until: 1.minute.from_now).perform_later
    assert_equal 1, HireFire::Macro::GoodJob.job_queue_size
  end

  def test_job_queue_size_includes_null_scheduled_at
    job_id = BasicJob.perform_later.job_id
    good_job_class.where(active_job_id: job_id).update_all(scheduled_at: nil)
    assert_equal 1, HireFire::Macro::GoodJob.job_queue_size
    assert_equal 1, HireFire::Macro::GoodJob.job_queue_size(:default)
  end

  def test_job_queue_size_counts_running_jobs_by_default
    job_id = BasicJob.perform_later.job_id
    mark_running(job_id, at: 1.minute.ago)
    assert_equal 1, HireFire::Macro::GoodJob.job_queue_size
    assert_equal 1, HireFire::Macro::GoodJob.job_queue_size(:default)
    assert_equal 1, HireFire::Macro::GoodJob.job_queue_size(skip_working: false)
    assert_equal 1, HireFire::Macro::GoodJob.job_queue_size(skip_working: nil)
  end

  def test_job_queue_size_skip_working_leaves_running_jobs_out
    job_id = BasicJob.perform_later.job_id
    mark_running(job_id, at: 1.minute.ago)
    assert_equal 0, HireFire::Macro::GoodJob.job_queue_size(skip_working: true)
    assert_equal 0, HireFire::Macro::GoodJob.job_queue_size(:default, skip_working: true)
  end

  def test_job_queue_size_with_waiting_due_future_running_and_finished_jobs
    BasicJob.perform_later
    BasicJob.set(queue: :mailer, wait_until: 1.minute.ago).perform_later
    BasicJob.set(wait_until: 1.minute.from_now).perform_later
    running_id = BasicJob.set(queue: :other).perform_later.job_id
    finished_id = BasicJob.set(queue: :other).perform_later.job_id
    mark_running(running_id, at: Time.now)
    good_job_class.where(active_job_id: finished_id).update_all(performed_at: 1.minute.ago, finished_at: Time.now)

    assert_equal 3, HireFire::Macro::GoodJob.job_queue_size
    assert_equal 1, HireFire::Macro::GoodJob.job_queue_size(:default)
    assert_equal 1, HireFire::Macro::GoodJob.job_queue_size(:mailer)
    assert_equal 1, HireFire::Macro::GoodJob.job_queue_size(:other)
    assert_equal 2, HireFire::Macro::GoodJob.job_queue_size(:default, :mailer)

    assert_equal 2, HireFire::Macro::GoodJob.job_queue_size(skip_working: true)
    assert_equal 1, HireFire::Macro::GoodJob.job_queue_size(:default, skip_working: true)
    assert_equal 1, HireFire::Macro::GoodJob.job_queue_size(:mailer, skip_working: true)
    assert_equal 0, HireFire::Macro::GoodJob.job_queue_size(:other, skip_working: true)
    assert_equal 2, HireFire::Macro::GoodJob.job_queue_size(:default, :mailer, skip_working: true)
  end

  def test_discarded_job_is_not_counted_as_running
    job_id = BasicJob.perform_later.job_id
    mark_running(job_id, at: 1.minute.ago)
    assert_equal 1, HireFire::Macro::GoodJob.job_queue_size

    ::GoodJob::Job.find_by!(active_job_id: job_id).discard_job("Discarded in a test")

    assert_equal 0, HireFire::Macro::GoodJob.job_queue_size
    assert_equal 0, HireFire::Macro::GoodJob.job_queue_working
  end

  def test_a_running_job_is_working_and_never_waiting
    job_id = Timecop.freeze(5.minutes.ago) { BasicJob.perform_later.job_id }
    mark_running(job_id, at: 4.minutes.ago)

    assert_equal 1, HireFire::Macro::GoodJob.job_queue_size
    assert_equal 1, HireFire::Macro::GoodJob.job_queue_working
    assert_equal 0, HireFire::Macro::GoodJob.job_queue_size(skip_working: true)
    assert_equal 0, HireFire::Macro::GoodJob.job_queue_latency
  end

  def test_a_job_whose_worker_died_counts_as_waiting
    job_id = Timecop.freeze(5.minutes.ago) { BasicJob.set(queue: "default").perform_later.job_id }
    mark_started(job_id, at: 4.minutes.ago)

    assert_equal 1, HireFire::Macro::GoodJob.job_queue_size
    assert_equal 1, HireFire::Macro::GoodJob.job_queue_size(skip_working: true)
    assert_equal 1, HireFire::Macro::GoodJob.job_queue_size(:default, skip_working: true)
    assert_equal 0, HireFire::Macro::GoodJob.job_queue_size(:mailer, skip_working: true)
    assert_equal 0, HireFire::Macro::GoodJob.job_queue_working
    assert_in_delta 300, HireFire::Macro::GoodJob.job_queue_latency, LATENCY_DELTA
    assert_in_delta 300, HireFire::Macro::GoodJob.job_queue_latency(:default), LATENCY_DELTA
    assert_equal 0, HireFire::Macro::GoodJob.job_queue_latency(:mailer)
  end

  if Gem::Version.new(::GoodJob::VERSION) >= Gem::Version.new("4.0.0")
    def test_a_job_whose_worker_died_counts_as_waiting_while_it_still_names_that_worker
      job_id = BasicJob.perform_later.job_id
      mark_started(job_id, at: 1.minute.ago)
      good_job_class.where(active_job_id: job_id).update_all(locked_by_id: SecureRandom.uuid, locked_at: 1.minute.ago, lock_type: 0)

      assert_equal 1, HireFire::Macro::GoodJob.job_queue_size(skip_working: true)
      assert_equal 0, HireFire::Macro::GoodJob.job_queue_working
    end

    def test_a_job_claimed_with_the_skip_locked_strategy_is_working_without_an_advisory_lock
      job_id = BasicJob.perform_later.job_id
      mark_started(job_id, at: 1.minute.ago)
      good_job_class.where(active_job_id: job_id).update_all(locked_by_id: SecureRandom.uuid, lock_type: 1)

      assert_equal 1, HireFire::Macro::GoodJob.job_queue_working
      assert_equal 1, HireFire::Macro::GoodJob.job_queue_size
      assert_equal 0, HireFire::Macro::GoodJob.job_queue_size(skip_working: true)
      assert_equal 0, HireFire::Macro::GoodJob.job_queue_latency
    end

    def test_a_skip_locked_claim_that_was_released_counts_as_waiting
      job_id = BasicJob.perform_later.job_id
      mark_started(job_id, at: 1.minute.ago)
      good_job_class.where(active_job_id: job_id).update_all(locked_by_id: nil, lock_type: 1)

      assert_equal 0, HireFire::Macro::GoodJob.job_queue_working
      assert_equal 1, HireFire::Macro::GoodJob.job_queue_size(skip_working: true)
    end
  end

  def test_the_oldest_waiting_job_sets_the_latency_whether_it_started_before_or_not
    interrupted = Timecop.freeze(2.minutes.ago) { BasicJob.perform_later.job_id }
    Timecop.freeze(5.minutes.ago) { BasicJob.perform_later }
    mark_started(interrupted, at: 1.minute.ago)

    assert_in_delta 300, HireFire::Macro::GoodJob.job_queue_latency, LATENCY_DELTA
    assert_equal 2, HireFire::Macro::GoodJob.job_queue_size(skip_working: true)

    older_interrupted = Timecop.freeze(10.minutes.ago) { BasicJob.perform_later.job_id }
    mark_started(older_interrupted, at: 9.minutes.ago)

    assert_in_delta 600, HireFire::Macro::GoodJob.job_queue_latency, LATENCY_DELTA
    assert_equal 3, HireFire::Macro::GoodJob.job_queue_size(skip_working: true)
  end

  def test_job_queue_size_excludes_finished_before_perform_without_discard_event
    job_id = Timecop.freeze(2.minutes.ago) { BasicJob.perform_later.job_id }
    mark_finished_before_perform(job_id, finished_at: 1.minute.ago, scheduled_at: 2.minutes.ago)
    assert_equal 0, HireFire::Macro::GoodJob.job_queue_size
  end

  def test_job_queue_size_with_discarded_jobs
    skip "GoodJob #{::GoodJob::VERSION} does not support error events" unless error_event_supported?
    job_id = Timecop.freeze(1.minute.ago) { BasicJob.perform_later.job_id }
    mark_discarded(job_id, at: 1.minute.ago)
    assert_equal 0, HireFire::Macro::GoodJob.job_queue_size
  end

  def test_job_queue_size_with_retried_jobs
    skip "GoodJob #{::GoodJob::VERSION} does not support error events" unless error_event_supported?
    job_id = Timecop.freeze(1.minute.ago) { BasicJob.perform_later.job_id }
    good_job_class.where(active_job_id: job_id).update_all(
      performed_at: nil,
      finished_at: nil,
      scheduled_at: 1.minute.ago,
      error_event: RETRIED_ENUM
    )
    assert_equal 1, HireFire::Macro::GoodJob.job_queue_size
    mark_running(job_id, at: Time.now)
    assert_equal 1, HireFire::Macro::GoodJob.job_queue_size
    assert_equal 0, HireFire::Macro::GoodJob.job_queue_size(skip_working: true)
  end

  def test_ready_queue_ignores_terminal_and_running_neighbors
    ready_id = Timecop.freeze(3.minutes.ago) { BasicJob.perform_later.job_id }
    running_id = Timecop.freeze(2.minutes.ago) { BasicJob.perform_later.job_id }
    finished_id = Timecop.freeze(4.minutes.ago) { BasicJob.perform_later.job_id }

    mark_running(running_id, at: 2.minutes.ago)
    mark_finished_before_perform(finished_id, finished_at: 1.minute.ago, scheduled_at: 4.minutes.ago)

    assert_equal 1, HireFire::Macro::GoodJob.job_queue_size(skip_working: true)
    assert_equal 1, HireFire::Macro::GoodJob.job_queue_size(:default, skip_working: true)
    assert_equal 2, HireFire::Macro::GoodJob.job_queue_size
    assert_in_delta 180, HireFire::Macro::GoodJob.job_queue_latency, LATENCY_DELTA

    remaining = good_job_class.where(active_job_id: ready_id).where(finished_at: nil, performed_at: nil)
    assert_equal 1, remaining.count
  end

  def test_finished_success_rows_are_excluded
    job_id = Timecop.freeze(5.minutes.ago) { BasicJob.perform_later.job_id }
    good_job_class.where(active_job_id: job_id).update_all(
      performed_at: 4.minutes.ago,
      finished_at: 3.minutes.ago,
      scheduled_at: 5.minutes.ago
    )
    assert_equal 0, HireFire::Macro::GoodJob.job_queue_size
    assert_equal 0, HireFire::Macro::GoodJob.job_queue_latency
  end

  def test_a_discarded_job_that_was_never_marked_finished_does_not_count_as_waiting
    skip "GoodJob #{::GoodJob::VERSION} does not support error events" unless error_event_supported?
    discarded_id = Timecop.freeze(2.minutes.ago) { BasicJob.perform_later.job_id }
    Timecop.freeze(1.minute.ago) { BasicJob.perform_later }
    good_job_class.where(active_job_id: discarded_id).update_all(performed_at: nil, finished_at: nil, error_event: DISCARDED_ENUM)

    assert_equal 1, HireFire::Macro::GoodJob.job_queue_size
    assert_in_delta 60, HireFire::Macro::GoodJob.job_queue_latency, LATENCY_DELTA
  end

  if ::GoodJob::VERSION.to_i < 4
    def test_a_schema_without_the_error_event_column_is_read_without_it
      Timecop.freeze(1.minute.ago) { BasicJob.perform_later }

      good_job_class.transaction do
        good_job_class.connection.execute("ALTER TABLE good_jobs DROP COLUMN error_event")
        good_job_class.reset_column_information

        assert_equal 1, HireFire::Macro::GoodJob.job_queue_size
        assert_in_delta 60, HireFire::Macro::GoodJob.job_queue_latency, LATENCY_DELTA
        raise ActiveRecord::Rollback
      end
    ensure
      good_job_class.reset_column_information
    end
  end

  def test_error_event_support_follows_schema_not_version
    skip "GoodJob #{::GoodJob::VERSION} does not support error events" unless error_event_supported?

    id = BasicJob.perform_later.job_id
    good_job_class.where(active_job_id: id).update_all(
      performed_at: nil,
      finished_at: nil,
      scheduled_at: Time.now - 10,
      error_event: DISCARDED_ENUM
    )
    assert_equal 0, HireFire::Macro::GoodJob.job_queue_size(:default)

    real_columns = good_job_class.column_names
    good_job_class.stubs(:column_names).returns(real_columns - ["error_event"])
    assert_equal 1, HireFire::Macro::GoodJob.job_queue_size(:default)
  end

  def test_deprecated_queue_returns_what_job_queue_size_returns_for_each_call_shape
    BasicJob.perform_later
    BasicJob.set(queue: :mailer, wait_until: 1.minute.ago).perform_later
    BasicJob.set(queue: :mailer, wait_until: 1.minute.from_now).perform_later
    running_id = BasicJob.set(queue: :other).perform_later.job_id
    finished_id = BasicJob.perform_later.job_id
    mark_running(running_id, at: Time.now)
    good_job_class.where(active_job_id: finished_id).update_all(performed_at: 1.minute.ago, finished_at: Time.now)
    macro = HireFire::Macro::GoodJob

    assert_equal 3, macro.queue
    assert_equal macro.job_queue_size, macro.queue
    assert_equal macro.job_queue_size(:default), macro.queue(:default)
    assert_equal macro.job_queue_size(:mailer), macro.queue("mailer")
    assert_equal macro.job_queue_size(:default, :other), macro.queue(:default, :other)
    assert_equal 2, macro.queue(skip_working: true)
    assert_equal 0, macro.queue(:other, skip_working: true)
    assert_raises(ArgumentError) { macro.queue(unknown: true) }
  end

  def test_a_sample_leaves_the_primary_pool_alone_when_the_jobs_have_their_own_pool
    checkouts = primary_checkouts_while_on_its_own_pool(good_job_class) do
      HireFire::Macro::GoodJob.job_queue_size
      HireFire::Macro::GoodJob.job_queue_size(skip_working: true)
      HireFire::Macro::GoodJob.job_queue_latency
      HireFire::Macro::GoodJob.job_queue_working
    end

    assert_equal 0, checkouts
  end

  def test_sampling_does_not_permanently_checkout_or_deprecate_connections
    skip "ActiveRecord.permanent_connection_checkout unavailable" unless ActiveRecord.respond_to?(:permanent_connection_checkout=)

    Timecop.freeze(1.minute.ago) { BasicJob.perform_later }
    interrupted_id = Timecop.freeze(2.minutes.ago) { BasicJob.perform_later.job_id }
    mark_started(interrupted_id, at: 1.minute.ago)

    pool = good_job_class.connection_pool
    previous_mode = ActiveRecord.permanent_connection_checkout
    previous_behavior = ActiveRecord.deprecator.behavior
    warnings = []
    ActiveRecord.deprecator.behavior = ->(message, *_args) { warnings << message }

    [true, :deprecated, :disallowed].each do |mode|
      ActiveRecord.permanent_connection_checkout = mode
      warnings.clear

      [
        -> { HireFire::Macro::GoodJob.job_queue_latency },
        -> { HireFire::Macro::GoodJob.job_queue_working },
        -> { HireFire::Macro::GoodJob.job_queue_size },
        -> { HireFire::Macro::GoodJob.job_queue_size(skip_working: true) }
      ].each do |sample|
        pool.release_connection
        refute pool.active_connection?, "expected no active connection before sampling in mode #{mode.inspect}"
        sample.call
        refute pool.active_connection?, "sampling pinned a connection in mode #{mode.inspect}"
      end

      assert_empty warnings, "unexpected deprecation warnings in mode #{mode.inspect}: #{warnings.inspect}"
    end
  ensure
    pool&.release_connection
    ActiveRecord.permanent_connection_checkout = previous_mode unless previous_mode.nil?
    ActiveRecord.deprecator.behavior = previous_behavior unless previous_behavior.nil?
  end

  def test_job_queue_working_idle_is_zero
    working = HireFire::Macro::GoodJob.job_queue_working
    assert_integer_count working
    assert_equal 0, working
    assert_equal 0, HireFire::Macro::GoodJob.job_queue_working(:default)
  end

  def test_job_queue_working_counts_in_flight_and_filters_queues
    default_id = BasicJob.perform_later.job_id
    mailer_id = BasicJob.set(queue: :mailer).perform_later.job_id
    mark_running(default_id, at: Time.now)
    mark_running(mailer_id, at: Time.now)

    working = HireFire::Macro::GoodJob.job_queue_working
    assert_integer_count working
    assert_equal 2, working
    assert_equal 1, HireFire::Macro::GoodJob.job_queue_working(:default)
    assert_equal 1, HireFire::Macro::GoodJob.job_queue_working(:mailer)
    assert_equal 0, HireFire::Macro::GoodJob.job_queue_working(:critical)
    assert_equal 2, HireFire::Macro::GoodJob.job_queue_working(:default, :mailer)
  end

  def test_job_queue_working_excludes_ready_and_finished
    ready_id = BasicJob.perform_later.job_id
    finished_id = BasicJob.set(queue: :mailer).perform_later.job_id
    running_id = BasicJob.set(queue: :other).perform_later.job_id
    mark_running(running_id, at: Time.now)
    good_job_class.where(active_job_id: finished_id).update_all(
      performed_at: 1.minute.ago,
      finished_at: Time.now
    )

    assert_equal 1, HireFire::Macro::GoodJob.job_queue_working
    assert_equal 0, HireFire::Macro::GoodJob.job_queue_working(:default)
    assert_equal 0, HireFire::Macro::GoodJob.job_queue_working(:mailer)
    assert_equal 1, HireFire::Macro::GoodJob.job_queue_working(:other)
    assert_equal 1, HireFire::Macro::GoodJob.job_queue_size(:default)
    assert_equal 0, HireFire::Macro::GoodJob.job_queue_size(:mailer)
    assert_equal 1, HireFire::Macro::GoodJob.job_queue_size(:other)
    assert_equal 0, HireFire::Macro::GoodJob.job_queue_size(:other, skip_working: true)
    assert_equal 1, good_job_class.where(active_job_id: ready_id).count
  end

  def test_pauses_are_never_read_while_they_cannot_apply
    BasicJob.perform_later
    insert_pauses("queues" => ["default"])

    reads = settings_reads do
      assert_equal 1, HireFire::Macro::GoodJob.job_queue_size
      assert_equal 1, HireFire::Macro::GoodJob.job_queue_size(skip_working: true)
    end
    assert_equal 0, reads
  end

  if Gem::Version.new(::GoodJob::VERSION) < Gem::Version.new("4.8.0")
    def test_sampling_does_without_the_configuration_that_good_job_has_since_3_4
      BasicJob.perform_later
      ::GoodJob.stubs(:configuration).raises(NoMethodError, "undefined method 'configuration' for module GoodJob")

      assert_equal 1, HireFire::Macro::GoodJob.job_queue_size
      assert_in_delta 0, HireFire::Macro::GoodJob.job_queue_latency, LATENCY_DELTA
    end
  end

  if Gem::Version.new(::GoodJob::VERSION) >= Gem::Version.new("4.8.0")
    def test_a_paused_queue_leaves_its_waiting_jobs_out
      with_pauses do
        Timecop.freeze(1.minute.ago) { BasicJob.perform_later }
        BasicJob.set(wait_until: 1.minute.ago).perform_later
        BasicJob.set(queue: :mailer).perform_later
        ::GoodJob::Setting.pause(queue: "default")

        assert_equal 0, HireFire::Macro::GoodJob.job_queue_size(:default)
        assert_equal 0, HireFire::Macro::GoodJob.job_queue_size(:default, skip_working: true)
        assert_equal 0.0, HireFire::Macro::GoodJob.job_queue_latency(:default)
        assert_equal 1, HireFire::Macro::GoodJob.job_queue_size(:mailer)
        assert_equal 1, HireFire::Macro::GoodJob.job_queue_size(:default, :mailer)
        assert_equal 1, HireFire::Macro::GoodJob.job_queue_size
      end
    end

    def test_a_paused_queue_still_counts_its_running_jobs
      with_pauses do
        mark_running(BasicJob.perform_later.job_id, at: 1.minute.ago)
        BasicJob.perform_later
        ::GoodJob::Setting.pause(queue: "default")

        assert_equal 1, HireFire::Macro::GoodJob.job_queue_size(:default)
        assert_equal 1, HireFire::Macro::GoodJob.job_queue_working(:default)
        assert_equal 0, HireFire::Macro::GoodJob.job_queue_size(:default, skip_working: true)
        assert_equal 1, HireFire::Macro::GoodJob.job_queue_size
      end
    end

    def test_a_job_whose_worker_died_leaves_with_the_pause
      with_pauses do
        job_id = Timecop.freeze(5.minutes.ago) { BasicJob.perform_later.job_id }
        mark_started(job_id, at: 4.minutes.ago)
        ::GoodJob::Setting.pause(queue: "default")

        assert_equal 0, HireFire::Macro::GoodJob.job_queue_size
        assert_equal 0, HireFire::Macro::GoodJob.job_queue_size(skip_working: true)
        assert_equal 0, HireFire::Macro::GoodJob.job_queue_working
        assert_equal 0.0, HireFire::Macro::GoodJob.job_queue_latency
      end
    end

    def test_a_paused_job_class_or_label_leaves_its_waiting_jobs_out
      with_pauses do
        Timecop.freeze(3.minutes.ago) { BasicJob.perform_later }
        other_id = Timecop.freeze(1.minute.ago) { BasicJob.perform_later.job_id }
        labeled_id = Timecop.freeze(2.minutes.ago) { BasicJob.perform_later.job_id }
        running_id = BasicJob.perform_later.job_id
        good_job_class.where(active_job_id: other_id).update_all(job_class: "OtherJob")
        good_job_class.where(active_job_id: labeled_id).update_all(labels: ["reports"])
        mark_running(running_id, at: 1.minute.ago)

        ::GoodJob::Setting.pause(job_class: "BasicJob")
        assert_equal 2, HireFire::Macro::GoodJob.job_queue_size
        assert_equal 1, HireFire::Macro::GoodJob.job_queue_size(skip_working: true)
        assert_equal 1, HireFire::Macro::GoodJob.job_queue_working
        assert_in_delta 60, HireFire::Macro::GoodJob.job_queue_latency, LATENCY_DELTA

        ::GoodJob::Setting.unpause(job_class: "BasicJob")
        ::GoodJob::Setting.pause(label: "reports")
        assert_equal 3, HireFire::Macro::GoodJob.job_queue_size
        assert_equal 2, HireFire::Macro::GoodJob.job_queue_size(skip_working: true)
        assert_in_delta 180, HireFire::Macro::GoodJob.job_queue_latency, LATENCY_DELTA
      end
    end

    def test_a_job_whose_worker_died_counts_in_a_queue_next_to_a_paused_one
      with_pauses do
        mark_started(BasicJob.perform_later.job_id, at: 1.minute.ago)
        BasicJob.set(queue: :mailer).perform_later
        ::GoodJob::Setting.pause(queue: "mailer")

        assert_equal 1, HireFire::Macro::GoodJob.job_queue_size
        assert_equal 1, HireFire::Macro::GoodJob.job_queue_size(:default)
        assert_equal 0, HireFire::Macro::GoodJob.job_queue_working
      end
    end

    def test_a_new_round_reads_the_pauses_again
      with_pauses do
        BasicJob.perform_later
        BasicJob.set(queue: :mailer).perform_later

        HireFire::Macro::GoodJob.before_sample_job_queues
        assert_equal 2, HireFire::Macro::GoodJob.job_queue_size
        ::GoodJob::Setting.pause(queue: "mailer")
        HireFire::Macro::GoodJob.after_sample_job_queues

        HireFire::Macro::GoodJob.before_sample_job_queues
        assert_equal 1, HireFire::Macro::GoodJob.job_queue_size
        ::GoodJob::Setting.unpause(queue: "mailer")
        HireFire::Macro::GoodJob.after_sample_job_queues

        HireFire::Macro::GoodJob.before_sample_job_queues
        assert_equal 2, HireFire::Macro::GoodJob.job_queue_size
        HireFire::Macro::GoodJob.after_sample_job_queues
      end
    end

    def test_a_fork_reset_ends_the_round_the_child_inherited
      with_pauses do
        BasicJob.perform_later
        BasicJob.set(queue: :mailer).perform_later
        HireFire::Macro::GoodJob.before_sample_job_queues
        assert_equal 2, HireFire::Macro::GoodJob.job_queue_size

        HireFire::Macro::GoodJob.reinit_after_fork
        ::GoodJob::Setting.pause(queue: "mailer")

        assert_equal 1, HireFire::Macro::GoodJob.job_queue_size
      end
    end

    def test_an_unpaused_queue_counts_its_waiting_jobs_again
      with_pauses do
        Timecop.freeze(1.minute.ago) { BasicJob.perform_later }
        ::GoodJob::Setting.pause(queue: "default")
        assert_equal 0, HireFire::Macro::GoodJob.job_queue_size

        ::GoodJob::Setting.unpause(queue: "default")
        assert_equal 1, HireFire::Macro::GoodJob.job_queue_size
        assert_in_delta 60, HireFire::Macro::GoodJob.job_queue_latency, LATENCY_DELTA
      end
    end

    def test_pauses_are_left_alone_without_enable_pauses
      BasicJob.perform_later
      ::GoodJob::Setting.pause(queue: "default")

      reads = settings_reads { assert_equal 1, HireFire::Macro::GoodJob.job_queue_size }
      assert_equal 0, reads
    end

    def test_the_pauses_are_read_once_in_a_round_and_on_every_call_outside_one
      with_pauses do
        BasicJob.perform_later
        BasicJob.set(queue: :mailer).perform_later

        reads = settings_reads(PAUSE_READ) do
          HireFire::Macro::GoodJob.before_sample_job_queues
          assert_equal 2, HireFire::Macro::GoodJob.job_queue_size
          assert_equal 1, HireFire::Macro::GoodJob.job_queue_size(:mailer)
          HireFire::Macro::GoodJob.job_queue_latency(:mailer)
          HireFire::Macro::GoodJob.after_sample_job_queues
        end
        assert_equal 1, reads

        ::GoodJob::Setting.pause(queue: "mailer")

        reads = settings_reads(PAUSE_READ) do
          HireFire::Macro::GoodJob.before_sample_job_queues
          assert_equal 1, HireFire::Macro::GoodJob.job_queue_size
          assert_equal 0, HireFire::Macro::GoodJob.job_queue_size(:mailer)
          assert_equal 0.0, HireFire::Macro::GoodJob.job_queue_latency(:mailer)
          HireFire::Macro::GoodJob.after_sample_job_queues
        end
        assert_equal 1, reads

        reads = settings_reads(PAUSE_READ) do
          HireFire::Macro::GoodJob.job_queue_size
          HireFire::Macro::GoodJob.job_queue_latency
        end
        assert_equal 2, reads
      end
    end

    def test_plan_execute_on_a_paused_queue_records_its_running_jobs_alone
      with_pauses do
        buffer = HireFire.configuration.buffer
        mark_running(BasicJob.perform_later.job_id, at: 1.minute.ago)
        BasicJob.perform_later
        ::GoodJob::Setting.pause(queue: "default")

        sample_plan("name" => "worker", "adapter" => "good_job", "strategy" => "jqs", "queues" => ["default"], "options" => {})
        flushed = buffer.flush
        assert_equal 1, flushed.dig("worker", "jqs")&.values&.last
        assert_nil flushed.dig("worker", "wrk")

        sample_plan("name" => "worker", "adapter" => "good_job", "strategy" => "jqs", "queues" => ["default"], "options" => {"skip_working" => true})
        flushed = buffer.flush
        assert_equal 0, flushed.dig("worker", "jqs")&.values&.last
        assert_equal 1, flushed.dig("worker", "wrk")&.values&.last
      end
    end

    def test_paused_cache_does_not_leak_nil_when_a_round_ends_concurrently
      with_pauses do
        BasicJob.perform_later
        BasicJob.set(queue: :mailer).perform_later

        round1 = HireFire::Macro::GoodJob.before_sample_job_queues
        round2 = HireFire::Macro::GoodJob.before_sample_job_queues
        assert_equal 2, HireFire::Macro::GoodJob.job_queue_size

        HireFire::Macro::GoodJob.after_sample_job_queues(round1)
        ::GoodJob::Setting.pause(queue: "mailer")
        reads = settings_reads(PAUSE_READ) { assert_equal 2, HireFire::Macro::GoodJob.job_queue_size }
        assert_equal 0, reads
        HireFire::Macro::GoodJob.after_sample_job_queues(round2)

        ::GoodJob::Setting.unpause(queue: "mailer")
        in_read = Queue.new
        release_read = Queue.new
        original_paused = ::GoodJob::Setting.method(:paused)
        intercepted = false
        ::GoodJob::Setting.define_singleton_method(:paused) do |*args|
          result = original_paused.call(*args)
          unless intercepted
            intercepted = true
            in_read << true
            release_read.pop
          end
          result
        end

        first_round = HireFire::Macro::GoodJob.before_sample_job_queues
        racer = Thread.new { HireFire::Macro::GoodJob.job_queue_size }
        Timeout.timeout(5) { in_read.pop }

        HireFire::Macro::GoodJob.after_sample_job_queues(first_round)
        ::GoodJob::Setting.pause(queue: "mailer")
        second_round = HireFire::Macro::GoodJob.before_sample_job_queues

        release_read << true
        assert_equal 2, racer.value

        assert_equal 1, HireFire::Macro::GoodJob.job_queue_size
      ensure
        release_read << true if release_read
        racer&.join(5)
        ::GoodJob::Setting.define_singleton_method(:paused, original_paused) if original_paused
        HireFire::Macro::GoodJob.after_sample_job_queues(second_round) if second_round
      end
    end
  end

  private

  def with_pauses
    Rails.application.config.good_job.enable_pauses = true
    yield
  ensure
    Rails.application.config.good_job.delete(:enable_pauses)
    HireFire::Macro::GoodJob.reinit_after_fork
  end

  def insert_pauses(pauses)
    ::GoodJob::Setting.create!(key: "pauses", value: {"queues" => [], "job_classes" => [], "labels" => []}.merge(pauses))
  end

  def settings_reads(sql = /good_job_settings/, &block)
    capture_sql(&block).count { |statement| statement.match?(sql) }
  end

  def mark_started(job_id, at:)
    good_job_class.where(active_job_id: job_id).update_all(
      performed_at: at,
      finished_at: nil
    )
  end

  def mark_running(job_id, at:)
    mark_started(job_id, at: at)
    good_job_class.find_by!(active_job_id: job_id).advisory_lock!
  end

  def mark_finished_before_perform(job_id, finished_at:, scheduled_at:)
    attrs = {
      performed_at: nil,
      finished_at: finished_at,
      scheduled_at: scheduled_at
    }
    attrs[:error_event] = nil if error_event_supported?
    good_job_class.where(active_job_id: job_id).update_all(attrs)
  end

  def mark_discarded(job_id, at:)
    good_job_class.where(active_job_id: job_id).update_all(
      performed_at: nil,
      scheduled_at: at,
      finished_at: nil,
      error_event: DISCARDED_ENUM
    )
  end

  def good_job_class
    (::GoodJob::VERSION.to_i >= 4) ? ::GoodJob::Job : ::GoodJob::Execution
  end

  def error_event_supported?
    good_job_class.column_names.include?("error_event")
  end

  def prepare_database
    prepare_active_record_database
    good_job_class.delete_all
    ::GoodJob::Setting.delete_all
  end
end
