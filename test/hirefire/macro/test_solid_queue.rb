# frozen_string_literal: true

require "test_helper"
require "support/active_record_database"
require "support/own_pool"
require "solid_queue/version"

major_version = Gem::Version.new(::SolidQueue::VERSION).segments[0]
require_relative "../../env/rails_solid_queue_#{major_version}/config/environment"

class HireFire::Macro::SolidQueueTest < Minitest::Test
  include ActiveRecordDatabase
  include OwnPool

  LATENCY_DELTA = 2
  PAUSE_READ = /\ASELECT "solid_queue_pauses"\."queue_name" FROM/

  def setup
    super
    prepare_database
    SolidQueue.logger = Logger.new(File::NULL)
  end

  def teardown
    HireFire::Macro::SolidQueue.reinit_after_fork
    super
  end

  def test_library_loaded_is_true_when_solid_queue_gem_is_loaded
    assert HireFire::Macro::SolidQueue.library_loaded?
    assert HireFire::Plan.any_library_loaded?
  end

  def test_job_queue_latency_without_jobs
    latency = HireFire::Macro::SolidQueue.job_queue_latency(:default)
    assert_float_seconds latency
    assert_equal 0, latency
  end

  def test_job_queue_latency_clamps_future_created_at_to_zero
    BasicJob.perform_later
    ::SolidQueue::ReadyExecution.where(queue_name: "default").update_all(created_at: 1.minute.from_now)
    assert_equal 0.0, HireFire::Macro::SolidQueue.job_queue_latency(:default)
  end

  def test_the_paused_queues_are_read_once_in_a_round_and_on_every_call_outside_one
    BasicJob.perform_later
    BasicJob.set(queue: :mailer).perform_later

    in_round = capture_sql do
      HireFire::Macro::SolidQueue.before_sample_job_queues
      assert_equal 2, HireFire::Macro::SolidQueue.job_queue_size
      pause_queue("mailer")
      assert_equal 2, HireFire::Macro::SolidQueue.job_queue_size
      assert_equal 1, HireFire::Macro::SolidQueue.job_queue_size(:mailer)
      HireFire::Macro::SolidQueue.after_sample_job_queues
    end
    assert_equal 1, in_round.count { |sql| sql.match?(PAUSE_READ) }

    outside_round = capture_sql do
      assert_equal 1, HireFire::Macro::SolidQueue.job_queue_size
      assert_equal 0, HireFire::Macro::SolidQueue.job_queue_size(:mailer)
    end
    assert_equal 2, outside_round.count { |sql| sql.match?(PAUSE_READ) }
  end

  def test_a_new_round_reads_the_paused_queues_again
    BasicJob.perform_later
    BasicJob.set(queue: :mailer).perform_later

    HireFire::Macro::SolidQueue.before_sample_job_queues
    assert_equal 2, HireFire::Macro::SolidQueue.job_queue_size
    pause_queue("mailer")
    HireFire::Macro::SolidQueue.before_sample_job_queues

    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_size
  end

  def test_stale_round_token_and_inflight_read_cannot_clobber_a_newer_round
    BasicJob.perform_later
    BasicJob.set(queue: :mailer).perform_later

    round1 = HireFire::Macro::SolidQueue.before_sample_job_queues
    round2 = HireFire::Macro::SolidQueue.before_sample_job_queues
    assert_equal 2, HireFire::Macro::SolidQueue.job_queue_size

    HireFire::Macro::SolidQueue.after_sample_job_queues(round1)
    pause_queue("mailer")
    reads = capture_sql { assert_equal 2, HireFire::Macro::SolidQueue.job_queue_size }
    assert_equal 0, reads.count { |sql| sql.match?(PAUSE_READ) }
    HireFire::Macro::SolidQueue.after_sample_job_queues(round2)

    resume_queue("mailer")
    in_pluck = Queue.new
    release_pluck = Queue.new
    original_pluck = ::SolidQueue::Pause.method(:pluck)
    intercepted = false
    ::SolidQueue::Pause.define_singleton_method(:pluck) do |*args|
      result = original_pluck.call(*args)
      unless intercepted
        intercepted = true
        in_pluck << true
        release_pluck.pop
      end
      result
    end

    first_round = HireFire::Macro::SolidQueue.before_sample_job_queues
    racer = Thread.new { HireFire::Macro::SolidQueue.job_queue_size }
    Timeout.timeout(5) { in_pluck.pop }

    HireFire::Macro::SolidQueue.after_sample_job_queues(first_round)
    pause_queue("mailer")
    second_round = HireFire::Macro::SolidQueue.before_sample_job_queues

    release_pluck << true
    assert_equal 2, racer.value

    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_size
  ensure
    release_pluck << true if release_pluck
    racer&.join(5)
    ::SolidQueue::Pause.singleton_class.send(:remove_method, :pluck) if ::SolidQueue::Pause.singleton_class.method_defined?(:pluck, false)
    HireFire::Macro::SolidQueue.after_sample_job_queues(second_round) if second_round
  end

  def test_the_first_job_of_a_queue_without_rows_is_counted_at_once
    BasicJob.perform_later
    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_size
    assert_equal 0, HireFire::Macro::SolidQueue.job_queue_size(:"mail*")

    BasicJob.set(queue: :mailer).perform_later
    BasicJob.set(queue: :mailer, wait: 1.minute).perform_later
    insert_claimed_job(BasicJob, queue: :reports)

    assert_equal 3, HireFire::Macro::SolidQueue.job_queue_size
    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_size(:"mail*")
    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_working
    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_working(:"rep*")
  end

  def test_a_sample_reads_no_queue_names_from_the_jobs
    BasicJob.perform_later
    insert_claimed_job(BasicJob, queue: :mailer)
    ::SolidQueue::Queue.expects(:all).never
    statements = capture_sql do
      assert_equal 2, HireFire::Macro::SolidQueue.job_queue_size
      assert_equal 1, HireFire::Macro::SolidQueue.job_queue_size(:"mail*")
      assert_operator HireFire::Macro::SolidQueue.job_queue_latency, :>=, 0
      assert_equal 1, HireFire::Macro::SolidQueue.job_queue_working(:"mail*")
    end

    assert_empty statements.select { |sql| sql.include?("DISTINCT") }
  end

  def test_a_wildcard_matches_the_characters_of_its_prefix_as_they_are
    BasicJob.set(queue: :mail_x).perform_later
    BasicJob.set(queue: :mailXx).perform_later
    BasicJob.set(queue: :"mail%x").perform_later
    BasicJob.set(queue: :"mail!x").perform_later
    BasicJob.set(queue: :Mail_y).perform_later
    BasicJob.set(queue: :émail).perform_later
    insert_claimed_job(BasicJob, queue: :mailXy)

    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_size(:"mail_*")
    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_size(:"mail%*")
    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_size(:"mail!*")
    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_size(:"émai*")
    assert_equal 0, HireFire::Macro::SolidQueue.job_queue_size(:"Mail_x*")
    assert_equal 7, HireFire::Macro::SolidQueue.job_queue_size(:*)
    assert_equal 0, HireFire::Macro::SolidQueue.job_queue_working(:"mail_*")
    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_working(:"mailX*")
  end

  def test_bare_wildcard_skips_substr_and_claimed_join
    Timecop.freeze(1.minute.ago) { BasicJob.perform_later }
    BasicJob.set(queue: :mailer).perform_later
    pause_queue(:mailer)
    insert_claimed_job(BasicJob, queue: :reports)

    statements = capture_sql do
      assert_equal 2, HireFire::Macro::SolidQueue.job_queue_size(:*)
      assert_equal 2, HireFire::Macro::SolidQueue.job_queue_size(:default, :*)
      assert_in_delta 60, HireFire::Macro::SolidQueue.job_queue_latency(:*), LATENCY_DELTA
    end
    assert_empty statements.grep(/SUBSTR/i)

    working_sql = capture_sql do
      assert_equal 1, HireFire::Macro::SolidQueue.job_queue_working(:*)
    end
    assert_empty working_sql.grep(/SUBSTR|JOIN/i)
  end

  def test_a_fork_reset_ends_the_round_the_child_inherited
    BasicJob.perform_later
    BasicJob.set(queue: :mailer).perform_later
    HireFire::Macro::SolidQueue.before_sample_job_queues
    assert_equal 2, HireFire::Macro::SolidQueue.job_queue_size

    HireFire::Macro::SolidQueue.reinit_after_fork
    pause_queue("mailer")

    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_size
  end

  def test_a_sample_leaves_the_primary_pool_alone_when_the_jobs_have_their_own_pool
    checkouts = primary_checkouts_while_on_its_own_pool(SolidQueue::Record) do
      HireFire::Macro::SolidQueue.job_queue_size
      HireFire::Macro::SolidQueue.job_queue_size(skip_working: true)
      HireFire::Macro::SolidQueue.job_queue_latency
      HireFire::Macro::SolidQueue.job_queue_working
    end

    assert_equal 0, checkouts
  end

  def test_job_queue_latency_with_jobs
    BasicJob.perform_later
    Timecop.freeze(1.minute.ago) { BasicJob.set(queue: :mailer).perform_later }
    assert_in_delta 0, HireFire::Macro::SolidQueue.job_queue_latency(:default), LATENCY_DELTA
    latency = HireFire::Macro::SolidQueue.job_queue_latency(:default, :mailer)
    assert_float_seconds latency
    assert_in_delta 60, latency, LATENCY_DELTA
  end

  def test_job_queue_latency_with_scheduled_job
    Timecop.freeze(1.minute.ago) do
      BasicJob.set(wait_until: 2.minutes.from_now).perform_later
      BasicJob.set(queue: :mailer, wait_until: 1.second.from_now).perform_later
    end
    assert_equal 0.0, HireFire::Macro::SolidQueue.job_queue_latency(:default)
    assert_in_delta 60, HireFire::Macro::SolidQueue.job_queue_latency(:mailer), LATENCY_DELTA
  end

  def test_job_queue_latency_with_finished_jobs
    Timecop.freeze(1.minute.ago) { insert_finished_job(BasicJob) }
    assert_equal 0.0, HireFire::Macro::SolidQueue.job_queue_latency(:default)
  end

  def test_job_queue_latency_with_blocked_jobs
    insert_blocked_job(BlockedJob)
    Timecop.freeze(5.seconds.ago) do
      insert_blocked_job(BlockedJob, queue: :mailer)
    end
    Timecop.freeze(5.seconds.from_now) do
      assert_equal 0.0, HireFire::Macro::SolidQueue.job_queue_latency
      assert_equal 0.0, HireFire::Macro::SolidQueue.job_queue_latency(:default)
      assert_equal 0.0, HireFire::Macro::SolidQueue.job_queue_latency(:default, :mailer)
    end
    Timecop.freeze(30.seconds.from_now) do
      assert_equal 0.0, HireFire::Macro::SolidQueue.job_queue_latency
      assert_equal 0.0, HireFire::Macro::SolidQueue.job_queue_latency(:default)
      assert_equal 0.0, HireFire::Macro::SolidQueue.job_queue_latency(:default, :mailer)
    end
  end

  def test_job_queue_latency_with_claimed_jobs
    Timecop.freeze(1.minute.ago) { insert_claimed_job(BasicJob) }
    assert_equal 0.0, HireFire::Macro::SolidQueue.job_queue_latency(:default)
  end

  def test_job_queue_latency_ignores_claimed_and_blocked_when_ready_exists
    Timecop.freeze(2.minutes.ago) { insert_claimed_job(BasicJob) }
    Timecop.freeze(3.minutes.ago) { insert_blocked_job(BlockedJob, queue: :mailer) }
    Timecop.freeze(1.minute.ago) { BasicJob.set(queue: :other).perform_later }
    Timecop.freeze(4.minutes.ago) do
      BasicJob.set(queue: :mailer_notification, wait_until: 1.second.from_now).perform_later
    end

    assert_in_delta 240, HireFire::Macro::SolidQueue.job_queue_latency, LATENCY_DELTA
    assert_equal 0.0, HireFire::Macro::SolidQueue.job_queue_latency(:default)
    assert_equal 0.0, HireFire::Macro::SolidQueue.job_queue_latency(:mailer)
    assert_in_delta 60, HireFire::Macro::SolidQueue.job_queue_latency(:other), LATENCY_DELTA
    assert_in_delta 240, HireFire::Macro::SolidQueue.job_queue_latency(:mailer_notification), LATENCY_DELTA
  end

  def test_job_queue_latency_with_paused_queues
    Timecop.freeze(1.minute.ago) { BasicJob.perform_later }
    Timecop.freeze(2.minutes.ago) { BasicJob.set(queue: :mailer).perform_later }
    Timecop.freeze(3.minutes.ago) do
      BasicJob.set(queue: :mailer, wait_until: 1.minute.from_now).perform_later
    end

    assert_equal 1, ::SolidQueue::ScheduledExecution.due.count
    assert_in_delta 120, HireFire::Macro::SolidQueue.job_queue_latency, LATENCY_DELTA

    pause_queue(:mailer)
    assert_in_delta 60, HireFire::Macro::SolidQueue.job_queue_latency, LATENCY_DELTA
    assert_equal 0.0, HireFire::Macro::SolidQueue.job_queue_latency(:mailer)

    resume_queue(:mailer)
    assert_in_delta 120, HireFire::Macro::SolidQueue.job_queue_latency, LATENCY_DELTA
  end

  def test_job_queue_latency_with_wildcard_queues
    Timecop.freeze(1.minute.ago) { BasicJob.set(queue: :mailer_notification).perform_later }
    Timecop.freeze(2.minutes.ago) { BasicJob.set(queue: :mailer_newsletter).perform_later }
    Timecop.freeze(30.seconds.ago) { BasicJob.set(queue: :other).perform_later }

    assert_in_delta 120, HireFire::Macro::SolidQueue.job_queue_latency(:"mailer_*"), LATENCY_DELTA
  end

  def test_job_queue_size_without_jobs
    size = HireFire::Macro::SolidQueue.job_queue_size
    assert_integer_count size
    assert_equal 0, size
    assert_equal 0, HireFire::Macro::SolidQueue.job_queue_size(:default)
    assert_equal 0, HireFire::Macro::SolidQueue.job_queue_size(:default, :mailer)
  end

  def test_job_queue_size_with_jobs
    BasicJob.perform_later
    BasicJob.set(queue: :mailer).perform_later
    BasicJob.set(queue: :mailer_notification).perform_later
    BasicJob.set(queue: :mailer_newsletter).perform_later
    size = HireFire::Macro::SolidQueue.job_queue_size
    assert_integer_count size
    assert_equal 4, size
    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_size(:default)
    assert_equal 2, HireFire::Macro::SolidQueue.job_queue_size(:default, :mailer)
    assert_equal 3, HireFire::Macro::SolidQueue.job_queue_size(:"mailer*")
    assert_equal 2, HireFire::Macro::SolidQueue.job_queue_size(:"mailer_*")
  end

  def test_job_queue_size_with_paused_queues
    BasicJob.perform_later
    BasicJob.set(queue: :mailer).perform_later
    pause_queue(:default)
    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_size
    assert_equal 0, HireFire::Macro::SolidQueue.job_queue_size(:default)
    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_size(:default, :mailer)
    pause_queue(:mailer)
    assert_equal 0, HireFire::Macro::SolidQueue.job_queue_size
    assert_equal 0, HireFire::Macro::SolidQueue.job_queue_size(:default)
    assert_equal 0, HireFire::Macro::SolidQueue.job_queue_size(:default, :mailer)
    resume_queue(:default)
    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_size
    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_size(:default)
    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_size(:default, :mailer)
  end

  def test_job_queue_size_with_scheduled_jobs
    Timecop.freeze(2.minutes.ago) do
      BasicJob.set(wait_until: 1.minute.from_now).perform_later
      BasicJob.set(queue: :mailer, wait_until: 1.minute.from_now).perform_later
    end
    BasicJob.set(wait_until: 1.minute.from_now).perform_later
    BasicJob.set(queue: :mailer, wait_until: 1.minute.from_now).perform_later

    assert_equal 4, ::SolidQueue::ScheduledExecution.count
    assert_equal 2, ::SolidQueue::ScheduledExecution.due.count
    assert_equal 0, ::SolidQueue::ReadyExecution.count
    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_size(:default)
    assert_equal 2, HireFire::Macro::SolidQueue.job_queue_size(:default, :mailer)
  end

  def test_job_queue_size_counts_scheduled_jobs_that_became_due_in_their_own_queue
    Timecop.freeze(5.minutes.ago) do
      BasicJob.set(wait_until: 3.minutes.from_now).perform_later
      2.times { BasicJob.set(queue: :mailer, wait_until: 2.minutes.from_now).perform_later }
    end
    BasicJob.perform_later

    assert_equal 3, ::SolidQueue::ScheduledExecution.count
    assert_equal 2, HireFire::Macro::SolidQueue.job_queue_size(:default)
    assert_equal 2, HireFire::Macro::SolidQueue.job_queue_size(:mailer)
    assert_equal 4, HireFire::Macro::SolidQueue.job_queue_size
    assert_in_delta 180, HireFire::Macro::SolidQueue.job_queue_latency(:mailer), LATENCY_DELTA
    assert_in_delta 120, HireFire::Macro::SolidQueue.job_queue_latency(:default), LATENCY_DELTA
  end

  def test_a_queue_name_without_a_wildcard_is_matched_exactly
    BasicJob.set(queue: :mail).perform_later
    2.times { BasicJob.set(queue: :mailer).perform_later }

    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_size(:mail)
    assert_equal 2, HireFire::Macro::SolidQueue.job_queue_size(:mailer)
    assert_equal 3, HireFire::Macro::SolidQueue.job_queue_size(:"mail*")
  end

  def test_job_queue_size_with_finished_jobs
    insert_finished_job(BasicJob)
    insert_finished_job(BasicJob, queue: :mailer)
    assert_equal 0, HireFire::Macro::SolidQueue.job_queue_size
    assert_equal 0, HireFire::Macro::SolidQueue.job_queue_size(:default)
    assert_equal 0, HireFire::Macro::SolidQueue.job_queue_size(:default, :mailer)
  end

  def test_job_queue_size_with_blocked_jobs
    insert_blocked_job(BlockedJob)
    insert_blocked_job(BlockedJob, queue: :mailer)
    assert_equal 0, HireFire::Macro::SolidQueue.job_queue_size
    assert_equal 0, HireFire::Macro::SolidQueue.job_queue_size(:default)
    assert_equal 0, HireFire::Macro::SolidQueue.job_queue_size(:default, :mailer)
    Timecop.freeze(15.seconds.from_now) do
      assert_equal 0, HireFire::Macro::SolidQueue.job_queue_size
      assert_equal 0, HireFire::Macro::SolidQueue.job_queue_size(:default)
      assert_equal 0, HireFire::Macro::SolidQueue.job_queue_size(:default, :mailer)
    end
  end

  def test_job_queue_size_with_mixed_literal_and_wildcard_queues
    BasicJob.perform_later
    BasicJob.set(queue: :mailer_notification).perform_later
    BasicJob.set(queue: :mailer_newsletter).perform_later
    BasicJob.set(queue: :other).perform_later

    assert_equal 3, HireFire::Macro::SolidQueue.job_queue_size(:default, :"mailer_*")
  end

  def test_job_queue_size_counts_claimed_jobs_by_default
    insert_claimed_job(BasicJob)
    insert_claimed_job(BasicJob, queue: :mailer)
    assert_equal 2, HireFire::Macro::SolidQueue.job_queue_size
    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_size(:default)
    assert_equal 2, HireFire::Macro::SolidQueue.job_queue_size(:default, :mailer)
    assert_equal 2, HireFire::Macro::SolidQueue.job_queue_size(skip_working: false)
    assert_equal 2, HireFire::Macro::SolidQueue.job_queue_size(skip_working: nil)
  end

  def test_job_queue_size_skip_working_leaves_claimed_jobs_out
    insert_claimed_job(BasicJob)
    insert_claimed_job(BasicJob, queue: :mailer)
    assert_equal 0, HireFire::Macro::SolidQueue.job_queue_size(skip_working: true)
    assert_equal 0, HireFire::Macro::SolidQueue.job_queue_size(:default, skip_working: true)
    assert_equal 0, HireFire::Macro::SolidQueue.job_queue_size(:default, :mailer, skip_working: true)
  end

  def test_job_queue_size_with_ready_due_future_claimed_and_blocked_jobs
    BasicJob.perform_later
    BasicJob.set(queue: :mailer).perform_later
    Timecop.freeze(2.minutes.ago) { BasicJob.set(wait_until: 1.minute.from_now).perform_later }
    BasicJob.set(wait_until: 1.minute.from_now).perform_later
    insert_claimed_job(BasicJob, queue: :other)
    insert_blocked_job(BlockedJob, queue: :mailer_notification)

    assert_equal 2, ::SolidQueue::ScheduledExecution.count
    assert_equal 1, ::SolidQueue::ScheduledExecution.due.count
    assert_equal 4, HireFire::Macro::SolidQueue.job_queue_size
    assert_equal 2, HireFire::Macro::SolidQueue.job_queue_size(:default)
    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_size(:mailer)
    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_size(:other)
    assert_equal 0, HireFire::Macro::SolidQueue.job_queue_size(:mailer_notification)

    assert_equal 3, HireFire::Macro::SolidQueue.job_queue_size(skip_working: true)
    assert_equal 2, HireFire::Macro::SolidQueue.job_queue_size(:default, skip_working: true)
    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_size(:mailer, skip_working: true)
    assert_equal 0, HireFire::Macro::SolidQueue.job_queue_size(:other, skip_working: true)
    assert_equal 0, HireFire::Macro::SolidQueue.job_queue_size(:mailer_notification, skip_working: true)
  end

  def test_job_queue_size_counts_the_claimed_jobs_of_a_paused_queue
    insert_claimed_job(BasicJob)
    insert_claimed_job(BasicJob, queue: :mailer)
    BasicJob.perform_later
    Timecop.freeze(2.minutes.ago) { BasicJob.set(wait_until: 1.minute.from_now).perform_later }
    pause_queue(:default)

    assert_equal 1, ::SolidQueue::ScheduledExecution.due.count
    assert_equal 2, HireFire::Macro::SolidQueue.job_queue_size
    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_size(:default)
    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_size(:mailer)
    assert_equal 2, HireFire::Macro::SolidQueue.job_queue_size(:default, :mailer)
    assert_equal 0.0, HireFire::Macro::SolidQueue.job_queue_latency(:default)
  end

  def test_a_paused_queue_named_by_a_wildcard_counts_its_claimed_jobs_alone
    insert_claimed_job(BasicJob, queue: :mailer_notification)
    BasicJob.set(queue: :mailer_notification).perform_later
    BasicJob.set(queue: :mailer_newsletter).perform_later
    pause_queue(:mailer_notification)

    assert_equal 2, HireFire::Macro::SolidQueue.job_queue_size(:"mailer_*")
    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_size(:"mailer_*", skip_working: true)
    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_working(:"mailer_*")
  end

  def test_job_queue_size_with_skip_working_reads_zero_for_a_paused_queue
    insert_claimed_job(BasicJob)
    BasicJob.perform_later
    BasicJob.set(queue: :mailer).perform_later
    pause_queue(:default)

    assert_equal 0, HireFire::Macro::SolidQueue.job_queue_size(:default, skip_working: true)
    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_size(skip_working: true)
  end

  def test_a_paused_queue_counts_its_waiting_jobs_again_once_resumed
    insert_claimed_job(BasicJob)
    BasicJob.perform_later
    Timecop.freeze(1.minute.ago) { BasicJob.perform_later }
    pause_queue(:default)

    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_size(:default)
    assert_equal 0, HireFire::Macro::SolidQueue.job_queue_latency(:default)

    resume_queue(:default)
    assert_equal 3, HireFire::Macro::SolidQueue.job_queue_size(:default)
    assert_in_delta 60, HireFire::Macro::SolidQueue.job_queue_latency(:default), LATENCY_DELTA
  end

  def test_job_queue_working_idle_is_zero
    working = HireFire::Macro::SolidQueue.job_queue_working
    assert_integer_count working
    assert_equal 0, working
    assert_equal 0, HireFire::Macro::SolidQueue.job_queue_working(:default)
  end

  def test_job_queue_working_counts_in_flight_and_filters_queues
    insert_claimed_job(BasicJob)
    insert_claimed_job(BasicJob, queue: :mailer)

    working = HireFire::Macro::SolidQueue.job_queue_working
    assert_integer_count working
    assert_equal 2, working
    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_working(:default)
    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_working(:mailer)
    assert_equal 0, HireFire::Macro::SolidQueue.job_queue_working(:critical)
    assert_equal 2, HireFire::Macro::SolidQueue.job_queue_working(:default, :mailer)
  end

  def test_job_queue_working_counts_the_claimed_jobs_of_a_paused_queue
    insert_claimed_job(BasicJob)
    insert_claimed_job(BasicJob, queue: :mailer)
    pause_queue(:default)

    assert_equal 2, HireFire::Macro::SolidQueue.job_queue_working
    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_working(:default)
    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_working(:mailer)
  end

  def test_job_queue_working_reads_no_paused_queues
    insert_claimed_job(BasicJob)
    pause_queue(:default)
    statements = capture_sql do
      assert_equal 1, HireFire::Macro::SolidQueue.job_queue_working(:default)
    end

    assert_equal 0, statements.count { |sql| sql.match?(PAUSE_READ) }
  end

  def test_job_queue_working_expands_wildcards
    insert_claimed_job(BasicJob, queue: :mailer)
    insert_claimed_job(BasicJob, queue: :mailer_notification)
    insert_claimed_job(BasicJob, queue: :critical)

    assert_equal 2, HireFire::Macro::SolidQueue.job_queue_working(:"mailer*")
    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_working(:"mailer_*")
  end

  def test_job_queue_working_excludes_ready_and_blocked
    BasicJob.perform_later
    insert_blocked_job(BlockedJob, queue: :mailer)
    insert_claimed_job(BasicJob, queue: :other)

    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_working
    assert_equal 0, HireFire::Macro::SolidQueue.job_queue_working(:default)
    assert_equal 0, HireFire::Macro::SolidQueue.job_queue_working(:mailer)
    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_working(:other)
    assert_equal 1, HireFire::Macro::SolidQueue.job_queue_size(:other)
    assert_equal 0, HireFire::Macro::SolidQueue.job_queue_size(:other, skip_working: true)
  end

  def test_plan_execute_on_a_paused_queue_records_its_running_jobs_alone
    buffer = HireFire.configuration.buffer

    insert_claimed_job(BasicJob)
    BasicJob.perform_later
    BasicJob.perform_later
    pause_queue(:default)

    sample_plan("name" => "worker", "adapter" => "solid_queue", "strategy" => "jqs", "queues" => ["default"], "options" => {})
    flushed = buffer.flush
    assert_equal 1, flushed.dig("worker", "jqs")&.values&.last
    assert_nil flushed.dig("worker", "wrk")

    sample_plan("name" => "worker", "adapter" => "solid_queue", "strategy" => "jqs", "queues" => ["default"], "options" => {"skip_working" => true})
    flushed = buffer.flush
    assert_equal 0, flushed.dig("worker", "jqs")&.values&.last
    assert_equal 1, flushed.dig("worker", "wrk")&.values&.last
  end

  private

  def prepare_database
    prepare_active_record_database
    SolidQueue::Job.delete_all
    SolidQueue::Pause.delete_all
    SolidQueue::Process.delete_all
    SolidQueue::Semaphore.delete_all
  end

  def pause_queue(queue_name)
    SolidQueue::Queue.new(queue_name).pause
  end

  def resume_queue(queue_name)
    SolidQueue::Queue.new(queue_name).resume
  end

  def insert_finished_job(job_class, **options)
    job_count = SolidQueue::Job.count
    ready_count = SolidQueue::ReadyExecution.count
    job = job_class.set(**options).perform_later
    SolidQueue::Job.transaction do
      SolidQueue::ReadyExecution.find_by(job_id: job.provider_job_id).destroy
      SolidQueue::Job.find(job.provider_job_id).update!(finished_at: Time.now)
    end
    assert_equal job_count + 1, SolidQueue::Job.count
    assert_equal ready_count, SolidQueue::ReadyExecution.count
  end

  def insert_claimed_job(job_class, **options)
    job_count = SolidQueue::Job.count
    claimed_count = SolidQueue::ClaimedExecution.count
    ready_count = SolidQueue::ReadyExecution.count
    job = job_class.set(**options).perform_later

    process = SolidQueue::Process.create!(
      pid: 1,
      kind: "Worker",
      last_heartbeat_at: Time.now,
      name: "test-worker-1"
    )

    SolidQueue::Job.transaction do
      SolidQueue::ReadyExecution.find_by(job_id: job.provider_job_id).destroy!
      SolidQueue::ClaimedExecution.create!(job_id: job.provider_job_id, process_id: process.id)
    end

    assert_equal job_count + 1, SolidQueue::Job.count
    assert_equal claimed_count + 1, SolidQueue::ClaimedExecution.count
    assert_equal ready_count, SolidQueue::ReadyExecution.count
  end

  def insert_blocked_job(job_class, **options)
    job_count = SolidQueue::Job.count
    blocked_count = SolidQueue::BlockedExecution.count
    ready_count = SolidQueue::ReadyExecution.count
    job = job_class.set(**options).perform_later
    SolidQueue::Job.transaction do
      SolidQueue::ReadyExecution.where(job_id: job.provider_job_id).destroy_all
      SolidQueue::BlockedExecution.where(job_id: job.provider_job_id).destroy_all
      SolidQueue::BlockedExecution.create!(
        job_id: job.provider_job_id,
        queue_name: job.queue_name,
        priority: job.priority,
        concurrency_key: job.concurrency_key,
        expires_at: BlockedJob::BLOCK_DURATION.from_now
      )
    end
    assert_equal job_count + 1, SolidQueue::Job.count
    assert_equal blocked_count + 1, SolidQueue::BlockedExecution.count
    assert_equal ready_count, SolidQueue::ReadyExecution.count
  end
end
