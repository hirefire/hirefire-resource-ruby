# frozen_string_literal: true

require "test_helper"

class HireFire::ProbeTest < Minitest::Test
  def test_start_returns_a_probe
    probe = HireFire::Probe.start
    assert_instance_of HireFire::Probe, probe
  end

  def test_finish_empty_ops
    probe = HireFire::Probe.start
    payload = probe.finish

    assert_kind_of Numeric, payload["wave_ms"]
    assert_operator payload["wave_ms"], :>=, 0
    assert_equal [], payload["ops"]
  end

  def test_record_builds_op_shape
    probe = HireFire::Probe.start
    entry = {
      "adapter" => "sidekiq",
      "strategy" => "jql",
      "queues" => ["default", "mailers"],
      "options" => {"schema" => "public"}
    }
    probe.record(entry, 12.3456)
    payload = probe.finish

    assert_equal 1, payload["ops"].size
    op = payload["ops"].first
    assert_equal "sidekiq", op["adapter"]
    assert_equal "jql", op["strategy"]
    assert_equal ["default", "mailers"], op["queues"]
    assert_equal({"schema" => "public"}, op["options"])
    assert_equal 12.346, op["ms"]
  end

  def test_record_normalizes_missing_and_wrong_type_fields
    probe = HireFire::Probe.start
    probe.record(
      {"adapter" => nil, "strategy" => :jqs, "queues" => "default", "options" => ["x"]},
      1.0
    )
    op = probe.finish["ops"].first

    assert_nil op["adapter"]
    assert_equal "jqs", op["strategy"]
    assert_equal [], op["queues"]
    assert_equal({}, op["options"])
    assert_equal 1.0, op["ms"]
  end

  def test_record_normalizes_empty_adapter_to_nil
    logger, io = capture_logger
    probe = HireFire::Probe.start
    probe.record({"adapter" => "", "strategy" => "jql", "queues" => [], "options" => {}}, 1.5)

    op = probe.finish["ops"].first
    assert_nil op["adapter"]

    probe.log_to(logger)
    assert_equal "[HireFire] sample adapter=nil strategy=jql queues= ms=1.5", log_lines(io)[1]
  end

  def test_record_nil_strategy_is_empty_string
    probe = HireFire::Probe.start
    probe.record({"adapter" => "a", "strategy" => nil}, 0.5)
    assert_equal "", probe.finish["ops"].first["strategy"]
  end

  def test_record_non_hash_entry_coerces
    probe = HireFire::Probe.start
    probe.record(nil, 2.0)
    probe.record("bad", 3.0)
    ops = probe.finish["ops"]

    assert_equal 2, ops.size
    ops.each do |op|
      assert_nil op["adapter"]
      assert_equal "", op["strategy"]
      assert_equal [], op["queues"]
      assert_equal({}, op["options"])
    end
    assert_equal 2.0, ops[0]["ms"]
    assert_equal 3.0, ops[1]["ms"]
  end

  def test_measure_times_block_and_records
    probe = HireFire::Probe.start
    called = false
    result = probe.measure({"adapter" => "a", "strategy" => "jql", "queues" => ["q"]}) do
      called = true
      sleep 0.01
      :ok
    end

    assert called
    assert_equal :ok, result
    op = probe.finish["ops"].first
    assert_equal "a", op["adapter"]
    assert_equal "jql", op["strategy"]
    assert_equal ["q"], op["queues"]
    assert_kind_of Numeric, op["ms"]
    assert_operator op["ms"], :>=, 5
  end

  def test_measure_does_not_record_when_block_raises
    probe = HireFire::Probe.start
    assert_raises(RuntimeError) do
      probe.measure({"strategy" => "jql"}) { raise "boom" }
    end
    assert_equal [], probe.finish["ops"]
  end

  def test_measure_keeps_prior_ops_when_later_raises
    probe = HireFire::Probe.start
    probe.measure({"strategy" => "jql"}) { :ok }
    assert_raises(RuntimeError) do
      probe.measure({"strategy" => "jqs"}) { raise "boom" }
    end
    payload = probe.finish

    assert_equal 1, payload["ops"].size
    assert_equal "jql", payload["ops"].first["strategy"]
    assert_kind_of Numeric, payload["wave_ms"]
  end

  def test_finish_wave_ms_covers_all_ops
    probe = HireFire::Probe.start
    probe.measure({"strategy" => "jql"}) { sleep 0.01 }
    probe.measure({"strategy" => "jqs"}) { sleep 0.01 }
    payload = probe.finish
    ops_ms = payload["ops"].sum { |op| op["ms"] }

    assert_equal 2, payload["ops"].size
    payload["ops"].each do |op|
      assert_operator payload["wave_ms"], :>=, op["ms"]
    end
    assert_operator payload["wave_ms"] + 1.0, :>=, ops_ms
    assert_operator payload["wave_ms"], :>=, 10
  end

  def test_finish_is_stable_when_called_twice
    probe = HireFire::Probe.start
    probe.record({"strategy" => "jql"}, 3.0)
    first = probe.finish
    second = probe.finish

    assert_same first, second
    assert_equal first["wave_ms"], second["wave_ms"]
  end

  def test_finish_ops_isolated_from_later_record
    probe = HireFire::Probe.start
    probe.record({"strategy" => "jql"}, 1.0)
    first = probe.finish
    first_wave_ms = first["wave_ms"]
    first_ops = first["ops"]

    sleep 0.01
    probe.record({"strategy" => "jqs"}, 2.0)
    second = probe.finish

    assert_equal 1, first_ops.size
    assert_equal "jql", first_ops.first["strategy"]
    assert_equal first_wave_ms, first["wave_ms"]
    assert_equal 2, second["ops"].size
    refute_same first, second
    assert_operator second["wave_ms"], :>=, first_wave_ms
  end

  def test_times_are_milliseconds_with_three_decimals
    HireFire::Clock.stubs(:monotonic).returns(10.0, 10.5, 10.5123456, 11.0004567)
    probe = HireFire::Probe.start

    probe.measure({"adapter" => "sidekiq", "strategy" => "jql"}) { :sampled }

    assert_equal({"wave_ms" => 1000.457, "ops" => [{"adapter" => "sidekiq", "strategy" => "jql", "queues" => [], "options" => {}, "ms" => 12.346}]}, probe.finish)
  end

  def test_log_lines_carry_the_round_time_the_number_of_operations_and_each_operation
    logger, io = capture_logger
    probe = HireFire::Probe.start
    probe.record({"adapter" => "sidekiq", "strategy" => "jqs", "queues" => %w[default mailers]}, 4.25)
    probe.record({"strategy" => "jql"}, 1)

    probe.log_to(logger)

    lines = log_lines(io)
    assert_match(/\A\[HireFire\] sample_job_queues wave_ms=\d+\.\d+ ops=2\z/, lines[0])
    assert_equal '[HireFire] sample adapter="sidekiq" strategy=jqs queues=default,mailers ms=4.25', lines[1]
    assert_equal "[HireFire] sample adapter=nil strategy=jql queues= ms=1.0", lines[2]
    assert_equal 3, lines.size
  end

  def test_a_log_line_writes_an_adapter_name_that_would_break_it_as_an_escape
    logger, io = capture_logger
    probe = HireFire::Probe.start
    probe.record({"adapter" => "side\u{85}kiq", "strategy" => "jqs", "queues" => []}, 1)

    probe.log_to(logger)

    assert_includes io.string, 'sample adapter="side\x85kiq" strategy=jqs'
  end

  def test_a_log_line_escapes_strategy_and_queue_names_that_would_break_the_line
    logger, io = capture_logger
    probe = HireFire::Probe.start
    probe.record(
      {
        "adapter" => "sidekiq",
        "strategy" => "jqs\n[HireFire] forged",
        "queues" => ["def\rault", "mail\ners\u{85}\u{2028}"]
      },
      1
    )

    probe.log_to(logger)

    lines = log_lines(io)
    assert_equal 2, lines.size
    assert_equal(
      '[HireFire] sample adapter="sidekiq" strategy=jqs\n[HireFire] forged ' \
      'queues=def\rault,mail\ners\x85\u2028 ms=1.0',
      lines[1]
    )
  end

  def test_a_log_line_handles_binary_and_invalid_utf8_queue_names
    logger, io = capture_logger
    probe = HireFire::Probe.start
    probe.record({"adapter" => "sidekiq", "strategy" => "jqs", "queues" => ["caf\xC3\xA9".b, "bad\xFF", "日本語"]}, 1)

    probe.log_to(logger)

    lines = log_lines(io)
    assert_equal 2, lines.size
    assert_equal "[HireFire] sample adapter=\"sidekiq\" strategy=jqs queues=café,bad\uFFFD,日本語 ms=1.0", lines[1]
  end

  def test_record_sanitizes_non_finite_floats_deep_nesting_and_non_json_values
    deep_json = "#{"{\"a\":" * 96}1#{"}" * 96}"
    deep_array = 20.times.reduce(1) { |acc, _| [acc] }
    parsed = JSON.parse(%({"overflow":1e1000,"neg":-1e1000,"finite":1.5,"flag":true,"deep":#{deep_json}}))
    probe = HireFire::Probe.start
    probe.record(
      {
        "adapter" => "sidekiq",
        "strategy" => "jql",
        "queues" => ["default", Float::INFINITY, Float::NAN, :critical, deep_array],
        "options" => parsed.merge("nan" => Float::NAN, :sym_key => :sym_val)
      },
      1.25
    )

    payload = probe.finish
    op = payload["ops"].first
    assert_equal ["default", nil, nil, "critical"], op["queues"].first(4)
    arr_node = op["queues"][4]
    15.times do
      assert_instance_of Array, arr_node
      arr_node = arr_node.first
    end
    assert_nil arr_node

    assert_nil op["options"]["overflow"]
    assert_nil op["options"]["neg"]
    assert_equal 1.5, op["options"]["finite"]
    assert_equal true, op["options"]["flag"]
    assert_nil op["options"]["nan"]
    assert_equal "sym_val", op["options"]["sym_key"]

    node = op["options"]["deep"]
    15.times do
      assert_instance_of Hash, node
      node = node["a"]
    end
    assert_nil node

    encoded = JSON.generate([{"name" => "worker", "metrics" => {"jql" => {"1000" => 1}}, "sample_trace" => payload}])
    assert_kind_of String, encoded
  end
end
