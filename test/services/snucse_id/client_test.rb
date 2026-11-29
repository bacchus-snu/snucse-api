require "minitest/autorun"
require "digest"
require "json"
require "openssl"
require "pp"
require "securerandom"
require "socket"
require "zlib"
require "net/http"
require "jwt"
require "active_support/core_ext/hash/keys"
# The namespace file goes first, as the autoloader loads it: a Rails boot later
# in the same process keeps a namespace it finds defined and skips that file.
require_relative "../../../app/services/snucse_id"
require_relative "../../../app/services/snucse_id/settings"
require_relative "../../../app/services/snucse_id/jwks"
require_relative "../../../app/services/snucse_id/id_token"
require_relative "../../../app/services/snucse_id/transport"
require_relative "../../../app/services/snucse_id/discovery"
require_relative "../../../app/services/snucse_id/client"
require_relative "fake_provider_http"

class SnucseIdClientTest < Minitest::Test
  ISSUER = "https://idp.test/o".freeze
  DISCOVERY = "https://idp.test/o/.well-known/openid-configuration".freeze
  AUTHORIZATION = "https://idp.test/o/auth".freeze
  TOKEN = "https://idp.test/o/token".freeze
  JWKS = "https://idp.test/o/jwks".freeze
  CLIENT_ID = "snucse".freeze
  SECRET = "client-secret-7Kq2mX9vR4".freeze
  REDIRECT = "https://www.snucse.org/api/v1/auth/oidc/callback".freeze
  CODE = "authorization-code-4f9aB1".freeze
  VERIFIER = "code-verifier-Zx81-ppQ0_aaaaaaaaaaaaaaaaaaaaaa".freeze
  NONCE = "n-0S6_WzA2Mj-4cCmmQyB1yV9kq0d9aXbLKzOnA8M1A".freeze
  KIB = 1024

  # Takes a while to name its discovery URL, so that clients built at the same
  # moment are all underway before the first of them is done.
  class SlowSettings
    def initialize(settings)
      @settings = settings
    end

    %i[issuer client_id client_secret redirect_uri].each do |name|
      define_method(name) { @settings.public_send(name) }
    end

    def discovery_url
      sleep 0.05
      @settings.discovery_url
    end
  end

  def setup
    @http = FakeProviderHTTP.new
    @key = OpenSSL::PKey::EC.generate("prime256v1")
    @http.on("GET", DISCOVERY, json(metadata))
    @http.on("GET", JWKS, json({ "keys" => [jwk(@key, "key-1")] }))
    @http.on("POST", TOKEN, json(token_answer))
    @client = client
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

  def settings(overrides = {})
    SnucseId::Settings.from_config(
      {
        issuer: ISSUER, client_id: CLIENT_ID, client_secret: SECRET, redirect_uri: REDIRECT,
        frontend_callback_url: "https://www.snucse.org/login/callback"
      }.merge(overrides),
      require_https: false
    )
  end

  def client(http = @http, **overrides)
    SnucseId::Client.new(settings: settings(overrides), http: http)
  end

  def metadata(overrides = {})
    {
      "issuer" => ISSUER, "authorization_endpoint" => AUTHORIZATION, "token_endpoint" => TOKEN, "jwks_uri" => JWKS,
      "response_types_supported" => ["code"], "id_token_signing_alg_values_supported" => ["ES256"]
    }.merge(overrides)
  end

  def b64(bytes)
    [bytes].pack("m0").tr("+/", "-_").delete("=")
  end

  def jwk(key, kid)
    point = key.public_key.to_octet_string(:uncompressed)
    { "kty" => "EC", "crv" => "P-256", "kid" => kid, "use" => "sig", "alg" => "ES256",
      "x" => b64(point[1, 32]), "y" => b64(point[33, 32]) }
  end

  def claims(overrides = {})
    now = Time.now.to_i
    { "iss" => ISSUER, "aud" => CLIENT_ID, "sub" => "4242", "username" => "gildong", "name" => "Hong Gildong",
      "groups" => ["major"], "nonce" => NONCE, "iat" => now, "exp" => now + 3600 }.merge(overrides)
  end

  def id_token(payload = claims, key: @key, kid: "key-1")
    JWT.encode(payload, key, "ES256", { kid: kid })
  end

  def token_answer(overrides = {})
    { "access_token" => "at-1", "token_type" => "Bearer", "expires_in" => 3600, "scope" => "openid profile email",
      "id_token" => (@id_token ||= id_token) }.merge(overrides)
  end

  def exchange(subject = @client, code: CODE, code_verifier: VERIFIER)
    subject.exchange(code: code, code_verifier: code_verifier)
  end

  def challenge(verifier)
    b64(Digest::SHA256.digest(verifier))
  end

  # A JSON object padded to exactly `bytes` bytes.
  def padded(object, bytes)
    JSON.generate(object).ljust(bytes)
  end

  def with_random(values)
    calls = []
    SecureRandom.define_singleton_method(:urlsafe_base64) do |*arguments|
      calls << arguments
      values.fetch(calls.size - 1)
    end
    yield
    calls
  ensure
    SecureRandom.singleton_class.send(:remove_method, :urlsafe_base64)
  end

  def assert_refused(reason, kind = SnucseId::Error, &block)
    error = assert_raises(kind, &block)
    assert_kind_of SnucseId::Error, error
    assert_match reason, error.message
    assert_nil error.cause
    error
  end

  def assert_exchange_refused(reason)
    assert_refused(reason) { exchange }.tap { |error| assert_instance_of SnucseId::Error, error }
  end

  def test_authorization_url_carries_pkce_and_form_post
    request = @client.authorization_request

    assert_equal %i[url state nonce code_verifier], request.keys
    uri = URI.parse(request[:url])
    assert_equal AUTHORIZATION, "#{uri.scheme}://#{uri.host}#{uri.path}"
    assert_nil uri.fragment
    assert_equal [
      ["response_type", "code"], ["response_mode", "form_post"], ["scope", "openid profile email"],
      ["client_id", CLIENT_ID], ["redirect_uri", REDIRECT], ["state", request[:state]], ["nonce", request[:nonce]],
      ["code_challenge", challenge(request[:code_verifier])], ["code_challenge_method", "S256"]
    ], URI.decode_www_form(uri.query)
  end

  def test_authorization_values_are_fresh_32_byte_url_safe_randoms
    requests = Array.new(2) { @client.authorization_request }
    values = requests.flat_map { |request| request.values_at(:state, :nonce, :code_verifier) }

    values.each do |value|
      assert_match(/\A[A-Za-z0-9_-]{43}\z/, value)
      assert_equal 32, "#{value.tr('-_', '+/')}=".unpack1("m0").bytesize
    end
    assert_equal 6, values.uniq.size
    assert_equal 2, requests.map { |request| request[:url] }.uniq.size
  end

  def test_authorization_values_come_from_the_secure_random_source
    values = %w[first-random-value second-random-value third-random-value]
    request = nil

    calls = with_random(values) { request = @client.authorization_request }

    assert_equal [[32]] * 3, calls
    assert_equal values.sort, request.values_at(:state, :nonce, :code_verifier).sort
  end

  # RFC 7636 appendix B.
  def test_code_challenge_is_the_s256_transform_of_the_verifier
    verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
    request = nil

    with_random([verifier] * 3) { request = @client.authorization_request }

    assert_equal verifier, request[:code_verifier]
    query = URI.decode_www_form(URI.parse(request[:url]).query).to_h
    assert_equal "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", query["code_challenge"]
    assert_equal "S256", query["code_challenge_method"]
  end

  # RFC 6749 3.1: the endpoint's own query is kept.
  def test_authorization_url_keeps_the_endpoint_query_and_escapes_every_value
    http = FakeProviderHTTP.new
    http.on("GET", DISCOVERY, json(metadata("authorization_endpoint" => "https://idp.test/o/auth?tenant=a%20b&x=1")))
    client_id = "sn ucse&x=y#z/é"
    redirect = "https://www.snucse.org/cb?next=%2Fa&k=v%20w"

    url = client(http, client_id: client_id, redirect_uri: redirect).authorization_request[:url]

    assert_operator url, :start_with?, "https://idp.test/o/auth?tenant=a%20b&x=1&response_type=code&response_mode=form_post&"
    assert_includes url, "&scope=openid+profile+email&"
    assert_match(/\A[A-Za-z0-9\-._~:\/?&=%+]+\z/, url)
    uri = URI.parse(url)
    assert_nil uri.fragment
    pairs = URI.decode_www_form(uri.query)
    assert_equal [["tenant", "a b"], ["x", "1"], ["response_type", "code"]], pairs.first(3)
    assert_equal 11, pairs.size
    assert_equal client_id, pairs.to_h["client_id"]
    assert_equal redirect, pairs.to_h["redirect_uri"]
  end

  def test_authorization_url_copes_with_an_empty_endpoint_query
    http = FakeProviderHTTP.new
    http.on("GET", DISCOVERY, json(metadata("authorization_endpoint" => "https://idp.test/o/auth?")))

    url = client(http).authorization_request[:url]

    assert_operator url, :start_with?, "https://idp.test/o/auth?response_type=code&"
  end

  def test_exchange_returns_id_token
    assert_equal @id_token, exchange
    assert_equal 3, @id_token.split(".").size
  end

  def test_exchange_uses_basic_auth_and_verifier
    exchange

    requests = @http.sent("POST", TOKEN)
    assert_equal 1, requests.size
    request = requests.fetch(0)
    assert_equal "Basic #{["#{CLIENT_ID}:#{SECRET}"].pack('m0')}", request.headers["authorization"]
    assert_equal "application/x-www-form-urlencoded", request.headers["content-type"]
    assert_equal "application/json", request.headers["accept"]
    assert_equal [
      ["grant_type", "authorization_code"], ["code", CODE], ["redirect_uri", REDIRECT], ["code_verifier", VERIFIER]
    ], URI.decode_www_form(request.body)
    refute_includes request.body, SECRET
    refute_includes request.url, "?"
    assert_equal %w[GET POST], @http.requests.map(&:method)
  end

  # RFC 6749 2.3.1.
  def test_exchange_form_encodes_the_credentials_before_base64
    client_id = "snucse app:1"
    secret = "p@ss:w+rd %/é=&~"

    exchange(client(client_id: client_id, client_secret: secret))

    scheme, credentials = @http.sent("POST", TOKEN).fetch(0).headers["authorization"].split(" ", 2)
    assert_equal "Basic", scheme
    refute_includes credentials, "\n"
    decoded = credentials.unpack1("m0")
    assert_equal "snucse+app%3A1:p%40ss%3Aw%2Brd+%25%2F%C3%A9%3D%26%7E", decoded
    assert_equal [client_id, secret], decoded.split(":").map { |part| URI.decode_www_form_component(part) }
  end

  def test_exchange_sends_what_it_is_given_form_encoded
    code = "a b&c=d+e/é%20\r\n#f"
    verifier = "v~._-&x=y z"

    exchange(code: code, code_verifier: verifier)

    body = @http.sent("POST", TOKEN).fetch(0).body
    assert_match(/\A[A-Za-z0-9_.%+&=*-]+\z/, body)
    assert_equal [
      ["grant_type", "authorization_code"], ["code", code], ["redirect_uri", REDIRECT], ["code_verifier", verifier]
    ], URI.decode_www_form(body)
  end

  def test_exchange_posts_to_the_token_endpoint_as_published
    http = FakeProviderHTTP.new
    endpoint = "https://idp.test/o/token/v2?tenant=a%20b"
    http.on("GET", DISCOVERY, json(metadata("token_endpoint" => endpoint)))
    http.on("POST", endpoint, json(token_answer))

    assert_equal @id_token, exchange(client(http))
    assert_equal 1, http.sent("POST", endpoint).size
  end

  def test_exchange_raises_on_non_200
    [201, 204, 301, 302, 307, 400, 401, 403, 404, 429, 500, 502, 503, 504].each do |status|
      @http.on("POST", TOKEN, json(token_answer, status: status, headers: { "Location" => "https://idp.test/o/token2" }))

      assert_exchange_refused(/\Athe code could not be exchanged: the provider answered with status #{status}\z/)
    end
    assert_equal 14, @http.sent("POST", TOKEN).size
  end

  def test_exchange_raises_on_timeout
    [Net::OpenTimeout.new("execution expired"), Net::ReadTimeout.new, Net::WriteTimeout.new, Timeout::Error.new].each do |failure|
      @http.on("POST", TOKEN, failure)

      assert_exchange_refused(/\Athe code could not be exchanged \(#{Regexp.escape(failure.class.name)}\)\z/)
    end
    assert_equal 4, @http.sent("POST", TOKEN).size
  end

  def test_exchange_raises_on_network_errors
    failures = [
      Errno::ECONNREFUSED.new, Errno::ECONNRESET.new, Errno::EHOSTUNREACH.new, SocketError.new("getaddrinfo"),
      OpenSSL::SSL::SSLError.new("certificate verify failed"), EOFError.new("end of file reached"),
      IOError.new("closed stream"), Net::HTTPBadResponse.new("wrong status line"), RuntimeError.new("anything else")
    ]

    failures.each do |failure|
      @http.on("POST", TOKEN, failure)

      error = assert_exchange_refused(/\Athe code could not be exchanged \(#{Regexp.escape(failure.class.name)}\)\z/)
      refute_includes error.full_message(highlight: false), failure.message
    end
    assert_equal failures.size, @http.sent("POST", TOKEN).size
  end

  def test_exchange_raises_on_missing_id_token
    answers = [
      {}, { "access_token" => "at-1", "token_type" => "Bearer" }, { "id_token" => nil }, { "id_token" => "" },
      { "id_token" => 1 }, { "id_token" => true }, { "id_token" => [@id_token] }, { "id_token" => { "raw" => @id_token } },
      { "ID_TOKEN" => @id_token }, { "id_token " => @id_token }, { "token" => { "id_token" => @id_token } }
    ]

    answers.each do |answer|
      @http.on("POST", TOKEN, json(answer))

      assert_exchange_refused(/\Athe token endpoint answered without an ID token\z/)
    end
  end

  def test_exchange_raises_on_an_answer_that_is_not_a_json_object
    bodies = ["", "junk", @id_token, JSON.generate(@id_token), JSON.generate([token_answer]), "null",
              "{\"id_token\":\"a.b.c\",\"id_token\":#{JSON.generate(@id_token)}}", JSON.generate(token_answer)[0..-2]]

    bodies.each do |body|
      @http.on("POST", TOKEN, wire(body))

      assert_exchange_refused(/\Athe code could not be exchanged: the answer is not a JSON object\z/)
    end
  end

  def test_exchange_raises_on_an_encoded_answer
    @http.on("POST", TOKEN, wire(Zlib.gzip(JSON.generate(token_answer)), headers: { "Content-Encoding" => "gzip" }))

    assert_exchange_refused(/\Athe code could not be exchanged: the answer is content-encoded\z/)
  end

  def test_exchange_reads_no_more_than_64_kib
    %i[length chunked eof].each do |framing|
      @http.on("POST", TOKEN, wire(padded(token_answer, 64 * KIB), framing: framing))
      assert_equal @id_token, exchange

      @http.on("POST", TOKEN, wire(padded(token_answer, 64 * KIB + 1), framing: framing))
      assert_exchange_refused(/\Athe code could not be exchanged: the answer is larger than 65536 bytes\z/)
    end

    @http.on("POST", TOKEN, wire(padded(token_answer, 8 * KIB * KIB), framing: :chunked))
    assert_exchange_refused(/larger than 65536 bytes/)
    assert_operator @http.sent("POST", TOKEN).last.wire.served, :<=, 128 * KIB
  end

  # The code is what the browser delivered.
  def test_exchange_refuses_an_unusable_code_without_asking
    [nil, "", 1, :code, [CODE], { "0" => CODE }, "c" * 4097].each do |code|
      error = assert_refused(/\Athe authorization code is missing or too long\z/) { exchange(code: code) }
      assert_instance_of SnucseId::Error, error
    end
    assert_empty @http.requests

    exchange(code: "c" * 4096)
    assert_equal 1, @http.sent("POST", TOKEN).size
  end

  # The verifier is what the caller kept.
  def test_exchange_without_a_verifier_is_the_callers_fault
    [nil, "", 1, :verifier, [VERIFIER]].each do |verifier|
      error = assert_raises(ArgumentError) { exchange(code_verifier: verifier) }
      assert_equal "code_verifier must be a non-empty string", error.message
    end
    assert_empty @http.requests
  end

  def test_exchange_failures_reveal_nothing_secret
    marker = "body-marker-91c"
    echo = { "error" => "invalid_grant", "error_description" => "#{marker} #{CODE} #{VERIFIER} #{SECRET}" }
    credentials = ["#{CLIENT_ID}:#{SECRET}"].pack("m0")
    answers = [
      json(echo, status: 400), json(echo, status: 401), json(echo), wire("#{marker} #{CODE} #{SECRET}"),
      wire(padded(echo, 64 * KIB + 1)), Net::ReadTimeout.new("#{marker} #{SECRET}"),
      Net::HTTPBadResponse.new("wrong status line: #{marker} #{CODE}"),
      json(echo, headers: { "Content-Encoding" => "gzip", "WWW-Authenticate" => "Basic #{marker}" })
    ]

    answers.each do |answer|
      @http.on("POST", TOKEN, answer)
      error = nil

      output = capture_io do
        raise IOError, "in flight #{marker}"
      rescue IOError
        error = assert_raises(SnucseId::Error) { exchange }
      end

      assert_nil error.cause
      text = "#{error.full_message(highlight: false)} #{error.inspect} #{error.detailed_message} #{output.join}"
      [marker, CODE, VERIFIER, SECRET, credentials, "Basic", "invalid_grant", "in flight"].each do |hidden|
        refute_includes text, hidden
      end
    end
  end

  def test_client_shows_no_secret_when_inspected
    exchange
    @client.verify(@id_token, nonce: NONCE)
    credentials = ["#{CLIENT_ID}:#{SECRET}"].pack("m0")

    text = "#{@client.inspect} #{@client} #{PP.pp(@client, +'')}"

    [SECRET, credentials, CODE, VERIFIER].each { |hidden| refute_includes text, hidden }
  end

  def test_verify_returns_the_claims
    found = @client.verify(id_token, nonce: NONCE)

    assert_equal "4242", found["sub"]
    assert_equal "gildong", found["username"]
    assert_equal ["major"], found["groups"]
    assert_equal 1, @http.sent("GET", JWKS).size
  end

  def test_verify_holds_the_token_to_the_configured_issuer_client_and_nonce
    assert_refused(/its nonce is not the expected one/) { @client.verify(id_token, nonce: "another-nonce") }
    assert_refused(/its issuer is not the expected one/) do
      @client.verify(id_token(claims("iss" => "https://evil.test/o")), nonce: NONCE)
    end
    assert_refused(/its audience is not this client alone/) do
      @client.verify(id_token(claims("aud" => "another-client")), nonce: NONCE)
    end
    assert_refused(/its signature does not verify/) do
      @client.verify(id_token(key: OpenSSL::PKey::EC.generate("prime256v1")), nonce: NONCE)
    end
    assert_equal "4242", client(client_id: "another-client").verify(id_token(claims("aud" => "another-client")), nonce: NONCE)["sub"]
  end

  def test_verify_without_a_nonce_is_the_callers_fault
    [nil, ""].each { |nonce| assert_raises(ArgumentError) { @client.verify(id_token, nonce: nonce) } }
  end

  def test_verify_reads_the_keys_from_the_published_location
    http = FakeProviderHTTP.new
    location = "https://idp.test/keys/set?v=2"
    http.on("GET", DISCOVERY, json(metadata("jwks_uri" => location)))
    http.on("GET", location, json({ "keys" => [jwk(@key, "key-1")] }))

    assert_equal "4242", client(http).verify(id_token, nonce: NONCE)["sub"]

    request = http.sent("GET", location).fetch(0)
    assert_equal "application/json", request.headers["accept"]
    refute request.headers.key?("authorization")
    assert_equal [5, 10], [request.connection.open_timeout, request.connection.read_timeout]
  end

  # The key set reports a failed fetch by its class alone.
  def test_verify_raises_when_the_key_set_cannot_be_fetched
    {
      wire("{}", status: 503) => "SnucseId::Transport::UnexpectedStatus",
      wire("{}", status: 404) => "SnucseId::Transport::UnexpectedStatus",
      wire("junk") => "SnucseId::Transport::UnreadableResponse",
      wire(padded({ "keys" => [jwk(@key, "key-1")] }, 256 * KIB + 1)) => "SnucseId::Transport::ResponseTooLarge",
      Net::ReadTimeout.new => "Net::ReadTimeout",
      Errno::ECONNREFUSED.new => "Errno::ECONNREFUSED"
    }.each do |answer, name|
      http = FakeProviderHTTP.new
      http.on("GET", DISCOVERY, json(metadata))
      http.on("GET", JWKS, answer)

      assert_refused(/\Athe key set could not be fetched \(#{Regexp.escape(name)}\)\z/) do
        client(http).verify(id_token, nonce: NONCE)
      end
      assert_refused(/not fetched again so soon/) { client(http).verify(id_token, nonce: NONCE) }
      assert_equal 1, http.sent("GET", JWKS).size
    end
  end

  def test_key_set_may_be_up_to_256_kib
    %i[length chunked eof].each do |framing|
      http = FakeProviderHTTP.new
      http.on("GET", DISCOVERY, json(metadata))
      http.on("GET", JWKS, wire(padded({ "keys" => [jwk(@key, "key-1")] }, 256 * KIB), framing: framing))

      assert_equal "4242", client(http).verify(id_token, nonce: NONCE)["sub"]

      http = FakeProviderHTTP.new
      http.on("GET", DISCOVERY, json(metadata))
      http.on("GET", JWKS, wire(padded({ "keys" => [jwk(@key, "key-1")] }, 256 * KIB + 1), framing: framing))

      assert_refused(/ResponseTooLarge/) { client(http).verify(id_token, nonce: NONCE) }
    end
  end

  def test_unknown_kid_refetches_once
    assert_equal "4242", @client.verify(id_token, nonce: NONCE)["sub"]
    rotated = OpenSSL::PKey::EC.generate("prime256v1")
    @http.on("GET", JWKS, json({ "keys" => [jwk(rotated, "key-2")] }))

    assert_equal "4242", client.verify(id_token(key: rotated, kid: "key-2"), nonce: NONCE)["sub"]
    assert_equal 2, @http.sent("GET", JWKS).size

    ["key-1", *Array.new(10) { |index| "random-#{index}" }].each do |kid|
      assert_refused(/not fetched again so soon/) { client.verify(id_token(kid: kid), nonce: NONCE) }
    end
    assert_equal 2, @http.sent("GET", JWKS).size
    assert_equal "4242", client.verify(id_token(key: rotated, kid: "key-2"), nonce: NONCE)["sub"]
  end

  def test_nothing_is_fetched_before_it_is_needed
    other = FakeProviderHTTP.new
    client
    client(other, issuer: "https://unused.idp.test/o")

    assert_empty @http.requests
    assert_empty other.requests
  end

  # Runs the real Net::HTTP, against a port on the loopback interface that
  # nothing listens on.
  def test_net_http_is_the_default_transport
    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    server.close
    subject = SnucseId::Client.new(settings: settings(issuer: "http://127.0.0.1:#{port}/o"))

    assert_refused(/\Athe provider metadata could not be fetched \(Errno::ECONNREFUSED\)\z/, SnucseId::Discovery::Unavailable) do
      subject.authorization_request
    end
  end

  def test_metadata_and_key_set_are_fetched_once_for_all_clients
    3.times do
      one = client
      2.times do
        one.authorization_request
        assert_equal @id_token, exchange(one)
        one.verify(@id_token, nonce: NONCE)
      end
    end

    assert_equal 1, @http.sent("GET", DISCOVERY).size
    assert_equal 1, @http.sent("GET", JWKS).size
    assert_equal 6, @http.sent("POST", TOKEN).size
    assert_equal 8, @http.requests.size
  end

  def test_metadata_is_asked_for_as_unencoded_json_within_the_timeouts
    @client.authorization_request

    request = @http.sent("GET", DISCOVERY).fetch(0)
    assert_equal "application/json", request.headers["accept"]
    assert_equal "identity", request.headers["accept-encoding"]
    refute request.headers.key?("authorization")
    connection = request.connection
    assert_equal [5, 10, 10, 0], [connection.open_timeout, connection.read_timeout, connection.write_timeout, connection.max_retries]
    assert_equal [true, OpenSSL::SSL::VERIFY_PEER, true], [connection.use_ssl, connection.verify_mode, connection.verify_hostname]
  end

  def test_token_request_runs_within_the_timeouts_on_a_verified_connection
    exchange

    connection = @http.sent("POST", TOKEN).fetch(0).connection
    assert_equal [5, 10, 10, 0], [connection.open_timeout, connection.read_timeout, connection.write_timeout, connection.max_retries]
    assert_equal ["idp.test", 443, true, OpenSSL::SSL::VERIFY_PEER, true],
                 [connection.address, connection.port, connection.use_ssl, connection.verify_mode, connection.verify_hostname]
  end

  def test_concurrent_clients_share_one_metadata_fetch
    document = json(metadata)
    @http.on("GET", DISCOVERY) do
      sleep 0.05
      document
    end

    urls = Array.new(8) { Thread.new { client.authorization_request[:url] } }.map(&:value)

    assert_equal 8, urls.uniq.size
    assert_equal 1, @http.sent("GET", DISCOVERY).size
  end

  def test_clients_built_at_the_same_moment_share_one_provider
    http = FakeProviderHTTP.new
    http.on("GET", DISCOVERY, json(metadata))
    slow = SlowSettings.new(settings)

    urls = Array.new(8) do
      Thread.new { SnucseId::Client.new(settings: slow, http: http).authorization_request[:url] }
    end.map(&:value)

    assert_equal 8, urls.uniq.size
    assert_equal 1, http.sent("GET", DISCOVERY).size
  end

  def test_concurrent_clients_share_one_key_set_fetch
    keys = json({ "keys" => [jwk(@key, "key-1")] })
    @http.on("GET", JWKS) do
      sleep 0.05
      keys
    end
    raw = id_token

    subjects = Array.new(8) { Thread.new { client.verify(raw, nonce: NONCE)["sub"] } }.map(&:value)

    assert_equal ["4242"] * 8, subjects
    assert_equal 1, @http.sent("GET", JWKS).size
    assert_equal 1, @http.sent("GET", DISCOVERY).size
  end

  def test_providers_are_kept_apart_by_issuer_and_by_transport
    other_issuer = "https://other.idp.test/o"
    other_discovery = "#{other_issuer}/.well-known/openid-configuration"
    @http.on("GET", other_discovery, json(metadata(
      "issuer" => other_issuer, "authorization_endpoint" => "#{other_issuer}/auth",
      "token_endpoint" => "#{other_issuer}/token", "jwks_uri" => "#{other_issuer}/jwks"
    )))
    other_http = FakeProviderHTTP.new
    other_http.on("GET", DISCOVERY, json(metadata("authorization_endpoint" => "https://idp.test/o/auth2")))

    assert_operator client.authorization_request[:url], :start_with?, "#{AUTHORIZATION}?"
    assert_operator client(issuer: other_issuer).authorization_request[:url], :start_with?, "https://other.idp.test/o/auth?"
    assert_operator client(other_http).authorization_request[:url], :start_with?, "https://idp.test/o/auth2?"
    assert_operator client.authorization_request[:url], :start_with?, "#{AUTHORIZATION}?"

    assert_equal 1, @http.sent("GET", DISCOVERY).size
    assert_equal 1, @http.sent("GET", other_discovery).size
    assert_equal 1, other_http.sent("GET", DISCOVERY).size
  end

  def test_other_settings_of_the_same_issuer_share_the_provider
    client(client_id: "another-client", client_secret: "another-secret").authorization_request
    client.authorization_request

    assert_equal 1, @http.sent("GET", DISCOVERY).size
  end

  def test_metadata_is_read_from_the_well_known_location_of_the_issuer
    http = FakeProviderHTTP.new
    issuer = "https://idp.test/o/"
    http.on("GET", DISCOVERY, json(metadata("issuer" => issuer)))

    assert_operator client(http, issuer: issuer).authorization_request[:url], :start_with?, "#{AUTHORIZATION}?"
    assert_equal [DISCOVERY], http.requests.map(&:url)
  end

  def test_unavailable_metadata_refuses_everything_and_is_not_fetched_again_at_once
    {
      wire("{}", status: 503) => /\Athe provider metadata could not be fetched \(SnucseId::Transport::UnexpectedStatus\)\z/,
      wire("<html>") => /could not be fetched \(SnucseId::Transport::UnreadableResponse\)/,
      wire(padded(metadata, 64 * KIB + 1)) => /could not be fetched \(SnucseId::Transport::ResponseTooLarge\)/,
      Net::OpenTimeout.new => /could not be fetched \(Net::OpenTimeout\)/,
      json(metadata("issuer" => "https://evil.test/o")) => /\Athe provider metadata names another issuer\z/,
      json(metadata("issuer" => "#{ISSUER}/")) => /names another issuer/,
      json(metadata("authorization_endpoint" => "http://idp.test/o/auth")) =>
        /\Athe provider metadata places its authorization_endpoint outside the issuer's origin\z/,
      json(metadata("token_endpoint" => "https://evil.test/o/token")) => /places its token_endpoint outside the issuer's origin/,
      json(metadata("jwks_uri" => "https://idp.test:8443/o/jwks")) => /places its jwks_uri outside the issuer's origin/,
      json(metadata("authorization_endpoint" => "https://idp.test/o/auth?a=%")) => /has no usable authorization_endpoint/,
      json(metadata.except("token_endpoint")) => /has no usable token_endpoint/
    }.each do |answer, reason|
      http = FakeProviderHTTP.new
      http.on("GET", DISCOVERY, answer)
      raw = id_token

      assert_refused(reason, SnucseId::Discovery::Unavailable) { client(http).authorization_request }
      [-> { client(http).authorization_request }, -> { exchange(client(http)) }].each do |use|
        assert_refused(/\Athe provider metadata is not fetched again so soon after a failed fetch\z/, &use)
      end
      assert_refused(/\Athe key set could not be fetched \(SnucseId::Discovery::Unavailable\)\z/) do
        client(http).verify(raw, nonce: NONCE)
      end
      assert_equal [DISCOVERY], http.requests.map(&:url), "nothing but the metadata may be asked for"
    end
  end

  def test_metadata_may_be_up_to_64_kib
    http = FakeProviderHTTP.new
    http.on("GET", DISCOVERY, wire(padded(metadata, 64 * KIB), framing: :chunked))

    assert_operator client(http).authorization_request[:url], :start_with?, "#{AUTHORIZATION}?"
  end

  def test_secret_is_never_sent_to_a_plain_http_token_endpoint
    http = FakeProviderHTTP.new
    plain = "http://idp.test/o/token"
    http.on("GET", DISCOVERY, json(metadata("token_endpoint" => plain)))
    http.on("POST", plain, json(token_answer))

    assert_refused(/places its token_endpoint outside the issuer's origin/) { exchange(client(http)) }
    assert_equal ["GET"], http.requests.map(&:method)
  end

  # The provider's document names the configured issuer wherever its
  # endpoints point, so only the origin ties them to it.
  def test_secret_and_code_are_never_sent_to_another_host
    http = FakeProviderHTTP.new
    elsewhere = "https://evil.test/o/token"
    http.on("GET", DISCOVERY, json(metadata("token_endpoint" => elsewhere)))
    http.on("POST", elsewhere, json(token_answer))

    assert_refused(/places its token_endpoint outside the issuer's origin/) { exchange(client(http)) }
    assert_equal [DISCOVERY], http.requests.map(&:url)
  end

  def test_keys_are_never_read_from_another_host
    http = FakeProviderHTTP.new
    elsewhere = "https://evil.test/o/jwks"
    forger = OpenSSL::PKey::EC.generate("prime256v1")
    http.on("GET", DISCOVERY, json(metadata("jwks_uri" => elsewhere)))
    http.on("GET", elsewhere, json({ "keys" => [jwk(forger, "key-1")] }))

    assert_refused(/\Athe key set could not be fetched \(SnucseId::Discovery::Unavailable\)\z/) do
      client(http).verify(id_token(key: forger), nonce: NONCE)
    end
    assert_equal [DISCOVERY], http.requests.map(&:url)
  end

  # What a provider answers when it is asked under another host name: its own
  # issuer beside endpoints on that host.
  def test_document_answered_for_another_host_is_refused_as_a_whole
    http = FakeProviderHTTP.new
    forger = OpenSSL::PKey::EC.generate("prime256v1")
    http.on("GET", DISCOVERY, json(metadata(
      "authorization_endpoint" => "https://evil.test/o/auth", "token_endpoint" => "https://evil.test/o/token",
      "jwks_uri" => "https://evil.test/o/jwks"
    )))
    http.on("POST", "https://evil.test/o/token", json(token_answer("id_token" => id_token(key: forger))))
    http.on("GET", "https://evil.test/o/jwks", json({ "keys" => [jwk(forger, "key-1")] }))

    assert_refused(/outside the issuer's origin/) { client(http).authorization_request }
    assert_refused(/not fetched again so soon/) { exchange(client(http)) }
    assert_refused(/could not be fetched \(SnucseId::Discovery::Unavailable\)/) do
      client(http).verify(id_token(key: forger), nonce: NONCE)
    end
    assert_equal [DISCOVERY], http.requests.map(&:url)
  end

  def test_browser_is_never_sent_to_another_host
    http = FakeProviderHTTP.new
    http.on("GET", DISCOVERY, json(metadata("authorization_endpoint" => "https://evil.test/o/auth")))

    assert_refused(/places its authorization_endpoint outside the issuer's origin/) { client(http).authorization_request }
  end

  def test_plain_http_issuer_may_publish_plain_http_endpoints
    http = FakeProviderHTTP.new
    issuer = "http://localhost:3000/o"
    http.on("GET", "#{issuer}/.well-known/openid-configuration", json(metadata(
      "issuer" => issuer, "authorization_endpoint" => "#{issuer}/auth", "token_endpoint" => "#{issuer}/token",
      "jwks_uri" => "#{issuer}/jwks"
    )))
    http.on("POST", "#{issuer}/token", json(token_answer))
    local = client(http, issuer: issuer)

    assert_operator local.authorization_request[:url], :start_with?, "#{issuer}/auth?"
    assert_equal @id_token, exchange(local)
    assert_equal [["localhost", 3000, false]] * 2, http.requests.map { |request|
      [request.connection.address, request.connection.port, request.connection.use_ssl]
    }
  end
end
