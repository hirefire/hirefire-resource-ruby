# frozen_string_literal: true

module HireFire
  extend self

  def configure
    yield configuration
    start_if_token
    configuration
  end

  def boot
    configure { |_| }
  end

  def configuration
    @configuration || CONFIGURATION_LOCK.synchronize { @configuration ||= Configuration.new }
  end

  def reset
    current = HANDOFF_LOCK.synchronize do
      @handoffs = @handoff_watch = nil
      CONFIGURATION_LOCK.synchronize { @configuration.tap { @configuration = nil } }
    end
    current&.stop_dispatcher
    Plan.release_macros(current&.logger)
    nil
  end

  def install_fork_hooks!
    Process.singleton_class.prepend(ForkHook) if Process.respond_to?(:_fork)
  end

  def after_fork_in_child
    HANDOFF_LOCK.synchronize { @handoffs = @handoff_watch = nil }
    if prefork_web_handoff?(configuration) && !forked_for_a_job?
      configuration.dispatcher.start
    else
      configuration.dispatcher.abandon_inherited_state!
    end
  rescue => e
    Log.safe(configuration.logger, :error, "[HireFire] After-fork restart failed: #{Log.format_error(e)}")
  end

  def after_fork_in_parent(child)
    config = configuration
    return unless prefork_web_handoff?(config)
    return if forked_for_a_job?

    HANDOFF_LOCK.synchronize do
      current = CONFIGURATION_LOCK.synchronize { @configuration }
      return unless current.equal?(config) && prefork_web_handoff?(current)

      current.stop_dispatcher(flush: false)
      (@handoffs ||= []) << child
      @handoff_watch ||= watch_handoffs
    end
  rescue => e
    Log.safe(configuration.logger, :error, "[HireFire] After-fork parent stop failed: #{Log.format_error(e)}")
  end

  def after_daemon(restart)
    HANDOFF_LOCK.synchronize { @handoffs = @handoff_watch = nil }
    if restart
      configuration.dispatcher.start
    elsif @configuration
      @configuration.dispatcher.abandon_inherited_state!
    end
  rescue => e
    Log.safe(configuration.logger, :error, "[HireFire] After-daemon restart failed: #{Log.format_error(e)}")
  end

  module ForkHook
    def _fork
      pid = ForkGuard.hold { super() }
      if pid == 0
        HireFire.after_fork_in_child
      else
        HireFire.after_fork_in_parent(pid)
      end
      pid
    end

    def daemon(*args)
      running = !!HireFire.instance_variable_get(:@configuration)&.dispatcher_running?
      ForkGuard.hold { super(*args) }.tap { HireFire.after_daemon(running) }
    end
  end
  private_constant :ForkHook

  HANDOFF_LOCK = Mutex.new
  private_constant :HANDOFF_LOCK

  CONFIGURATION_LOCK = Mutex.new
  private_constant :CONFIGURATION_LOCK

  JOB_FORKERS = %r{/lib/resque/worker\.rb\z}
  private_constant :JOB_FORKERS

  private

  def prefork_web_handoff?(config)
    config.prefork_web_handoff? && config.token && !Identity.one_off?
  end

  def forked_for_a_job?
    caller_locations.any? { |location| JOB_FORKERS.match?(location.absolute_path.to_s) }
  end

  def watch_handoffs
    thread = Thread.new do
      sleep(Dispatcher::Session::TICK) until handoffs_settled?
    rescue => e
      HANDOFF_LOCK.synchronize do
        @handoffs = @handoff_watch = nil if @handoff_watch.equal?(Thread.current)
      end
      Log.safe(configuration.logger, :error, "[HireFire] After-fork resume failed: #{Log.format_error(e)}")
    end
    thread.name = "hirefire-handoff"
    thread.thread_variable_set(:fork_safe, true)
    thread
  end

  def handoffs_settled?
    HANDOFF_LOCK.synchronize do
      return true unless @handoff_watch.equal?(Thread.current)

      if @handoffs && !configuration.dispatcher.running?
        return false if @handoffs.keep_if { |child| process_alive?(child) }.any?

        start_if_token
      end
      @handoffs = @handoff_watch = nil
      true
    end
  end

  def process_alive?(pid)
    Process.kill(0, pid)
    true
  rescue Errno::ESRCH
    false
  rescue Errno::EPERM
    true
  end

  def start_if_token
    return unless configuration.token
    return if Identity.one_off?

    configuration.dispatcher.start
  end
end

HireFire.install_fork_hooks!

at_exit do
  HireFire.instance_variable_get(:@configuration)&.stop_dispatcher
rescue
  nil
end
