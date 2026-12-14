# frozen_string_literal: true

require "test_helper"

class HireFire::Macro::Helpers::ActiveRecordConnectionTest < Minitest::Test
  def setup
    super
    @host = Module.new do
      extend HireFire::Macro::Helpers::ActiveRecordConnection
      extend self

      def probe
        with_connection { :ran }
      end
    end
  end

  def test_yields_without_active_record
    assert_equal :ran, @host.probe
  end

  def test_uses_connection_pool_when_active_record_is_present
    pool = Object.new
    checked_out = false
    pool.define_singleton_method(:with_connection) do |&block|
      checked_out = true
      block.call
    end

    ar_base = Module.new
    ar_base.define_singleton_method(:connection_pool) { pool }
    active_record = Module.new
    active_record.const_set(:Base, ar_base)

    with_const(Object, :ActiveRecord, active_record) do
      assert_equal :ran, @host.probe
      assert checked_out
    end
  end

  def test_uses_the_pool_of_the_given_model_and_not_the_primary_pool
    primary = Object.new
    primary.define_singleton_method(:with_connection) { |&_block| raise "the primary pool was checked out" }
    ar_base = Module.new
    ar_base.define_singleton_method(:connection_pool) { primary }
    active_record = Module.new
    active_record.const_set(:Base, ar_base)

    pool = Object.new
    pool.define_singleton_method(:with_connection) { |&block| block.call(:queue_connection) }
    model = Object.new
    model.define_singleton_method(:connection_pool) { pool }
    host = @host
    host.define_singleton_method(:probe_model) { |target| with_connection(target) { |connection| connection } }

    with_const(Object, :ActiveRecord, active_record) do
      assert_equal :queue_connection, host.probe_model(model)
    end
  end

  def test_yields_nil_for_a_model_without_a_connection_pool
    host = @host
    host.define_singleton_method(:probe_model) { |target| with_connection(target) { |connection| [:ran, connection] } }

    assert_equal [:ran, nil], host.probe_model(Object.new)
  end

  def test_yields_when_active_record_lacks_connection_pool
    active_record = Module.new
    active_record.const_set(:Base, Module.new)

    with_const(Object, :ActiveRecord, active_record) do
      assert_equal :ran, @host.probe
    end
  end

  def test_passes_prevent_permanent_checkout_when_pool_supports_it
    seen_keyword = nil
    pool = Object.new
    pool.define_singleton_method(:with_connection) do |prevent_permanent_checkout: false, &block|
      seen_keyword = prevent_permanent_checkout
      block.call(:conn)
    end
    model = Object.new
    model.define_singleton_method(:connection_pool) { pool }
    host = @host
    host.define_singleton_method(:probe_model) { |target| with_connection(target) { |connection| connection } }

    assert_equal :conn, host.probe_model(model)
    assert_equal true, seen_keyword

    seen_kwargs = nil
    wrapper_pool = Object.new
    wrapper_pool.define_singleton_method(:with_connection) do |**kwargs, &block|
      seen_kwargs = kwargs
      block.call(:wrapped)
    end
    wrapper_model = Object.new
    wrapper_model.define_singleton_method(:connection_pool) { wrapper_pool }

    assert_equal :wrapped, host.probe_model(wrapper_model)
    assert_equal({prevent_permanent_checkout: true}, seen_kwargs)
  end
end
