require "test_helper"
require "jwt"
require_relative "../../../services/snucse_id/fake_provider_http"

# Drives the endpoints as a browser does, cookies included, against a provider
# that answers on the wire: it issues a code for a login, redeems it only with
# the client's credentials and the verifier of the request's challenge, and
# signs an ID token that carries the request's nonce.
class Api::V1::AuthControllerTest < ActionDispatch::IntegrationTest
  ISSUER = "https://idp.test/o".freeze
  DISCOVERY = "#{ISSUER}/.well-known/openid-configuration".freeze
  AUTHORIZATION = "#{ISSUER}/auth".freeze
  TOKEN = "#{ISSUER}/token".freeze
  JWKS = "#{ISSUER}/jwks".freeze
  CLIENT_ID = "snucse".freeze
  CLIENT_SECRET = "test-client-secret".freeze
  REDIRECT_URI = "https://www.snucse.org/api/v1/auth/oidc/callback".freeze
  SPA_CALLBACK = "https://www.snucse.org/login/callback".freeze

  START = "/api/v1/auth/oidc/start".freeze
  CALLBACK = "/api/v1/auth/oidc/callback".freeze
  EXCHANGE = "/api/v1/auth/oidc/exchange".freeze
  SESSION = "/api/v1/auth/session".freeze
  ME = "/api/v1/users/me".freeze

  STATE_COOKIE = "__Host-snucse_oidc_state".freeze
  BROWSER_COOKIE = "__Host-snucse_oidc_browser".freeze
  COOKIE_PATH = "/".freeze
  RANDOM = /\A[A-Za-z0-9_-]{43}\z/

  # Answers as the real client until told to fail, and notes how many
  # transactions were open whenever the provider was asked.
  class ProbedClient
    attr_reader :open_transactions, :calls
    attr_accessor :failure

    def initialize(client)
      @client = client
      @open_transactions = []
      @calls = []
    end

    %i[authorization_request exchange verify].each do |name|
      define_method(name) do |*arguments, **options|
        @calls << name
        @open_transactions << ActiveRecord::Base.lease_connection.open_transactions
        raise @failure if @failure

        @client.public_send(name, *arguments, **options)
      end
    end
  end

  setup do
    https!
    host! "www.snucse.org"
    @key = OpenSSL::PKey::EC.generate("prime256v1")
    @grants = {}
    @id_tokens = []
    @http = FakeProviderHTTP.new
    @http.on("GET", DISCOVERY, FakeProviderHTTP.json(metadata))
    @http.on("GET", JWKS, FakeProviderHTTP.json({ "keys" => [jwk(@key, "key-1")] }))
    @http.on("POST", TOKEN) { |request| token_answer(request) }
    @original_factory = Api::V1::AuthController.client_factory
    http = @http
    Api::V1::AuthController.client_factory = -> { SnucseId::Client.new(settings: SnucseId.settings, http: http) }
  end

  teardown do
    Api::V1::AuthController.client_factory = @original_factory
    assert_empty @http.unexpected.map(&:url)
  end

  # --- the provider -------------------------------------------------------

  def metadata
    { "issuer" => ISSUER, "authorization_endpoint" => AUTHORIZATION, "token_endpoint" => TOKEN, "jwks_uri" => JWKS,
      "response_types_supported" => ["code"], "id_token_signing_alg_values_supported" => ["ES256"] }
  end

  def b64(bytes)
    [bytes].pack("m0").tr("+/", "-_").delete("=")
  end

  def s256(text)
    b64(Digest::SHA256.digest(text.to_s))
  end

  def jwk(key, kid)
    point = key.public_key.to_octet_string(:uncompressed)
    { "kty" => "EC", "crv" => "P-256", "kid" => kid, "use" => "sig", "alg" => "ES256",
      "x" => b64(point[1, 32]), "y" => b64(point[33, 32]) }
  end

  def identity(overrides = {})
    { "sub" => "9001", "username" => "newcomer", "name" => "새내기", "groups" => ["snucse-web-users"],
      "student_id" => "2026-12345", "email" => "newcomer@snu.ac.kr" }.merge(overrides)
  end

  def link(user, sub)
    user.update_columns(id_sub: sub)
    identity("sub" => sub, "username" => user.username, "name" => "홍길동", "groups" => [],
             "student_id" => "2020-10001", "email" => "gildong@snu.ac.kr")
  end

  # The provider's side of a login: a code for `identity`, redeemable once by
  # whoever holds the verifier of the request's challenge. `claims` overrides
  # what the ID token says.
  def grant(authorization, identity = self.identity, claims: {}, key: @key)
    now = Time.now.to_i
    code = "code-#{SecureRandom.hex(12)}"
    @grants[code] = {
      challenge: authorization.fetch("code_challenge"), key: key,
      claims: identity.merge("iss" => ISSUER, "aud" => CLIENT_ID, "nonce" => authorization.fetch("nonce"),
                             "iat" => now, "exp" => now + 3600, "auth_time" => now, "at_hash" => "hash-of-access-token")
                      .merge(claims)
    }
    code
  end

  def token_answer(request)
    form = URI.decode_www_form(request.body).to_h
    grant = @grants.delete(form["code"])
    credentials = "Basic #{["#{CLIENT_ID}:#{CLIENT_SECRET}"].pack('m0')}"
    unless grant && request.headers["authorization"] == credentials && form["redirect_uri"] == REDIRECT_URI &&
           s256(form["code_verifier"]) == grant[:challenge]
      return FakeProviderHTTP.json({ "error" => "invalid_grant" }, status: 400)
    end

    @id_tokens << JWT.encode(grant[:claims], grant[:key], "ES256", { kid: "key-1" })
    FakeProviderHTTP.json({ "access_token" => "provider-access-token", "token_type" => "Bearer", "expires_in" => 3600,
                            "id_token" => @id_tokens.last })
  end

  def token_requests
    @http.sent("POST", TOKEN)
  end

  # --- the browser --------------------------------------------------------

  def another_browser
    open_session.tap do |session|
      session.https!
      session.host! "www.snucse.org"
    end
  end

  # Returns the parameters of the authorization request the browser is sent
  # to the provider with.
  def start(browser = integration_session)
    browser.get START
    assert_equal 302, browser.response.status
    location = browser.response.location
    assert_operator location, :start_with?, "#{AUTHORIZATION}?"
    URI.decode_www_form(URI.parse(location).query).to_h
  end

  # Returns the fragment the browser is sent back to the SPA with.
  def callback(fields, browser = integration_session, path: CALLBACK)
    browser.post path, params: fields
    assert_equal 302, browser.response.status
    assert_equal "no-store", browser.response.headers["Cache-Control"]
    target, fragment = browser.response.location.split("#", 2)
    assert_equal SPA_CALLBACK, target
    URI.decode_www_form(fragment.to_s).to_h
  end

  def login(identity = self.identity, browser = integration_session, **options)
    authorization = start(browser)
    callback({ code: grant(authorization, identity, **options), state: authorization["state"] }, browser)
  end

  def exchange(body, browser = integration_session)
    browser.post EXCHANGE, params: body, as: :json
    assert_equal "no-store", browser.response.headers["Cache-Control"]
    browser.response
  end

  def json(response = self.response)
    JSON.parse(response.body)
  end

  def authorized(token)
    { "Authorization" => "Token token=\"#{token}\"" }
  end

  def set_cookies(response = self.response)
    Array(response.headers["Set-Cookie"]).flat_map { |line| line.split("\n") }
  end

  # The attributes of the cookie as the response sets it, lower-cased.
  def cookie_attributes(name, response = self.response)
    line = set_cookies(response).find { |cookie| cookie.start_with?("#{name}=") }
    return if line.nil?

    line.split(/;\s*/).drop(1).to_h do |attribute|
      key, value = attribute.split("=", 2)
      [key.downcase, value || true]
    end
  end

  def put_cookie(name, value, browser = integration_session)
    browser.cookies.delete(name)
    browser.cookies.merge("#{name}=#{Rack::Utils.escape(value)}; path=#{COOKIE_PATH}; secure",
                          URI.parse("https://www.snucse.org#{START}"))
  end

  # What the application reads from a signed cookie of this value.
  def unsigned(name, value)
    request = ActionDispatch::Request.new(Rails.application.env_config.merge(Rack::MockRequest.env_for("https://www.snucse.org/")))
    ActionDispatch::Cookies::CookieJar.build(request, { name => value }).signed[name]
  end

  def cookie_names(response = self.response)
    set_cookies(response).map { |line| line[/\A[^=]+/] }.sort
  end

  # What a browser asks of a cookie whose name starts with __Host- before it
  # takes it, also when the cookie is being removed, and what this
  # application adds.
  def assert_host_only(attributes)
    assert_equal "/", attributes["path"]
    assert_equal true, attributes["secure"]
    refute attributes.key?("domain")
    assert_equal true, attributes["httponly"]
    assert_equal "lax", attributes["samesite"].downcase
  end

  def assert_cookie_cleared(name, response = self.response)
    attributes = cookie_attributes(name, response)
    refute_nil attributes, "#{name} is not cleared"
    assert_host_only attributes
    assert_equal "0", attributes["max-age"]
    assert_operator Time.httpdate(attributes["expires"]), :<, Time.now
  end

  # The value this application's cookie jar holds for `value` when it signs
  # with `digest`.
  def signed_with(digest, name, value)
    env = Rails.application.env_config.merge(Rack::MockRequest.env_for("https://www.snucse.org/"),
                                             "action_dispatch.signed_cookie_digest" => digest)
    jar = ActionDispatch::Cookies::CookieJar.build(ActionDispatch::Request.new(env), {})
    jar.signed[name] = { value: value, expires: 10.minutes }
    jar[name]
  end

  # --- what is stored -----------------------------------------------------

  def state_key(state)
    "oidc:state:#{state}"
  end

  def ticket_key(ticket)
    "oidc:ticket:#{Digest::SHA256.hexdigest(ticket)}"
  end

  def store_for(key)
    SnucseId::SealedStore.new(key.start_with?("oidc:state:") ? :state : :ticket)
  end

  # What the entry under `key` says, opened as the application opens it.
  def stored(key)
    store_for(key).unseal(key, $redis.get(key))
  end

  # Writes under `key` an entry the application itself could have written.
  def store_sealed(key, value, ttl = 10.minutes)
    $redis.set(key, store_for(key).seal(key, value, ttl))
  end

  # A sealed entry: ciphertext, initialization vector and tag, each in base64.
  SEALED = %r{\A[A-Za-z0-9+/]+={0,2}--[A-Za-z0-9+/]+={0,2}--[A-Za-z0-9+/]+={0,2}\z}

  # Parts of a sealed entry that are not what a seal writes, each of its own
  # length class: OpenSSL refuses some of these by raising rather than by
  # failing the tag.
  def malformed_entries(sealed)
    data, iv, tag = sealed.split("--")
    { "an initialization vector of 10 bytes" => [data, "AAAAAAAAAAAAAA==", tag].join("--"),
      "an initialization vector of 11 bytes" => [data, "AAAAAAAAAAAAAAA=", tag].join("--"),
      "an initialization vector of 13 bytes" => [data, "AAAAAAAAAAAAAAAAAA==", tag].join("--"),
      "no initialization vector" => [data, "", tag].join("--"),
      "no ciphertext" => ["", iv, tag].join("--"),
      "a tag of 17 bytes" => [data, iv, "AAAAAAAAAAAAAAAAAAAAAAA="].join("--") }
  end

  def state_keys
    $redis.keys("oidc:state:*")
  end

  def ticket_keys
    $redis.keys("oidc:ticket:*")
  end

  def everything_stored
    $redis.keys("*").map { |key| "#{key} #{$redis.get(key)}" }.join("\n")
  end

  def with_client(client)
    previous = Api::V1::AuthController.client_factory
    Api::V1::AuthController.client_factory = -> { client }
    yield
  ensure
    Api::V1::AuthController.client_factory = previous
  end

  def probed_client
    ProbedClient.new(Api::V1::AuthController.client_factory.call)
  end

  def with_decision(result)
    singleton = SnucseId::LoginDecision.singleton_class
    singleton.alias_method :call_for_real, :call
    singleton.define_method(:call) { |_claims| result }
    yield
  ensure
    singleton.alias_method :call, :call_for_real
    singleton.remove_method :call_for_real
  end

  # Runs the block and returns how many transactions were open when the
  # member's account was asked for.
  def transactions_open_at_create_member
    seen = nil
    probe = lambda do |real|
      seen = ActiveRecord::Base.lease_connection.open_transactions
      real.call
    end
    with_create_member(probe) { yield }
    seen
  end

  # Runs the block with SnucseId::Accounts.create_member! replaced; the
  # replacement is handed the real call to make or to leave out.
  def with_create_member(replacement)
    accounts = SnucseId::Accounts.singleton_class
    accounts.alias_method :create_member_for_real!, :create_member!
    accounts.define_method(:create_member!) do |claims, **options|
      replacement.call(-> { create_member_for_real!(claims, **options) })
    end
    yield
  ensure
    accounts.alias_method :create_member!, :create_member_for_real!
    accounts.remove_method :create_member_for_real!
  end

  # Lines the application logs at the level production logs at, or above
  # the level given.
  def logged(level = Logger::INFO)
    output = StringIO.new
    logger = ActiveSupport::Logger.new(output, level: level)
    Rails.logger.broadcast_to(logger)
    yield
    output.string
  ensure
    Rails.logger.stop_broadcasting_to(logger)
  end

  def assert_refused_at_callback(reason, fields, browser = integration_session)
    assert_no_difference "ApiKey.count" do
      assert_equal({ "error" => reason }, callback(fields, browser))
    end
    assert_empty ticket_keys
    assert_nil cookie_attributes(BROWSER_COOKIE, browser.response)
  end

  # --- start --------------------------------------------------------------

  def test_start_redirects_with_state_cookie
    get START

    assert_response :found
    assert_equal "no-store", response.headers["Cache-Control"]
    uri = URI.parse(response.location)
    assert_equal AUTHORIZATION, "#{uri.scheme}://#{uri.host}#{uri.path}"
    query = URI.decode_www_form(uri.query).to_h
    assert_equal %w[response_type response_mode scope client_id redirect_uri state nonce code_challenge code_challenge_method],
                 query.keys
    assert_equal ["code", "form_post", "openid profile email", CLIENT_ID, REDIRECT_URI, "S256"],
                 query.values_at("response_type", "response_mode", "scope", "client_id", "redirect_uri", "code_challenge_method")
    state, nonce = query.values_at("state", "nonce")
    assert_match RANDOM, state
    assert_match RANDOM, nonce

    assert_equal [state_key(state)], $redis.keys("*")
    assert_match SEALED, $redis.get(state_key(state))
    [nonce, "code_verifier", "nonce"].each { |hidden| refute_includes everything_stored, hidden }
    entry = stored(state_key(state))
    assert_equal %w[code_verifier nonce], entry.keys.sort
    assert_equal nonce, entry["nonce"]
    assert_match RANDOM, entry["code_verifier"]
    assert_equal query["code_challenge"], s256(entry["code_verifier"])
    assert_includes 3595..3600, $redis.ttl(state_key(state))

    assert_equal ["__Host-snucse_oidc_state"], cookie_names
    attributes = cookie_attributes(STATE_COOKIE)
    assert_host_only attributes
    assert_equal "3600", attributes["max-age"]
    assert_in_delta 60.minutes.from_now.to_f, Time.httpdate(attributes["expires"]).to_f, 5
    refute_equal state, cookies[STATE_COOKIE]
    assert_equal state, unsigned(STATE_COOKIE, cookies[STATE_COOKIE])
  end

  def test_each_start_has_values_of_its_own
    first = start
    second = start(another_browser)

    %w[state nonce code_challenge].each { |name| refute_equal first[name], second[name] }
    assert_equal 2, state_keys.size
  end

  def test_start_needs_no_token_and_refuses_without_the_provider
    @http.on("GET", DISCOVERY, FakeProviderHTTP.wire("{}", status: 503))

    output = logged { get START }

    assert_response :found
    assert_equal "#{SPA_CALLBACK}#error=idp", response.location
    assert_empty $redis.keys("*")
    assert_empty set_cookies
    assert_includes output, "the provider metadata could not be fetched"
  end

  def test_start_refuses_when_the_state_cannot_be_kept
    $redis.define_singleton_method(:set) { |*, **| raise Redis::CannotConnectError, "the store is away" }

    output = logged { get START }

    assert_equal "#{SPA_CALLBACK}#error=idp", response.location
    assert_empty set_cookies
    assert_includes output, "SNUCSE ID sign-in failed: Redis::CannotConnectError"
    refute_includes output, "the store is away"
  ensure
    $redis.singleton_class.send(:remove_method, :set)
  end

  # --- callback: the state ------------------------------------------------

  def test_callback_without_cookie_refuses_state
    authorization = start
    code = grant(authorization, link(users(:admin), "4242"))
    cookies.delete(STATE_COOKIE)

    assert_refused_at_callback("state", { code: code, state: authorization["state"] })

    assert_empty token_requests
    assert_equal [state_key(authorization["state"])], state_keys, "a request without the cookie spends nothing"
    assert_empty set_cookies
  end

  def test_callback_with_the_cookie_of_another_login_refuses_state
    victim = another_browser
    authorization = start(victim)
    attackers = start
    code = grant(attackers, link(users(:other), "666"))

    assert_refused_at_callback("state", { code: code, state: attackers["state"] }, victim)

    assert_empty token_requests
    assert_equal 2, state_keys.size
    assert_cookie_cleared STATE_COOKIE, victim.response
    assert_equal 2, [authorization["state"], attackers["state"]].uniq.size
  end

  def test_callback_refuses_a_cookie_this_application_did_not_sign
    authorization = start
    state = authorization["state"]
    signed = cookies[STATE_COOKIE]
    forged = [state, signed.sub(/.\z/) { |last| last == "0" ? "1" : "0" }, "#{signed.split('--').first}--#{'0' * 64}", ""]

    forged.each do |value|
      put_cookie(STATE_COOKIE, value)

      assert_refused_at_callback("state", { code: grant(authorization), state: state })
    end
    assert_empty token_requests
    assert_equal [state_key(state)], state_keys
  end

  def test_callback_refuses_a_cookie_signed_with_another_digest
    assert_equal "SHA256", Rails.application.config.action_dispatch.signed_cookie_digest
    identity = link(users(:admin), "4242")

    authorization = start
    put_cookie(STATE_COOKIE, signed_with("SHA1", STATE_COOKIE, authorization["state"]))
    assert_refused_at_callback("state", { code: grant(authorization, identity), state: authorization["state"] })
    assert_empty token_requests
    assert_equal [state_key(authorization["state"])], state_keys

    # Signed the same way with the configured digest, the cookie is taken.
    authorization = start
    put_cookie(STATE_COOKIE, signed_with("SHA256", STATE_COOKIE, authorization["state"]))
    assert_equal ["ticket"], callback({ code: grant(authorization, identity), state: authorization["state"] }).keys
  end

  # A Secure cookie is left out of the answer to a request that counts as
  # plain HTTP, which is every request behind a proxy that ends TLS unless
  # the application is told to take them all for HTTPS.
  def test_cookies_are_written_only_to_what_counts_as_https
    https!(false)
    get START
    assert_response :found
    assert_operator response.location, :start_with?, "#{AUTHORIZATION}?"
    assert_empty set_cookies

    behind_proxy = Rack::MockRequest.new(ActionDispatch::AssumeSSL.new(Rails.application))
    answer = behind_proxy.get("http://www.snucse.org#{START}")
    assert_equal 302, answer.status
    assert_match(/\A__Host-snucse_oidc_state=[^;]+; path=\/; .*secure/, Array(answer.headers["set-cookie"]).join("\n"))

    production = Rails.root.join("config/environments/production.rb").read
    assert_match(/^\s*config\.assume_ssl = true$/, production)
  end

  def test_callback_refuses_a_state_that_is_not_text
    authorization = start
    signed = cookies[STATE_COOKIE]
    code = grant(authorization)

    [{ code: code }, { code: code, state: "" }, { code: code, state: [authorization["state"]] },
     { code: code, state: { "0" => authorization["state"] } }, { code: code, state: "#{authorization['state']}x" },
     { code: code, state: authorization["state"].swapcase }].each do |fields|
      put_cookie(STATE_COOKIE, signed)

      assert_refused_at_callback("state", fields)
      assert_cookie_cleared STATE_COOKIE
    end
    assert_empty token_requests
    assert_equal [state_key(authorization["state"])], state_keys
  end

  def test_callback_reads_code_and_state_from_the_body_only
    authorization = start
    code = grant(authorization, link(users(:admin), "4242"))
    query = URI.encode_www_form(code: code, state: authorization["state"])

    assert_no_difference "ApiKey.count" do
      assert_equal({ "error" => "state" }, callback({}, path: "#{CALLBACK}?#{query}"))
    end
    assert_empty token_requests
    assert_equal [state_key(authorization["state"])], state_keys
    assert_raises(ActionController::RoutingError) { get "#{CALLBACK}?#{query}" }
  end

  def test_callback_state_is_single_use
    identity = link(users(:admin), "4242")
    authorization = start
    signed = cookies[STATE_COOKIE]
    code = grant(authorization, identity)

    assert_difference "ApiKey.count", 1 do
      assert_equal ["ticket"], callback({ code: code, state: authorization["state"] }).keys
    end
    assert_empty state_keys
    assert_cookie_cleared STATE_COOKIE
    assert cookies[STATE_COOKIE].blank?

    # The same form again, from a browser that kept the cookie.
    put_cookie(STATE_COOKIE, signed)
    assert_no_difference ["ApiKey.count", "ticket_keys.size"] do
      assert_equal({ "error" => "state" }, callback({ code: code, state: authorization["state"] }))
    end
    assert_cookie_cleared STATE_COOKIE

    # And with a code of its own, as when the provider's page was open twice.
    put_cookie(STATE_COOKIE, signed)
    assert_no_difference ["ApiKey.count", "ticket_keys.size"] do
      assert_equal({ "error" => "state" }, callback({ code: grant(authorization, identity), state: authorization["state"] }))
    end
    assert_equal 1, token_requests.size
  end

  def test_second_start_in_one_browser_replaces_the_first_login
    identity = link(users(:admin), "4242")
    first = start
    second = start

    assert_refused_at_callback("state", { code: grant(first, identity), state: first["state"] })
    assert_cookie_cleared STATE_COOKIE
    # The refusal took the cookie along, so the login it belonged to is over too.
    assert_refused_at_callback("state", { code: grant(second, identity), state: second["state"] })
    assert_empty token_requests
  end

  # The provider keeps a sign-in open for an hour, its email step included.
  def test_state_cookie_expires_with_the_login
    identity = link(users(:admin), "4242")
    authorization = start
    travel 59.minutes do
      ticket = callback({ code: grant(authorization, identity), state: authorization["state"] }).fetch("ticket")
      assert_equal 200, exchange({ ticket: ticket }).status
    end

    authorization = start
    signed = cookies[STATE_COOKIE]
    travel 60.minutes + 1.second do
      code = grant(authorization, identity)
      put_cookie(STATE_COOKIE, signed)

      assert_refused_at_callback("state", { code: code, state: authorization["state"] })
    end
    assert_equal 1, token_requests.size
  end

  def test_callback_refuses_a_stored_login_it_cannot_use
    unusable = [nil, "", "junk", "[]", "{}", {}, [], "text", 1, { nonce: "n" }, { code_verifier: "v" },
                { nonce: "", code_verifier: "v" }, { nonce: "n", code_verifier: " " },
                { nonce: ["n"], code_verifier: "v" }, { nonce: "n", code_verifier: 1 }]
    unusable.each do |value|
      authorization = start
      key = state_key(authorization["state"])
      if value.nil?
        $redis.del(key)
      elsif value.is_a?(String)
        $redis.set(key, value)
      else
        store_sealed(key, value)
      end
      client = probed_client

      with_client(client) do
        assert_refused_at_callback("state", { code: grant(authorization), state: authorization["state"] })
      end

      assert_empty client.calls, "the provider is not asked for #{value.inspect}"
      assert_nil $redis.get(key)
      assert_cookie_cleared STATE_COOKIE
    end
  end

  # Whoever can write to the store learns the state from the address the
  # browser is sent to, and may write under it a nonce and a verifier of
  # their own choosing; only what this application sealed for that key
  # is believed.
  def test_callback_believes_no_state_entry_it_did_not_seal_for_its_key
    identity = link(users(:admin), "4242")
    other = start(another_browser)
    authorization = start
    key = state_key(authorization["state"])
    entry = stored(key)
    forgeries = {
      "the same entry in the clear" => JSON.generate(entry),
      "the entry of another login" => $redis.get(state_key(other["state"])),
      "a ticket's entry sealed for this key" => SnucseId::SealedStore.new(:ticket).seal(key, entry, 10.minutes),
      "the entry sealed for another key" =>
        SnucseId::SealedStore.new(:state).seal(state_key(other["state"]), entry, 10.minutes)
    }
    sealed = $redis.get(key)
    data, iv, tag = sealed.split("--")
    flip = ->(part) { part.sub(/\A./) { |first| first == "A" ? "B" : "A" } }
    forgeries.merge!("a changed ciphertext" => [flip.call(data), iv, tag].join("--"),
                     "a changed initialization vector" => [data, flip.call(iv), tag].join("--"),
                     "a changed tag" => [data, iv, flip.call(tag)].join("--"),
                     "a cut tag" => [data, iv, tag[0, 16]].join("--"),
                     "the entry with more after it" => "#{sealed}AAAA")
    forgeries.merge!(malformed_entries(sealed))

    forgeries.each do |name, value|
      put_cookie(STATE_COOKIE, signed_with("SHA256", STATE_COOKIE, authorization["state"]))
      $redis.set(key, value)
      client = probed_client

      output = logged do
        with_client(client) do
          assert_refused_at_callback("state", { code: grant(authorization, identity), state: authorization["state"] })
        end
      end

      assert_empty client.calls, name
      assert_nil $redis.get(key), name
      refute_includes output, "SNUCSE ID sign-in failed", name
    end

    put_cookie(STATE_COOKIE, signed_with("SHA256", STATE_COOKIE, authorization["state"]))
    $redis.set(key, sealed)
    assert_equal ["ticket"], callback({ code: grant(authorization, identity), state: authorization["state"] }).keys
  end

  # --- callback: the provider --------------------------------------------

  def test_callback_idp_failure_refuses
    identity = link(users(:admin), "4242")
    stranger = OpenSSL::PKey::EC.generate("prime256v1")
    now = Time.now.to_i
    failures = {
      "a token endpoint that fails" => -> { @http.on("POST", TOKEN, FakeProviderHTTP.json({ "error" => "server_error" }, status: 500)) },
      "a token endpoint that does not answer" => -> { @http.on("POST", TOKEN, Net::ReadTimeout.new) },
      "an answer that is not JSON" => -> { @http.on("POST", TOKEN, FakeProviderHTTP.wire("<html>")) },
      "an answer without an ID token" => -> { @http.on("POST", TOKEN, FakeProviderHTTP.json({ "access_token" => "at" })) },
      "a token for another login" => { claims: { "nonce" => "another-nonce" } },
      "a token without a nonce" => { claims: { "nonce" => nil } },
      "a token for another client" => { claims: { "aud" => "another-client" } },
      "a token of another issuer" => { claims: { "iss" => "https://evil.test/o" } },
      "an expired token" => { claims: { "iat" => now - 7200, "exp" => now - 3600 } },
      "a token signed by a stranger" => { key: stranger },
      "a token without a subject" => { claims: { "sub" => nil } }
    }

    failures.each do |name, failure|
      @http.on("POST", TOKEN) { |request| token_answer(request) }
      options = failure.is_a?(Hash) ? failure : {}
      authorization = start
      code = grant(authorization, identity, **options)
      failure.call if failure.respond_to?(:call)
      sent = token_requests.size

      output = logged { assert_refused_at_callback("idp", { code: code, state: authorization["state"] }) }

      assert_equal sent + 1, token_requests.size, name
      assert_empty state_keys, name
      assert_cookie_cleared STATE_COOKIE
      assert_match(/SNUCSE ID sign-in failed: (the code could not be exchanged|the token endpoint answered|ID token refused)/, output, name)
      refute_includes output, code, name
    end
    refute_equal "홍길동", users(:admin).reload.name, "a refused login writes nothing"
  end

  def test_callback_refuses_what_the_provider_reports_as_an_error
    authorization = start
    code = grant(authorization, link(users(:admin), "4242"))

    output = logged do
      assert_refused_at_callback("idp", { error: "access_denied", error_description: "denied\nInjected line",
                                           state: authorization["state"], code: code })
    end

    assert_empty token_requests
    assert_empty state_keys
    assert_cookie_cleared STATE_COOKIE
    assert_includes output, "SNUCSE ID sign-in failed: the provider reported access_denied"
    refute_match(/^Injected line/, output)

    ["weird\nSecond line", "", "e" * 65, ["access_denied"]].each do |error|
      authorization = start
      output = logged do
        assert_refused_at_callback("idp", { error: error, state: authorization["state"] })
      end
      assert_includes output, "SNUCSE ID sign-in failed: the provider reported an error"
      refute_match(/^Second line/, output)
    end

    # Without the state of this browser's login the report counts for nothing.
    authorization = start
    cookies.delete(STATE_COOKIE)
    assert_refused_at_callback("state", { error: "access_denied", state: authorization["state"] })
    assert_equal [state_key(authorization["state"])], state_keys
  end

  def test_callback_refuses_an_unusable_code_without_asking
    [nil, "", ["code"], { "0" => "code" }, "c" * 4097].each do |code|
      authorization = start

      assert_refused_at_callback("idp", { code: code, state: authorization["state"] }.compact)

      assert_empty state_keys
    end
    assert_empty token_requests
  end

  def test_callback_refuses_whatever_the_client_raises
    link(users(:admin), "4242")
    secret = "a-secret-in-the-message"
    [SnucseId::Error.new("the provider is away"), ArgumentError.new(secret), RuntimeError.new(secret),
     Redis::BaseError.new(secret), ActiveRecord::StatementInvalid.new(secret)].each do |failure|
      authorization = start
      client = probed_client
      client.failure = failure

      output = logged do
        with_client(client) do
          assert_refused_at_callback("idp", { code: grant(authorization), state: authorization["state"] })
        end
      end

      assert_equal [:exchange], client.calls
      assert_empty state_keys
      assert_cookie_cleared STATE_COOKIE
      shown = failure.is_a?(SnucseId::Error) ? failure.message : failure.class.name
      assert_includes output, "SNUCSE ID sign-in failed: #{shown}"
      refute_includes output, secret
    end
  end

  def test_callback_refuses_when_the_ticket_cannot_be_kept
    identity = link(users(:admin), "4242")
    authorization = start
    $redis.define_singleton_method(:set) { |*, **| raise Redis::BaseError, "the store is away" }

    assert_refused_at_callback("idp", { code: grant(authorization, identity), state: authorization["state"] })
    assert_cookie_cleared STATE_COOKIE
  ensure
    $redis.singleton_class.send(:remove_method, :set)
  end

  def test_callback_refuses_when_the_store_cannot_be_reached
    identity = link(users(:admin), "4242")
    authorization = start
    client = probed_client
    $redis.define_singleton_method(:getdel) { |*| raise Redis::CannotConnectError, "the store is away" }

    output = logged do
      with_client(client) do
        assert_refused_at_callback("idp", { code: grant(authorization, identity), state: authorization["state"] })
      end
    end

    assert_empty client.calls
    assert_cookie_cleared STATE_COOKIE
    assert_includes output, "SNUCSE ID sign-in failed: Redis::CannotConnectError"
    refute_includes output, "the store is away"
  ensure
    $redis.singleton_class.send(:remove_method, :getdel)
  end

  def test_no_transaction_wraps_a_request_to_the_provider
    identity = link(users(:admin), "4242")
    baseline = ActiveRecord::Base.connection.open_transactions
    client = probed_client

    with_client(client) do
      assert_equal ["ticket"], login(identity).keys
      assert_equal ["ticket"], login(identity).keys
    end

    assert_equal %i[authorization_request exchange verify] * 2, client.calls
    assert_equal [baseline] * 6, client.open_transactions
  end

  # --- callback: the decision --------------------------------------------

  def test_callback_signs_in_linked_user
    user = users(:admin)
    identity = link(user, "4242")
    fragment = nil

    assert_difference -> { ApiKey.count } => 1, -> { User.count } => 0 do
      fragment = login(identity)
    end

    assert_equal ["ticket"], fragment.keys
    ticket = fragment["ticket"]
    assert_match RANDOM, ticket
    request = token_requests.fetch(0)
    assert_equal 1, token_requests.size
    assert_equal %w[grant_type code redirect_uri code_verifier], URI.decode_www_form(request.body).map(&:first)

    user.reload
    assert_equal ["홍길동", "2020-10001", "gildong@snu.ac.kr"], [user.name, user.bs_number, user.email]

    api_key = ApiKey.order(:id).last
    assert_equal [ticket_key(ticket)], $redis.keys("*")
    assert_match SEALED, $redis.get(ticket_key(ticket))
    held = stored(ticket_key(ticket))
    assert_equal %w[api_key_id browser], held.keys.sort
    assert_equal api_key.id, held["api_key_id"]
    assert_includes 55..60, $redis.ttl(ticket_key(ticket))
    [ticket, api_key.access_token, @id_tokens.last, "provider-access-token", "api_key_id", held["browser"]].each do |hidden|
      refute_includes everything_stored, hidden
    end

    assert_equal 200, exchange({ ticket: ticket }).status
    assert_equal({ "accessToken" => api_key.access_token }, json)
    assert_equal user, api_key.user
    assert api_key.usable?
    assert_in_delta 30.days.from_now.to_f, api_key.expires_at.to_f, 10
    assert_empty $redis.keys("oidc:*")

    get ME, headers: authorized(api_key.access_token)
    assert_response :success
    assert_equal user.id, json["id"]
  end

  def test_linked_user_signs_in_whatever_the_groups
    identity = link(users(:other), "777").merge("groups" => [], "username" => "admin")

    ticket = login(identity).fetch("ticket")

    exchange({ ticket: ticket })
    assert_equal users(:other), ApiKey.find_by!(access_token: json.fetch("accessToken")).user
  end

  def test_refusal_reasons_reach_fragment
    barred = User.create!(username: "waiting", level: 0)
    refusals = {
      "taken" => identity("username" => "_16"),
      "not_major" => identity("groups" => ["minor"]),
      "barred" => link(barred, "5150"),
      "idp" => identity("sub" => "s" * 256)
    }

    refusals.each do |reason, identity|
      assert_no_difference ["User.count", "Profile.count", "Follow.count"] do
        output = logged do
          authorization = start
          assert_refused_at_callback(reason, { code: grant(authorization, identity), state: authorization["state"] })
        end
        assert_includes output, "SNUCSE ID sign-in refused: #{reason}"
      end
      assert_empty $redis.keys("*"), reason
      assert_cookie_cleared STATE_COOKIE
    end
    assert_equal 4, token_requests.size
    assert_equal 0, barred.reload.level
  end

  def test_fragment_carries_no_reason_but_the_known_ones
    ["anything else", "state", "state&ticket=x", nil, 1].each do |reason|
      with_decision(SnucseId::LoginDecision::Result.new(outcome: :refuse, user: nil, reason: reason)) do
        authorization = start
        assert_refused_at_callback("idp", { code: grant(authorization), state: authorization["state"] })
      end
    end

    with_decision(SnucseId::LoginDecision::Result.new(outcome: :anything, user: users(:admin), reason: nil)) do
      authorization = start
      assert_refused_at_callback("idp", { code: grant(authorization), state: authorization["state"] })
    end
  end

  def test_callback_refuses_when_the_account_is_gone
    identity = link(users(:admin), "4242")
    gone = User.create!(username: "leaver", level: 2)
    User.where(id: gone.id).delete_all

    output = logged do
      with_decision(SnucseId::LoginDecision::Result.new(outcome: :sign_in, user: gone, reason: nil)) do
        authorization = start
        assert_refused_at_callback("idp", { code: grant(authorization, identity), state: authorization["state"] })
      end
    end

    # The place named is the application's, not the library's that raised.
    assert_match(%r{SNUCSE ID sign-in failed: ActiveRecord::RecordNotFound at app/services/snucse_id/accounts\.rb:\d+}, output)
  end

  def test_callback_refuses_a_body_it_cannot_read
    unreadable = { params: "{\"state\": ", headers: { "Content-Type" => "application/json" } }

    output = logged do
      assert_no_difference "ApiKey.count" do
        post CALLBACK, **unreadable
      end
    end

    assert_response :found
    assert_equal "#{SPA_CALLBACK}#error=state", response.location
    assert_equal "no-store", response.headers["Cache-Control"]
    assert_empty set_cookies
    refute_includes output, "SNUCSE ID sign-in failed"

    authorization = start
    output = logged do
      assert_no_difference "ApiKey.count" do
        post CALLBACK, **unreadable
      end
    end

    assert_equal "#{SPA_CALLBACK}#error=state", response.location
    assert_cookie_cleared STATE_COOKIE
    assert_equal [state_key(authorization["state"])], state_keys
    assert_empty token_requests
    refute_includes output, "SNUCSE ID sign-in failed"
  end

  # --- the ticket ---------------------------------------------------------

  def test_exchange_ticket_is_single_use
    identity = link(users(:admin), "4242")
    ticket = login(identity).fetch("ticket")

    assert_no_difference "ApiKey.count" do
      assert_equal 200, exchange({ ticket: ticket }).status
      token = json.fetch("accessToken")

      assert_equal 401, exchange({ ticket: ticket }).status
      assert_equal({}, json)
      assert_equal 401, exchange({ ticket: ticket, consent: true }).status
      assert_equal 1, ApiKey.usable.where(access_token: token).count
    end
  end

  def test_state_and_ticket_are_each_taken_in_one_step
    identity = link(users(:admin), "4242")
    two_steps = %i[get del unlink]
    two_steps.each { |name| $redis.define_singleton_method(name) { |*| raise "read and removed in two steps" } }

    ticket = login(identity).fetch("ticket")

    assert_equal 200, exchange({ ticket: ticket }).status
  ensure
    two_steps.each { |name| $redis.singleton_class.send(:remove_method, name) }
  end

  def test_exchange_refuses_what_is_no_ticket
    ticket = login(link(users(:admin), "4242")).fetch("ticket")

    assert_no_difference "ApiKey.count" do
      [{}, { ticket: nil }, { ticket: "" }, { ticket: SecureRandom.urlsafe_base64(32) }, { ticket: [ticket] },
       { ticket: { "0" => ticket } }, { ticket: ticket.swapcase }, { ticket: "#{ticket} " }, { ticket: 1 },
       { ticket: Digest::SHA256.hexdigest(ticket) }, { ticket: ticket_key(ticket) }].each do |body|
        assert_equal 401, exchange(body).status, body.inspect
        assert_equal({}, json)
      end
      post "#{EXCHANGE}?ticket=#{ticket}"
      assert_response :unauthorized
      post EXCHANGE, params: "not json", headers: { "Content-Type" => "text/plain" }
      assert_response :unauthorized
    end

    assert_equal 200, exchange({ ticket: ticket }).status, "none of these spent the ticket"
  end

  def test_exchange_refuses_a_ticket_whose_time_is_over
    ticket = login(link(users(:admin), "4242")).fetch("ticket")
    $redis.pexpire(ticket_key(ticket), 1)
    sleep 0.05

    assert_equal 401, exchange({ ticket: ticket }).status
    assert_equal({}, json)
  end

  def test_exchange_gives_out_no_key_that_stopped_being_usable
    identity = link(users(:admin), "4242")
    spoil = {
      "revoked" => ->(key) { key.revoke! },
      "expired" => ->(key) { key.update_columns(expires_at: 1.second.ago) },
      "without an expiry" => ->(key) { key.update_columns(expires_at: nil) },
      "deleted" => ->(key) { key.delete }
    }

    spoil.each do |name, change|
      ticket = login(identity).fetch("ticket")
      change.call(ApiKey.order(:id).last)

      assert_equal 401, exchange({ ticket: ticket }).status, name
      assert_equal({}, json)
    end
  end

  def test_exchange_refuses_a_stored_ticket_it_cannot_use
    user = users(:admin)
    ticket = login(link(user, "4242")).fetch("ticket")
    browser = stored(ticket_key(ticket)).fetch("browser")
    key = ApiKey.order(:id).last
    claims = identity
    entries = [nil, "text", 1, [], {}, { browser: browser }, { api_key_id: key.id.to_s, browser: browser },
               { api_key_id: [key.id], browser: browser }, { api_key_id: key.id, claims: claims, browser: browser },
               { claims: [claims], browser: browser }, { claims: claims }, { user_id: user.id, browser: browser }]

    assert_no_difference ["ApiKey.count", "User.count"] do
      entries.each do |entry|
        store_sealed(ticket_key(ticket), entry)

        assert_equal 401, exchange({ ticket: ticket, consent: true }).status, entry.inspect
        assert_equal({}, json)
        assert_nil $redis.get(ticket_key(ticket))
      end
    end
    assert key.reload.usable?, "the key was there to be handed over all along"

    # An entry that names a key without naming a browser takes the key along.
    store_sealed(ticket_key(ticket), { api_key_id: key.id })
    assert_difference -> { ApiKey.count } => -1, -> { User.count } => 0 do
      assert_equal 401, exchange({ ticket: ticket }).status
    end
    refute ApiKey.exists?(key.id)
  end

  # Whoever can write to the store, and holds the browser cookie of a
  # sign-in of their own, could otherwise write a grant of their choosing
  # under a ticket of their choosing.
  def test_exchange_believes_no_grant_it_did_not_seal
    victim = users(:admin)
    victim_identity = link(victim, "4242")
    victim_key = api_keys(:admin_key)
    own_ticket = login(link(users(:other), "666")).fetch("ticket")
    browser = Digest::SHA256.hexdigest(unsigned(BROWSER_COOKIE, cookies[BROWSER_COOKIE]))
    forged = {
      "a sign-in grant" => { "api_key_id" => victim_key.id, "browser" => browser },
      "a consent grant" => { "claims" => victim_identity, "browser" => browser },
      "a consent grant for a new subject" => { "claims" => identity, "browser" => browser },
      "a sign-in grant for another browser" => { "api_key_id" => victim_key.id, "browser" => "0" * 64 }
    }
    made_up = SecureRandom.urlsafe_base64(32)
    victim_keys = ApiKey.where(user: victim).pluck(:id, :revoked_at)

    assert_no_difference ["ApiKey.count", "User.count", "Profile.count", "Follow.count"] do
      forged.each do |name, grant|
        [own_ticket, made_up].each do |ticket|
          $redis.set(ticket_key(ticket), JSON.generate(grant))

          assert_equal 401, exchange({ ticket: ticket, consent: true }).status, name
          assert_equal({}, json, name)
          assert_nil $redis.get(ticket_key(ticket)), name
        end
      end
    end
    assert victim_key.reload.usable?, "a forged grant takes no key along"
    assert_equal victim_keys, ApiKey.where(user: victim).pluck(:id, :revoked_at)
    assert_nil User.find_by(id_sub: "9001")
  end

  def test_exchange_refuses_a_ticket_entry_moved_or_changed
    admins = login(link(users(:admin), "4242")).fetch("ticket")
    others = login(link(users(:other), "666")).fetch("ticket")
    admins_entry = $redis.get(ticket_key(admins))
    others_key = ApiKey.order(:id).last
    state = start(another_browser).fetch("state")
    unused = SecureRandom.urlsafe_base64(32)
    data, iv, tag = admins_entry.split("--")
    flip = ->(part) { part.sub(/\A./) { |first| first == "A" ? "B" : "A" } }
    replaced = {
      "the entry of another ticket" => [others, admins_entry],
      "the entry of a ticket that was never issued" => [unused, admins_entry],
      "a state's entry" => [unused, $redis.get(state_key(state))],
      "a state's entry sealed for this key" =>
        [unused, SnucseId::SealedStore.new(:state).seal(ticket_key(unused), stored(ticket_key(admins)), 10.minutes)],
      "a changed ciphertext" => [others, [flip.call(data), iv, tag].join("--")],
      "a changed initialization vector" => [others, [data, flip.call(iv), tag].join("--")],
      "a changed tag" => [others, [data, iv, flip.call(tag)].join("--")]
    }
    replaced.merge!(malformed_entries(admins_entry).transform_values { |entry| [others, entry] })

    output = logged do
      assert_no_difference ["ApiKey.count", "User.count"] do
        replaced.each do |name, (ticket, entry)|
          $redis.set(ticket_key(ticket), entry)

          assert_equal 401, exchange({ ticket: ticket }).status, name
          assert_equal({}, json, name)
        end
      end
    end
    refute_includes output, "SNUCSE ID sign-in failed"
    assert others_key.reload.usable?, "an entry that is not believed takes no key along"

    assert_equal 200, exchange({ ticket: admins }).status
    assert_equal users(:admin), ApiKey.find_by!(access_token: json.fetch("accessToken")).user
  end

  # Whoever can read and write the store may keep a copy of an entry and
  # write it back later; the seal ends with the entry's lifetime.
  def test_an_entry_written_back_after_its_lifetime_is_unknown
    identity = link(users(:admin), "4242")
    ticket = login(identity).fetch("ticket")
    key = ticket_key(ticket)
    copy = $redis.get(key)
    assert_equal 200, exchange({ ticket: ticket }).status

    travel(59.seconds) { refute_nil store_for(key).unseal(key, copy) }
    travel 60.seconds + 1 do
      assert_nil store_for(key).unseal(key, copy)
      $redis.set(key, copy)

      assert_no_difference "ApiKey.count" do
        assert_equal 401, exchange({ ticket: ticket }).status
      end
      assert_equal({}, json)
    end

    authorization = start
    key = state_key(authorization["state"])
    copy = $redis.get(key)
    $redis.del(key)
    client = probed_client

    travel(59.minutes) { refute_nil store_for(key).unseal(key, copy) }
    travel 60.minutes + 1 do
      put_cookie(STATE_COOKIE, signed_with("SHA256", STATE_COOKIE, authorization["state"]))
      $redis.set(key, copy)

      with_client(client) do
        assert_refused_at_callback("state", { code: grant(authorization, identity), state: authorization["state"] })
      end
    end
    assert_empty client.calls
  end

  def test_the_store_holds_nothing_it_could_tell_of_a_member
    member = identity("sub" => "subject-9001", "username" => "newcomer", "name" => "새내기", "groups" => ["snucse-web-users"],
                      "student_id" => "2026-12345", "email" => "newcomer@snu.ac.kr")
    ticket = login(member).fetch("ticket")
    start

    assert_equal 2, $redis.keys("oidc:*").size
    $redis.keys("oidc:*").each { |key| assert_match SEALED, $redis.get(key), key }
    ["subject-9001", "newcomer", "새내기", "2026-12345", "newcomer@snu.ac.kr", "snucse-web-users", "claims", "browser",
     stored(ticket_key(ticket)).fetch("browser")].each do |readable|
      refute_includes everything_stored, readable
    end
    assert_equal member, stored(ticket_key(ticket)).fetch("claims")
  end

  def test_exchange_refuses_when_the_store_cannot_be_reached
    sign_in = login(link(users(:admin), "4242")).fetch("ticket")
    consent = login(identity).fetch("ticket")
    $redis.define_singleton_method(:getdel) { |*| raise Redis::CannotConnectError, "the store is away" }

    output = logged do
      assert_no_difference ["ApiKey.count", "User.count"] do
        [{ ticket: sign_in }, { ticket: consent, consent: true }].each do |body|
          assert_equal 403, exchange(body).status
          assert_equal({ "error" => "idp" }, json)
        end
      end
    end

    assert_includes output, "SNUCSE ID sign-in failed: Redis::CannotConnectError"
    refute_includes output, "the store is away"
    $redis.singleton_class.send(:remove_method, :getdel)
    assert_equal 200, exchange({ ticket: sign_in }).status, "the ticket was not spent"
  ensure
    $redis.singleton_class.send(:remove_method, :getdel) if $redis.singleton_methods.include?(:getdel)
  end

  def test_exchange_refuses_a_body_it_cannot_read
    ticket = login(link(users(:admin), "4242")).fetch("ticket")

    assert_no_difference "ApiKey.count" do
      post EXCHANGE, params: "{\"ticket\": \"#{ticket}\"", headers: { "Content-Type" => "application/json" }
    end

    assert_response :unauthorized
    assert_equal({}, json)
    assert_equal "no-store", response.headers["Cache-Control"]
    assert_equal 200, exchange({ ticket: ticket }).status, "the ticket was not spent"
  end

  # --- the ticket and the browser ----------------------------------------

  def test_callback_gives_the_browser_its_half_of_the_ticket
    fragment = login(link(users(:admin), "4242"))

    assert_equal %w[__Host-snucse_oidc_browser __Host-snucse_oidc_state], cookie_names
    assert_cookie_cleared STATE_COOKIE
    attributes = cookie_attributes(BROWSER_COOKIE)
    assert_host_only attributes
    assert_equal "600", attributes["max-age"]
    assert_in_delta 10.minutes.from_now.to_f, Time.httpdate(attributes["expires"]).to_f, 5
    secret = unsigned(BROWSER_COOKIE, cookies[BROWSER_COOKIE])
    assert_match RANDOM, secret
    refute_equal secret, fragment["ticket"]
    assert_equal Digest::SHA256.hexdigest(secret), stored(ticket_key(fragment["ticket"])).fetch("browser")
    refute_includes everything_stored, secret
  end

  def test_ticket_is_worth_nothing_in_another_browser
    identity = link(users(:admin), "4242")
    stranger = another_browser
    ticket = login(identity).fetch("ticket")
    key = ApiKey.order(:id).last

    assert_difference "ApiKey.count", -1 do
      assert_equal 401, exchange({ ticket: ticket }, stranger).status
    end
    assert_equal({}, JSON.parse(stranger.response.body))
    refute ApiKey.exists?(key.id), "the key whose token nobody was given is gone"
    assert_equal 401, exchange({ ticket: ticket }).status, "the ticket is spent by whoever presents it"
  end

  def test_consent_ticket_shown_by_another_browser_writes_nothing
    stranger = another_browser
    ticket = login(identity).fetch("ticket")

    assert_no_difference ["ApiKey.count", "User.count"] do
      assert_equal 401, exchange({ ticket: ticket, consent: true }, stranger).status
      assert_equal 401, exchange({ ticket: ticket, consent: true }).status
    end
  end

  def test_ticket_of_another_login_is_refused_in_a_browser_with_a_login_of_its_own
    victim = another_browser
    victims = login(link(users(:admin), "4242"), victim).fetch("ticket")
    attackers = login(link(users(:other), "666")).fetch("ticket")

    # Only the key the refused ticket names goes; the browser's own stays.
    assert_difference "ApiKey.count", -1 do
      assert_equal 401, exchange({ ticket: attackers }, victim).status
    end
    assert_equal 200, exchange({ ticket: victims }, victim).status
    assert_equal users(:admin), ApiKey.find_by!(access_token: JSON.parse(victim.response.body).fetch("accessToken")).user
  end

  def test_exchange_refuses_a_browser_half_this_application_did_not_sign
    identity = link(users(:admin), "4242")

    forgeries = [
      ->(signed, secret) { secret },
      ->(signed, _secret) { "#{signed.split('--').first}--#{'0' * 64}" },
      ->(_signed, _secret) { "" }
    ]
    forgeries.each do |forgery|
      ticket = login(identity).fetch("ticket")
      signed = cookies[BROWSER_COOKIE]
      put_cookie(BROWSER_COOKIE, forgery.call(signed, unsigned(BROWSER_COOKIE, signed)))

      assert_equal 401, exchange({ ticket: ticket }).status
      cookies.delete(BROWSER_COOKIE)
    end

    ticket = login(identity).fetch("ticket")
    cookies.delete(BROWSER_COOKIE)
    assert_equal 401, exchange({ ticket: ticket }).status
  end

  def test_logins_of_one_browser_do_not_spend_each_others_tickets
    identity = link(users(:admin), "4242")
    first = login(identity).fetch("ticket")
    secret = unsigned(BROWSER_COOKIE, cookies[BROWSER_COOKIE])
    second = login(identity).fetch("ticket")

    assert_equal "600", cookie_attributes(BROWSER_COOKIE)["max-age"], "the cookie's time starts again"
    assert_equal secret, unsigned(BROWSER_COOKIE, cookies[BROWSER_COOKIE])
    assert_equal 200, exchange({ ticket: first }).status
    assert_equal 200, exchange({ ticket: second }).status
  end

  # --- consent ------------------------------------------------------------

  def test_consent_ticket_requires_consent
    fragment = nil
    assert_no_difference ["User.count", "ApiKey.count", "Profile.count"] do
      fragment = login(identity)
    end

    assert_equal({ "consent" => "1" }, fragment.except("ticket"))
    assert_operator response.location, :end_with?, "#ticket=#{fragment['ticket']}&consent=1"
    ticket = fragment.fetch("ticket")
    held = stored(ticket_key(ticket))
    assert_equal %w[browser claims], held.keys.sort
    assert_equal identity, held["claims"]
    assert_includes 595..600, $redis.ttl(ticket_key(ticket))
    [ticket, @id_tokens.last, "provider-access-token", "nonce", "at_hash", ISSUER].each do |hidden|
      refute_includes everything_stored, hidden
    end

    refusals = [{}, { consent: false }, { consent: nil }, { consent: "true" }, { consent: "1" }, { consent: 1 },
                { consent: [true] }, { consent: { "0" => true } }, { consent: "yes" }]
    assert_no_difference ["User.count", "ApiKey.count", "Profile.count", "Follow.count"] do
      refusals.each do |body|
        ticket = login(identity).fetch("ticket")

        assert_equal 400, exchange(body.merge(ticket: ticket)).status, body.inspect
        assert_equal({ "error" => "consent_required" }, json)
        assert_equal 401, exchange({ ticket: ticket, consent: true }).status, "a ticket shown without consent is spent"
      end

      ticket = login(identity).fetch("ticket")
      post "#{EXCHANGE}?consent=true", params: { ticket: ticket, consent: "true" }
      assert_response :bad_request
      ticket = login(identity).fetch("ticket")
      post "#{EXCHANGE}?consent=true", params: { ticket: ticket }, as: :json
      assert_response :bad_request
    end
    assert_nil User.find_by(id_sub: "9001")
  end

  def test_consent_creates_member
    ticket = login(identity).fetch("ticket")
    baseline = ActiveRecord::Base.lease_connection.open_transactions
    seen = nil

    assert_difference -> { User.count } => 1, -> { Profile.count } => 1, -> { Follow.count } => 6, -> { ApiKey.count } => 1 do
      seen = transactions_open_at_create_member do
        assert_equal 200, exchange({ ticket: ticket, consent: true }).status
      end
    end

    assert_equal baseline, seen, "the account is opened outside any transaction"
    user = User.find_by!(id_sub: "9001")
    api_key = ApiKey.find_by!(access_token: json.fetch("accessToken"))
    assert_equal ["accessToken"], json.keys
    assert_equal user, api_key.user
    assert api_key.usable?
    assert_in_delta 30.days.from_now.to_f, api_key.expires_at.to_f, 10
    assert_equal ["newcomer", "새내기", 2, "2026-12345", "newcomer@snu.ac.kr"],
                 [user.username, user.name, user.level, user.bs_number, user.email]
    assert_in_delta Time.current.to_f, user.privacy_consented_at.to_f, 10
    assert_equal "newcomer", Profile.find_by!(admin_id: user.id).sid
    assert_empty $redis.keys("oidc:*")

    assert_no_difference ["User.count", "ApiKey.count"] do
      assert_equal 401, exchange({ ticket: ticket, consent: true }).status
    end

    get ME, headers: authorized(api_key.access_token)
    assert_response :success

    # From now on the subject is a linked account like any other.
    assert_equal ["ticket"], login(identity("groups" => [])).keys
  end

  def test_exchange_reports_what_is_refused_by_the_time_of_consent
    changes = {
      "taken" => -> { ReservedWord.create!(word: "newcomer") },
      "barred" => -> { User.create!(username: "newcomer", level: 0, id_sub: "9001") }
    }

    changes.each do |reason, change|
      User.where(id_sub: "9001").delete_all
      ReservedWord.where(word: "newcomer").delete_all
      ticket = login(identity).fetch("ticket")
      change.call

      assert_no_difference ["User.count", "ApiKey.count", "Profile.count", "Follow.count"] do
        assert_equal 403, exchange({ ticket: ticket, consent: true }).status, reason
        assert_equal({ "error" => reason }, json)
        assert_equal 401, exchange({ ticket: ticket, consent: true }).status
      end
    end
  end

  def test_exchange_reports_no_reason_but_the_known_ones
    ["anything else", "state", nil, 1].each do |reason|
      ticket = login(identity).fetch("ticket")

      with_decision(SnucseId::LoginDecision::Result.new(outcome: :refuse, user: nil, reason: reason)) do
        assert_equal 403, exchange({ ticket: ticket, consent: true }).status
        assert_equal({ "error" => "idp" }, json)
      end
    end
  end

  def test_exchange_refuses_when_the_account_is_gone
    ticket = login(identity).fetch("ticket")
    gone = User.create!(username: "leaver", level: 2)
    User.where(id: gone.id).delete_all

    output = logged do
      with_decision(SnucseId::LoginDecision::Result.new(outcome: :sign_in, user: gone, reason: nil)) do
        assert_no_difference "ApiKey.count" do
          assert_equal 403, exchange({ ticket: ticket, consent: true }).status
          assert_equal({ "error" => "idp" }, json)
        end
      end
    end

    assert_match(%r{SNUCSE ID sign-in failed: ActiveRecord::RecordNotFound at app/services/snucse_id/accounts\.rb:\d+}, output)
  end

  def test_exchange_refuses_when_the_account_does_not_validate
    ticket = login(identity).fetch("ticket")
    output = nil

    assert_no_difference ["User.count", "ApiKey.count"] do
      with_create_member(->(_real) { raise ActiveRecord::RecordInvalid, User.new }) do
        output = logged { assert_equal 403, exchange({ ticket: ticket, consent: true }).status }
      end
    end

    assert_equal({ "error" => "idp" }, json)
    assert_includes output, "SNUCSE ID sign-in failed: ActiveRecord::RecordInvalid at test/controllers/api/v1/auth_controller_test.rb"
    assert_equal 401, exchange({ ticket: ticket, consent: true }).status
  end

  # The database gives up on the transaction that opens the account, and
  # nothing of the account stays.
  def test_exchange_refuses_when_the_database_gives_up_on_the_account
    failures = { "a deadlock" => [Follow, ActiveRecord::Deadlocked, 3],
                 "a lock wait timeout" => [Profile, ActiveRecord::LockWaitTimeout, 1] }

    failures.each do |name, (model, failure, at_call)|
      ticket = login(identity).fetch("ticket")
      calls = 0
      model.define_singleton_method(:create!) do |*arguments, &block|
        raise failure, "the database gave up" if (calls += 1) == at_call

        super(*arguments, &block)
      end
      output = nil

      assert_no_difference ["User.count", "Profile.count", "Follow.count", "ApiKey.count"], name do
        output = logged { assert_equal 403, exchange({ ticket: ticket, consent: true }).status, name }
      end

      assert_equal({ "error" => "idp" }, json, name)
      assert_equal at_call, calls, name
      assert_includes output, "SNUCSE ID sign-in failed: #{failure.name} at ", name
      refute_includes output, "the database gave up", name
      assert_equal 401, exchange({ ticket: ticket, consent: true }).status, name
    ensure
      model.singleton_class.send(:remove_method, :create!)
    end

    ticket = login(identity).fetch("ticket")
    assert_equal 200, exchange({ ticket: ticket, consent: true }).status, "the next sign-in opens the account"
  end

  # The profile reaches the search index only after the account is
  # committed; the member signs in, and a reindex finds the profile later.
  def test_consent_signs_in_when_the_search_index_fails_after_the_account_is_stored
    client = Profile.__elasticsearch__.client
    failures = [Faraday::ConnectionFailed.new("the index is away"),
                Elastic::Transport::Transport::Errors::InternalServerError.new("[500] the index is away")]

    failures.each_with_index do |failure, index|
      sub = "indexless-#{index}"
      ticket = login(identity("sub" => sub, "username" => "indexless#{index}")).fetch("ticket")
      client.define_singleton_method(:index) { |*, **| raise failure }
      output = nil

      assert_difference -> { User.count } => 1, -> { Profile.count } => 1, -> { Follow.count } => 6, -> { ApiKey.count } => 1 do
        output = logged(Logger::ERROR) { assert_equal 200, exchange({ ticket: ticket, consent: true }).status }
      end

      user = User.find_by!(id_sub: sub)
      assert_equal user, ApiKey.find_by!(access_token: json.fetch("accessToken")).user
      profile = Profile.find_by!(admin_id: user.id)
      assert_includes output, "SNUCSE ID sign-in: account #{user.id} is opened, but its profile #{profile.id} " \
                              "is not in the search index (#{failure.class})"
      refute_includes output, "the index is away"
    ensure
      client.singleton_class.send(:remove_method, :index) if client.singleton_methods.include?(:index)
    end
  end

  def test_second_consent_of_one_subject_enters_the_account_the_first_opened
    other_tab = another_browser
    first = login(identity).fetch("ticket")
    second = login(identity, other_tab).fetch("ticket")

    assert_difference -> { User.count } => 1, -> { ApiKey.count } => 2 do
      assert_equal 200, exchange({ ticket: first, consent: true }).status
      assert_equal 200, exchange({ ticket: second, consent: true }, other_tab).status
    end

    tokens = [json, JSON.parse(other_tab.response.body)].map { |body| body.fetch("accessToken") }
    assert_equal 2, tokens.uniq.size
    assert_equal [User.find_by!(id_sub: "9001")], ApiKey.where(access_token: tokens).map(&:user).uniq
  end

  # --- what three-byte columns hold ----------------------------------------

  # The tables as a database created with utf8mb3 has them: none of their
  # text columns holds a character beyond U+FFFF.
  THREE_BYTE_TABLES = [User, Profile, ApiKey, ReservedWord].freeze

  def test_linked_member_signs_in_without_the_fields_three_byte_columns_cannot_hold
    user = users(:admin)
    identity = link(user, "4242").merge("name" => "홍길동\u{1F600}", "email" => "gildong\u{1F600}@snu.ac.kr")

    with_three_byte_tables(*THREE_BYTE_TABLES) do
      ticket = login(identity).fetch("ticket")

      assert_equal 200, exchange({ ticket: ticket }).status
      assert_equal user, ApiKey.find_by!(access_token: json.fetch("accessToken")).user
      user.reload
      assert_equal [nil, "2020-10001", nil], [user.name, user.bs_number, user.email]
    end
  end

  def test_consent_opens_the_account_without_the_fields_three_byte_columns_cannot_hold
    with_three_byte_tables(*THREE_BYTE_TABLES) do
      ticket = login(identity("name" => "새내기\u{1F600}", "student_id" => "2026-\u{10000}")).fetch("ticket")

      assert_difference -> { User.count } => 1, -> { Profile.count } => 1, -> { ApiKey.count } => 1 do
        assert_equal 200, exchange({ ticket: ticket, consent: true }).status
      end
      user = User.find_by!(id_sub: "9001")
      assert_equal ["newcomer", nil, nil, "newcomer@snu.ac.kr"], [user.username, user.name, user.bs_number, user.email]
      assert_equal %w[newcomer newcomer], Profile.where(admin_id: user.id).pick(:sid, :name)
    end
  end

  def test_subject_or_username_three_byte_columns_cannot_hold_is_refused_at_the_callback
    with_three_byte_tables(*THREE_BYTE_TABLES) do
      [identity("sub" => "9001\u{1F600}"), identity("username" => "newcomer\u{1F600}"),
       link(users(:admin), "4242").merge("sub" => "4242\u{1F600}")].each do |claims|
        output = logged do
          authorization = start
          assert_refused_at_callback("idp", { code: grant(authorization, claims), state: authorization["state"] })
        end

        assert_includes output, "SNUCSE ID sign-in refused: idp"
        refute_includes output, "sign-in failed", claims.inspect
      end
    end
  end

  # The claims of a consent ticket are decided on again by the time of
  # consent, on what the columns hold then.
  def test_exchange_refuses_a_consent_ticket_whose_claims_three_byte_columns_cannot_hold
    with_three_byte_tables(*THREE_BYTE_TABLES) do
      { "sub" => "9001\u{1F600}", "username" => "newcomer\u{1F600}" }.each do |claim, value|
        ticket = login(identity).fetch("ticket")
        held = stored(ticket_key(ticket))
        store_sealed(ticket_key(ticket), held.merge("claims" => held["claims"].merge(claim => value)))

        assert_no_difference ["User.count", "ApiKey.count", "Profile.count", "Follow.count"] do
          assert_equal 403, exchange({ ticket: ticket, consent: true }).status, claim
          assert_equal({ "error" => "idp" }, json)
        end
      end
    end
  end

  # --- logout -------------------------------------------------------------

  def test_destroy_session_revokes_token
    user = users(:admin)
    kept = ApiKey.create!(user: user)
    ticket = login(link(user, "4242")).fetch("ticket")
    exchange({ ticket: ticket })
    token = json.fetch("accessToken")

    delete SESSION, headers: authorized(token)

    assert_response :no_content
    assert_empty response.body
    assert_equal "no-store", response.headers["Cache-Control"]
    api_key = ApiKey.find_by!(access_token: token)
    assert_not_nil api_key.revoked_at
    assert_in_delta Time.current.to_f, api_key.revoked_at.to_f, 10
    assert kept.reload.usable?, "only the presented key is revoked"
    assert api_keys(:admin_key).reload.usable?

    get ME, headers: authorized(token)
    assert_response :unauthorized
    get ME, headers: authorized(kept.access_token)
    assert_response :success

    revoked_at = api_key.revoked_at
    delete SESSION, headers: authorized(token)
    assert_response :unauthorized
    assert_equal({}, json)
    assert_equal revoked_at, api_key.reload.revoked_at
  end

  def test_destroy_session_answers_401_without_a_usable_token
    assert_no_changes -> { ApiKey.order(:id).pluck(:id, :revoked_at) } do
      delete SESSION
      assert_response :unauthorized
      assert_equal "no-store", response.headers["Cache-Control"]

      ["0123456789abcdef", api_keys(:revoked_key).access_token, api_keys(:expired_key).access_token].each do |token|
        delete SESSION, headers: authorized(token)

        assert_response :unauthorized, token
        assert_equal({}, json)
        assert_equal "no-store", response.headers["Cache-Control"], token
      end
    end
  end

  def test_destroy_session_needs_no_active_level
    user = users(:other)
    user.update_columns(level: 1)

    delete SESSION, headers: authorized(api_keys(:other_key).access_token)

    assert_response :no_content
    assert_not_nil api_keys(:other_key).reload.revoked_at
  end

  # --- logging ------------------------------------------------------------

  def test_logs_reveal_nothing_a_login_could_be_resumed_with
    user = users(:admin)
    identity = link(user, "4242")
    secrets = {}

    output = logged do
      authorization = start
      secrets[:state] = authorization["state"]
      secrets[:nonce] = authorization["nonce"]
      secrets[:challenge] = authorization["code_challenge"]
      secrets[:state_cookie] = cookies[STATE_COOKIE]
      secrets[:verifier] = stored(state_key(authorization["state"])).fetch("code_verifier")
      secrets[:code] = grant(authorization, identity)
      secrets[:ticket] = callback({ code: secrets[:code], state: authorization["state"] }).fetch("ticket")
      secrets[:browser_cookie] = cookies[BROWSER_COOKIE]
      secrets[:browser] = unsigned(BROWSER_COOKIE, cookies[BROWSER_COOKIE])
      secrets[:id_token] = @id_tokens.last
      exchange({ ticket: secrets[:ticket] })
      secrets[:access_token] = json.fetch("accessToken")
      secrets[:consent_ticket] = login(self.identity).fetch("ticket")
      exchange({ ticket: secrets[:consent_ticket], consent: true })
      delete SESSION, headers: authorized(secrets[:access_token])
    end

    assert_equal 4, output.scan("Redirected to [FILTERED]").size, output
    refute_match(/Redirected to (?!\[FILTERED\])/, output)
    assert_includes output, "Processing by Api::V1::AuthController#oidc_callback"
    assert_equal 12, secrets.compact.size
    secrets.each { |name, value| refute_includes output, value, "the log shows the #{name}" }
    refute_includes output, CLIENT_SECRET
  end

  def test_redirects_that_carry_a_login_are_filtered_from_the_log
    request = ActionDispatch::Request.new(Rails.application.env_config.merge(Rack::MockRequest.env_for("https://www.snucse.org/")))
    %w[code state nonce ticket id_token access_token code_verifier].each do |name|
      assert_equal({ name => "[FILTERED]" }, request.parameter_filter.filter(name => "value"))
    end
    logged_as = lambda do |location|
      response = ActionDispatch::Response.new
      response.request = request
      response.location = location
      response.filtered_location
    end

    ["#{AUTHORIZATION}?response_type=code&state=s&nonce=n&code_challenge=c", "#{AUTHORIZATION}?nonce=n",
     "#{AUTHORIZATION}?tenant=a&state=s", "#{SPA_CALLBACK}#ticket=t", "#{SPA_CALLBACK}#ticket=t&consent=1",
     "#{SPA_CALLBACK}#consent=1&ticket=t", "#{SPA_CALLBACK}?from=mail#ticket=t"].each do |location|
      assert_equal "[FILTERED]", logged_as.call(location), location
    end
    assert_equal "#{SPA_CALLBACK}#error=not_major", logged_as.call("#{SPA_CALLBACK}#error=not_major")
  end
end
