# frozen_string_literal: true

module HireFire
  module ForkGuard
    extend self

    ACTIVE = Gem::Version.new(RUBY_VERSION) < Gem::Version.new("3.4")
    LOCK = Thread::Mutex.new
    private_constant :ACTIVE, :LOCK

    def active?
      ACTIVE
    end

    def hold
      return yield if !active? || LOCK.owned?

      entered = false
      LOCK.synchronize do
        entered = true
        yield
      end
    rescue ThreadError
      raise if entered

      yield
    end
  end
end
