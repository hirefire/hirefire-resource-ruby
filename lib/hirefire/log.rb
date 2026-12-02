# frozen_string_literal: true

module HireFire
  module Log
    extend self

    CREDENTIALS = %r{(://)\S*@}
    UNPRINTABLE = /[\p{C}\p{Z}&&[^ ]]/
    SHORT_ESCAPES = {"\n" => '\n', "\r" => '\r', "\t" => '\t'}.freeze
    UNSHOWN = "(cannot be shown)"

    def format_error(error)
      "#{shown { error.class }}: #{shown { error.message }}"
    end

    def verbose?
      value = ENV["HIREFIRE_VERBOSE"].to_s
      !value.empty? && !%w[0 false no].include?(value.downcase)
    end

    def safe(logger, level, message)
      logger.public_send(level, message) if logger.respond_to?(level)
    rescue
      nil
    end

    private

    def shown
      utf8(yield.to_s).gsub(CREDENTIALS, '\1***@').gsub(UNPRINTABLE) { |char| escape(char) }
    rescue StandardError, ScriptError
      UNSHOWN
    end

    def utf8(text)
      text = text.b.force_encoding(Encoding::UTF_8) if text.encoding == Encoding::BINARY
      text.encode(Encoding::UTF_8, invalid: :replace, undef: :replace, replace: "\uFFFD")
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
