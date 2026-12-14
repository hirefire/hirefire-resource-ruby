# frozen_string_literal: true

module HireFire
  module Sample
    extend self

    TEXT = /\A[ \t\r\n]*([0-9]+(?:\.[0-9]+)?)[ \t\r\n]*\z/

    def coerce(value)
      number = case value
      when Integer then value
      when String then parse(value)
      when Numeric then value.to_f if value.real?
      end
      return if number.nil? || !number.finite? || number < 0

      (number.is_a?(Float) && number.zero?) ? 0.0 : number
    end

    def format(value)
      klass = ::Kernel.instance_method(:class).bind_call(value)
      text = klass.name
      preview = Log.redact(value.nil? ? "nil" : value.to_s)
      preview = "#{preview.byteslice(0, 64).scrub}…" if preview.bytesize > 64
      "#{text}(#{Log.quote(preview)})"
    rescue
      text || ::Module.instance_method(:to_s).bind_call(klass)
    end

    private

    def parse(text)
      digits = text.b[TEXT, 1] or return
      digits.include?(".") ? Float(digits) : Integer(digits, 10)
    end
  end
end
