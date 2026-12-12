# frozen_string_literal: true

require "test_helper"
require "bigdecimal"

class HireFire::SampleTest < Minitest::Test
  def test_a_number_of_zero_or_more_is_a_sample_of_the_type_the_wire_takes
    [
      [0, 0],
      [7, 7],
      [10**400, 10**400],
      [0.0, 0.0],
      [1.5, 1.5],
      [BigDecimal("2.5"), 2.5],
      [BigDecimal(0), 0.0],
      [Rational(1, 4), 0.25]
    ].each do |value, expected|
      sample = HireFire::Sample.coerce(value)

      assert_equal expected, sample
      assert_equal expected.class, sample.class
    end
  end

  def test_a_value_that_is_not_a_finite_number_of_zero_or_more_is_no_sample
    [
      true,
      false,
      nil,
      [1],
      -1,
      -0.5,
      BigDecimal(-1),
      Rational(-1, 4),
      Float::NAN,
      Float::INFINITY,
      BigDecimal("NaN"),
      BigDecimal("Infinity"),
      BigDecimal("1e400"),
      Rational(10**400),
      Complex(1, 1)
    ].each do |value|
      assert_nil HireFire::Sample.coerce(value), "#{value.inspect} was accepted"
    end
  end

  def test_a_string_that_is_a_plain_decimal_number_is_that_number
    [
      ["0", 0],
      [" 42\n", 42],
      ["\t7\r\n", 7],
      ["007", 7],
      ["010", 10],
      ["1.123", 1.123],
      ["1.50", 1.5],
      ["5.0", 5.0],
      ["1" + "0" * 400, 10**400]
    ].each do |text, expected|
      sample = HireFire::Sample.coerce(text)

      assert_equal expected, sample
      assert_equal expected.class, sample.class
    end
  end

  def test_a_string_that_is_not_a_plain_decimal_number_is_no_sample
    [
      "",
      " ",
      "-1",
      "+5",
      ".5",
      "5.",
      "1e3",
      "0x10",
      "1_000",
      "NaN",
      "Infinity",
      "inf",
      "5 jobs",
      "1 2",
      "\u0663",
      "\u00a05",
      "1" + "0" * 400 + ".5"
    ].each do |text|
      assert_nil HireFire::Sample.coerce(text), "#{text.inspect} was accepted"
    end
  end

  def test_a_rejected_value_is_named_with_its_type
    assert_equal 'String("many")', HireFire::Sample.format("many")
    assert_equal 'NilClass("nil")', HireFire::Sample.format(nil)
  end

  def test_a_rejected_value_of_64_bytes_is_printed_in_full_and_a_longer_one_is_cut
    assert_equal 'String("' + "a" * 64 + '")', HireFire::Sample.format("a" * 64)
    assert_equal 'String("' + "a" * 64 + '…")', HireFire::Sample.format("a" * 65)
  end

  def test_a_cut_inside_a_character_of_several_bytes_leaves_a_valid_text
    assert_equal %(String("a#{"é" * 31}\uFFFD…")), HireFire::Sample.format("a" + "é" * 40)
  end

  def test_a_value_that_cannot_be_printed_is_named_by_its_type_alone
    unprintable = Class.new do
      def self.name
        "Unprintable"
      end

      def to_s
        raise "no text"
      end
    end

    assert_equal "Unprintable", HireFire::Sample.format(unprintable.new)
  end
end
