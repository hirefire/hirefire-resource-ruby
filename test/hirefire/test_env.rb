# frozen_string_literal: true

require "test_helper"

class HireFire::EnvTest < Minitest::Test
  NAME = "HIREFIRE_ENV_TEST_VALUE"

  def teardown
    ENV.delete(NAME)
    super
  end

  def test_a_variable_that_is_not_set_reads_as_nil
    assert_nil HireFire::Env[NAME]
  end

  def test_an_empty_or_blank_variable_reads_as_nil
    ["", " ", "\t\n"].each do |value|
      ENV[NAME] = value

      assert_nil HireFire::Env[NAME]
    end
  end

  def test_a_value_that_is_not_valid_utf8_is_read_with_the_replacement_character
    ENV[NAME] = " web\xFF\xC3 "

    assert_equal "web\uFFFD\uFFFD", HireFire::Env[NAME]
    assert_predicate HireFire::Env[NAME], :valid_encoding?
  end

  def test_a_value_that_arrives_as_binary_text_is_read_as_utf8
    with_const(HireFire::Env, :ENV, {NAME => "caf\xC3\xA9 ".b}) do
      assert_equal "café", HireFire::Env[NAME]
      assert_equal Encoding::UTF_8, HireFire::Env[NAME].encoding
    end
  end

  def test_clean_reads_a_given_value_the_way_a_variable_is_read
    assert_equal "tok\u{FFFD}", HireFire::Env.clean(" tok\xFF ")
    assert_equal "caf\u{E9}", HireFire::Env.clean("caf\xC3\xA9".b)
    assert_equal "tok\u{FFFD}", HireFire::Env.clean((+"tok\xFF").force_encoding(Encoding::US_ASCII))
    assert_equal "12", HireFire::Env.clean(12)
    assert_predicate HireFire::Env.clean("tok\xFF"), :valid_encoding?
  end

  def test_clean_reads_a_blank_or_missing_value_as_nil
    ["", " ", "\t\n", nil].each do |value|
      assert_nil HireFire::Env.clean(value)
    end
  end

  def test_a_value_is_read_without_its_surrounding_whitespace
    ENV[NAME] = "  web \n"

    assert_equal "web", HireFire::Env[NAME]
  end
end
