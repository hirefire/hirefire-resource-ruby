# frozen_string_literal: true

module HireFire
  module Env
    def self.[](name)
      clean(ENV[name])
    end

    def self.clean(value)
      text = value.to_s.b.force_encoding(Encoding::UTF_8).scrub.strip
      text unless text.empty?
    end
  end
end
