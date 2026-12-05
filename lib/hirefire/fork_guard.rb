# frozen_string_literal: true

module HireFire
  # Keeps a fork out of the moment a thread of the client opens a connection.
  #
  # fork() copies the locks of the C library in the state they have. A child
  # forked while another thread is inside getaddrinfo() inherits the lock of
  # the name resolution as taken, and its own first lookup then hangs (Ruby
  # 3.1 and 3.2) or times out (Ruby 3.3). Ruby 3.4 and later hold a fork back
  # during a name resolution themselves, so the guard is active below 3.4 alone.
  #
  # The client opens its connection inside #hold, and the fork hook forks
  # inside #hold, so a fork waits until the connection is open, and a
  # connection waits until the fork is done.
  module ForkGuard
    extend self

    ACTIVE = Gem::Version.new(RUBY_VERSION) < Gem::Version.new("3.4")
    LOCK = Thread::Mutex.new
    private_constant :ACTIVE, :LOCK

    def active?
      ACTIVE
    end

    # Runs the block while holding the lock. A thread that holds it already
    # goes on, and so does a signal handler, which may not take a lock.
    # Mutex#synchronize releases the lock even when Timeout interrupts the
    # block, where a lock followed by a begin/ensure could miss it.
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
