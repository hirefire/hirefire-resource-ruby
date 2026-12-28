# frozen_string_literal: true

require "test_helper"

class HireFire::IdentityTest < Minitest::Test
  def test_resolves_to_nil_when_nothing_is_set
    assert_nil HireFire::Identity.resolve
  end

  def test_explicit_service_name_wins
    ENV["HIREFIRE_SERVICE_NAME"] = "clock"
    ENV["DYNO"] = "web.1"
    ENV["RENDER_SERVICE_ID"] = "srv-d5abc1def2gh3ijk4lm0"
    assert_equal "clock", HireFire::Identity.resolve
  end

  def test_falls_back_to_heroku_dyno_prefix
    ENV["DYNO"] = "worker.42"
    assert_equal "worker", HireFire::Identity.resolve
  end

  def test_resolves_fir_pod_names
    ENV["DYNO"] = "web-5fb9c979-lft2l"
    assert_equal "web", HireFire::Identity.resolve
  end

  def test_resolves_fir_pod_names_with_mixed_case_suffixes
    ENV["DYNO"] = "web-12A34B56D-E78F9"
    assert_equal "web", HireFire::Identity.resolve
  end

  def test_resolves_fir_pod_names_with_underscores
    ENV["DYNO"] = "worker_latency-6d7f788ddb-cdct6"
    assert_equal "worker_latency", HireFire::Identity.resolve
  end

  def test_fir_pod_name_preserves_dashes_inside_the_process_name
    ENV["DYNO"] = "my-worker-5fb9c979-lft2l"
    assert_equal "my-worker", HireFire::Identity.resolve
  end

  def test_resolves_fir_worker_latency_hyphen_name
    ENV["DYNO"] = "worker-latency-6d7f788ddb-cdct6"
    assert_equal "worker-latency", HireFire::Identity.resolve
  end

  def test_cedar_worker_latency_dot_suffix_keeps_underscore
    ENV["DYNO"] = "worker_latency.1"
    assert_equal "worker_latency", HireFire::Identity.resolve
  end

  def test_falls_back_to_the_id_of_the_render_service_and_not_to_its_name
    ENV["RENDER_SERVICE_NAME"] = "background-worker-x1y2"
    assert_nil HireFire::Identity.resolve

    ENV["RENDER_SERVICE_ID"] = "srv-d5abc1def2gh3ijk4lm0"
    assert_equal "srv-d5abc1def2gh3ijk4lm0", HireFire::Identity.resolve
  end

  def test_blank_values_are_ignored
    ENV["HIREFIRE_SERVICE_NAME"] = ""
    ENV["DYNO"] = "web.1"
    assert_equal "web", HireFire::Identity.resolve
  end

  def test_strips_whitespace_from_identity_env
    ENV["HIREFIRE_SERVICE_NAME"] = "  clock  \n"
    assert_equal "clock", HireFire::Identity.resolve

    ENV["HIREFIRE_SERVICE_NAME"] = nil
    ENV["DYNO"] = "  worker.1  "
    assert_equal "worker", HireFire::Identity.resolve

    ENV["DYNO"] = nil
    ENV["RENDER_SERVICE_ID"] = "\tsrv-d5abc1def2gh3ijk4lm0\t"
    assert_equal "srv-d5abc1def2gh3ijk4lm0", HireFire::Identity.resolve
  end

  def test_whitespace_only_identity_env_is_absent
    ENV["HIREFIRE_SERVICE_NAME"] = "   "
    ENV["DYNO"] = "web.1"
    assert_equal "web", HireFire::Identity.resolve
  end

  def test_heroku_conflict_when_explicit_disagrees_with_dyno_prefix
    ENV["HIREFIRE_SERVICE_NAME"] = "web"
    ENV["DYNO"] = "worker.1"
    assert HireFire::Identity.heroku_conflict?
  end

  def test_no_heroku_conflict_when_they_agree
    ENV["HIREFIRE_SERVICE_NAME"] = "worker"
    ENV["DYNO"] = "worker.1"
    refute HireFire::Identity.heroku_conflict?
  end

  def test_no_heroku_conflict_without_dyno
    ENV["HIREFIRE_SERVICE_NAME"] = "web"
    refute HireFire::Identity.heroku_conflict?
  end

  def test_no_heroku_conflict_when_names_differ_only_in_case
    ENV["HIREFIRE_SERVICE_NAME"] = "Worker"
    ENV["DYNO"] = "worker.1"
    refute HireFire::Identity.heroku_conflict?
  end

  def test_heroku_dyno_takes_precedence_over_the_render_service
    ENV["DYNO"] = "worker.1"
    ENV["RENDER_SERVICE_ID"] = "srv-d5abc1def2gh3ijk4lm0"
    assert_equal "worker", HireFire::Identity.resolve
  end

  def test_dyno_name_without_a_suffix_is_returned_as_is
    ENV["DYNO"] = "web"
    assert_equal "web", HireFire::Identity.resolve
  end

  def test_dyno_name_with_a_single_trailing_segment_is_preserved
    ENV["DYNO"] = "worker-abc123"
    assert_equal "worker-abc123", HireFire::Identity.resolve
  end

  def test_the_name_cut_from_the_dyno_is_read_without_surrounding_whitespace
    ENV["DYNO"] = "web .1"

    assert_equal "web", HireFire::Identity.heroku_dyno
    assert_equal "web", HireFire::Identity.resolve
  end

  def test_dyno_that_strips_to_empty_is_unresolved
    ENV["DYNO"] = ".1"
    assert_nil HireFire::Identity.resolve

    ENV["DYNO"] = "-ab-cd"
    assert_nil HireFire::Identity.resolve
  end

  def test_platform_http_role_heroku_cedar_web
    ENV["DYNO"] = "web.1"
    assert HireFire::Identity.heroku_web_process?
    assert HireFire::Identity.platform_http_role?
  end

  def test_platform_http_role_heroku_fir_web
    ENV["DYNO"] = "web-5fb9c979-lft2l"
    assert HireFire::Identity.heroku_web_process?
    assert HireFire::Identity.platform_http_role?
  end

  def test_platform_http_role_heroku_worker_is_not_web
    %w[worker.1 worker.42].each do |dyno|
      ENV["DYNO"] = dyno
      refute HireFire::Identity.heroku_web_process?, dyno
      refute HireFire::Identity.platform_http_role?, dyno
    end
  end

  def test_platform_http_role_uses_dyno_not_explicit_service_name
    ENV["HIREFIRE_SERVICE_NAME"] = "web"
    ENV["DYNO"] = "worker.1"
    refute HireFire::Identity.platform_http_role?
  end

  def test_platform_http_role_render_web_service_type
    ENV["RENDER_SERVICE_TYPE"] = "web"
    assert HireFire::Identity.render_web_service?
    assert HireFire::Identity.platform_http_role?
  end

  def test_platform_http_role_is_case_insensitive
    ENV["DYNO"] = "Web.1"
    assert HireFire::Identity.platform_http_role?

    ENV["DYNO"] = nil
    ENV["RENDER_SERVICE_TYPE"] = "Web"
    assert HireFire::Identity.platform_http_role?
  end

  def test_platform_http_role_render_worker_type
    ENV["RENDER_SERVICE_TYPE"] = "worker"
    refute HireFire::Identity.render_web_service?
    refute HireFire::Identity.platform_http_role?
  end

  def test_platform_http_role_render_pserv_is_not_web_role
    ENV["RENDER_SERVICE_TYPE"] = "pserv"
    refute HireFire::Identity.platform_http_role?
  end

  def test_platform_http_role_false_with_no_platform_env
    refute HireFire::Identity.platform_http_role?
    refute HireFire::Identity.heroku_web_process?
    refute HireFire::Identity.render_web_service?
  end

  def test_heroku_web_process_rejects_names_that_only_start_with_web
    %w[webworker.1 webbing.1 web_service.1].each do |dyno|
      ENV["DYNO"] = dyno
      refute HireFire::Identity.heroku_web_process?, dyno
      refute HireFire::Identity.platform_http_role?, dyno
    end
  end

  def test_heroku_web_process_rejects_fir_web_worker_hyphen_name
    ENV["DYNO"] = "web-worker-5fb9c979-lft2l"
    assert_equal "web-worker", HireFire::Identity.resolve
    refute HireFire::Identity.heroku_web_process?
    refute HireFire::Identity.platform_http_role?
  end

  def test_heroku_web_process_rejects_fir_worker
    ENV["DYNO"] = "worker-12a34b56d-e78f9"
    refute HireFire::Identity.heroku_web_process?
    refute HireFire::Identity.platform_http_role?
  end

  def test_one_off_is_true_for_the_heroku_run_and_release_dynos
    %w[run.4821 release.7310 RUN.12 run-a1b2c3d4-xyz12].each do |dyno|
      ENV["DYNO"] = dyno
      assert HireFire::Identity.one_off?, "#{dyno} was not seen as a one-off dyno"
    end
  end

  def test_one_off_is_false_for_formation_dynos_and_without_a_dyno
    assert_equal %w[run release], HireFire::Identity::ONE_OFF_DYNOS
    refute HireFire::Identity.one_off?
    %w[web.1 worker.2 scheduler.5512 runner.1 released.1].each do |dyno|
      ENV["DYNO"] = dyno
      refute HireFire::Identity.one_off?, "#{dyno} was seen as a one-off dyno"
    end
  end

  def test_one_off_reads_the_dyno_and_not_the_explicit_service_name
    ENV["HIREFIRE_SERVICE_NAME"] = "run"
    refute HireFire::Identity.one_off?

    ENV["HIREFIRE_SERVICE_NAME"] = "web"
    ENV["DYNO"] = "release.7310"
    assert HireFire::Identity.one_off?
  end

  def test_one_off_is_true_for_the_jobs_builds_and_pre_deploy_commands_of_render
    ENV["RENDER_SERVICE_ID"] = "srv-d5abc1def2gh3ijk4lm0"
    %w[job-d5abc1def2gh3ijk4lm0 bld-d5abc1def2gh3ijk4lm0 dce-d5abc1def2gh3ijk4lm0].each do |instance|
      ENV["RENDER_INSTANCE_ID"] = instance
      assert HireFire::Identity.one_off?, "#{instance} was not seen as a one-off process"
    end
  end

  def test_one_off_is_false_for_the_instances_of_a_render_service
    assert_equal %w[job- bld- dce-], HireFire::Identity::ONE_OFF_INSTANCES
    ENV["RENDER_SERVICE_ID"] = "srv-d5abc1def2gh3ijk4lm0"
    ["srv-d5abc1def2gh3ijk4lm0-7c9d8f6b5-xk2lp", "srv-job-bld-dce-", "jobs", " ", nil].each do |instance|
      ENV["RENDER_INSTANCE_ID"] = instance
      refute HireFire::Identity.one_off?, "#{instance.inspect} was seen as a one-off process"
    end
  end

  def test_heroku_conflict_false_when_only_dyno_present
    ENV["DYNO"] = "web.1"
    refute HireFire::Identity.heroku_conflict?
  end

  def test_render_service_type_blank_is_not_web_role
    ENV["RENDER_SERVICE_TYPE"] = "   "
    refute HireFire::Identity.render_web_service?
    refute HireFire::Identity.platform_http_role?
  end
end
