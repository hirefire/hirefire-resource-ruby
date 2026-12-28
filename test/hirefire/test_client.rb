# frozen_string_literal: true

require "test_helper"

class HireFire::ClientTest < Minitest::Test
  def setup
    super
    ENV["HIREFIRE_TOKEN"] = "test-token-value"
  end

  def test_submit_samples_sends_payload_and_headers
    request = stub_request(:post, "https://data.hirefire.io/metrics/ingest")
      .with(
        body: '[{"name":"web","metrics":{"1000":[]}}]',
        headers: {
          "Content-Type" => "application/json",
          "Authorization" => "Bearer test-token-value",
          "User-Agent" => "hirefire-resource-ruby/#{HireFire::VERSION}"
        }
      )
      .to_return(status: 200)

    client.submit_samples('[{"name":"web","metrics":{"1000":[]}}]')

    assert_requested request
  end

  def test_request_lease_sends_process_id_and_user_agent_without_legacy_headers
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    lease_request = stub_request(:post, "https://data.hirefire.io/metrics/lease")
      .with(headers: {
        "Authorization" => "Bearer test-token-value",
        "User-Agent" => "hirefire-resource-ruby/#{HireFire::VERSION}",
        "HireFire-Process-ID" => "abc123"
      })
      .to_return(status: 200, headers: {"HireFire-Lease-Granted" => "true", "HireFire-Lease-TTL" => "9"})

    client.submit_samples("[]")
    response = client.request_lease("abc123")

    assert_requested lease_request
    assert_equal 200, response.status
    assert_equal "true", response["hirefire-lease-granted"]
    assert_equal 9, response.integer("HIREFIRE-LEASE-TTL")
    assert_equal "", response.body
    assert_requested(:post, %r{\Ahttps://data\.hirefire\.io/metrics/(ingest|lease)\z}, times: 2) do |request|
      request.headers.keys.none? { |name| name.casecmp?("HireFire-Agent") || name.casecmp?("HireFire-Token") }
    end
  end

  def test_request_lease_names_the_process_percent_encoded
    stub_request(:post, "https://data.hirefire.io/metrics/lease").to_return(status: 200)
    {
      {"DYNO" => "worker_latency.1"} => "worker_latency",
      {"RENDER_SERVICE_ID" => "srv-d5abc1def2gh3ijk4lm0"} => "srv-d5abc1def2gh3ijk4lm0",
      {"HIREFIRE_SERVICE_NAME" => "Mail w\u00F6rker (1+1)/\r\nX: 100%"} => "Mail%20w%C3%B6rker%20%281%2B1%29%2F%0D%0AX%3A%20100%25"
    }.each do |identity, name|
      with_env(identity) { client.request_lease("abc123") }

      assert_requested(:post, "https://data.hirefire.io/metrics/lease", headers: {"HireFire-Process-Name" => name})
    end
  end

  def test_request_lease_sends_no_name_for_a_process_that_has_none_or_one_over_the_limit
    stub_request(:post, "https://data.hirefire.io/metrics/lease").to_return(status: 200)

    client.request_lease("abc123")
    with_env("HIREFIRE_SERVICE_NAME" => "x" * 129) { client.request_lease("abc123") }

    assert_requested(:post, "https://data.hirefire.io/metrics/lease", times: 2) do |request|
      request.headers.keys.none? { |name| name.casecmp?("HireFire-Process-Name") }
    end
  end

  def test_submit_samples_returns_401_and_413_and_raises_on_other_non_2xx
    stub_request(:post, "https://data.hirefire.io/metrics/ingest")
      .to_return(status: 401, headers: {"HireFire-Dispatch-Frequency" => "30"})
    unauthorized = client.submit_samples("[]")
    assert unauthorized.unauthorized?
    refute unauthorized.ok?
    refute unauthorized.too_large?
    assert_equal 30, unauthorized.integer("HireFire-Dispatch-Frequency")

    stub_request(:post, "https://data.hirefire.io/metrics/ingest")
      .to_return(status: 413, body: '{"error":"payload too large"}')
    too_large = client.submit_samples("[]")
    assert too_large.too_large?
    refute too_large.ok?
    refute too_large.unauthorized?
    assert_equal 413, too_large.status

    [422, 500].each do |status|
      stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: status)
      error = assert_raises(HireFire::Errors::RequestError) { client.submit_samples("[]") }
      assert_includes error.message, status.to_s
    end
  end

  def test_connection_bypasses_ambient_http_proxy
    proxy_vars = %w[http_proxy HTTP_PROXY https_proxy HTTPS_PROXY all_proxy ALL_PROXY]
    with_env(proxy_vars.to_h { |key| [key, "http://proxy.invalid:8080"] }) do
      stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
      client.submit_samples("[]")
      http = client.instance_variable_get(:@http)

      assert_nil http.proxy_address
      refute http.proxy_from_env?
    end
  end

  def test_connection_options_and_reuse
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)

    client.submit_samples("[]")
    first = client.instance_variable_get(:@http)
    client.submit_samples("[]")

    assert first.started?
    assert_same first, client.instance_variable_get(:@http)
    assert_equal 5, first.open_timeout
    assert_equal 5, first.read_timeout
    assert_equal 5, first.write_timeout
    assert_equal 60, first.keep_alive_timeout
    assert_operator first.keep_alive_timeout, :>, HireFire::Dispatcher::Session::MAX_DISPATCH_FREQUENCY
  end

  def test_raises_on_timeout_and_transport_errors
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_timeout
    error = assert_raises(HireFire::Errors::RequestError) { client.submit_samples("[]") }
    assert_includes error.message, "timed out"

    stub_request(:post, "https://data.hirefire.io/metrics/lease").to_timeout
    assert_raises(HireFire::Errors::RequestError) { client.request_lease("abc123") }

    [
      SocketError.new("Failed"),
      Errno::ECONNREFUSED,
      IOError.new("broken pipe"),
      OpenSSL::SSL::SSLError.new("certificate verify failed"),
      Zlib::DataError.new("incorrect header check")
    ].each do |transport_error|
      stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_raise(transport_error)
      error = assert_raises(HireFire::Errors::RequestError) { client.submit_samples("[]") }
      assert_includes error.message, "Network error"
      assert_nil client.instance_variable_get(:@http)
    end

    stub_request(:post, "https://data.hirefire.io/metrics/ingest")
      .to_return(status: 200, headers: {"Content-Length" => "many"}, body: "{}")
    error = assert_raises(HireFire::Errors::RequestError) { client.submit_samples("[]") }
    assert_match(/\ANetwork error \(Net::HTTPHeaderSyntaxError: wrong Content-Length format.*\)\.\z/, error.message)
  end

  def test_a_network_error_whose_message_cannot_join_the_text_is_a_request_error
    wide = Class.new(SocketError) { def self.to_s = "Caf\u{E9}Error" }
    errors = {
      SocketError.new("getaddrinfo".encode(Encoding::UTF_16LE)) => "Network error (SocketError: getaddrinfo).",
      wide.new("\xE9chec".b) => "Network error (Caf\u{E9}Error: \u{FFFD}chec).",
      SocketError.new("getaddrinfo: \xE9chec".b) => "Network error (SocketError: getaddrinfo: \u{FFFD}chec)."
    }

    errors.each do |raised, message|
      stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_raise(raised)
      error = assert_raises(HireFire::Errors::RequestError) { client.submit_samples("[]") }
      assert_equal message, error.message
      assert_predicate error.message, :valid_encoding?
    end
  end

  def test_retries_once_on_each_stale_connection_error_and_no_more
    [
      EOFError.new("end of file"),
      Errno::ECONNRESET.new,
      Errno::ECONNABORTED.new,
      Errno::EPIPE.new,
      OpenSSL::SSL::SSLError.new("SSL_read: unexpected eof while reading"),
      Net::HTTPBadResponse.new("bad response"),
      Net::ProtocolError.new("protocol error")
    ].each do |error|
      fresh = HireFire::Client.new(HireFire.configuration)
      stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
      fresh.submit_samples("[]")
      prior = fresh.instance_variable_get(:@http)

      WebMock.reset_executed_requests!
      retry_req = stub_request(:post, "https://data.hirefire.io/metrics/ingest")
        .to_raise(error).then.to_return(status: 200)
      assert fresh.submit_samples("[]").ok?, error.class.name
      assert_requested retry_req, times: 2
      refute_same prior, fresh.instance_variable_get(:@http)
    end

    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    client.submit_samples("[]")
    WebMock.reset_executed_requests!
    persistent = stub_request(:post, "https://data.hirefire.io/metrics/ingest")
      .to_raise(Errno::ECONNRESET).then.to_raise(Errno::ECONNRESET)
    assert_raises(HireFire::Errors::RequestError) { client.submit_samples("[]") }
    assert_requested persistent, times: 2
  end

  def test_does_not_retry_cold_or_non_stale_failures
    [Errno::ECONNRESET.new, OpenSSL::SSL::SSLError.new("certificate verify failed")].each do |error|
      WebMock.reset_executed_requests!
      cold = stub_request(:post, "https://data.hirefire.io/metrics/ingest")
        .to_raise(error).then.to_return(status: 200)
      assert_raises(HireFire::Errors::RequestError) { HireFire::Client.new(HireFire.configuration).submit_samples("[]") }
      assert_requested cold, times: 1
    end

    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    client.submit_samples("[]")
    WebMock.reset_executed_requests!
    non_stale = stub_request(:post, "https://data.hirefire.io/metrics/ingest")
      .to_raise(SocketError.new("getaddrinfo boom")).then.to_return(status: 200)
    error = assert_raises(HireFire::Errors::RequestError) { client.submit_samples("[]") }
    assert_equal "Network error (SocketError: getaddrinfo boom).", error.message
    assert_requested non_stale, times: 1
  end

  def test_forked_child_opens_fresh_connection_and_close_leaves_parent_alone
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    client.submit_samples("[]")
    inherited = client.instance_variable_get(:@http)

    child_pid = Process.pid + 1
    Process.stubs(:pid).returns(child_pid)
    inherited.expects(:finish).never

    client.submit_samples("[]")
    child_http = client.instance_variable_get(:@http)
    refute_nil child_http
    refute_same inherited, child_http

    Process.stubs(:pid).returns(child_pid + 1)
    child_http.expects(:finish).never
    client.close
    assert_nil client.instance_variable_get(:@http)
  end

  def test_one_deadline_covers_a_whole_request_and_drops_the_connection
    slow = false
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return do
      sleep(0.3) if slow
      {status: 200}
    end
    timed = HireFire::Client.new(HireFire.configuration, timeout: 0.1)

    assert timed.submit_samples("[]").ok?
    prior = timed.instance_variable_get(:@http)
    assert prior.started?

    slow = true
    error = assert_raises(HireFire::Errors::RequestError) { timed.submit_samples("[]") }
    assert_equal "Request timed out.", error.message
    assert_nil timed.instance_variable_get(:@http)
    refute prior.started?

    slow = false
    assert timed.submit_samples("[]").ok?
    refute_same prior, timed.instance_variable_get(:@http)
  end

  def test_close_finishes_connection_and_swallows_shutdown_errors
    client.close

    [nil, IOError.new("closed stream"), OpenSSL::SSL::SSLError.new("shutdown while in init")].each do |error|
      fresh = HireFire::Client.new(HireFire.configuration)
      stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
      fresh.submit_samples("[]")
      established = fresh.instance_variable_get(:@http)
      established.stubs(:finish).raises(error) if error

      fresh.close
      refute established.started? unless error
      assert_nil fresh.instance_variable_get(:@http)
    end
  end

  def test_response_body_size_limits
    limit = HireFire::Client::MAX_BODY_BYTES
    body = "x" * limit
    stub_request(:post, "https://data.hirefire.io/metrics/lease")
      .to_return(status: 200, headers: {"Content-Length" => limit.to_s}, body: body)
    assert_equal body, client.request_lease("abc123").body

    stub_request(:post, "https://data.hirefire.io/metrics/lease")
      .to_return(status: 200, headers: {"Content-Length" => (limit + 1).to_s}, body: "short")
    error = assert_raises(HireFire::Errors::RequestError) { client.request_lease("abc123") }
    assert_equal "Response body exceeded #{limit} bytes (status 200).", error.message
    assert_nil client.instance_variable_get(:@http)

    stub_request(:post, "https://data.hirefire.io/metrics/ingest")
      .to_return(status: 500, body: "x" * (limit + 1))
      .then.to_return(status: 200)
    error = assert_raises(HireFire::Errors::RequestError) { client.submit_samples("[]") }
    assert_equal "Response body exceeded #{limit} bytes (status 500).", error.message
    assert_nil client.instance_variable_get(:@http)
    assert client.submit_samples("[]").ok?
  end

  def test_response_status_and_integer_header_parsing
    assert HireFire::Client::Response.new(200, {}, "").ok?
    assert HireFire::Client::Response.new(299, {}, "").ok?
    refute HireFire::Client::Response.new(199, {}, "").ok?
    refute HireFire::Client::Response.new(300, {}, "").ok?

    headers = {"plain" => "30", "padded" => " 7 ", "zero" => "0", "negative" => "-5", "words" => "soon", "mixed" => "3abc", "decimal" => "1.5", "grouped" => "1_000", "empty" => ""}
    response = HireFire::Client::Response.new(200, headers, "")
    assert_equal 30, response.integer("plain")
    assert_equal 7, response.integer("padded")
    %w[zero negative words mixed decimal grouped empty missing].each do |name|
      assert_nil response.integer(name), "#{name} was read as a number"
    end
  end

  def test_raises_without_valid_token_and_sends_nothing
    request = stub_request(:post, %r{\Ahttps://data\.hirefire\.io/metrics/}).to_return(status: 200)
    [nil, ""].each do |token|
      ENV["HIREFIRE_TOKEN"] = token
      error = assert_raises(HireFire::Errors::RequestError) { client.submit_samples("[]") }
      assert_equal "HireFire token is not set. Set HIREFIRE_TOKEN or config.token to enable metric dispatch.", error.message
      assert_raises(HireFire::Errors::RequestError) { client.request_lease("abc123") }
    end
    assert_not_requested request
  end

  def test_data_url_defaults_stripping_prefix_and_ipv6
    [nil, "", "   "].each do |value|
      ENV["HIREFIRE_DATA_URL"] = value
      req = stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
      HireFire::Client.new(HireFire.configuration).submit_samples("[]")
      assert_requested req
      WebMock.reset_executed_requests!
    end

    {
      "  https://custom.hirefire.io  " => "https://custom.hirefire.io/metrics/ingest",
      "https://custom.hirefire.io/prefix/" => "https://custom.hirefire.io/prefix/metrics/ingest",
      "https://proxy.example.com/hf" => "https://proxy.example.com/hf/metrics/ingest",
      "http://[::1]:9999" => "http://[::1]:9999/metrics/ingest"
    }.each do |env_url, expected|
      ENV["HIREFIRE_DATA_URL"] = env_url
      req = stub_request(:post, expected).to_return(status: 200)
      custom = HireFire::Client.new(HireFire.configuration)
      custom.submit_samples("[]")
      assert_requested req
      assert_equal "::1", custom.instance_variable_get(:@http).address if env_url.include?("[::1]")
    end
  end

  def test_data_url_strips_query_fragment_userinfo_and_default_ports
    {
      "http://[::1]:8080/v1?a=1#b" => "http://[::1]:8080/v1",
      "http://[::1]/v1" => "http://[::1]/v1",
      "http://example.com:80/v1" => "http://example.com/v1",
      "https://example.com:443/v1" => "https://example.com/v1",
      "https://example.com/v1/?x=1" => "https://example.com/v1",
      "https://example.com/v1?foo=bar#frag" => "https://example.com/v1",
      "https://example.com?foo=bar#frag" => "https://example.com",
      "https://user:pass@example.com/v1" => "https://example.com/v1"
    }.each do |env_url, expected_base|
      config = HireFire::Configuration.new
      capture_logs(config)
      ENV["HIREFIRE_DATA_URL"] = env_url
      ingest = stub_request(:post, "#{expected_base}/metrics/ingest").to_return(status: 200)
      lease = stub_request(:post, "#{expected_base}/metrics/lease").to_return(status: 200)

      custom = HireFire::Client.new(config)
      custom.submit_samples("[]")
      custom.request_lease("abc123")

      assert_requested ingest
      assert_requested lease
      assert_equal expected_base, custom.send(:base_url), env_url
      assert_nil custom.send(:ingest_uri).userinfo, env_url
      assert_nil custom.send(:lease_uri).userinfo, env_url
      assert_equal "::1", custom.instance_variable_get(:@http).address if env_url.include?("[::1]")
      WebMock.reset_executed_requests!
    end
  end

  def test_plain_http_warning_only_for_non_loopback_hosts
    log = capture_logs
    ENV["HIREFIRE_DATA_URL"] = "http://collector.example.com:8080"
    stub_request(:post, %r{\Ahttp://collector\.example\.com:8080/metrics/}).to_return(status: 200)

    client.submit_samples("[]")
    client.request_lease("abc123")
    HireFire::Client.new(HireFire.configuration).submit_samples("[]")
    assert_equal 1, log.string.scan("HIREFIRE_DATA_URL uses http, so the HireFire token is sent to collector.example.com in clear text. Use an https URL.").size

    ["http://localhost:9999", "http://LocalHost:9999", "http://127.0.0.1:9999", "http://[::1]:9999", "https://collector.example.com"].each do |url|
      config = HireFire::Configuration.new
      log = capture_logs(config)
      ENV["HIREFIRE_DATA_URL"] = url
      stub_request(:post, "#{url}/metrics/ingest").to_return(status: 200)
      HireFire::Client.new(config).submit_samples("[]")
      assert_empty log.string, url
    end

    userinfo_config = HireFire::Configuration.new
    userinfo_log = capture_logs(userinfo_config)
    ENV["HIREFIRE_DATA_URL"] = "http://user:secret-pass@collector.example.com:8080/prefix"
    stub_request(:post, "http://collector.example.com:8080/prefix/metrics/ingest").to_return(status: 200)
    HireFire::Client.new(userinfo_config).submit_samples("[]")
    assert_includes userinfo_log.string,
      "HIREFIRE_DATA_URL uses http, so the HireFire token is sent to collector.example.com in clear text. Use an https URL."
    refute_includes userinfo_log.string, "user"
    refute_includes userinfo_log.string, "secret-pass"
    refute_includes userinfo_log.string, "test-token-value"
  end

  def test_token_never_leaks_into_request_errors
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_timeout
    refute_includes assert_raises(HireFire::Errors::RequestError) { client.submit_samples("[]") }.message, "test-token-value"

    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_raise(Errno::ECONNREFUSED)
    refute_includes assert_raises(HireFire::Errors::RequestError) { client.submit_samples("[]") }.message, "test-token-value"

    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 500, body: "server error")
    refute_includes assert_raises(HireFire::Errors::RequestError) { client.submit_samples("[]") }.message, "test-token-value"

    stub_request(:post, "https://data.hirefire.io/metrics/lease")
      .to_return(status: 200, headers: {"Content-Length" => (HireFire::Client::MAX_BODY_BYTES + 1).to_s}, body: "short")
    refute_includes assert_raises(HireFire::Errors::RequestError) { client.request_lease("abc123") }.message, "test-token-value"

    ENV["HIREFIRE_DATA_URL"] = "ftp://collector.example.com"
    refute_includes assert_raises(HireFire::Errors::RequestError) { HireFire::Client.new(HireFire.configuration).submit_samples("[]") }.message, "test-token-value"
  end

  def test_invalid_data_url_fails_with_reason
    ["/", "///", " / ", "collector.example.com", "ftp://collector.example.com", "https://", "http:///metrics", "ht tp://collector.example.com", "//collector.example.com", "https://collector\xFF.example.com"].each do |url|
      ENV["HIREFIRE_DATA_URL"] = url
      error = assert_raises(HireFire::Errors::RequestError, "#{url.inspect} was accepted") do
        HireFire::Client.new(HireFire.configuration).submit_samples("[]")
      end
      assert_equal "HIREFIRE_DATA_URL must be an http or https URL with a host.", error.message
    end
  end

  def test_below_ruby_3_4_connects_to_next_address_and_fails_with_last_when_all_refuse
    HireFire::ForkGuard.stubs(:active?).returns(true)
    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    acceptor = Thread.new { server.accept }
    WebMock.disable_net_connect!(allow_localhost: true, net_http_connect_on_start: true)
    ENV["HIREFIRE_DATA_URL"] = "http://hirefire.test:#{port}"
    other = HireFire::Client.new(HireFire.configuration)
    other.define_singleton_method(:lookup) { |_host, _port| ["::1", "127.0.0.1"] }
    stub_request(:post, "http://hirefire.test:#{port}/metrics/ingest").to_return(status: 200)

    assert other.submit_samples("[]").ok?
    assert_equal "127.0.0.1", other.instance_variable_get(:@http).ipaddr
    assert Timeout.timeout(5) { acceptor.value }
    acceptor.value.close
    server.close

    ENV["HIREFIRE_DATA_URL"] = "http://localhost:#{port}"
    failing = HireFire::Client.new(HireFire.configuration)
    failing.define_singleton_method(:lookup) { |_host, _port| ["::1", "127.0.0.1"] }
    error = assert_raises(HireFire::Errors::RequestError) { failing.submit_samples("[]") }
    assert_match(/ECONNREFUSED.*127\.0\.0\.1:#{port}/, error.message)
  ensure
    acceptor&.value&.close if acceptor&.join(1) && !acceptor.value&.closed?
    acceptor&.kill
    server&.close unless server&.closed?
    WebMock.disable_net_connect!
  end

  def test_below_ruby_3_4_lookup_failure_and_address_deduplication
    HireFire::ForkGuard.stubs(:active?).returns(true)
    ENV["HIREFIRE_DATA_URL"] = "http://localhost:9"
    Addrinfo.stubs(:getaddrinfo).raises(SocketError, "getaddrinfo: Name or service not known")

    error = assert_raises(HireFire::Errors::RequestError) { client.submit_samples("[]") }
    assert_equal "Network error (SocketError: Failed to open TCP connection to localhost:9 (getaddrinfo: Name or service not known)).", error.message

    addresses = ["::1", "127.0.0.1", "::1"].map { |ip| Addrinfo.tcp(ip, 9) }
    Addrinfo.stubs(:getaddrinfo).returns(addresses)
    Net::HTTP.any_instance.expects(:start).twice.raises(Errno::ECONNREFUSED)
    assert_raises(HireFire::Errors::RequestError) { client.submit_samples("[]") }
  end

  def test_from_ruby_3_4_the_client_leaves_the_lookup_to_net_http
    HireFire::ForkGuard.stubs(:active?).returns(false)
    looked_up = false
    client.define_singleton_method(:lookup) do |_host, _port|
      looked_up = true
      ["127.0.0.1"]
    end
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)

    assert client.submit_samples("[]").ok?
    refute looked_up
  end

  def test_tls_handshake_timeout_closes_client_socket_without_leaking_fd
    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    accepted = Queue.new
    acceptor = Thread.new do
      peer = server.accept
      peer.readpartial(4096)
      accepted << peer
    end

    WebMock.disable_net_connect!(allow_localhost: true, net_http_connect_on_start: true)
    ENV["HIREFIRE_DATA_URL"] = "https://127.0.0.1:#{port}"
    timed = HireFire::Client.new(HireFire.configuration, timeout: 0.1)

    error = assert_raises(HireFire::Errors::RequestError) { timed.submit_samples("[]") }
    assert_equal "Request timed out.", error.message
    assert_nil timed.instance_variable_get(:@http)

    peer = Timeout.timeout(2) { accepted.pop }
    assert peer.wait_readable(0.5), "client leaked open TCP socket after TLS handshake timeout"
    assert_raises(EOFError) { peer.read_nonblock(1) }
  ensure
    peer&.close unless peer&.closed?
    acceptor&.kill
    acceptor&.join(1)
    server&.close unless server&.closed?
    WebMock.disable_net_connect!
  end

  def test_connection_finishes_started_http_if_storing_it_fails
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    started_http = nil
    failing = HireFire::Client.new(HireFire.configuration)
    failing.define_singleton_method(:open_connection) do |http|
      http.start
      started_http = http
      raise Timeout::Error, "timed out right after start"
    end

    error = assert_raises(HireFire::Errors::RequestError) { failing.submit_samples("[]") }
    assert_equal "Request timed out.", error.message
    refute_nil started_http
    refute started_http.started?, "started Net::HTTP was not finished when connection setup raised"
    assert_nil failing.instance_variable_get(:@http)
  end

  private

  def client
    @client ||= HireFire::Client.new(HireFire.configuration)
  end
end
