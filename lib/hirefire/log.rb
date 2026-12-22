# frozen_string_literal: true

require "json"

module HireFire
  module Log
    extend self

    UNPRINTABLE = /[\p{C}\p{Z}&&[^ ]]/
    SHORT_ESCAPES = {"\n" => '\n', "\r" => '\r', "\t" => '\t'}.freeze
    UNSHOWN = "an error that cannot be shown (%s)"
    ADDRESS_PREFIX = %r{\A(?:[A-Za-z][A-Za-z0-9+.-]*://|//)}
    private_constant :UNPRINTABLE, :SHORT_ESCAPES, :UNSHOWN, :ADDRESS_PREFIX

    class Once
      LIMIT = 256

      def initialize(configuration)
        @configuration = configuration
        @mutex = Mutex.new
        @seen = {}
      end

      def log(level, kind, key = nil)
        @mutex.synchronize do
          seen = (@seen[kind] ||= {})
          return if seen[key]

          seen.shift while seen.size >= LIMIT
          seen[key] = true
        end
        Log.safe(@configuration.logger, level, yield)
      end
    end

    def format_error(error)
      "#{clean(error.class.to_s)}: #{clean(error.message.to_s)}"
    rescue StandardError, ScriptError
      format(UNSHOWN, clean(type_name(error)))
    end

    def quote(value)
      return one_line(value.inspect) unless value.is_a?(String)

      one_line(JSON.generate(utf8(value)))
    end

    def one_line(value)
      utf8(value.to_s).gsub(UNPRINTABLE) { |char| escape(char) }
    end

    def redact(value)
      hide(utf8(value.to_s))
    end

    def verbose?
      value = Env["HIREFIRE_VERBOSE"]
      !value.nil? && !%w[0 false no].include?(value.downcase)
    end

    def address(url)
      text = utf8(url.to_s)
      rest = text[ADDRESS_PREFIX]&.length || 0
      one_line(hide_from(text, rest)[/\A[^?#]*/])
    end

    def safe(logger, level, message)
      logger.public_send(level, message) if logger.respond_to?(level)
    rescue
      nil
    end

    private

    def clean(text)
      one_line(redact(text))
    end

    def hide(text)
      text.gsub(/\S+/) { |run| hide_url(run) }
    end

    def hide_url(run)
      start = run.index("://")
      return run unless start

      hide_from(run, start + 3)
    end

    def hide_from(run, rest)
      query = run.index(/[?#]/, rest)
      stop = query || run.size
      return "#{run[0, rest]}***" if run.index("@", stop)

      at = run.rindex("@")
      head = (at && at >= rest) ? "#{run[0, rest]}***#{run[at...stop]}" : run[0, stop]
      query ? "#{head}#{run[query]}***" : head
    end

    def type_name(error)
      Module.instance_method(:to_s).bind_call(Kernel.instance_method(:class).bind_call(error))
    end

    def utf8(text)
      text = text.b.force_encoding(Encoding::UTF_8) if text.encoding == Encoding::BINARY
      text.encode(Encoding::UTF_8, invalid: :replace, undef: :replace, replace: "\uFFFD")
    rescue EncodingError
      text.b.force_encoding(Encoding::UTF_8).scrub
    end

    def escape(char)
      SHORT_ESCAPES.fetch(char) do
        code = char.ord
        if code < 0x100
          format('\x%02x', code)
        elsif code < 0x10000
          format('\u%04x', code)
        else
          format('\U%08x', code)
        end
      end
    end
  end
end
