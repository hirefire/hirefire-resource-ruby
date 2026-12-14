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
    config, handing_off = ForkGuard.synchronize(HANDOFF_LOCK) do
      was_handing_off = !@handoffs.nil?
      @handoffs = @handoff_watch = nil
      [ForkGuard.synchronize(CONFIGURATION_LOCK) { @configuration }, was_handing_off]
    end
    unless config
      Plan.reinit_macros_after_fork(nil)
      return
    end

    if prefork_web_handoff?(config) && (handing_off || config.dispatcher_active_for_fork?) && !forked_for_a_job?
      config.dispatcher.start
    else
      config.dispatcher.abandon_inherited_state!
    end
  rescue => e
    Log.safe(config&.logger, :error, "[HireFire] After-fork restart failed: #{Log.format_error(e)}")
  end

  def after_fork_in_parent(child)
    config = ForkGuard.synchronize(CONFIGURATION_LOCK) { @configuration }
    return unless config && prefork_web_handoff?(config)
    return if forked_for_a_job?

    ForkGuard.synchronize(HANDOFF_LOCK) do
      current = ForkGuard.synchronize(CONFIGURATION_LOCK) { @configuration }
      return unless current.equal?(config) && prefork_web_handoff?(current)
      return unless !@handoffs.nil? || current.dispatcher_live?

      created = @handoffs.nil?
      @handoffs ||= []
      begin
        current.stop_dispatcher(flush: false)
      rescue
        @handoffs = nil if created
        raise
      end
      @handoffs << child
      @handoff_watch ||= watch_handoffs(current)
    end
  rescue => e
    Log.safe(config&.logger, :error, "[HireFire] After-fork parent stop failed: #{Log.format_error(e)}")
  end

  def after_daemon(restart)
    config = ForkGuard.synchronize(HANDOFF_LOCK) do
      @handoffs = @handoff_watch = nil
      ForkGuard.synchronize(CONFIGURATION_LOCK) { @configuration }
    end
    if restart
      config ||= configuration
      config.dispatcher.start
    elsif config
      config.dispatcher.abandon_inherited_state!
    end
  rescue => e
    Log.safe(config&.logger, :error, "[HireFire] After-daemon restart failed: #{Log.format_error(e)}")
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

  def watch_handoffs(config)
    thread = Thread.new do
      sleep(Dispatcher::Session::TICK) until handoffs_settled?(config)
    rescue => e
      HANDOFF_LOCK.synchronize do
        @handoff_watch = nil if @handoff_watch.equal?(Thread.current)
      end
      Log.safe(config.logger, :error, "[HireFire] After-fork resume failed: #{Log.format_error(e)}")
    end
    thread.name = "hirefire-handoff"
    thread.thread_variable_set(:fork_safe, true)
    thread
  end

  def handoffs_settled?(config)
    HANDOFF_LOCK.synchronize do
      return true unless @handoff_watch.equal?(Thread.current)

      current = CONFIGURATION_LOCK.synchronize { @configuration }
      if @handoffs && current.equal?(config) && !current.dispatcher_running?
        return false if @handoffs.keep_if { |child| process_alive?(child) }.any?

        start_if_token(current)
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

  def start_if_token(config = configuration)
    return unless config.token
    return if Identity.one_off?

    config.dispatcher.start
  end
end

HireFire.install_fork_hooks!

at_exit do
  HireFire.instance_variable_get(:@configuration)&.stop_dispatcher
rescue
  nil
end
