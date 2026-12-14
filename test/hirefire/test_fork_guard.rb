# frozen_string_literal: true

require "test_helper"
require "socket"
require "timeout"

class HireFire::ForkGuardTest < Minitest::Test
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
      refute lock.locked?
    end
  end

  def test_hold_lets_go_of_the_lock_when_its_block_raises
    HireFire::ForkGuard.stubs(:active?).returns(true)

    assert_raises(RuntimeError) { HireFire::ForkGuard.hold { raise "boom" } }
    refute lock.locked?
  end

  def test_a_hold_inside_a_hold_of_the_same_thread_goes_on_without_the_lock
    HireFire::ForkGuard.stubs(:active?).returns(true)

    assert_equal :inner, HireFire::ForkGuard.hold { HireFire::ForkGuard.hold { :inner } }
    refute lock.locked?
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
    refute lock.locked?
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
    refute lock.locked?
  ensure
    release << true
    holder&.join(5)
  end

  def test_a_timeout_inside_the_block_lets_go_of_the_lock
    HireFire::ForkGuard.stubs(:active?).returns(true)

    assert_raises(Timeout::Error) { Timeout.timeout(0.1) { HireFire::ForkGuard.hold { sleep 1 } } }
    refute lock.locked?
  end

  def test_a_fork_waits_while_the_client_looks_up_the_host
    HireFire::ForkGuard.stubs(:active?).returns(true)
    looking = Queue.new
    client = HireFire::Client.new(HireFire.configuration)
    client.define_singleton_method(:lookup) do |_host, _port|
      looking << true
      sleep 0.5
      ["127.0.0.1"]
    end
    ENV["HIREFIRE_TOKEN"] = "fork-guard-token"
    ENV["HIREFIRE_DATA_URL"] = "https://127.0.0.1:9"
    stub_request(:post, "https://127.0.0.1:9/metrics/lease").to_return(status: 200)
    connecting = Thread.new { client.request_lease("fork-guard") }
    Timeout.timeout(5) { looking.pop }

    pid = nil
    elapsed = seconds_to { pid = Process.fork { exit!(0) } }
    Process.wait(pid)

    assert_operator elapsed, :>=, 0.3
  ensure
    connecting&.join(5)
  end

  def test_a_fork_does_not_wait_while_the_client_connects_and_shakes_hands
    HireFire::ForkGuard.stubs(:active?).returns(true)

    assert_operator fork_while_the_client_connects, :<, 0.3
  end

  def test_a_fork_does_not_wait_where_ruby_keeps_a_fork_out_of_a_name_lookup_itself
    HireFire::ForkGuard.stubs(:active?).returns(false)
    entered = Queue.new
    holder = Thread.new do
      HireFire::ForkGuard.hold do
        entered << true
        sleep 0.5
      end
    end
    Timeout.timeout(5) { entered.pop }

    pid = nil
    elapsed = seconds_to { pid = Process.fork { exit!(0) } }
    Process.wait(pid)

    assert_operator elapsed, :<, 0.3
  ensure
    holder&.join(5)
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
      writer.write(seconds_to { Process.daemon(true, true) })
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
    previous = Signal.trap("USR2") { held = HireFire::ForkGuard.hold { lock.owned? } }

    Process.kill("USR2", Process.pid)
    wait_until(5) { !held.nil? }

    assert_equal false, held
  ensure
    Signal.trap("USR2", previous || "DEFAULT")
  end

  def test_synchronize_holds_the_lock_normally_and_yields_without_it_in_trap_context
    mutex = Mutex.new
    assert_equal true, HireFire::ForkGuard.synchronize(mutex) { mutex.owned? }
    refute mutex.locked?

    held = nil
    previous = Signal.trap("USR2") { held = HireFire::ForkGuard.synchronize(mutex) { mutex.owned? } }

    Process.kill("USR2", Process.pid)
    wait_until(5) { !held.nil? }

    assert_equal false, held
    refute mutex.locked?
  ensure
    Signal.trap("USR2", previous || "DEFAULT")
  end

  def test_synchronize_reraises_thread_error_raised_inside_the_block_without_running_twice
    mutex = Mutex.new
    runs = 0

    assert_raises(ThreadError) do
      HireFire::ForkGuard.synchronize(mutex) do
        runs += 1
        raise ThreadError, "from the block"
      end
    end

    assert_equal 1, runs
    refute mutex.locked?
  end

  private

  def lock
    HireFire::ForkGuard.const_get(:LOCK)
  end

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

    pid = nil
    elapsed = seconds_to { pid = Process.fork { exit!(0) } }
    Process.wait(pid)
    elapsed
  ensure
    connecting&.join(5)
    acceptor&.join(5)
    server&.close
    WebMock.disable_net_connect!
  end
end
