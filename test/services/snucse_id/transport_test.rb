require "minitest/autorun"
require "json"
require "openssl"
require "socket"
require "zlib"
require "net/http"
# The namespace file goes first, as the autoloader loads it: a Rails boot later
# in the same process keeps a namespace it finds defined and skips that file.
require_relative "../../../app/services/snucse_id"
require_relative "../../../app/services/snucse_id/transport"
require_relative "fake_provider_http"

class SnucseIdTransportTest < Minitest::Test
  URL = "https://idp.test/o/thing".freeze
  LIMIT = 4096
  # The most a single read takes off the socket.
  ONE_READ = 16 * 1024
  MIB = 1024 * 1024
  ANSWER = { "name" => "value", "list" => [1, 2], "nested" => { "a" => nil } }.freeze

  def setup
    @http = FakeProviderHTTP.new
    @transport = SnucseId::Transport.new(@http)
  end

  def teardown
    assert_empty @http.unexpected.map(&:url)
    assert_empty @http.debug_outputs
  end

  def wire(...)
    FakeProviderHTTP.wire(...)
  end

  def json(...)
    FakeProviderHTTP.json(...)
  end

  def get(url = URL, limit: LIMIT)
    @transport.get(url, limit: limit)
  end

  # A JSON object of exactly `bytes` bytes.
  def padded(bytes)
    '{"a":1}'.ljust(bytes)
  end

  def assert_refused(kind, reason, url = URL, limit: LIMIT)
    error = assert_raises(kind) { get(url, limit: limit) }
    assert_instance_of kind, error
    assert_kind_of SnucseId::Transport::BadResponse, error
    assert_kind_of SnucseId::Error, error
    assert_match reason, error.message
    assert_nil error.cause
    error
  end

  def test_get_returns_the_json_object
    @http.on("GET", URL, json(ANSWER))

    assert_equal ANSWER, get
  end

  def test_get_asks_for_unencoded_json
    @http.on("GET", URL, json(ANSWER))
    get

    request = @http.requests.fetch(0)
    assert_equal 1, @http.requests.size
    assert_equal "GET", request.method
    assert_equal URL, request.url
    assert_nil request.body
    assert_equal "application/json", request.headers["accept"]
    assert_equal "identity", request.headers["accept-encoding"]
    refute request.headers.key?("authorization")
  end

  def test_post_form_sends_the_form_under_the_given_authorization
    @http.on("POST", URL, json(ANSWER))
    form = { grant_type: "authorization_code", code: "a b&c=d/é", redirect_uri: "https://rp.test/cb?x=1&y=2" }

    assert_equal ANSWER, @transport.post_form(URL, form, authorization: "Basic abc=", limit: LIMIT)

    request = @http.requests.fetch(0)
    assert_equal 1, @http.requests.size
    assert_equal "POST", request.method
    assert_equal URL, request.url
    assert_equal "application/x-www-form-urlencoded", request.headers["content-type"]
    assert_equal "Basic abc=", request.headers["authorization"]
    assert_equal "application/json", request.headers["accept"]
    assert_equal "identity", request.headers["accept-encoding"]
    assert_equal form.to_a.map { |name, value| [name.to_s, value] }, URI.decode_www_form(request.body)
    assert_match(/\A[A-Za-z0-9_.%+&=-]+\z/, request.body)
  end

  def test_connection_follows_the_url
    {
      "https://idp.test/o/thing" => ["idp.test", 443, true],
      "https://idp.test:8443/o/thing?a=1&b=%20c" => ["idp.test", 8443, true],
      "http://localhost:3000/o/thing" => ["localhost", 3000, false],
      "http://localhost/o/thing" => ["localhost", 80, false],
      "https://[::1]:8443/o/thing" => ["::1", 8443, true]
    }.each do |url, (address, port, tls)|
      http = FakeProviderHTTP.new
      http.on("GET", url.sub("[::1]", "::1"), json(ANSWER))

      assert_equal ANSWER, SnucseId::Transport.new(http).get(url, limit: LIMIT)

      connection = http.requests.fetch(0).connection
      assert_equal [address, port, tls], [connection.address, connection.port, connection.use_ssl], url
    end
  end

  def test_every_connection_is_bounded_and_verifies_its_peer
    @http.on("GET", URL, json(ANSWER))
    @http.on("POST", URL, json(ANSWER))
    get
    @transport.post_form(URL, {}, authorization: "Basic abc=", limit: LIMIT)

    connections = @http.requests.map(&:connection)
    assert_equal 2, connections.uniq.size
    connections.each do |connection|
      assert_equal 5, connection.open_timeout
      assert_equal 10, connection.read_timeout
      assert_equal 10, connection.write_timeout
      assert_equal 0, connection.max_retries
      assert_equal OpenSSL::SSL::VERIFY_PEER, connection.verify_mode
      assert_equal true, connection.verify_hostname
    end
  end

  def test_whole_exchange_is_bounded_in_time
    @http.on("GET", URL) do
      sleep 5
      json(ANSWER)
    end
    transport = SnucseId::Transport.new(@http, deadline: 0.05)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    assert_raises(Timeout::Error) { transport.get(URL, limit: LIMIT) }

    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 2
    assert_equal 20, @transport.deadline
    assert_equal 0.05, transport.deadline
  end

  def test_only_200_is_an_answer
    body = JSON.generate(ANSWER).ljust(1024 * 1024)

    [201, 202, 203, 204, 206, 300, 301, 302, 303, 304, 307, 308, 400, 401, 403, 404, 429, 500, 502, 503, 504].each do |status|
      http = FakeProviderHTTP.new
      http.on("GET", URL, wire(body, status: status, headers: { "Location" => "https://idp.test/o/elsewhere" }))

      error = assert_raises(SnucseId::Transport::UnexpectedStatus, status.to_s) do
        SnucseId::Transport.new(http).get(URL, limit: 2 * 1024 * 1024)
      end

      assert_equal "the provider answered with status #{status}", error.message
      assert_kind_of SnucseId::Transport::BadResponse, error
      assert_nil error.cause
      assert_equal 1, http.requests.size, "status #{status} must neither be retried nor followed"
      assert_operator http.requests.fetch(0).wire.served, :<=, ONE_READ, "status #{status}: the body must stay unread"
    end
  end

  def test_body_up_to_the_limit_is_read
    %i[length chunked eof].each do |framing|
      @http.on("GET", URL, wire(padded(LIMIT), framing: framing))

      assert_equal({ "a" => 1 }, get, framing)
    end
  end

  def test_body_one_byte_over_the_limit_raises
    %i[length chunked eof].each do |framing|
      @http.on("GET", URL, wire(padded(LIMIT + 1), framing: framing))

      assert_refused SnucseId::Transport::ResponseTooLarge, /\Athe answer is larger than #{LIMIT} bytes\z/
    end
  end

  def test_limit_is_the_callers
    @http.on("GET", URL, wire(padded(300)))

    assert_equal({ "a" => 1 }, get(limit: 300))
    assert_refused SnucseId::Transport::ResponseTooLarge, /larger than 299 bytes/, limit: 299
  end

  def test_declared_length_over_the_limit_raises_before_the_body_is_read
    @http.on("GET", URL, wire(padded(1024 * 1024)))

    assert_refused SnucseId::Transport::ResponseTooLarge, /larger than #{LIMIT} bytes/

    assert_operator @http.requests.fetch(0).wire.served, :<=, ONE_READ
  end

  def test_declared_length_counts_even_when_the_body_is_shorter
    @http.on("GET", URL, wire(padded(100), headers: { "Content-Length" => (LIMIT + 1).to_s }))

    assert_refused SnucseId::Transport::ResponseTooLarge, /larger than #{LIMIT} bytes/
  end

  def test_body_without_a_declared_length_is_read_no_further_than_the_limit
    %i[chunked eof].each do |framing|
      http = FakeProviderHTTP.new
      http.on("GET", URL, wire(padded(1024 * 1024), framing: framing))

      assert_raises(SnucseId::Transport::ResponseTooLarge) { SnucseId::Transport.new(http).get(URL, limit: LIMIT) }

      wire = http.requests.fetch(0).wire
      assert_operator wire.served, :<=, LIMIT + 2 * ONE_READ, framing
      assert_operator wire.size, :>, 1024 * 1024
    end
  end

  def test_chunk_declared_larger_than_the_limit_is_read_no_further_than_the_limit
    @http.on("GET", URL, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n#{'f' * 16}\r\n#{padded(MIB)}")

    assert_refused SnucseId::Transport::ResponseTooLarge, /larger than #{LIMIT} bytes/

    assert_operator @http.requests.fetch(0).wire.served, :<=, LIMIT + 2 * ONE_READ
  end

  # Before the body it is the library that bounds the reading: the header as
  # a whole, each of its lines and each chunk-size line.
  def test_oversized_header_is_not_read_to_its_end
    {
      "one line" => "X-Padding: #{'a' * (4 * MIB)}\r\n",
      "many lines" => "X-Padding: #{'a' * 1000}\r\n" * 4200
    }.each do |shape, padding|
      http = FakeProviderHTTP.new
      http.on("GET", URL, "HTTP/1.1 200 OK\r\n#{padding}Content-Length: 7\r\n\r\n{\"a\":1}")

      assert_raises(Net::HTTPBadResponse, shape) { SnucseId::Transport.new(http).get(URL, limit: LIMIT) }

      wire = http.requests.fetch(0).wire
      assert_operator wire.served, :<=, MIB + 2 * ONE_READ, shape
      assert_operator wire.size, :>, 4 * MIB, shape
    end
  end

  def test_endless_chunk_size_line_is_not_read_to_its_end
    @http.on("GET", URL, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n#{'f' * (4 * MIB)}")

    assert_raises(Net::HTTPBadResponse) { get }

    assert_operator @http.requests.fetch(0).wire.served, :<=, MIB + 2 * ONE_READ
  end

  def test_content_encoded_answer_raises
    packed = Zlib.gzip(JSON.generate(ANSWER))

    ["gzip", "GZIP", "x-gzip", "deflate", "br", "zstd", "identity, gzip", ""].each do |encoding|
      @http.on("GET", URL, wire(packed, headers: { "Content-Encoding" => encoding }))

      assert_refused SnucseId::Transport::UnreadableResponse, /\Athe answer is content-encoded\z/
    end
  end

  def test_answer_stated_as_unencoded_is_read
    ["identity", "Identity", " identity "].each do |encoding|
      @http.on("GET", URL, json(ANSWER, headers: { "Content-Encoding" => encoding }))

      assert_equal ANSWER, get
    end
  end

  def test_answer_that_is_not_a_json_object_raises
    bodies = [
      "", " ", "junk", "<html>sign in</html>", "null", "true", "1", '"text"', "[]", '[{"a":1}]', '{"a":1', '{"a":1}}',
      '{"a":1} {"b":2}', "{'a':1}", '{"a":1,"a":2}', "\xEF\xBB\xBF{\"a\":1}".b, "{\"a\":\"\xFF\"}".b,
      "#{'[' * 200}#{']' * 200}", "{\"a\":#{'[' * 200}#{']' * 200}}"
    ]

    bodies.each do |body|
      @http.on("GET", URL, wire(body))

      error = assert_refused(SnucseId::Transport::UnreadableResponse, /\Athe answer is not a JSON object\z/)
      refute_includes error.full_message(highlight: false), "sign in"
    end
  end

  def test_member_names_stay_strings
    @http.on("GET", URL, wire('{"json_class":"String","a":{"b":1}}'))

    assert_equal({ "json_class" => "String", "a" => { "b" => 1 } }, get)
  end

  def test_failure_to_reach_the_provider_is_raised_as_it_is
    failures = [
      Net::OpenTimeout.new("execution expired"), Net::ReadTimeout.new, Net::WriteTimeout.new, Timeout::Error.new,
      Errno::ECONNREFUSED.new, Errno::ECONNRESET.new, Errno::EHOSTUNREACH.new, Errno::EPIPE.new,
      SocketError.new("getaddrinfo: Name or service not known"), OpenSSL::SSL::SSLError.new("certificate verify failed"),
      EOFError.new("end of file reached"), IOError.new("closed stream"), Net::HTTPBadResponse.new("wrong status line")
    ]

    failures.each do |failure|
      http = FakeProviderHTTP.new
      http.on("GET", URL, failure)
      http.on("POST", URL, failure)
      transport = SnucseId::Transport.new(http)

      assert_same failure, assert_raises(failure.class) { transport.get(URL, limit: LIMIT) }
      assert_same failure, (assert_raises(failure.class) do
        transport.post_form(URL, { a: 1 }, authorization: "Basic abc=", limit: LIMIT)
      end)
      assert_equal %w[GET POST], http.requests.map(&:method), "#{failure.class} must not be retried"
    end
  end

  def test_answer_cut_short_is_not_an_answer
    cut = wire(padded(2000), framing: :chunked)[0, 1200]
    @http.on("GET", URL, cut)

    error = assert_raises(StandardError) { get }

    refute_kind_of SnucseId::Error, error
  end

  def test_malformed_length_is_not_an_answer
    @http.on("GET", URL, wire(padded(100), headers: { "Content-Length" => "plenty" }))

    assert_raises(Net::HTTPHeaderSyntaxError) { get }
  end

  def test_url_that_is_not_absolute_http_is_the_callers_fault
    ["ftp://idp.test/o/thing", "/o/thing", "idp.test/o/thing", "", "https:///o/thing", "mailto:a@idp.test"].each do |url|
      assert_raises(ArgumentError, url) { get(url) }
      assert_raises(ArgumentError, url) { @transport.post_form(url, {}, authorization: "Basic abc=", limit: LIMIT) }
    end
    assert_empty @http.requests
  end

  def test_refusal_says_nothing_of_what_was_sent_or_answered
    secret = "s3cret-in-the-answer"
    answers = [
      wire("{\"error\":\"#{secret}\"}", status: 400),
      wire("#{secret} is not JSON"),
      wire("[\"#{secret}\"]"),
      wire("{\"a\":\"#{secret}\"}".ljust(LIMIT + 1)),
      wire(Zlib.gzip("{\"a\":\"#{secret}\"}"), headers: { "Content-Encoding" => "gzip", "X-Note" => secret })
    ]

    answers.each do |answer|
      @http.on("POST", URL, answer)

      error = begin
        raise IOError, "in flight"
      rescue IOError
        assert_raises(SnucseId::Transport::BadResponse) do
          @transport.post_form(URL, { code: "the-code" }, authorization: "Basic the-credentials", limit: LIMIT)
        end
      end

      assert_nil error.cause
      text = "#{error.full_message(highlight: false)} #{error.inspect} #{error.detailed_message}"
      [secret, "the-code", "the-credentials", "in flight"].each { |hidden| refute_includes text, hidden }
    end
  end

  # The rest runs the real Net::HTTP against servers on the loopback interface.

  def read_request(socket)
    head = +""
    head << socket.readpartial(4096) until head.include?("\r\n\r\n")
    head, body = head.split("\r\n\r\n", 2)
    length = head[/^content-length:\s*(\d+)/i, 1].to_i
    body << socket.readpartial(4096) while body.bytesize < length
    [head, body]
  end

  # Serves one connection with what `respond` writes and yields the port and
  # a queue that receives the request, or the error that ended the serving.
  def loopback(respond, tls: nil)
    server = TCPServer.new("127.0.0.1", 0)
    listener = tls ? OpenSSL::SSL::SSLServer.new(server, tls) : server
    outcome = Queue.new
    thread = Thread.new do
      socket = listener.accept
      request = read_request(socket)
      respond.call(socket)
      outcome << request
    rescue StandardError => e
      outcome << e
    ensure
      socket&.close
    end
    thread.report_on_exception = false
    yield server.addr[1], outcome
  ensure
    thread&.join(5)
    thread&.kill
    server&.close
  end

  def real
    SnucseId::Transport.new
  end

  def test_net_http_is_the_default_and_takes_every_setting
    answer = JSON.generate(ANSWER)
    respond = ->(socket) { socket.write("HTTP/1.1 200 OK\r\nContent-Length: #{answer.bytesize}\r\n\r\n#{answer}") }

    loopback(respond) do |port, outcome|
      assert_equal ANSWER, real.get("http://127.0.0.1:#{port}/o/keys?v=2", limit: LIMIT)

      head, body = outcome.pop
      assert_match(%r{\AGET /o/keys\?v=2 HTTP/1\.1\r\n}, head)
      assert_match(%r{^Accept: application/json\r?$}i, head)
      assert_match(/^Accept-Encoding: identity\r?$/i, head)
      refute_match(/^Authorization:/i, head)
      assert_empty body
    end

    loopback(respond) do |port, outcome|
      url = "http://127.0.0.1:#{port}/o/token?a=1"
      form = { grant_type: "authorization_code", code: "a b&c" }

      assert_equal ANSWER, real.post_form(url, form, authorization: "Basic abc=", limit: LIMIT)

      head, body = outcome.pop
      assert_match(%r{\APOST /o/token\?a=1 HTTP/1\.1\r\n}, head)
      assert_match(/^Authorization: Basic abc=\r?$/i, head)
      assert_match(%r{^Content-Type: application/x-www-form-urlencoded\r?$}i, head)
      assert_match(%r{^Accept: application/json\r?$}i, head)
      assert_match(/^Accept-Encoding: identity\r?$/i, head)
      assert_match(/^Connection: close\r?$/i, head)
      assert_equal "grant_type=authorization_code&code=a+b%26c", body
    end
  end

  def test_net_http_is_interrupted_at_the_deadline
    release = Queue.new

    loopback(->(_socket) { release.pop }) do |port, _outcome|
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      error = assert_raises(Timeout::Error) do
        SnucseId::Transport.new(deadline: 0.2).get("http://127.0.0.1:#{port}/o/keys", limit: LIMIT)
      end

      assert_instance_of Timeout::Error, error
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 2
    ensure
      release << true
    end
  end

  def test_net_http_stops_reading_an_endless_body
    cap = 64 * 1024 * 1024
    written = 0
    respond = lambda do |socket|
      socket.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n{\"a\":\"")
      block = "x" * ONE_READ
      written += socket.write(block) while written < cap
    end

    loopback(respond) do |port, outcome|
      assert_raises(SnucseId::Transport::ResponseTooLarge) { real.get("http://127.0.0.1:#{port}/o/keys", limit: LIMIT) }

      assert_kind_of SystemCallError, outcome.pop, "the server must find the connection closed"
      assert_operator written, :<, cap
    end
  end

  def test_net_http_refuses_a_certificate_it_cannot_verify
    key = OpenSSL::PKey::EC.generate("prime256v1")
    certificate = OpenSSL::X509::Certificate.new
    certificate.version = 2
    certificate.serial = 1
    certificate.subject = certificate.issuer = OpenSSL::X509::Name.parse("/CN=127.0.0.1")
    certificate.public_key = key
    certificate.not_before = Time.now - 60
    certificate.not_after = Time.now + 600
    extensions = OpenSSL::X509::ExtensionFactory.new(certificate, certificate)
    certificate.add_extension(extensions.create_extension("subjectAltName", "IP:127.0.0.1"))
    certificate.sign(key, "SHA256")
    context = OpenSSL::SSL::SSLContext.new
    context.cert = certificate
    context.key = key
    answer = JSON.generate(ANSWER)
    respond = ->(socket) { socket.write("HTTP/1.1 200 OK\r\nContent-Length: #{answer.bytesize}\r\n\r\n#{answer}") }

    loopback(respond, tls: context) do |port, outcome|
      error = assert_raises(OpenSSL::SSL::SSLError) { real.get("https://127.0.0.1:#{port}/o/keys", limit: LIMIT) }

      assert_match(/certificate verify failed/, error.message)
      assert_kind_of StandardError, outcome.pop, "no request may reach the server"
    end
  end

  def test_net_http_reports_a_closed_port_as_it_is
    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    server.close

    assert_raises(Errno::ECONNREFUSED) { real.get("http://127.0.0.1:#{port}/o/keys", limit: LIMIT) }
  end
end
