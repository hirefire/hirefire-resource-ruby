# frozen_string_literal: true

module HireFire
  module Sample
    extend self

    TEXT = /\A[ \t\r\n]*([0-9]+(?:\.[0-9]+)?)[ \t\r\n]*\z/

    def valid?(value)
      number = coerce(value)
      !number.nil? && number.finite? && number >= 0
    end

    def coerce(value)
      case value
      when Integer then value
      when String then parse(value)
      when Numeric then value.to_f if value.real?
      end
    end

    def format(value)
      text = value.class.name
      preview = value.nil? ? "nil" : value.to_s
      preview = "#{preview.byteslice(0, 64)}…" if preview.bytesize > 64
      "#{text}(#{Log.quote(preview)})"
    rescue
      value.class.name
    end

    private

    def parse(text)
      digits = text.b[TEXT, 1] or return
      digits.include?(".") ? Float(digits) : Integer(digits, 10)
    end
  end
end
