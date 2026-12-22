# frozen_string_literal: true

require "test_helper"
require "timeout"

class HireFire::LogTest < Minitest::Test
  def test_delegates_to_the_logger
    logger, log = capture_logger

    HireFire::Log.safe(logger, :error, "boom")

    assert_includes log.string, "boom"
  end

  def test_swallows_a_raising_logger
    logger = Object.new
    logger.define_singleton_method(:error) { |*| raise IOError, "closed stream" }

    assert_nil HireFire::Log.safe(logger, :error, "boom")
  end

  def test_skips_a_logger_that_does_not_respond_to_the_level
    logger = Object.new

    assert_nil HireFire::Log.safe(logger, :error, "boom")
  end

  def test_safe_with_nil_logger
    assert_nil HireFire::Log.safe(nil, :error, "boom")
  end

  def test_verbose_is_off_without_the_variable_and_for_the_words_that_mean_no
    [nil, "", "0", "false", "no", "FALSE", "No"].each do |value|
      ENV["HIREFIRE_VERBOSE"] = value

      refute HireFire::Log.verbose?, value.inspect
    end
  end

  def test_verbose_reads_a_value_without_its_surrounding_whitespace
    ENV["HIREFIRE_VERBOSE"] = " false\n"

    refute HireFire::Log.verbose?
  end

  def test_verbose_is_on_for_a_value_that_is_not_valid_utf8
    ENV["HIREFIRE_VERBOSE"] = "\xFF"

    assert HireFire::Log.verbose?
  end

  def test_verbose_is_on_for_any_other_value
    %w[1 true yes on].each do |value|
      ENV["HIREFIRE_VERBOSE"] = value

      assert HireFire::Log.verbose?, value
    end
  end

  def test_format_error_names_the_class_and_the_message
    assert_equal "ArgumentError: bad value", HireFire::Log.format_error(ArgumentError.new("bad value"))
  end

  def test_format_error_strips_url_userinfo
    error = RuntimeError.new("redis://user:secret@127.0.0.1:6379/0 failed")
    text = HireFire::Log.format_error(error)
    refute_includes text, "secret"
    assert_includes text, "redis://***@127.0.0.1:6379/0"
  end

  def test_address_hides_credentials_and_drops_the_query_and_fragment
    {
      "amqps://user:secret@rabbit.example/vhost" => "amqps://***@rabbit.example/vhost",
      "rediss://user:secret@redis.example:6380/1" => "rediss://***@redis.example:6380/1",
      "redis://:secret@host/0?password=other#x" => "redis://***@host/0",
      "redis://:pa?ss#wo@host/0" => "redis://***",
      "postgres://db.example/app?password=secret" => "postgres://db.example/app",
      "redis://host\n:6379" => 'redis://host\n:6379',
      "redis://user:pass@host:6379/0" => "redis://***@host:6379/0",
      "redis://user:my secret@host:6379/0" => "redis://***@host:6379/0",
      "redis://user:p\nSECRET@host:6379/0" => "redis://***@host:6379/0",
      "redis://user:p\t\r\nSECRET@host:6379/0?password=other#frag" => "redis://***@host:6379/0",
      "redis://user:my secret@host:6379/0?token=a b#frag" => "redis://***@host:6379/0",
      "redis://:pa?my secret@host/0" => "redis://***",
      "redis://user:pa?ss word@host:6379/0" => "redis://***",
      "default:s3cret@redis.example:6379" => "***@redis.example:6379",
      "//user:pass@redis.example:6379/0" => "//***@redis.example:6379/0",
      "//user:pass@host/0?secret=1" => "//***@host/0",
      "user:p@ss@host:6379?password=1" => "***@host:6379",
      "default:pa?ss@redis.example:6379" => "***",
      "//default:pa?ss@redis.example:6379" => "//***",
      "default:s3cret@host:6379?next=https://other" => "***@host:6379",
      "//user:pass@host:6379/0?next=http://other" => "//***@host:6379/0",
      "user:my secret@host:6379/0" => "***@host:6379/0",
      "//user:my secret@host:6379/0" => "//***@host:6379/0",
      "host:6379" => "host:6379",
      "//host:6379/0" => "//host:6379/0"
    }.each do |url, expected|
      assert_equal expected, HireFire::Log.address(url), url.inspect
    end
  end

  def test_format_error_hides_a_password_that_holds_a_slash_or_an_at_sign
    {
      "redis://:p/ss@host" => "redis://***@host",
      "rediss://:pa@ss@host:6380/1" => "rediss://***@host:6380/1",
      "amqp://user:p@ss/w@rd@broker/vhost failed" => "amqp://***@broker/vhost failed"
    }.each do |message, hidden|
      assert_equal "RuntimeError: #{hidden}", format_message(message)
    end
  end

  def test_format_error_hides_the_query_and_fragment_of_a_url
    {
      "redis://host:6379/0?password=secret" => "redis://host:6379/0?***",
      "redis://host:6379/0#secret" => "redis://host:6379/0#***",
      "rediss://user:secret@host:6380/0?password=other&ssl_cert_reqs=none" => "rediss://***@host:6380/0?***",
      "postgres://host/app?password=secret failed" => "postgres://host/app?*** failed",
      "redis://?password=secret" => "redis://?***",
      "what? who@host" => "what? who@host"
    }.each do |message, expected|
      assert_equal "RuntimeError: #{expected}", format_message(message)
    end
  end

  def test_format_error_hides_all_of_a_url_with_an_at_sign_after_its_query
    {
      "redis://host:6379/0?name=a@b failed" => "redis://*** failed",
      "redis://host:6379/0?password=p@ss" => "redis://***",
      "redis://:pa?ss@host:6379/0" => "redis://***",
      "redis://:pa#ss@host:6379/0" => "redis://***"
    }.each do |message, expected|
      assert_equal "RuntimeError: #{expected}", format_message(message)
    end
  end

  def test_format_error_hides_an_empty_user_and_leaves_an_at_sign_before_the_scheme_alone
    assert_equal "RuntimeError: redis://***@host:6379/0", format_message("redis://@host:6379/0")
    assert_equal "RuntimeError: user@://host", format_message("user@://host")
  end

  def test_format_error_hides_the_credentials_of_every_url_and_stops_at_whitespace
    assert_equal "RuntimeError: a://***@h b://***@i", format_message("a://u:p@h b://v:q@i")
    assert_equal "RuntimeError: see https://a.example/x and mail me@b.example",
      format_message("see https://a.example/x and mail me@b.example")
  end

  def test_format_error_writes_line_breaks_and_tabs_as_their_short_escapes
    assert_equal 'RuntimeError: a b\tc\nd\re', format_message("a b\tc\nd\re")
  end

  def test_format_error_writes_control_and_separator_characters_as_escapes_by_code_point
    {
      "x\u0000y\u000Bz\u000C\e\u007F" => 'x\x00y\x0bz\x0c\x1b\x7f',
      "nbsp\u00A0nel\u0085shy\u00AD" => 'nbsp\xa0nel\x85shy\xad',
      "ls\u2028ps\u2029zw\u200Bbom\uFEFF" => 'ls\u2028ps\u2029zw\u200bbom\ufeff',
      "em\u2003sp ogham\u1680wide\u3000" => 'em\u2003sp ogham\u1680wide\u3000',
      "tag\u{E0001}pua\uE000max\u{10FFFF}" => 'tag\U000e0001pua\ue000max\U0010ffff'
    }.each do |message, escaped|
      assert_equal "RuntimeError: #{escaped}", format_message(message)
    end
  end

  def test_format_error_keeps_printable_text_and_the_space
    message = "café \uFFFD 日本語 back\\slash 'quoted' \"twice\""

    assert_equal "RuntimeError: #{message}", format_message(message)
  end

  def test_format_error_hides_credentials_before_it_escapes_so_a_line_break_ends_a_url
    assert_equal 'RuntimeError: amqp://host\nadmin@example.com', format_message("amqp://host\nadmin@example.com")
  end

  def test_format_error_hides_credentials_in_a_long_run_of_urls_within_two_seconds
    message = "http://a," * 16_000

    formatted = Timeout.timeout(2) { format_message(message) }

    assert_equal "RuntimeError: #{message}", formatted
    assert_equal "RuntimeError: http://***@a,", format_message("http://u:p@a," * 3)
  end

  def test_format_error_replaces_invalid_bytes
    assert_equal "RuntimeError: getaddrinfo: \uFFFDchec \uFFFD", format_message("getaddrinfo: \xE9chec \xFF")
  end

  def test_format_error_hides_credentials_in_a_message_with_invalid_bytes
    assert_equal "RuntimeError: redis://***@host \uFFFD", format_message("redis://user:secret@host \xFF")
  end

  def test_format_error_reads_binary_text_as_utf8
    assert_equal "RuntimeError: café \uFFFD", format_message("café \xFF".b)
  end

  def test_format_error_converts_a_message_in_another_encoding
    assert_equal "RuntimeError: café", format_message("café".encode(Encoding::ISO_8859_1))
    assert_equal "RuntimeError: café redis://***@host", format_message("café redis://u:p@host".encode(Encoding::UTF_16LE))
  end

  def test_format_error_replaces_what_another_encoding_cannot_convert
    assert_equal "RuntimeError: ab\uFFFD", format_message("abc".encode(Encoding::UTF_16LE).byteslice(0, 5))
  end

  def test_format_error_shows_a_message_that_is_not_a_string
    assert_equal "RuntimeError: 12", format_message(12)
    assert_equal "RuntimeError: RuntimeError", format_message(nil)
    assert_equal "RuntimeError: [:a, 1]", format_message([:a, 1])
  end

  def test_format_error_names_the_class_when_the_message_cannot_be_read
    assert_equal "an error that cannot be shown (HireFire::LogTest::MessageRaisesError)",
      HireFire::Log.format_error(MessageRaisesError.new)
  end

  def test_format_error_names_the_class_when_the_message_raises_a_script_error
    assert_equal "an error that cannot be shown (HireFire::LogTest::MessageMissingError)",
      HireFire::Log.format_error(MessageMissingError.new)
  end

  def test_format_error_names_the_class_when_the_class_does_not_give_its_name
    assert_equal "an error that cannot be shown (HireFire::LogTest::NameRaisesError)",
      HireFire::Log.format_error(NameRaisesError.new("text"))
  end

  def test_format_error_does_not_raise_for_a_message_that_cannot_be_converted
    unreadable = Object.new
    unreadable.define_singleton_method(:to_s) { raise "no text" }

    assert_equal "an error that cannot be shown (RuntimeError)", format_message(unreadable)
  end

  def test_format_error_reads_the_bytes_of_an_encoding_that_has_no_converter
    assert_equal "RuntimeError: abc redis://***@host",
      format_message(String.new("abc redis://u:p@host", encoding: Encoding::UTF_7))
  end

  def test_format_error_does_not_raise_for_an_object_that_is_not_an_error
    assert_equal "an error that cannot be shown (BasicObject)", HireFire::Log.format_error(BasicObject.new)
    assert_equal "an error that cannot be shown (String)", HireFire::Log.format_error("text")
  end

  def test_quote_writes_a_text_that_can_be_printed_as_its_json_text
    ["worker", "a b", 'say "hi"', "back\\slash", "é 日本", ""].each do |text|
      assert_equal JSON.generate(text), HireFire::Log.quote(text)
    end
    assert_equal '"first\nsecond\ttab"', HireFire::Log.quote("first\nsecond\ttab")
  end

  def test_quote_writes_what_json_leaves_in_a_text_and_what_would_break_a_line_as_an_escape
    assert_equal '"a\u2028b\x85c"', HireFire::Log.quote("a\u{2028}b\u{85}c")
    assert_equal '"a\u2029b\x7fc\xa0d"', HireFire::Log.quote("a\u{2029}b\u{7f}c\u{a0}d")
  end

  def test_quote_shows_a_value_that_is_no_text_as_ruby_does
    assert_equal "nil", HireFire::Log.quote(nil)
    assert_equal "7", HireFire::Log.quote(7)
    assert_equal ":worker", HireFire::Log.quote(:worker)
  end

  def test_quote_escapes_line_breaks_and_unprintable_characters_in_non_string_values
    custom = Object.new
    custom.define_singleton_method(:inspect) { "custom\n[HireFire] forged\r\u{85}\u{2028}" }

    assert_equal 'custom\n[HireFire] forged\r\x85\u2028', HireFire::Log.quote(custom)
    assert_equal ':"a\u2028b"', HireFire::Log.quote(:"a\u2028b")
  end

  def test_quote_replaces_invalid_bytes_and_reads_binary_text_as_utf8
    assert_equal %("caf\u{FFFD}"), HireFire::Log.quote("caf\xE9")
    assert_equal %("café"), HireFire::Log.quote("caf\xC3\xA9".b)
  end

  def test_one_line_escapes_line_breaks_and_unprintable_characters_without_quoting_or_redacting
    assert_equal 'a b\tc\nd\re', HireFire::Log.one_line("a b\tc\nd\re")
    assert_equal 'a\u2028b\x85c\u2029d\x7fe\xa0f', HireFire::Log.one_line("a\u{2028}b\u{85}c\u{2029}d\u{7f}e\u{a0}f")
    assert_equal 'say "hi" https://user:secret@host/path?a=1',
      HireFire::Log.one_line('say "hi" https://user:secret@host/path?a=1')
    assert_equal "", HireFire::Log.one_line(nil)
    assert_equal "jqs", HireFire::Log.one_line(:jqs)
  end

  def test_one_line_replaces_invalid_bytes_and_reads_binary_text_as_utf8
    assert_equal "caf\u{FFFD}", HireFire::Log.one_line("caf\xE9")
    assert_equal "café", HireFire::Log.one_line("caf\xC3\xA9".b)
    assert_equal "café", HireFire::Log.one_line("café".encode(Encoding::ISO_8859_1))
  end

  def test_redact_converts_to_utf8_and_hides_url_credentials_and_queries
    assert_equal "redis://***@host:6379/0?***", HireFire::Log.redact("redis://user:secret@host:6379/0?token=abc")
    assert_equal "redis://***@host/0\nsecond", HireFire::Log.redact("redis://user:secret@host/0\nsecond")
    assert_equal "café redis://***@host \uFFFD", HireFire::Log.redact("café redis://u:p@host \xFF".b)
    assert_equal "café", HireFire::Log.redact("café".encode(Encoding::ISO_8859_1))
  end

  def test_safe_returns_logger_result_on_success
    logger = Object.new
    logger.define_singleton_method(:info) { |msg| "logged:#{msg}" }

    assert_equal "logged:ok", HireFire::Log.safe(logger, :info, "ok")
  end

  private

  class MessageRaisesError < StandardError
    def message
      raise "no message"
    end
  end

  class NameRaisesError < StandardError
    def self.to_s
      raise "no name"
    end
  end

  class MessageMissingError < StandardError
    def message
      raise NotImplementedError, "no message on this platform"
    end
  end

  def format_message(message)
    HireFire::Log.format_error(RuntimeError.new(message))
  end
end

class HireFire::Log::OnceTest < Minitest::Test
  def setup
    super
    @log = capture_logs
    @once = HireFire::Log::Once.new(HireFire.configuration)
  end

  def test_a_line_is_logged_the_first_time_and_not_again
    3.times { @once.log(:warn, :cpu_unresolved) { "no identity" } }

    assert_equal 1, @log.string.scan("no identity").size
    assert_match(/WARN/, @log.string)
  end

  def test_the_message_is_not_built_for_a_line_that_was_logged_before
    built = 0
    2.times { @once.log(:error, :problem, "worker") { (built += 1).to_s } }

    assert_equal 1, built
  end

  def test_each_key_of_a_kind_and_each_kind_gets_its_own_line
    @once.log(:error, :unknown_adapter, "worker") { "first" }
    @once.log(:error, :unknown_adapter, "mailer") { "second" }
    @once.log(:error, :unloaded_adapter, "worker") { "third" }
    @once.log(:error, :unknown_adapter, ["worker", "sidekiq"]) { "fourth" }
    @once.log(:error, :unknown_adapter, "worker") { "fifth" }

    assert_equal %w[first second third fourth], log_lines(@log)
  end

  def test_the_line_is_logged_at_the_level_given
    @once.log(:info, :a) { "informed" }
    @once.log(:error, :b) { "failed" }

    assert_match(/INFO -- : informed/, @log.string)
    assert_match(/ERROR -- : failed/, @log.string)
  end

  def test_a_kind_remembers_its_last_256_keys
    assert_equal 256, HireFire::Log::Once::LIMIT
    (1..HireFire::Log::Once::LIMIT).each { |index| @once.log(:warn, :queue, index) { "line" } }
    @once.log(:warn, :queue, 1) { "line" }
    assert_equal HireFire::Log::Once::LIMIT, @log.string.scan("line").size

    @once.log(:warn, :queue, HireFire::Log::Once::LIMIT + 1) { "line" }
    @once.log(:warn, :queue, 2) { "line" }
    @once.log(:warn, :queue, 1) { "line" }
    assert_equal HireFire::Log::Once::LIMIT + 2, @log.string.scan("line").size
  end

  def test_threads_that_arrive_together_log_one_line
    gate = Queue.new
    threads = Array.new(8) do
      Thread.new do
        gate.pop
        @once.log(:warn, :together) { "together" }
      end
    end
    8.times { gate << true }
    threads.each(&:join)

    assert_equal 1, @log.string.scan("together").size
  end

  def test_the_logger_in_use_when_the_line_is_due_receives_it
    later = capture_logs

    @once.log(:warn, :swapped) { "to the new logger" }

    assert_empty @log.string
    assert_includes later.string, "to the new logger"
  end

  def test_a_logger_that_raises_does_not_raise_into_the_caller
    broken = Object.new
    broken.define_singleton_method(:warn) { |_message| raise IOError, "closed stream" }
    HireFire.configuration.logger = broken

    assert_nil @once.log(:warn, :broken) { "lost" }
  end
end
