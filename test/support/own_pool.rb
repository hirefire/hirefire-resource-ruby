# frozen_string_literal: true

module OwnPool
  def primary_checkouts_while_on_its_own_pool(model)
    primary = ActiveRecord::Base.connection_pool
    defined = []
    established = false
    model.establish_connection(ActiveRecord::Base.connection_db_config)
    established = true
    refute_same primary, model.connection_pool

    checkouts = 0
    %i[with_connection lease_connection checkout].each do |method_name|
      next unless primary.respond_to?(method_name)

      original = primary.method(method_name)
      primary.define_singleton_method(method_name) do |*args, **kwargs, &block|
        checkouts += 1
        original.call(*args, **kwargs, &block)
      end
      defined << method_name
    end
    yield
    checkouts
  ensure
    defined&.each { |method_name| primary.singleton_class.remove_method(method_name) }
    model.remove_connection if established
  end
end
