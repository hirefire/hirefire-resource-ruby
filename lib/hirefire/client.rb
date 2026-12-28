# frozen_string_literal: true

require "net/http"
require "openssl"
require "timeout"
require "zlib"

module HireFire
  class Client
    STALE_CONNECTION_ERRORS = [
      EOFError,
      Errno::ECONNRESET,
      Errno::ECONNABORTED,
      Errno::EPIPE,
      OpenSSL::SSL::SSLError,
      Net::HTTPBadResponse,
      Net::ProtocolError
    ].freeze

    TIMEOUT = 5
    MAX_BODY_BYTES = 131_072
    DEFAULT_URL = "https://data.hirefire.io"
    LOCAL_HOSTS = ["localhost", "127.0.0.1", "::1"].freeze

    Response = Struct.new(:status, :headers, :body) do
      def ok?
        status.between?(200, 299)
      end

      def unauthorized?
        status == 401
      end

      def too_large?
        status == 413
      end

      def [](name)
        headers[name]
      end

      def integer(name)
        text = self[name].to_s.strip
        value = text.to_i if text.match?(/\A\d+\z/)
        value if value&.positive?
      end
    end

    def initialize(configuration, timeout: TIMEOUT)
      @configuration = configuration
      @timeout = timeout
      @mutex = Mutex.new
      @http = nil
      @owner_pid = nil
    end

    def submit_samples(body)
      require_token!
      uri = ingest_uri
      request = Net::HTTP::Post.new(uri.request_uri)
      request["User-Agent"] = "hirefire-resource-ruby/#{HireFire::VERSION}"
      request["Content-Type"] = "application/json"
      request["Authorization"] = "Bearer #{token}"
      request.body = body
      response = execute(uri, request)
      return response if response.ok? || response.unauthorized? || response.too_large?

      raise Errors::RequestError, "Ingest request failed with #{response.status} status."
    end

    def request_lease(process_id)
      require_token!
      uri = lease_uri
      request = Net::HTTP::Post.new(uri.request_uri)
      request["User-Agent"] = "hirefire-resource-ruby/#{HireFire::VERSION}"
      request["Authorization"] = "Bearer #{token}"
      request["HireFire-Process-ID"] = process_id
      request["HireFire-Process-Name"] = percent_encode(@configuration.process_name)
      execute(uri, request)
    end

    def close
      @mutex.synchronize { reset_connection }
    end

    private

    def execute(uri, request)
      @mutex.synchronize do
        response = Timeout.timeout(@timeout, Timeout::Error) { perform(uri, request) }
        Response.new(response.code.to_i, response, response.body)
      rescue Timeout::Error
        reset_connection
        raise Errors::RequestError, "Request timed out."
      rescue Errors::RequestError
        reset_connection
        raise
      end
    end

    def perform(uri, request)
      reused = reusable?
      connection(uri).request(request) { |response| read_body(response) }
    rescue SocketError, SystemCallError, IOError, OpenSSL::SSL::SSLError, Zlib::Error,
      Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError, Net::ProtocolError => e
      reset_connection
      retry if reused && stale_connection?(e)
      raise Errors::RequestError, "Network error (#{Log.format_error(e)})."
    end

    def read_body(response)
      raise_oversized_body!(response.code) if response.content_length.to_i > MAX_BODY_BYTES

      body = "".b
      response.read_body do |chunk|
        body << chunk
        raise_oversized_body!(response.code) if body.bytesize > MAX_BODY_BYTES
      end
      response.body = body
    end

    def raise_oversized_body!(code)
      raise Errors::RequestError, "Response body exceeded #{MAX_BODY_BYTES} bytes (status #{code})."
    end

    def connection(uri)
      return @http if reusable?

      http = Net::HTTP.new(uri.hostname, uri.port, nil)
      http.use_ssl = uri.scheme == "https"
      http.open_timeout = @timeout
      http.read_timeout = @timeout
      http.write_timeout = @timeout
      http.keep_alive_timeout = 60
      begin
        open_connection(http)
        @owner_pid = Process.pid
        @http = http
      ensure
        finish_http(http) unless @http.equal?(http)
      end
    end

    def open_connection(http)
      return http.start unless ForkGuard.active?

      addresses = ForkGuard.hold { lookup(http.address, http.port) }
      addresses.each_with_index do |address, index|
        http.ipaddr = address
        return http.start
      rescue SystemCallError
        raise if index == addresses.size - 1
      end
    end

    def lookup(host, port)
      Addrinfo.getaddrinfo(host, port, nil, :STREAM).map(&:ip_address).uniq
    rescue SocketError => e
      raise e, "Failed to open TCP connection to #{host}:#{port} (#{e.message})"
    end

    def reusable?
      @http&.started? && @owner_pid == Process.pid
    end

    def reset_connection
      finish_http(@http) if @owner_pid == Process.pid
    ensure
      @http = nil
    end

    def finish_http(http)
      http.finish if http&.started?
    rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
      nil
    end

    def stale_connection?(error)
      STALE_CONNECTION_ERRORS.any? { |klass| error.is_a?(klass) }
    end

    def ingest_uri
      @ingest_uri ||= URI.parse("#{base_url}/metrics/ingest")
    end

    def lease_uri
      @lease_uri ||= URI.parse("#{base_url}/metrics/lease")
    end

    def base_url
      @base_url ||= begin
        url = Env["HIREFIRE_DATA_URL"] || DEFAULT_URL
        uri = parse_http_url(url)
        raise Errors::RequestError, "HIREFIRE_DATA_URL must be an http or https URL with a host." unless uri

        if uri.scheme == "http" && !LOCAL_HOSTS.include?(uri.hostname.downcase)
          @configuration.warn_plain_http_data_url_once(uri.hostname)
        end
        port = ":#{uri.port}" if uri.port && uri.port != uri.default_port
        "#{uri.scheme}://#{uri.host}#{port}#{uri.path.sub(%r{/+\z}, "")}"
      end
    end

    def parse_http_url(url)
      uri = URI.parse(url)
      uri if uri.is_a?(URI::HTTP) && !uri.hostname.to_s.empty?
    rescue URI::InvalidURIError
      nil
    end

    def token
      @configuration.token
    end

    def percent_encode(name)
      URI.encode_www_form_component(name).gsub("+", "%20") if name
    end

    def require_token!
      return if token

      raise Errors::RequestError,
        "HireFire token is not set. Set HIREFIRE_TOKEN or config.token to enable metric dispatch."
    end
  end
end
