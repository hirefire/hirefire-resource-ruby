# frozen_string_literal: true

require "test_helper"

class HireFire::Source::CPUTest < Minitest::Test
  def test_first_sample_only_seeds_the_baseline
    HireFire::Source::CPU::Usage.stubs(:reading).returns([10.0, :cgroup_v2])
    HireFire::Source::CPU::Usage.stubs(:available_cpus).returns(1.0)

    collector = HireFire::Source::CPU.new("clock", buffer)
    Timecop.freeze(Time.at(1000)) { assert_nil collector.sample }
    assert_empty buffer.flush
  end

  def test_normalizes_rounds_clamps_and_buffers_percentage
    sample_pair([[10.0, :cgroup_v2], [10.5, :cgroup_v2]])
    assert_equal({1001 => 50.0}, buffer.flush.dig("clock", "cpu"))

    sample_pair([[0.0, :cgroup_v2], [1.0, :cgroup_v2]], cpus: 4.0, name: "worker")
    assert_equal({1001 => 25.0}, buffer.flush.dig("worker", "cpu"))

    sample_pair([[0.0, :cgroup_v2], [0.25, :cgroup_v2]], cpus: 0.5)
    assert_equal({1001 => 50.0}, buffer.flush.dig("clock", "cpu"))

    sample_pair([[0.0, :cgroup_v2], [1.0 / 3.0, :cgroup_v2]])
    assert_equal({1001 => 33.33}, buffer.flush.dig("clock", "cpu"))

    sample_pair([[0.0, :cgroup_v2], [0.01125, :cgroup_v2]])
    assert_equal({1001 => 1.13}, buffer.flush.dig("clock", "cpu"))

    sample_pair([[0.0, :cgroup_v2], [5.0, :cgroup_v2]])
    assert_equal({1001 => 100.0}, buffer.flush.dig("clock", "cpu"))

    sample_pair([[10.0, :cgroup_v2], [10.0, :cgroup_v2]])
    assert_equal({1001 => 0.0}, buffer.flush.dig("clock", "cpu"))

    sample_pair([[0.0, :cgroup_v2], [1.0, :cgroup_v2]], elapsed: 2)
    assert_equal({1002 => 50.0}, buffer.flush.dig("clock", "cpu"))
  end

  def test_negative_delta_source_change_and_initial_unavailability_reseed_baseline
    [
      [[10.0, :cgroup_v2], [5.0, :cgroup_v2], [5.5, :cgroup_v2]],
      [[10.0, :process], [11.0, :cgroup_v2], [11.5, :cgroup_v2]],
      [[nil, nil], [10.0, :cgroup_v2], [10.5, :cgroup_v2]]
    ].each do |readings|
      HireFire::Source::CPU::Usage.stubs(:reading).returns(*readings)
      HireFire::Source::CPU::Usage.stubs(:available_cpus).returns(1.0)
      collector = HireFire::Source::CPU.new("clock", buffer)

      Timecop.freeze(Time.at(1000)) { assert_nil collector.sample }
      Timecop.freeze(Time.at(1001)) { assert_nil collector.sample }
      Timecop.freeze(Time.at(1002)) { collector.sample }

      assert_equal({1002 => 50.0}, buffer.flush.dig("clock", "cpu"))
    end
  end

  def test_skips_when_usage_elapsed_or_available_cpus_invalid
    sample_pair([[nil, nil], [nil, nil]])
    assert_empty buffer.flush

    sample_pair([[10.0, :cgroup_v2], [10.5, :cgroup_v2]], elapsed: 0)
    assert_empty buffer.flush

    [nil, 0.0].each do |cpus|
      sample_pair([[0.0, :cgroup_v2], [1.0, :cgroup_v2]], cpus: cpus)
      assert_empty buffer.flush
    end
  end

  def test_elapsed_delta_uses_the_monotonic_clock_not_wall_time
    HireFire::Source::CPU::Usage.stubs(:reading).returns([10.0, :cgroup_v2], [10.5, :cgroup_v2])
    HireFire::Source::CPU::Usage.stubs(:available_cpus).returns(1.0)
    HireFire::Clock.stubs(:monotonic).returns(100.0, 101.0)

    collector = HireFire::Source::CPU.new("clock", buffer)
    Timecop.freeze(Time.at(1000)) do
      collector.sample
      collector.sample
    end

    assert_equal({1000 => 50.0}, buffer.flush.dig("clock", "cpu"))
  end

  private

  def buffer
    HireFire.configuration.buffer
  end

  def sample_pair(readings, cpus: 1.0, elapsed: 1, name: "clock")
    HireFire::Source::CPU::Usage.stubs(:reading).returns(*readings)
    HireFire::Source::CPU::Usage.stubs(:available_cpus).returns(cpus)
    collector = HireFire::Source::CPU.new(name, buffer)
    Timecop.freeze(Time.at(1000)) { assert_nil collector.sample }
    Timecop.freeze(Time.at(1000 + elapsed)) { collector.sample }
  end
end
