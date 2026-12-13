# frozen_string_literal: true

require "test_helper"

class HireFire::StrategyTest < Minitest::Test
  def test_rqt_accepts_string_and_symbol
    assert HireFire::Strategy.rqt?("rqt")
    assert HireFire::Strategy.rqt?(:rqt)
  end

  def test_rqt_rejects_other_strategies
    refute HireFire::Strategy.rqt?("jql")
    refute HireFire::Strategy.rqt?(:jqs)
    refute HireFire::Strategy.rqt?(nil)
  end

  def test_job_queue_accepts_jql_and_jqs_as_string_or_symbol
    assert HireFire::Strategy.job_queue?("jql")
    assert HireFire::Strategy.job_queue?(:jql)
    assert HireFire::Strategy.job_queue?("jqs")
    assert HireFire::Strategy.job_queue?(:jqs)
  end

  def test_job_queue_rejects_other_strategies
    refute HireFire::Strategy.job_queue?("rqt")
    refute HireFire::Strategy.job_queue?(:rqt)
    refute HireFire::Strategy.job_queue?("cpu")
    refute HireFire::Strategy.job_queue?(:cpu)
    refute HireFire::Strategy.job_queue?("wrk")
    refute HireFire::Strategy.job_queue?(:wrk)
    refute HireFire::Strategy.job_queue?("")
    refute HireFire::Strategy.job_queue?(nil)
  end
end
