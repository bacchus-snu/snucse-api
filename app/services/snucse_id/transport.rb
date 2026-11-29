require 'net/http'

module SnucseId
  # Asks the provider one question over HTTP and returns the JSON object it
  # answers with.
  #
  # Every exchange is bounded. In time: each step of the connection has its
  # own timeout and the exchange as a whole has `deadline` seconds. In size:
  # the body may be `limit` bytes (the HTTP library bounds the header). No
  # content encoding is accepted, so `limit` counts bytes as they arrive and
  # reading stops with the first one beyond it. Nothing is retried and no
  # redirect is followed: only a 200 is an answer.
  #
  # A refusal names its reason and carries no cause; of what was sent or
  # answered it repeats the status code at most. A failure to reach the
  # provider is raised as the HTTP library raises it, for the caller to report
  # by its class; its message may quote the provider.
  class Transport
    # The provider answered, but not with what was asked for. Each reason has
    # a class of its own because a caller may report nothing but the class.
    class BadResponse < Error; end
    class UnexpectedStatus < BadResponse; end
    class ResponseTooLarge < BadResponse; end
    class UnreadableResponse < BadResponse; end

    OPEN_TIMEOUT = 5
    READ_TIMEOUT = 10
    WRITE_TIMEOUT = 10
    DEADLINE = 20
    HEADERS = { 'Accept' => 'application/json', 'Accept-Encoding' => 'identity' }.freeze

    attr_reader :deadline

    # http: Net::HTTP, or what builds connections the way it does.
    def initialize(http = Net::HTTP, deadline: DEADLINE)
      @http = http
      @deadline = deadline
    end

    def get(url, limit:)
      uri = absolute(url)
      ask(uri, Net::HTTP::Get.new(uri.request_uri, HEADERS), limit)
    end

    # authorization: the whole value of the Authorization header.
    def post_form(url, form, authorization:, limit:)
      uri = absolute(url)
      request = Net::HTTP::Post.new(uri.request_uri, HEADERS)
      request['Content-Type'] = 'application/x-www-form-urlencoded'
      request['Authorization'] = authorization
      request.body = URI.encode_www_form(form)
      ask(uri, request, limit)
    end

    private

    def absolute(url)
      uri = URI.parse(url)
      raise ArgumentError, 'the URL must be an absolute http(s) URL' unless uri.is_a?(URI::HTTP) && !uri.host.to_s.empty?

      uri
    end

    def ask(uri, request, limit)
      body = nil
      Timeout.timeout(@deadline) do
        connection(uri).request(request) { |response| body = read(response, limit) }
      end
      parse(body)
    end

    def connection(uri)
      @http.new(uri.hostname, uri.port).tap do |connection|
        connection.use_ssl = uri.is_a?(URI::HTTPS)
        connection.verify_mode = OpenSSL::SSL::VERIFY_PEER
        connection.verify_hostname = true
        connection.open_timeout = OPEN_TIMEOUT
        connection.read_timeout = READ_TIMEOUT
        connection.write_timeout = WRITE_TIMEOUT
        connection.max_retries = 0
      end
    end

    # Raising here leaves the rest of the answer unread: the connection is
    # closed instead.
    def read(response, limit)
      refuse(UnexpectedStatus, "the provider answered with status #{response.code}") unless response.code == '200'
      encoding = response['Content-Encoding']
      refuse(UnreadableResponse, 'the answer is content-encoded') unless encoding.nil? || encoding.strip.casecmp?('identity')

      too_large(limit) if response.content_length.to_i > limit
      body = ''.b
      response.read_body do |chunk|
        too_large(limit) if body.bytesize + chunk.bytesize > limit
        body << chunk
      end
      body
    end

    def too_large(limit)
      refuse(ResponseTooLarge, "the answer is larger than #{limit} bytes")
    end

    # A member given twice is refused: parsers disagree on which one counts.
    def parse(body)
      object = begin
        text = body.force_encoding(Encoding::UTF_8)
        JSON.parse(text, allow_duplicate_key: false) if text.valid_encoding?
      rescue StandardError
        nil
      end
      refuse(UnreadableResponse, 'the answer is not a JSON object') unless object.is_a?(Hash)
      object
    end

    def refuse(kind, reason)
      raise kind, reason, cause: nil
    end
  end
end
