# frozen_string_literal: true

require "test_helper"

class HireFire::ClientTest < Minitest::Test
  def client
    @client ||= HireFire::Client.new(HireFire.configuration)
  end

  def log
    @log ||= StringIO.new
  end

  def setup
    super
    ENV["HIREFIRE_TOKEN"] = "test-token-value"
    WebMock.reset_executed_requests!
    HireFire.configuration.logger = Logger.new(log)
  end

  def test_client_source_does_not_require_json
    path = File.expand_path("../../lib/hirefire/client.rb", __dir__)
    refute_match(/require ["']json["']/, File.read(path))
  end

  def test_submit_samples_sends_payload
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

  def test_submit_samples_returns_the_response_of_a_rejected_token_with_its_headers
    stub_request(:post, "https://data.hirefire.io/metrics/ingest")
      .to_return(status: 401, headers: {"HireFire-Dispatch-Frequency" => "30"})

    result = client.submit_samples('[{"name":"web","metrics":{"1000":[]}}]')

    assert result.unauthorized?
    refute result.ok?
    refute result.too_large?
    assert_equal 30, result.integer("HireFire-Dispatch-Frequency")
  end

  def test_submit_samples_raises_on_server_error
    stub_request(:post, "https://data.hirefire.io/metrics/ingest")
      .to_return(status: 500)

    error = assert_raises(HireFire::Errors::RequestError) do
      client.submit_samples('[{"name":"web","metrics":{"1000":[]}}]')
    end

    assert_includes error.message, "500"
  end

  def test_submit_samples_raises_on_unexpected_status
    stub_request(:post, "https://data.hirefire.io/metrics/ingest")
      .to_return(status: 422)

    assert_raises(HireFire::Errors::RequestError) do
      client.submit_samples('[{"name":"web","metrics":{"rqt":{"1000":[]}}}]')
    end
  end

  def test_submit_samples_returns_the_response_of_a_rejected_payload
    stub_request(:post, "https://data.hirefire.io/metrics/ingest")
      .to_return(status: 413, body: '{"error":"payload too large"}')

    result = client.submit_samples("[]")

    assert result.too_large?
    refute result.ok?
    refute result.unauthorized?
    assert_equal 413, result.status
  end

  def test_connection_bypasses_ambient_http_proxy
    ENV["http_proxy"] = "http://proxy.invalid:8080"
    ENV["HTTP_PROXY"] = "http://proxy.invalid:8080"
    ENV["https_proxy"] = "http://proxy.invalid:8080"
    ENV["HTTPS_PROXY"] = "http://proxy.invalid:8080"
    ENV["all_proxy"] = "http://proxy.invalid:8080"
    ENV["ALL_PROXY"] = "http://proxy.invalid:8080"

    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    client.submit_samples("[]")
    http = client.instance_variable_get(:@http)

    assert_nil http.proxy_address
    refute http.proxy_from_env?
  ensure
    ENV.delete("http_proxy")
    ENV.delete("HTTP_PROXY")
    ENV.delete("https_proxy")
    ENV.delete("HTTPS_PROXY")
    ENV.delete("all_proxy")
    ENV.delete("ALL_PROXY")
  end

  def test_submit_samples_raises_on_timeout
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_timeout

    error = assert_raises(HireFire::Errors::RequestError) do
      client.submit_samples('[{"name":"web","metrics":{"1000":[]}}]')
    end

    assert_includes error.message, "timed out"
  end

  def test_submit_samples_raises_on_transport_errors
    [
      SocketError.new("Failed"),
      Errno::ECONNREFUSED,
      IOError.new("broken pipe"),
      OpenSSL::SSL::SSLError.new("certificate verify failed")
    ].each do |transport_error|
      stub_request(:post, "https://data.hirefire.io/metrics/ingest")
        .to_raise(transport_error)

      error = assert_raises(HireFire::Errors::RequestError) do
        client.submit_samples('[{"name":"web","metrics":{"1000":[]}}]')
      end

      assert_includes error.message, "Network error"
    end
  end

  def test_reuses_a_single_connection_across_requests
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)

    client.submit_samples("[]")
    first = client.instance_variable_get(:@http)
    client.submit_samples("[]")
    second = client.instance_variable_get(:@http)

    assert first.started?
    assert_same first, second
  end

  def test_reconnects_and_retries_once_on_a_stale_keep_alive_socket
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    client.submit_samples("[]")
    established = client.instance_variable_get(:@http)

    stub_request(:post, "https://data.hirefire.io/metrics/ingest")
      .to_raise(Errno::ECONNRESET).then
      .to_return(status: 200)

    result = client.submit_samples("[]")

    assert result.ok?
    refute_same established, client.instance_variable_get(:@http)
  end

  def test_does_not_retry_a_cold_connection_failure
    stub_request(:post, "https://data.hirefire.io/metrics/ingest")
      .to_raise(Errno::ECONNRESET).then
      .to_return(status: 200)

    assert_raises(HireFire::Errors::RequestError) { client.submit_samples("[]") }
  end

  def test_opens_a_fresh_connection_in_a_forked_child
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    client.submit_samples("[]")
    inherited = client.instance_variable_get(:@http)

    client.instance_variable_set(:@owner_pid, client.instance_variable_get(:@owner_pid) - 1)
    inherited.expects(:finish).never

    client.submit_samples("[]")
    rebuilt = client.instance_variable_get(:@http)

    refute_same inherited, rebuilt
    assert_equal Process.pid, client.instance_variable_get(:@owner_pid)
  end

  def test_close_in_a_forked_child_does_not_finish_the_connection_of_its_parent
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    client.submit_samples("[]")
    child = Process.pid + 1
    Process.stubs(:pid).returns(child)
    Net::HTTP.any_instance.expects(:finish).never

    client.close
  end

  def test_keep_alive_timeout_outlasts_the_max_dispatch_interval
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    client.submit_samples("[]")

    assert_equal 60, client.instance_variable_get(:@http).keep_alive_timeout
    assert_operator 60, :>, HireFire::Dispatcher::MAX_DISPATCH_FREQUENCY
  end

  def test_one_deadline_covers_a_whole_request
    assert_equal 5, HireFire::Client::TIMEOUT
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return do
      sleep(0.3)
      {status: 200}
    end

    error = assert_raises(HireFire::Errors::RequestError) do
      HireFire::Client.new(HireFire.configuration, timeout: 0.1).submit_samples("[]")
    end

    assert_equal "Request timed out.", error.message
  end

  def test_a_request_after_one_that_passed_its_deadline_uses_a_new_connection
    slow = true
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return do
      sleep(0.3) if slow
      {status: 200}
    end
    client = HireFire::Client.new(HireFire.configuration, timeout: 0.1)

    assert_raises(HireFire::Errors::RequestError) { client.submit_samples("[]") }
    assert_nil client.instance_variable_get(:@http)
    slow = false

    assert client.submit_samples("[]").ok?
  end

  def test_open_read_and_write_timeouts_match
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    client.submit_samples("[]")
    http = client.instance_variable_get(:@http)

    assert_equal 5, http.open_timeout
    assert_equal 5, http.read_timeout
    assert_equal 5, http.write_timeout
  end

  def test_reconnects_and_retries_once_on_a_desynced_keep_alive_response
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    client.submit_samples("[]")
    established = client.instance_variable_get(:@http)

    stub_request(:post, "https://data.hirefire.io/metrics/ingest")
      .to_raise(Net::HTTPBadResponse).then
      .to_return(status: 200)

    result = client.submit_samples("[]")

    assert result.ok?
    refute_same established, client.instance_variable_get(:@http)
  end

  def test_close_finishes_and_clears_the_persistent_connection
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    client.submit_samples("[]")
    established = client.instance_variable_get(:@http)

    client.close

    assert established.started? == false
    assert_nil client.instance_variable_get(:@http)
  end

  def test_close_swallows_a_tls_error_of_the_connection_shutdown
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    client.submit_samples("[]")
    established = client.instance_variable_get(:@http)

    established.stubs(:finish).raises(OpenSSL::SSL::SSLError.new("shutdown while in init"))

    client.close

    assert_nil client.instance_variable_get(:@http)
  end

  def test_a_response_that_cannot_be_inflated_fails_the_request_and_drops_the_connection
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_raise(Zlib::DataError.new("incorrect header check"))

    error = assert_raises(HireFire::Errors::RequestError) { client.submit_samples("[]") }

    assert_equal "Network error (Zlib::DataError: incorrect header check).", error.message
    assert_nil client.instance_variable_get(:@http)
  end

  def test_a_response_with_a_malformed_content_length_fails_the_request_and_drops_the_connection
    stub_request(:post, "https://data.hirefire.io/metrics/ingest")
      .to_return(status: 200, headers: {"Content-Length" => "many"}, body: "{}")

    error = assert_raises(HireFire::Errors::RequestError) { client.submit_samples("[]") }

    assert_equal "Network error (Net::HTTPHeaderSyntaxError: wrong Content-Length format).", error.message
    assert_nil client.instance_variable_get(:@http)
  end

  def test_close_is_safe_without_a_connection
    client.close

    assert_nil client.instance_variable_get(:@http)
  end

  def test_close_swallows_a_failing_connection_shutdown
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    client.submit_samples("[]")
    established = client.instance_variable_get(:@http)

    established.stubs(:finish).raises(IOError.new("closed stream"))

    client.close

    assert_nil client.instance_variable_get(:@http)
  end

  def test_request_lease_sends_process_id
    request = stub_request(:post, "https://data.hirefire.io/metrics/lease")
      .with(headers: {
        "Authorization" => "Bearer test-token-value",
        "User-Agent" => "hirefire-resource-ruby/#{HireFire::VERSION}",
        "HireFire-Process-ID" => "abc123"
      })
      .to_return(status: 200, headers: {
        "HireFire-Lease-Granted" => "false",
        "HireFire-Sample-Frequency" => "15"
      })

    client.request_lease("abc123")

    assert_requested request
  end

  def test_a_response_whose_declared_length_is_over_the_limit_is_refused_before_its_body_is_read
    stub_request(:post, "https://data.hirefire.io/metrics/lease")
      .to_return(status: 200, headers: {"Content-Length" => (HireFire::Client::MAX_BODY_BYTES + 1).to_s}, body: "short")

    error = assert_raises(HireFire::Errors::RequestError) { client.request_lease("abc123") }

    assert_equal "Response body exceeded 131072 bytes (status 200).", error.message
  end

  def test_a_response_body_over_the_limit_is_refused_and_the_connection_is_dropped
    stub_request(:post, "https://data.hirefire.io/metrics/ingest")
      .to_return(status: 500, body: "x" * (HireFire::Client::MAX_BODY_BYTES + 1))
      .then.to_return(status: 200)

    error = assert_raises(HireFire::Errors::RequestError) { client.submit_samples("[]") }

    assert_equal "Response body exceeded 131072 bytes (status 500).", error.message
    assert_nil client.instance_variable_get(:@http)
    assert client.submit_samples("[]").ok?
  end

  def test_a_response_body_of_exactly_the_limit_is_read_in_full
    body = "x" * HireFire::Client::MAX_BODY_BYTES
    stub_request(:post, "https://data.hirefire.io/metrics/lease").to_return(status: 200, body: body)

    assert_equal 131_072, HireFire::Client::MAX_BODY_BYTES
    assert_equal body, client.request_lease("abc123").body
  end

  def test_a_response_without_a_body_reads_as_an_empty_string
    stub_request(:post, "https://data.hirefire.io/metrics/lease").to_return(status: 200)

    assert_equal "", client.request_lease("abc123").body
  end

  def test_a_response_reads_a_header_as_a_positive_whole_number_or_not_at_all
    headers = {"plain" => "30", "padded" => " 7 ", "zero" => "0", "negative" => "-5", "words" => "soon", "mixed" => "3abc", "decimal" => "1.5", "grouped" => "1_000", "empty" => ""}
    response = HireFire::Client::Response.new(200, headers, "")

    assert_equal 30, response.integer("plain")
    assert_equal 7, response.integer("padded")
    %w[zero negative words mixed decimal grouped empty missing].each do |name|
      assert_nil response.integer(name), "#{name} was read as a number"
    end
  end

  def test_a_response_is_ok_for_every_2xx_status_and_no_other
    assert HireFire::Client::Response.new(200, {}, "").ok?
    assert HireFire::Client::Response.new(299, {}, "").ok?
    refute HireFire::Client::Response.new(199, {}, "").ok?
    refute HireFire::Client::Response.new(300, {}, "").ok?
  end

  def test_a_response_reads_headers_without_regard_to_case
    stub_request(:post, "https://data.hirefire.io/metrics/lease")
      .to_return(status: 200, headers: {"HireFire-Lease-Granted" => "true", "HireFire-Lease-TTL" => "9"})

    response = client.request_lease("abc123")

    assert_equal "true", response["hirefire-lease-granted"]
    assert_equal 9, response.integer("HIREFIRE-LEASE-TTL")
    assert_equal 200, response.status
  end

  def test_request_lease_raises_on_timeout
    stub_request(:post, "https://data.hirefire.io/metrics/lease").to_timeout

    assert_raises(HireFire::Errors::RequestError) do
      client.request_lease("abc123")
    end
  end

  def test_raises_without_token
    ENV["HIREFIRE_TOKEN"] = nil

    error = assert_raises(HireFire::Errors::RequestError) do
      client.submit_samples("[]")
    end

    assert_includes error.message, "HIREFIRE_TOKEN"
    assert_equal "HireFire token is not set. Set HIREFIRE_TOKEN or config.token to enable metric dispatch.", error.message
  end

  def test_raises_with_empty_token
    ENV["HIREFIRE_TOKEN"] = ""

    error = assert_raises(HireFire::Errors::RequestError) do
      client.submit_samples("[]")
    end

    assert_includes error.message, "HIREFIRE_TOKEN"
  end

  def test_blank_and_slash_only_data_url_falls_back_to_default
    ["", "   ", "/", "///"].each do |value|
      ENV["HIREFIRE_DATA_URL"] = value
      fresh = HireFire::Client.new(HireFire.configuration)
      assert_equal "https://data.hirefire.io", fresh.send(:base_url),
        "expected default base for #{value.inspect}"
    end
  ensure
    ENV.delete("HIREFIRE_DATA_URL")
  end

  def test_whitespace_padded_data_url_is_stripped
    ENV["HIREFIRE_DATA_URL"] = "  https://custom.hirefire.io  "
    custom_client = HireFire::Client.new(HireFire.configuration)

    request = stub_request(:post, "https://custom.hirefire.io/metrics/ingest")
      .to_return(status: 200)

    custom_client.submit_samples('[{"name":"web","metrics":{"1000":[]}}]')

    assert_requested request
  ensure
    ENV.delete("HIREFIRE_DATA_URL")
  end

  def test_custom_data_url
    ENV["HIREFIRE_DATA_URL"] = "https://custom.hirefire.io"
    custom_client = HireFire::Client.new(HireFire.configuration)

    request = stub_request(:post, "https://custom.hirefire.io/metrics/ingest")
      .to_return(status: 200)

    custom_client.submit_samples('[{"name":"web","metrics":{"1000":[]}}]')

    assert_requested request
  end

  def test_custom_data_url_over_plain_http
    ENV["HIREFIRE_DATA_URL"] = "http://localhost:9999"
    custom_client = HireFire::Client.new(HireFire.configuration)

    request = stub_request(:post, "http://localhost:9999/metrics/ingest")
      .to_return(status: 200)

    custom_client.submit_samples('[{"name":"web","metrics":{"1000":[]}}]')

    assert_requested request
  end

  def test_a_plain_http_data_url_on_another_host_warns_once_that_the_token_is_sent_in_clear_text
    ENV["HIREFIRE_DATA_URL"] = "http://collector.example.com:8080"
    stub_request(:post, %r{\Ahttp://collector\.example\.com:8080/metrics/}).to_return(status: 200)

    client.submit_samples("[]")
    client.request_lease("abc123")
    HireFire::Client.new(HireFire.configuration).submit_samples("[]")

    assert_equal 1, log.string.scan("HIREFIRE_DATA_URL uses http, so the HireFire token is sent to collector.example.com in clear text. Use an https URL.").size
  ensure
    ENV.delete("HIREFIRE_DATA_URL")
  end

  def test_a_plain_http_data_url_on_this_host_and_an_https_url_do_not_warn
    ["http://localhost:9999", "http://LocalHost:9999", "http://127.0.0.1:9999", "http://[::1]:9999", "https://collector.example.com"].each do |url|
      ENV["HIREFIRE_DATA_URL"] = url
      stub_request(:post, "#{url}/metrics/ingest").to_return(status: 200)

      HireFire::Client.new(HireFire.configuration).submit_samples("[]")
    end

    assert_empty log.string
  ensure
    ENV.delete("HIREFIRE_DATA_URL")
  end

  def test_an_ipv6_address_in_the_data_url_reaches_the_connection_without_its_brackets
    ENV["HIREFIRE_DATA_URL"] = "http://[::1]:9999"
    stub_request(:post, "http://[::1]:9999/metrics/ingest").to_return(status: 200)

    client.submit_samples("[]")

    assert_equal "::1", client.instance_variable_get(:@http).address
  ensure
    ENV.delete("HIREFIRE_DATA_URL")
  end

  def test_a_data_url_that_is_not_valid_utf8_fails_the_request_with_the_same_reason
    ENV["HIREFIRE_DATA_URL"] = "https://collector\xFF.example.com"

    error = assert_raises(HireFire::Errors::RequestError) do
      HireFire::Client.new(HireFire.configuration).submit_samples("[]")
    end
    assert_equal "HIREFIRE_DATA_URL must be an http or https URL with a host.", error.message
  ensure
    ENV.delete("HIREFIRE_DATA_URL")
  end

  def test_a_data_url_that_is_not_an_http_url_with_a_host_fails_the_request_with_a_reason
    ["collector.example.com", "ftp://collector.example.com", "https://", "http:///metrics", "ht tp://collector.example.com", "//collector.example.com"].each do |url|
      ENV["HIREFIRE_DATA_URL"] = url

      error = assert_raises(HireFire::Errors::RequestError, "#{url.inspect} was accepted") do
        HireFire::Client.new(HireFire.configuration).submit_samples("[]")
      end
      assert_equal "HIREFIRE_DATA_URL must be an http or https URL with a host.", error.message
    end
  ensure
    ENV.delete("HIREFIRE_DATA_URL")
  end

  def test_custom_data_url_with_a_trailing_slash_does_not_double_the_path
    ENV["HIREFIRE_DATA_URL"] = "https://custom.hirefire.io/prefix/"
    custom_client = HireFire::Client.new(HireFire.configuration)

    request = stub_request(:post, "https://custom.hirefire.io/prefix/metrics/ingest")
      .to_return(status: 200)

    custom_client.submit_samples('[{"name":"web","metrics":{"1000":[]}}]')

    assert_requested request
  end

  def test_custom_data_url_honors_a_path_prefix
    ENV["HIREFIRE_DATA_URL"] = "https://proxy.example.com/hf"
    custom_client = HireFire::Client.new(HireFire.configuration)

    request = stub_request(:post, "https://proxy.example.com/hf/metrics/ingest")
      .to_return(status: 200)

    custom_client.submit_samples('[{"name":"web","metrics":{"1000":[]}}]')

    assert_requested request
  end

  def test_submit_samples_names_the_library_and_its_version_as_the_user_agent
    request = stub_request(:post, "https://data.hirefire.io/metrics/ingest")
      .with(headers: {"User-Agent" => "hirefire-resource-ruby/#{HireFire::VERSION}"})
      .to_return(status: 200)

    client.submit_samples("[]")

    assert_requested request
  end

  def test_request_lease_names_the_library_and_its_version_as_the_user_agent
    request = stub_request(:post, "https://data.hirefire.io/metrics/lease")
      .with(headers: {"User-Agent" => "hirefire-resource-ruby/#{HireFire::VERSION}"})
      .to_return(status: 200)

    client.request_lease("abc123")

    assert_requested request
  end

  def test_neither_request_sends_a_header_of_its_own_for_the_agent_or_the_token
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    stub_request(:post, "https://data.hirefire.io/metrics/lease")
      .to_return(status: 200, headers: {
        "HireFire-Lease-Granted" => "false",
        "HireFire-Sample-Frequency" => "15"
      })

    client.submit_samples("[]")
    client.request_lease("abc123")

    assert_requested(:post, %r{\Ahttps://data\.hirefire\.io/metrics/(ingest|lease)\z}, times: 2) do |request|
      request.headers.keys.none? { |name| name.casecmp?("HireFire-Agent") || name.casecmp?("HireFire-Token") }
    end
  end

  def test_request_lease_raises_without_a_token_and_sends_nothing
    ENV["HIREFIRE_TOKEN"] = nil
    request = stub_request(:post, "https://data.hirefire.io/metrics/lease").to_return(status: 200)

    error = assert_raises(HireFire::Errors::RequestError) { client.request_lease("abc123") }

    assert_equal "HireFire token is not set. Set HIREFIRE_TOKEN or config.token to enable metric dispatch.", error.message
    assert_not_requested request
  end

  def test_does_not_retry_an_error_on_a_reused_connection_that_is_not_a_stale_connection
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    client.submit_samples("[]")
    WebMock.reset_executed_requests!
    request = stub_request(:post, "https://data.hirefire.io/metrics/ingest")
      .to_raise(SocketError.new("getaddrinfo boom")).then
      .to_return(status: 200)

    error = assert_raises(HireFire::Errors::RequestError) { client.submit_samples("[]") }

    assert_equal "Network error (SocketError: getaddrinfo boom).", error.message
    assert_requested request, times: 1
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

  def test_a_response_whose_declared_length_is_exactly_the_limit_is_read
    limit = HireFire::Client::MAX_BODY_BYTES
    stub_request(:post, "https://data.hirefire.io/metrics/lease")
      .to_return(status: 200, headers: {"Content-Length" => limit.to_s}, body: "x" * limit)

    assert_equal limit, client.request_lease("abc123").body.bytesize
    assert_equal 131_072, limit
  end

  def test_retries_once_on_each_stale_connection_error
    [
      EOFError.new("end of file"),
      Errno::ECONNABORTED.new,
      Errno::EPIPE.new,
      Net::ProtocolError.new("protocol error")
    ].each do |error|
      fresh = HireFire::Client.new(HireFire.configuration)
      stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
      fresh.submit_samples("[]")

      stub_request(:post, "https://data.hirefire.io/metrics/ingest")
        .to_raise(error).then
        .to_return(status: 200)

      result = fresh.submit_samples("[]")
      assert result.ok?, error.class.name
    end
  end

  def test_does_not_retry_twice_on_persistent_stale_errors
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    client.submit_samples("[]")
    WebMock.reset_executed_requests!

    request = stub_request(:post, "https://data.hirefire.io/metrics/ingest")
      .to_raise(Errno::ECONNRESET).then
      .to_raise(Errno::ECONNRESET)

    assert_raises(HireFire::Errors::RequestError) { client.submit_samples("[]") }
    assert_requested request, times: 2
  end

  def test_below_ruby_3_4_the_client_connects_to_the_next_address_of_the_host_when_one_refuses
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
  ensure
    acceptor&.value&.close if acceptor&.join(1)
    acceptor&.kill
    server&.close
    WebMock.disable_net_connect!
    ENV.delete("HIREFIRE_DATA_URL")
  end

  def test_below_ruby_3_4_the_client_fails_with_the_error_of_the_last_address_when_every_one_refuses
    HireFire::ForkGuard.stubs(:active?).returns(true)
    closed = TCPServer.new("127.0.0.1", 0)
    port = closed.addr[1]
    closed.close
    WebMock.disable_net_connect!(allow_localhost: true, net_http_connect_on_start: true)
    ENV["HIREFIRE_DATA_URL"] = "http://localhost:#{port}"
    other = HireFire::Client.new(HireFire.configuration)
    other.define_singleton_method(:lookup) { |_host, _port| ["::1", "127.0.0.1"] }

    error = assert_raises(HireFire::Errors::RequestError) { other.submit_samples("[]") }

    assert_match(/ECONNREFUSED.*127\.0\.0\.1:#{port}/, error.message)
  ensure
    WebMock.disable_net_connect!
    ENV.delete("HIREFIRE_DATA_URL")
  end

  def test_below_ruby_3_4_a_failed_lookup_names_the_host_as_a_failed_connection_does
    HireFire::ForkGuard.stubs(:active?).returns(true)
    ENV["HIREFIRE_DATA_URL"] = "http://localhost:9"
    Addrinfo.stubs(:getaddrinfo).raises(SocketError, "getaddrinfo: Name or service not known")

    error = assert_raises(HireFire::Errors::RequestError) { client.submit_samples("[]") }

    assert_equal "Network error (SocketError: Failed to open TCP connection to localhost:9 " \
      "(getaddrinfo: Name or service not known)).", error.message
  ensure
    ENV.delete("HIREFIRE_DATA_URL")
  end

  def test_below_ruby_3_4_the_client_tries_each_address_of_the_host_once
    HireFire::ForkGuard.stubs(:active?).returns(true)
    ENV["HIREFIRE_DATA_URL"] = "http://localhost:9"
    addresses = ["::1", "127.0.0.1", "::1"].map { |ip| Addrinfo.tcp(ip, 9) }
    Addrinfo.stubs(:getaddrinfo).returns(addresses)
    Net::HTTP.any_instance.expects(:start).twice.raises(Errno::ECONNREFUSED)

    assert_raises(HireFire::Errors::RequestError) { client.submit_samples("[]") }
  ensure
    ENV.delete("HIREFIRE_DATA_URL")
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

  def test_reconnects_when_host_or_port_changes
    stub_request(:post, "https://data.hirefire.io/metrics/ingest").to_return(status: 200)
    client.submit_samples("[]")
    first = client.instance_variable_get(:@http)

    ENV["HIREFIRE_DATA_URL"] = "https://other.example.com"
    other = HireFire::Client.new(HireFire.configuration)
    stub_request(:post, "https://other.example.com/metrics/ingest").to_return(status: 200)
    other.submit_samples("[]")
    second = other.instance_variable_get(:@http)

    refute_same first, second
    assert_equal "other.example.com", second.address
  ensure
    ENV.delete("HIREFIRE_DATA_URL")
  end
end
