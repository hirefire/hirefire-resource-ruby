# frozen_string_literal: true

require "test_helper"
require "support/fake_server"
require "tmpdir"
require "rbconfig"

class HireFire::WireTest < Minitest::Test
  EPOCH = 1_767_225_600
  UUID = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/
  GRANT_HEADERS = {
    "HireFire-Lease-Granted" => "true",
    "HireFire-Lease-TTL" => "5",
    "HireFire-Sample-Frequency" => "15"
  }.freeze
  WORKER_PLAN = JSON.generate("job_queues" => [{"name" => "worker", "strategy" => "jqs"}]).freeze
  GRANT = {status: 200, headers: GRANT_HEADERS, body: WORKER_PLAN}.freeze
  NO_GRANT = {status: 200, headers: {"HireFire-Lease-Granted" => "false", "HireFire-Lease-TTL" => "5"}}.freeze
  APP = ->(_env) { [200, {}, ["served"]] }
  CHUNKED_GRANT = {
    raw: "HTTP/1.1 200 OK\r\nHireFire-Lease-Granted: true\r\nTransfer-Encoding: chunked\r\n\r\n" +
      ("10000\r\n#{"x" * 65_536}\r\n" * 3) + "0\r\n\r\n"
  }.freeze

  def setup
    super
    WebMock.disable_net_connect!(allow_localhost: true)
    @log = capture_logs
    @ingest = {status: 200}
    @lease = NO_GRANT
    @server = FakeServer.new do |request|
      action = (request.path == "/metrics/lease") ? @lease : @ingest
      action.respond_to?(:call) ? action.call(request) : action
    end
    ENV["HIREFIRE_TOKEN"] = "wire-token"
    ENV["HIREFIRE_DATA_URL"] = @server.url
  end

  def teardown
    HireFire.configuration.stop_dispatcher(flush: false)
    @server.stop
    WebMock.disable_net_connect!
    super
  end

  def test_the_first_request_of_a_web_process_carries_its_request_queue_time
    ENV["DYNO"] = "web.1"

    Timecop.freeze(Time.at(EPOCH)) do
      serve_request(queued_for: 0.025)
      request = wait_for_request("/metrics/ingest")

      assert_equal "POST", request.verb
      assert_equal "application/json", request.header("Content-Type")
      assert_equal "Bearer wire-token", request.header("Authorization")
      assert_equal "hirefire-resource-ruby/#{HireFire::VERSION}", request.header("User-Agent")
      assert_nil request.header("HireFire-Agent")
      assert_equal %([{"name":"web","metrics":{"rqt":{"#{EPOCH}":[25.0,1]}}}]), request.body
    end
  end

  def test_a_stop_with_a_final_flush_closes_the_connection
    ENV["DYNO"] = "web.1"
    serve_request(queued_for: 0.025)
    wait_for_request("/metrics/ingest")
    assert_operator @server.open_sockets, :>=, 1

    HireFire.configuration.stop_dispatcher

    wait_for("the server to see the connection closed") { @server.open_sockets.zero? }
  end

  def test_a_stop_without_a_final_flush_closes_the_connections_of_a_worker
    @lease = GRANT
    HireFire.configure { |config| config.dyno(:worker) { 42 } }
    wait_for_request("/metrics/lease")
    wait_for_request("/metrics/ingest")
    assert_operator @server.open_sockets, :>=, 2

    HireFire.configuration.stop_dispatcher(flush: false)

    wait_for("the server to see both connections closed") { @server.open_sockets.zero? }
  end

  def test_the_final_flush_goes_out_on_the_connection_the_dispatch_loop_had
    ENV["DYNO"] = "web.1"
    serve_request(queued_for: 0.025)
    wait_for_request("/metrics/ingest")
    connections = @server.accepted
    requests = @server.requests.size
    serve_request(queued_for: 0.025)

    HireFire.configuration.stop_dispatcher

    assert_operator @server.requests.size, :>, requests
    assert_equal connections, @server.accepted
  end

  def test_an_idle_web_process_reports_the_current_second_as_empty
    ENV["DYNO"] = "web.1"

    Timecop.freeze(Time.at(EPOCH)) do
      HireFire.configure { |_| }

      assert_equal %([{"name":"web","metrics":{"rqt":{"#{EPOCH}":[]}}}]), wait_for_request("/metrics/ingest").body
    end
  end

  def test_a_process_with_a_sampler_asks_for_the_lease_and_reports_what_the_plan_names
    @lease = GRANT

    HireFire.configure { |config| config.dyno(:worker) { 42 } }
    lease = wait_for_request("/metrics/lease")
    ingest = wait_for_request("/metrics/ingest")

    assert_equal "POST", lease.verb
    assert_equal "", lease.body
    assert_equal "Bearer wire-token", lease.header("Authorization")
    assert_equal "hirefire-resource-ruby/#{HireFire::VERSION}", lease.header("User-Agent")
    assert_nil lease.header("HireFire-Agent")
    assert_match UUID, lease.header("HireFire-Process-ID")
    assert_nil lease.header("HireFire-Process-Name")
    assert_match(/\A\[\{"name":"worker","metrics":\{"jqs":\{"\d{10}":42\}\}\}\]\z/, ingest.body)
  end

  def test_a_process_on_render_reports_as_the_id_of_its_service_and_samples_for_the_names_of_the_plan
    ENV["RENDER_SERVICE_ID"] = "srv-d5abc1def2gh3ijk4lm0"
    ENV["RENDER_SERVICE_NAME"] = "worker-x1y2"
    ENV["RENDER_SERVICE_TYPE"] = "web"
    ENV["RENDER_INSTANCE_ID"] = "srv-d5abc1def2gh3ijk4lm0-7c9d8f6b5-xk2lp"
    @lease = GRANT

    HireFire.configure { |config| config.dyno(:worker) { 42 } }
    lease = wait_for_request("/metrics/lease")
    wait_for("a report of the sampler") { reports.any? { |report| report["name"] == "worker" } }

    assert_equal "srv-d5abc1def2gh3ijk4lm0", lease.header("HireFire-Process-Name")
    assert_equal ["srv-d5abc1def2gh3ijk4lm0", "worker"], reports.map { |report| report["name"] }.uniq.sort
  end

  def test_a_process_that_is_not_granted_the_lease_reports_no_job_metrics
    @lease = NO_GRANT.merge(body: WORKER_PLAN)
    sampled = false

    with_const(HireFire::Dispatcher::Session, :TICK, 0.05) do
      HireFire.configure do |config|
        config.dyno(:worker) do
          sampled = true
          42
        end
      end
      wait_for_request("/metrics/lease")
      sleep(0.2)
      HireFire.configuration.stop_dispatcher
    end

    refute sampled
    assert_equal ["/metrics/lease"], @server.requests.map(&:path)
  end

  def test_a_process_without_a_sampler_or_a_job_library_does_not_ask_for_the_lease
    ENV["DYNO"] = "web.1"

    Timecop.freeze(Time.at(EPOCH)) do
      HireFire.configure { |_| }
      wait_for_request("/metrics/ingest")
      HireFire.configuration.stop_dispatcher

      assert_equal ["/metrics/ingest"], @server.requests.map(&:path).uniq
    end
  end

  def test_the_server_counts_only_the_requests_that_carry_the_token_header
    ENV["DYNO"] = "web.1"
    socket = TCPSocket.new("127.0.0.1", @server.port)
    socket.write("GET /stranger HTTP/1.1\r\nHost: 127.0.0.1\r\nUser-Agent: Go-http-client/1.1\r\n\r\n")
    reply = Timeout.timeout(5) { socket.read }

    assert_match(/\AHTTP\/1\.1 404 /, reply)
    assert_empty @server.requests
    assert_empty @server.request_counts
    assert_equal 0, @server.accepted
    assert_includes @server.ignored.map(&:path), "/stranger"

    HireFire.configure { |_| }
    wait_for_request("/metrics/ingest")

    assert_equal ["/metrics/ingest"], @server.requests.map(&:path).uniq
    assert_equal ["/metrics/ingest"], @server.request_counts.keys
    assert_equal 1, @server.accepted
  ensure
    socket&.close
  end

  def test_a_process_without_a_token_opens_no_connection
    ENV["HIREFIRE_TOKEN"] = nil
    ENV["DYNO"] = "web.1"

    HireFire.configure { |config| config.dyno(:worker) { 42 } }
    serve_request(queued_for: 0.025)

    refute HireFire.configuration.dispatcher.running?
    assert_equal 0, @server.accepted
    assert_empty @server.ignored.map(&:path).grep(%r{\A/metrics/})
  end

  def test_stop_sends_what_is_still_buffered
    ENV["DYNO"] = "web.1"

    Timecop.freeze(Time.at(EPOCH)) do
      HireFire.configure { |_| }
      wait_for_request("/metrics/ingest")
      serve_request(queued_for: 0.04)
      HireFire.configuration.stop_dispatcher

      assert_equal %([{"name":"web","metrics":{"rqt":{"#{EPOCH}":[40.0,1]}}}]), @server.requests.last.body
    end
  end

  def test_the_child_of_a_forking_worker_opens_no_connection
    skip "Process.fork unavailable" unless Process.respond_to?(:fork)
    ENV["HIREFIRE_SERVICE_NAME"] = "worker"
    @lease = GRANT

    HireFire.configure { |config| config.dyno(:worker) { 42 } }
    wait_for_request("/metrics/ingest")
    accepted = @server.accepted
    pid = Process.fork do
      sleep(0.2)
      HireFire.configuration.stop_dispatcher
      exit!(0)
    end
    Process.wait(pid)

    assert_equal accepted, @server.accepted
    assert HireFire.configuration.dispatcher.running?
  end

  def test_a_failed_dispatch_is_logged_and_the_next_one_succeeds
    ENV["DYNO"] = "web.1"
    attempts = 0
    @ingest = lambda do |_request|
      attempts += 1
      (attempts <= 2) ? {status: 500} : {status: 200}
    end

    HireFire.configure { |_| }
    wait_for_log("Dispatch error: HireFire::Errors::RequestError: Ingest request failed with 500 status.")
    wait_for_log("Dispatch recovered after 2 failed attempts.", seconds: 10)

    assert_operator attempts, :>=, 3
    assert HireFire.configuration.dispatcher.running?
    HireFire.configuration.stop_dispatcher(flush: false)
    wait_for("the dispatch thread to exit") { Thread.list.none? { |thread| thread.name == "hirefire-dispatch" } }
    assert_equal 1, @log.string.scan("Dispatch error").size
  end

  INGEST_FAULTS = {
    "a_reset_connection" => [{then: :reset}, "Dispatch error: HireFire::Errors::RequestError: Network error ("],
    "a_closed_connection" => [{then: :close}, "Dispatch error: HireFire::Errors::RequestError: Network error ("],
    "a_reply_that_is_not_http" => [{raw: "\x00\xFFthis is not http\r\n\r\n".b, after: :close}, "Dispatch error: HireFire::Errors::RequestError: Network error (Net::HTTPBadResponse"],
    "a_redirect" => [{status: 302, headers: {"Location" => "/elsewhere"}}, "Dispatch error: HireFire::Errors::RequestError: Ingest request failed with 302 status."],
    "a_rate_limit" => [{status: 429, headers: {"Retry-After" => "30"}}, "Dispatch error: HireFire::Errors::RequestError: Ingest request failed with 429 status."],
    "an_unavailable_server" => [{status: 503}, "Dispatch error: HireFire::Errors::RequestError: Ingest request failed with 503 status."],
    "a_rejected_payload" => [{status: 413}, "Dropped metrics payload: 52 bytes server rejected (413)."]
  }.freeze

  INGEST_FAULTS.each do |name, (action, message)|
    define_method(:"test_#{name}_is_logged_and_leaves_the_host_and_the_dispatcher_running") do
      ENV["DYNO"] = "web.1"
      @ingest = action

      Timecop.freeze(Time.at(EPOCH)) do
        HireFire.configure { |_| }
        wait_for_log(message)

        assert_equal [200, {}, ["served"]], serve_request(queued_for: 0.025)
        assert HireFire.configuration.dispatcher.running?
      end
    end
  end

  def test_a_rejected_token_is_not_logged
    ENV["DYNO"] = "web.1"
    @ingest = {status: 401}

    Timecop.freeze(Time.at(EPOCH)) do
      HireFire.configure { |_| }
      wait_for_request("/metrics/ingest")
      HireFire.configuration.stop_dispatcher(flush: false)
      wait_for("the dispatch thread to exit") { Thread.list.none? { |thread| thread.name == "hirefire-dispatch" } }

      assert_equal ["Starting dispatcher.", "Dispatcher stopped."], log_messages
    end
  end

  def test_a_refused_connection_is_logged_and_leaves_the_dispatcher_running
    ENV["DYNO"] = "web.1"
    closed = TCPServer.new("127.0.0.1", 0)
    ENV["HIREFIRE_DATA_URL"] = "http://127.0.0.1:#{closed.addr[1]}"
    closed.close

    HireFire.configure { |_| }
    wait_for_log("Dispatch error: HireFire::Errors::RequestError: Network error (Errno::ECONNREFUSED")

    assert HireFire.configuration.dispatcher.running?
  end

  def test_a_server_whose_certificate_cannot_be_verified_receives_no_request
    ENV["DYNO"] = "web.1"
    listener = TCPServer.new("127.0.0.1", 0)
    port = listener.addr[1]
    tls = OpenSSL::SSL::SSLServer.new(listener, self_signed_context)
    received = Queue.new
    acceptor = Thread.new do
      loop do
        client = tls.accept
        received << client.readpartial(4096)
        client.close
      rescue OpenSSL::SSL::SSLError, EOFError, Errno::ECONNRESET, Errno::EPIPE
        next
      rescue IOError, SystemCallError
        break
      end
    end
    ENV["HIREFIRE_DATA_URL"] = "https://127.0.0.1:#{port}"

    HireFire.configure { |_| }
    wait_for_log("Dispatch error: HireFire::Errors::RequestError: Network error (OpenSSL::SSL::SSLError")

    assert_includes @log.string, "certificate verify failed"
    assert HireFire.configuration.dispatcher.running?
    HireFire.configuration.stop_dispatcher(flush: false)
    unverified = OpenSSL::SSL::SSLContext.new.tap { |context| context.verify_mode = OpenSSL::SSL::VERIFY_NONE }
    control = OpenSSL::SSL::SSLSocket.new(TCPSocket.new("127.0.0.1", port), unverified)
    control.connect
    control.write("control")
    control.close
    wait_for("the control message") { !received.empty? }
    assert_equal ["control"], Array.new(received.size) { received.pop }
  ensure
    listener&.close
    acceptor&.join(1)
  end

  LEASE_FAULTS = {
    "a_grant_that_is_not_json" => ["{not json", "Lease grant body was not valid JSON. Plan ignored."],
    "a_grant_with_a_binary_body" => ["\xFF\xFE\x00\x01{".b, "Lease grant body was not valid JSON. Plan ignored."],
    "a_grant_that_is_not_an_object" => ["[1,2]", "Lease grant body was not a JSON object. Plan ignored."],
    "a_grant_without_a_list_of_entries" => [%({"job_queues":"worker"}), "Lease grant body job_queues was not an array. Plan ignored."],
    "a_grant_with_entries_of_the_wrong_shape" => [JSON.generate("job_queues" => [1, "two", nil, {"name" => 5}]), "Lease plan skipped 4 invalid job queue entries."],
    "a_grant_over_the_size_limit" => [JSON.generate("job_queues" => Array.new(4000) { |index| {"name" => "queue-#{index}", "strategy" => "jqs", "queues" => ["q#{index}"]} }), "HireFire::Errors::RequestError: Response body exceeded 131072 bytes (status 200)."],
    "a_chunked_grant_over_the_size_limit" => [:chunked, "HireFire::Errors::RequestError: Response body exceeded 131072 bytes (status 200)."]
  }.freeze

  LEASE_FAULTS.each do |name, (body, message)|
    define_method(:"test_#{name}_is_logged_and_samples_nothing") do
      @lease = (body == :chunked) ? CHUNKED_GRANT : {status: 200, headers: GRANT_HEADERS, body: body}

      Timecop.freeze(Time.at(EPOCH)) do
        HireFire.configure { |config| config.dyno(:worker) { 42 } }
        wait_for_log(message)
        HireFire.configuration.stop_dispatcher

        assert_equal ["/metrics/lease"], @server.requests.map(&:path)
      end
    end
  end

  def test_a_server_that_never_answers_fails_the_request_at_the_deadline_and_stop_returns_soon_after
    ENV["DYNO"] = "web.1"
    @ingest = {then: :stall}

    with_client_timeout(0.3) do
      HireFire.configure { |_| }
      wait_for_log("Dispatch error: HireFire::Errors::RequestError: Request timed out.")

      assert_operator seconds_to { HireFire.configuration.stop_dispatcher }, :<, 2
      assert_equal [200, {}, ["served"]], serve_request(queued_for: 0.025)
    end
  end

  def test_a_response_that_arrives_one_byte_at_a_time_fails_the_request_at_the_deadline
    ENV["DYNO"] = "web.1"
    @ingest = {status: 200, body: "x" * 40, drip: 0.1}

    with_client_timeout(0.3) do
      HireFire.configure { |_| }
      wait_for_log("Dispatch error: HireFire::Errors::RequestError: Request timed out.")

      assert_operator seconds_to { HireFire.configuration.stop_dispatcher }, :<, 2
    end
  end

  def test_a_tls_handshake_that_gets_no_answer_fails_the_request_at_the_deadline
    ENV["DYNO"] = "web.1"
    ENV["HIREFIRE_DATA_URL"] = "https://127.0.0.1:#{@server.port}"
    @server.on_accept = :stall

    with_client_timeout(0.3) do
      HireFire.configure { |_| }
      wait_for_log("Dispatch error: HireFire::Errors::RequestError: Request timed out.")

      assert HireFire.configuration.dispatcher.running?
      assert_operator seconds_to { HireFire.configuration.stop_dispatcher(flush: false) }, :<, 2
    end
  end

  def test_a_slow_answer_inside_the_deadline_is_a_success
    ENV["DYNO"] = "web.1"
    @ingest = {status: 200, delay: 0.2}

    with_client_timeout(1) do
      HireFire.configure { |_| }
      wait_for_request("/metrics/ingest")
      HireFire.configuration.stop_dispatcher(flush: false)
      wait_for("the dispatch thread to exit") { Thread.list.none? { |thread| thread.name == "hirefire-dispatch" } }

      assert_equal ["Starting dispatcher.", "Dispatcher stopped."], log_messages
    end
  end

  def test_a_failed_lease_request_is_logged_and_leaves_the_dispatcher_running
    @lease = {status: 500}

    HireFire.configure { |config| config.dyno(:worker) { 42 } }
    wait_for_log("Lease request error: HireFire::Errors::RequestError: Lease request failed with 500 status.")

    assert HireFire.configuration.dispatcher.running?
  end

  def test_a_process_that_daemonizes_keeps_reporting
    skip "Process.fork unavailable" unless Process.respond_to?(:fork)
    Dir.mktmpdir("hirefire-daemon") do |dir|
      go = File.join(dir, "go")
      pid_file = File.join(dir, "pid")
      script = <<~RUBY
        require "hirefire-resource"
        require "logger"
        HireFire.configure { |config| config.logger = Logger.new(File::NULL) }
        sleep(0.01) until File.exist?(ARGV[0])
        Process.daemon(true, true)
        File.write(ARGV[1], Process.pid.to_s)
        sleep(10)
      RUBY
      env = {"HIREFIRE_TOKEN" => "wire-token", "HIREFIRE_DATA_URL" => @server.url, "DYNO" => "web.1", "RUBYOPT" => nil}
      starter = Process.spawn(env, RbConfig.ruby, "-I", File.expand_path("../../lib", __dir__), "-e", script, go, pid_file)

      wait_for_request("/metrics/ingest")
      before = @server.requests.size
      File.write(go, "")
      Process.wait(starter)
      starter = nil
      wait_for("the pid of the daemon") { File.exist?(pid_file) && !File.read(pid_file).empty? }

      wait_for("a request from the daemon") { @server.accepted >= 2 && @server.requests.size > before }
      assert_operator @server.accepted, :>=, 2
    ensure
      kill_process(File.read(pid_file).to_i) if pid_file && File.exist?(pid_file)
      if starter
        kill_process(starter)
        begin
          Process.wait(starter)
        rescue Errno::ECHILD
          nil
        end
      end
    end
  end

  def test_the_token_never_appears_in_logs_across_verbose_dispatch_and_faults
    ENV["DYNO"] = "web.1"
    ENV["HIREFIRE_VERBOSE"] = "1"
    @lease = {status: 500}
    @ingest = {status: 500}

    HireFire.configure { |config| config.dyno(:worker) { 42 } }
    wait_for_log("Dispatch error:")
    wait_for_log("Lease request error:")

    @lease = GRANT
    @ingest = {status: 200}
    wait_for_log("Dispatching metrics:")
    HireFire.configuration.stop_dispatcher(flush: false)

    refute_includes @log.string, "wire-token"
  end

  private

  def kill_process(pid)
    Process.kill("KILL", pid) if pid.positive?
  rescue Errno::ESRCH
    nil
  end

  def self_signed_context
    key = OpenSSL::PKey::RSA.new(2048)
    certificate = OpenSSL::X509::Certificate.new
    certificate.version = 2
    certificate.serial = 1
    certificate.subject = OpenSSL::X509::Name.parse("/CN=127.0.0.1")
    certificate.issuer = certificate.subject
    certificate.public_key = key.public_key
    certificate.not_before = Time.now - 60
    certificate.not_after = Time.now + 3600
    certificate.sign(key, OpenSSL::Digest.new("SHA256"))
    OpenSSL::SSL::SSLContext.new.tap do |context|
      context.cert = certificate
      context.key = key
    end
  end

  def serve_request(queued_for:)
    status, headers, body = HireFire::Middleware.new(APP).call("HTTP_X_REQUEST_START" => "t=#{Time.now.to_f - queued_for}")
    [status, headers, body.enum_for(:each).to_a]
  ensure
    body.close if body.respond_to?(:close)
  end

  def with_client_timeout(seconds, &block)
    with_const(HireFire::Client, :TIMEOUT, seconds, &block)
  end

  def wait_for(what, seconds: 5, &block)
    wait_until(seconds, message: "#{what} did not happen within #{seconds} seconds", log: @log, &block)
  end

  def wait_for_request(path)
    wait_for("a request to #{path}") { @server.requests.find { |request| request.path == path } }
  end

  def reports
    @server.requests.select { |request| request.path == "/metrics/ingest" }.flat_map { |request| JSON.parse(request.body) }
  end

  def wait_for_log(message, seconds: 5)
    wait_for("the log line #{message.inspect}", seconds: seconds) { @log.string.include?(message) }
  end

  def log_messages
    log_lines(@log).map { |line| line.delete_prefix("[HireFire] ") }
  end
end
