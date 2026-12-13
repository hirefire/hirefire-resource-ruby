# frozen_string_literal: true

require "test_helper"
require "timeout"

class HireFire::RequestsTest < Minitest::Test
  Requests = HireFire::Requests

  PumaConfig = Struct.new(:options)

  def setup
    super
    @requests = Requests.new
  end

  def test_a_single_threaded_server_has_one_slot
    assert_equal 1, Requests.capacity("rack.multithread" => false)
  end

  def test_puma_has_a_slot_for_each_of_its_threads
    env = {"rack.multithread" => true, "puma.config" => PumaConfig.new({max_threads: 5})}

    assert_equal 5, Requests.capacity(env)
  end

  def test_a_threaded_server_of_unknown_size_has_no_known_capacity
    assert_nil Requests.capacity("rack.multithread" => true)
    assert_nil Requests.capacity({})
    assert_nil Requests.capacity("rack.multithread" => true, "puma.config" => Object.new)
    assert_nil Requests.capacity("rack.multithread" => true, "puma.config" => PumaConfig.new({max_threads: 0}))
    assert_nil Requests.capacity("rack.multithread" => true, "puma.config" => PumaConfig.new({max_threads: "5"}))
    assert_nil Requests.capacity("rack.multithread" => true, "puma.config" => PumaConfig.new({max_threads: 2.5}))
  end

  def test_a_puma_configuration_that_raises_has_no_known_capacity
    config = Object.new
    def config.options = raise(ArgumentError)

    assert_nil Requests.capacity("rack.multithread" => true, "puma.config" => config)
  end

  def test_a_process_with_a_free_slot_is_open
    assert_nil @requests.open_until

    Timecop.freeze(Time.at(1000)) { 2.times { @requests.start(3) } }

    assert_nil @requests.open_until
  end

  def test_a_process_whose_every_slot_is_taken_is_open_until_its_last_start
    Timecop.freeze(Time.at(1000)) { @requests.start(2) }
    Timecop.freeze(Time.at(1003)) { @requests.start(2) }

    assert_equal 1003, @requests.open_until
  end

  def test_a_finish_frees_a_slot_and_the_next_start_takes_it
    Timecop.freeze(Time.at(1000)) { 2.times { @requests.start(2) } }
    Timecop.freeze(Time.at(1005)) { @requests.finish }

    assert_nil @requests.open_until

    Timecop.freeze(Time.at(1007)) { @requests.start(2) }

    assert_equal 1007, @requests.open_until
  end

  def test_a_process_of_unknown_capacity_is_always_open
    Timecop.freeze(Time.at(1000)) { @requests.start(nil) }

    assert_nil @requests.open_until
  end

  def test_a_process_that_ever_ran_more_requests_than_its_capacity_is_always_open
    Timecop.freeze(Time.at(1000)) { 2.times { @requests.start(1) } }
    Timecop.freeze(Time.at(1001)) { @requests.finish }

    assert_nil @requests.open_until

    Timecop.freeze(Time.at(1002)) { @requests.finish }
    Timecop.freeze(Time.at(1003)) { @requests.start(1) }

    assert_nil @requests.open_until
  end

  def test_a_finish_without_a_start_leaves_the_count_at_zero
    @requests.finish
    Timecop.freeze(Time.at(1000)) { @requests.start(1) }

    assert_equal 1000, @requests.open_until
  end

  def test_a_fork_reset_forgets_the_requests_of_the_parent
    Timecop.freeze(Time.at(1000)) { 2.times { @requests.start(2) } }

    @requests.reinit_after_fork

    assert_nil @requests.open_until
    Timecop.freeze(Time.at(1010)) { @requests.start(1) }
    assert_equal 1010, @requests.open_until
  end

  def test_a_fork_reset_works_while_another_thread_holds_the_lock
    locked = Queue.new
    release = Queue.new
    holder = Thread.new do
      @requests.instance_variable_get(:@mutex).synchronize do
        locked << true
        release.pop
      end
    end
    Timeout.timeout(5) { locked.pop }

    @requests.reinit_after_fork

    Timeout.timeout(5) do
      Timecop.freeze(Time.at(1000)) { @requests.start(1) }
      assert_equal 1000, @requests.open_until
    end
  ensure
    release << true
    holder&.join(1)
  end
end
