# frozen_string_literal: true

module HireFire
  module Env
    extend self

    def [](name)
      clean(ENV[name])
    end

    def clean(value)
      text = value.to_s.b.force_encoding(Encoding::UTF_8).scrub.strip
      text unless text.empty?
    end
  end
end
