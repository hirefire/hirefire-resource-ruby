# frozen_string_literal: true

module HireFire
  module Identity
    extend self

    MAX_NAME_BYTES = 128
    ONE_OFF_DYNOS = %w[run release].freeze
    ONE_OFF_INSTANCES = %w[job- bld- dce-].freeze

    def resolve
      explicit || heroku_dyno || render_service
    end

    def explicit
      Env["HIREFIRE_SERVICE_NAME"]
    end

    def heroku_dyno
      dyno = Env["DYNO"]
      return unless dyno

      name = if dyno.include?(".")
        dyno.split(".").first
      else
        dyno.sub(/-[A-Za-z0-9]+-[A-Za-z0-9]+\z/, "")
      end
      name = name.to_s.strip
      name unless name.empty?
    end

    def render_service
      Env["RENDER_SERVICE_ID"]
    end

    def heroku_conflict?
      explicit && heroku_dyno && !explicit.casecmp?(heroku_dyno)
    end

    def one_off?
      heroku_one_off? || render_one_off?
    end

    def heroku_one_off?
      name = heroku_dyno
      !name.nil? && ONE_OFF_DYNOS.include?(name.downcase)
    end

    def render_one_off?
      instance = Env["RENDER_INSTANCE_ID"]
      !instance.nil? && instance.start_with?(*ONE_OFF_INSTANCES)
    end

    def platform_http_role?
      heroku_web_process? || render_web_service?
    end

    def heroku_web_process?
      name = heroku_dyno
      !name.nil? && name.casecmp?("web")
    end

    def render_web_service?
      type = Env["RENDER_SERVICE_TYPE"]
      !type.nil? && type.casecmp?("web")
    end
  end
end
