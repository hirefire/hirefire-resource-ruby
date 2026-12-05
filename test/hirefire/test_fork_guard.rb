# frozen_string_literal: true

require "test_helper"
require "socket"
require "timeout"

class ForkGuardTest < Minitest::Test
  def setup
    super
    skip "Process._fork unavailable" unless Process.respond_to?(:_fork)
  end

  def test_it_is_active_below_ruby_3_4_alone
    assert_equal Gem::Version.new(RUBY_VERSION) < Gem::Version.new("3.4"), HireFire::ForkGuard.active?
  end

  def test_hold_gives_back_what_its_block_returns_whether_active_or_not
    [true, false].each do |active|
      HireFire::ForkGuard.stubs(:active?).returns(active)

      assert_equal :done, HireFire::ForkGuard.hold { :done }
      refute HireFire::ForkGuard::LOCK.locked?
    end
  end

  def test_hold_lets_go_of_the_lock_when_its_block_raises
    HireFire::ForkGuard.stubs(:active?).returns(true)

    assert_raises(RuntimeError) { HireFire::ForkGuard.hold { raise "boom" } }
    refute HireFire::ForkGuard::LOCK.locked?
  end

  def test_a_hold_inside_a_hold_of_the_same_thread_goes_on_without_the_lock
    HireFire::ForkGuard.stubs(:active?).returns(true)

    assert_equal :inner, HireFire::ForkGuard.hold { HireFire::ForkGuard.hold { :inner } }
    refute HireFire::ForkGuard::LOCK.locked?
  end

  def test_a_thread_error_of_the_block_is_raised_and_the_block_runs_once
    HireFire::ForkGuard.stubs(:active?).returns(true)
    runs = 0

    assert_raises(ThreadError) do
      HireFire::ForkGuard.hold do
        runs += 1
        raise ThreadError, "from the block"
      end
    end
    assert_equal 1, runs
    refute HireFire::ForkGuard::LOCK.locked?
  end

  def test_a_timeout_while_waiting_for_the_lock_leaves_it_with_its_holder
    HireFire::ForkGuard.stubs(:active?).returns(true)
    entered = Queue.new
    release = Queue.new
    holder = Thread.new do
      HireFire::ForkGuard.hold do
        entered << true
        release.pop
      end
    end
    entered.pop

    assert_raises(Timeout::Error) { Timeout.timeout(0.1) { HireFire::ForkGuard.hold { flunk "ran without the lock" } } }
    release << true
    holder.join(5)
    refute HireFire::ForkGuard::LOCK.locked?
  end

  def test_a_timeout_inside_the_block_lets_go_of_the_lock
    HireFire::ForkGuard.stubs(:active?).returns(true)

    assert_raises(Timeout::Error) { Timeout.timeout(0.1) { HireFire::ForkGuard.hold { sleep 1 } } }
    refute HireFire::ForkGuard::LOCK.locked?
  end

  def test_a_fork_waits_while_the_client_opens_its_connection
    HireFire::ForkGuard.stubs(:active?).returns(true)

    assert_operator fork_while_the_client_connects, :>=, 0.3
  end

  def test_a_fork_does_not_wait_where_ruby_keeps_a_fork_out_of_a_name_lookup_itself
    HireFire::ForkGuard.stubs(:active?).returns(false)

    assert_operator fork_while_the_client_connects, :<, 0.3
  end

  def test_daemonizing_waits_while_the_client_opens_its_connection
    HireFire::ForkGuard.stubs(:active?).returns(true)
    reader, writer = IO.pipe

    pid = Process.fork do
      reader.close
      entered = Queue.new
      Thread.new do
        HireFire::ForkGuard.hold do
          entered << true
          sleep 0.5
        end
      end
      entered.pop
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      Process.daemon(true, true)
      writer.write(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started)
      writer.close
      exit!(0)
    end
    writer.close
    Process.wait(pid)

    assert_operator Float(Timeout.timeout(5) { reader.read }), :>=, 0.3
  ensure
    reader&.close
  end

  def test_a_hold_in_a_signal_handler_goes_on_without_the_lock
    HireFire::ForkGuard.stubs(:active?).returns(true)
    held = nil
    previous = Signal.trap("USR2") { held = HireFire::ForkGuard.hold { HireFire::ForkGuard::LOCK.owned? } }

    Process.kill("USR2", Process.pid)
    Timeout.timeout(5) { sleep 0.01 while held.nil? }

    assert_equal false, held
  ensure
    Signal.trap("USR2", previous || "DEFAULT")
  end

  private

  def fork_while_the_client_connects
    WebMock.disable_net_connect!(allow_localhost: true, net_http_connect_on_start: true)
    server = TCPServer.new("127.0.0.1", 0)
    accepted = Queue.new
    acceptor = Thread.new do
      socket = server.accept
      accepted << true
      sleep 0.5
      socket.close
    end
    ENV["HIREFIRE_TOKEN"] = "fork-guard-token"
    ENV["HIREFIRE_DATA_URL"] = "https://127.0.0.1:#{server.addr[1]}"
    client = HireFire::Client.new(HireFire.configuration)
    connecting = Thread.new do
      client.request_lease("fork-guard")
    rescue HireFire::Errors::RequestError
      nil
    end
    Timeout.timeout(5) { accepted.pop }

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    pid = Process.fork { exit!(0) }
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    Process.wait(pid)
    elapsed
  ensure
    connecting&.join(5)
    acceptor&.join(5)
    server&.close
    WebMock.disable_net_connect!
  end
end
