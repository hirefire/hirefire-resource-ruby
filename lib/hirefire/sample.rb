# frozen_string_literal: true

module HireFire
  module Sample
    extend self

    def valid?(value)
      return false unless value.is_a?(Numeric) && value.real?

      number = coerce(value)
      number.finite? && number >= 0
    end

    def coerce(value)
      value.is_a?(Integer) ? value : value.to_f
    end

    def format(value)
      text = value.class.name
      preview = value.nil? ? "nil" : value.to_s
      preview = "#{preview.byteslice(0, 64)}…" if preview.bytesize > 64
      "#{text}(#{Log.quote(preview)})"
    rescue
      value.class.name
    end
  end
end
