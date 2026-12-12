# frozen_string_literal: true

require "test_helper"

class HireFire::ErrorsTest < Minitest::Test
  ERROR_CLASSES = [
    HireFire::Errors::MissingQueueError,
    HireFire::Errors::JobQueueLatencyUnsupportedError,
    HireFire::Errors::SampleIncompleteError,
    HireFire::Errors::RequestError,
    HireFire::Errors::MissingSamplerError,
    HireFire::Errors::DuplicateDynoError
  ].freeze

  module SampleMacro
    extend HireFire::Errors::JobQueueLatencyUnsupported
  end

  def test_all_error_classes_inherit_from_standard_error_and_carry_messages
    ERROR_CLASSES.each do |error_class|
      assert_operator error_class, :<, StandardError
      error = error_class.new("details")
      assert_equal "details", error.message
    end
  end

  def test_job_queue_latency_unsupported_raises_for_any_call_shape_with_module_name
    expected = "#{SampleMacro.name} currently does not support job queue latency measurements."

    [
      -> { SampleMacro.job_queue_latency },
      -> { SampleMacro.job_queue_latency(:default, :mailer) },
      -> { SampleMacro.job_queue_latency(skip_retries: true) },
      -> { SampleMacro.job_queue_latency(:default, skip_retries: true) }
    ].each do |call|
      error = assert_raises(HireFire::Errors::JobQueueLatencyUnsupportedError, &call)
      assert_equal expected, error.message
    end
  end
end
