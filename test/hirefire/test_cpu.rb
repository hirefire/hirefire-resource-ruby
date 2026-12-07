# frozen_string_literal: true

require "test_helper"
require "tempfile"

class HireFire::Source::CPUTest < Minitest::Test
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
end

class HireFire::Source::CPU::UsageTest < Minitest::Test
  Usage = HireFire::Source::CPU::Usage

  def test_cgroup_v2_and_v1_usage_readings_and_fallthrough
    Usage.stubs(:read).with(Usage::CGROUP_V2_USAGE).returns("usage_usec 0\nuser_usec 0")
    assert_equal [0.0, :cgroup_v2], Usage.reading

    Usage.stubs(:read).with(Usage::CGROUP_V2_USAGE).returns("usage_usec 3000000\nuser_usec 1")
    assert_equal [3.0, :cgroup_v2], Usage.reading

    [nil, "usage_usec garbage", "usage_usec NaN", "usage_usec Infinity", "user_usec 1000000\nsystem_usec 500000"].each do |v2|
      Usage.stubs(:read).with(Usage::CGROUP_V2_USAGE).returns(v2)
      Usage.stubs(:read).with(Usage::CGROUP_V1_USAGE).returns("3000000000")
      assert_equal [3.0, :cgroup_v1], Usage.reading, v2.inspect
    end

    Usage.stubs(:read).with(Usage::CGROUP_V2_USAGE).returns(nil)
    Usage.stubs(:read).with(Usage::CGROUP_V1_USAGE).returns("0")
    assert_equal [0.0, :cgroup_v1], Usage.reading
  end

  def test_proc_and_process_clock_fallbacks_and_all_unavailable
    Usage.stubs(:read).with(Usage::CGROUP_V2_USAGE).returns(nil)
    Usage.stubs(:read).with(Usage::CGROUP_V1_USAGE).returns(nil)
    Dir.stubs(:glob).with(Usage::PROC_STAT_GLOB).returns(["/proc/1/stat", "/proc/2/stat", "/proc/3/stat"])
    Usage.stubs(:read).with("/proc/1/stat").returns("1 (ruby) S 0 1 1 0 -1 0 0 0 0 0 500 250 0 0 20 0 1 0 9 0 0")
    Usage.stubs(:read).with("/proc/2/stat").returns("2 (puma (worker)) S 1 1 1 0 -1 0 0 0 0 0 150 100 0 0 20 0 1 0 9 0 0")
    Usage.stubs(:read).with("/proc/3/stat").returns("3 garbled line without a comm paren")
    Usage.stubs(:clock_ticks).returns(100)
    assert_equal [10.0, :proc], Usage.reading

    Dir.stubs(:glob).with(Usage::PROC_STAT_GLOB).returns([])
    assert_nil Usage.proc_namespace_seconds
    seconds, source = Usage.reading
    assert_kind_of Float, seconds
    assert_equal :process, source

    Dir.stubs(:glob).with(Usage::PROC_STAT_GLOB).returns(["/proc/1/stat"])
    Usage.stubs(:read).with("/proc/1/stat").returns(nil)
    assert_nil Usage.proc_namespace_seconds

    Usage.stubs(:process_seconds).returns(nil)
    assert_equal [nil, nil], Usage.reading
  end

  def test_stat_ticks_parsing_and_rejection
    assert_equal 750, Usage.stat_ticks("4242 (rails (worker)) S 1 1 1 0 -1 0 0 0 0 0 500 250 0 0 20 0 1 0 100 0 0")
    assert_equal 5050, Usage.stat_ticks("7 (resque worker) S 1 1 1 0 -1 0 0 0 0 0 500 250 4000 300 20 0 1 0 100 0 0")
    assert_equal 750, Usage.stat_ticks("1 (ruby) S 0 1 1 0 -1 0 0 0 0 0 500 250 0 0")

    [
      "123 ruby S 0 1 1 0",
      "123 (ruby) S 0 1",
      "1 (ruby) S 0 1 1 0 -1 0 0 0 0 0 500",
      "1 (ruby) S 0 1 1 0 -1 0 0 0 0 0 500 250 4000",
      "1 (ruby) S 0 1 1 0 -1 0 0 0 0 0 abc 250 0 0 20 0 1 0 9 0 0",
      "1 (ruby) S 0 1 1 0 -1 0 0 0 0 0 500 def 0 0 20 0 1 0 9 0 0",
      "1 (ruby) S 0 1 1 0 -1 0 0 0 0 0 500 250 ghi 0 20 0 1 0 9 0 0",
      "1 (ruby) S 0 1 1 0 -1 0 0 0 0 0 500 250 0 jkl 20 0 1 0 9 0 0"
    ].each do |line|
      assert_nil Usage.stat_ticks(line), line
    end
  end

  def test_available_cpus_cgroup_v2_and_v1_quotas_and_invalid_fallthrough
    {"50000 100000" => 0.5, "1 2" => 0.5, "2 1" => 2.0}.each do |quota, expected|
      Usage.stubs(:read).with(Usage::CGROUP_V2_QUOTA).returns(quota)
      assert_in_delta expected, Usage.available_cpus, 0.0001, quota
    end

    ["max 100000", "abc 100000", "NaN 100000", "Infinity 100000", "0 100000", "50000 0", "50000"].each do |v2|
      Usage.stubs(:read).returns(nil)
      Usage.stubs(:read).with(Usage::CGROUP_V2_QUOTA).returns(v2)
      assert_equal Etc.nprocessors, Usage.available_cpus, v2
    end

    [["150000", "100000", 1.5], ["1", "2", 0.5], ["2", "1", 2.0]].each do |quota, period, expected|
      Usage.stubs(:read).returns(nil)
      Usage.stubs(:read).with(Usage::CGROUP_V1_QUOTA).returns(quota)
      Usage.stubs(:read).with(Usage::CGROUP_V1_PERIOD).returns(period)
      assert_in_delta expected, Usage.available_cpus, 0.0001
    end

    [["-1", "100000"], ["0", "100000"], ["150000", "0"], ["150000x", "100000"], ["150000", "NaN"]].each do |quota, period|
      Usage.stubs(:read).returns(nil)
      Usage.stubs(:read).with(Usage::CGROUP_V1_QUOTA).returns(quota)
      Usage.stubs(:read).with(Usage::CGROUP_V1_PERIOD).returns(period)
      assert_equal Etc.nprocessors, Usage.available_cpus, "#{quota}/#{period}"
    end
  end

  def test_heroku_and_render_entitlements_and_quota_precedence
    Usage.stubs(:read).returns(nil)
    Etc.stubs(:nprocessors).returns(3)

    ENV["DYNO"] = "worker.1"
    Usage.stubs(:read).with(Usage::CEDAR_MEMORY_LIMIT).returns("536870912")
    assert_equal 1.0, Usage.available_cpus
    Usage.stubs(:read).with(Usage::CEDAR_MEMORY_LIMIT).returns("1073741824")
    assert_equal 2.0, Usage.available_cpus
    Usage.stubs(:read).with(Usage::CEDAR_MEMORY_LIMIT).returns("2684354560")
    assert_equal 3, Usage.available_cpus
    Usage.stubs(:read).with(Usage::CEDAR_MEMORY_LIMIT).returns(nil)
    assert_equal 3, Usage.available_cpus

    Usage.stubs(:read).with(Usage::CGROUP_V2_QUOTA).returns("90000 100000")
    Usage.stubs(:read).with(Usage::CEDAR_MEMORY_LIMIT).returns("536870912")
    assert_in_delta 0.9, Usage.available_cpus, 0.0001

    Usage.stubs(:read).returns(nil)
    Usage.stubs(:read).with(Usage::CEDAR_MEMORY_LIMIT).returns("536870912")
    ENV["DYNO"] = " "
    assert_equal 3, Usage.available_cpus
    ENV.delete("DYNO")
    assert_equal 3, Usage.available_cpus

    ENV["RENDER_CPU_COUNT"] = "8"
    assert_equal 3, Usage.available_cpus
    ENV["RENDER"] = ""
    assert_equal 3, Usage.available_cpus

    ENV["RENDER"] = "true"
    ENV["RENDER_CPU_COUNT"] = "0.5"
    assert_in_delta 0.5, Usage.available_cpus, 0.0001
    [nil, "0", "nope", "Infinity", "NaN"].each do |val|
      ENV["RENDER_CPU_COUNT"] = val
      assert_equal 3, Usage.available_cpus, val.inspect
    end

    ENV["RENDER_CPU_COUNT"] = "8"
    Usage.stubs(:read).with(Usage::CGROUP_V2_QUOTA).returns("50000 100000")
    assert_in_delta 0.5, Usage.available_cpus, 0.0001
  end

  def test_read_proc_stat_encodings_and_clock_ticks
    Tempfile.create("usage") do |file|
      file.write(" 42\n")
      file.flush
      assert_equal "42", Usage.read(file.path)
    end
    Tempfile.create("usage") do |file|
      file.binmode
      file.write(" 4\xFF2\xE8\n")
      file.flush
      assert_equal " 4\xFF2\xE8\n".b.strip, Usage.read(file.path)
    end
    assert_nil Usage.read("/nonexistent/cgroup/file")

    File.stubs(:readable?).returns(true)
    File.stubs(:binread).raises(Errno::ENOENT)
    assert_nil Usage.read("/proc/1/stat")
    File.unstub(:readable?)
    File.unstub(:binread)

    with_proc_stat(
      "1 (ruby) S 0 1 1 0 -1 0 0 0 0 0 500 250 0 0 20 0 1 0 9 0 0\n",
      "2 (worker-日本\xE8\xAA) S 1 1 1 0 -1 0 0 0 0 0 150 100 0 0 20 0 1 0 9 0 0\n",
      "3 (worker-日本\xE8\xAA\n"
    ) do
      assert_in_delta 10.0, Usage.proc_namespace_seconds, 0.0001
    end

    with_default_external(Encoding::US_ASCII) do
      with_proc_stat("2 (wörker) S 1 1 1 0 -1 0 0 0 0 0 150 100 0 0 20 0 1 0 9 0 0\n") do
        assert_in_delta 2.5, Usage.proc_namespace_seconds, 0.0001
      end
    end

    assert_operator Usage.clock_ticks, :>, 0
    Etc.stubs(:sysconf).raises(NotImplementedError)
    assert_equal 100, Usage.clock_ticks
    Usage.stubs(:clock_ticks).returns(0)
    assert_equal 100, Usage.positive_clock_ticks
    Usage.stubs(:clock_ticks).returns(-5)
    assert_equal 100, Usage.positive_clock_ticks
    Usage.stubs(:clock_ticks).returns(250)
    assert_equal 250, Usage.positive_clock_ticks
  end

  private

  def with_proc_stat(*lines)
    Dir.mktmpdir("proc") do |directory|
      paths = lines.each_with_index.map do |line, index|
        File.join(directory, index.to_s).tap { |path| File.binwrite(path, line) }
      end
      Dir.stubs(:glob).with(Usage::PROC_STAT_GLOB).returns(paths)
      Usage.stubs(:clock_ticks).returns(100)
      yield
    end
  end

  def with_default_external(encoding)
    original = Encoding.default_external
    verbose, $VERBOSE = $VERBOSE, nil
    Encoding.default_external = encoding
    yield
  ensure
    Encoding.default_external = original
    $VERBOSE = verbose
  end
end
