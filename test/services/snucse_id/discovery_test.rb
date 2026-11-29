require "minitest/autorun"
require "json"
require "socket"
require "timeout"
require "uri"
# The namespace file goes first, as the autoloader loads it: a Rails boot later
# in the same process keeps a namespace it finds defined and skips that file.
require_relative "../../../app/services/snucse_id"
require_relative "../../../app/services/snucse_id/discovery"

class SnucseIdDiscoveryTest < Minitest::Test
  ISSUER = "https://idp.test/o".freeze
  TTL = 3600
  INTERVAL = 30
  ENDPOINTS = %w[authorization_endpoint token_endpoint jwks_uri].freeze

  def setup
    @now = 1000.0
    @fetches = 0
    @failure = nil
    @document = document
    @discovery = build(ISSUER)
  end

  def build(issuer, **options)
    SnucseId::Discovery.new(issuer: issuer, fetch: method(:fetch), ttl: TTL, refetch_interval: INTERVAL,
                            clock: -> { @now }, **options)
  end

  def fetch
    @fetches += 1
    raise @failure if @failure

    @document
  end

  # A provider's document, cut down to what matters here.
  def document(overrides = {})
    {
      "issuer" => ISSUER,
      "authorization_endpoint" => "https://idp.test/o/auth",
      "token_endpoint" => "https://idp.test/o/token",
      "jwks_uri" => "https://idp.test/o/jwks",
      "end_session_endpoint" => "https://idp.test/o/session/end",
      "response_types_supported" => ["code"],
      "id_token_signing_alg_values_supported" => ["ES256"],
      "token_endpoint_auth_methods_supported" => ["client_secret_basic"]
    }.merge(overrides)
  end

  def assert_unavailable(reason, discovery = @discovery)
    error = assert_raises(SnucseId::Discovery::Unavailable) { discovery.metadata }
    assert_kind_of SnucseId::Error, error
    assert_match reason, error.message
    assert_nil error.cause
    error
  end

  def test_returns_the_endpoints_the_provider_publishes
    metadata = @discovery.metadata

    assert_equal "https://idp.test/o/auth", metadata.authorization_endpoint
    assert_equal "https://idp.test/o/token", metadata.token_endpoint
    assert_equal "https://idp.test/o/jwks", metadata.jwks_uri
    assert_predicate metadata, :frozen?
    ENDPOINTS.each { |name| assert_predicate metadata.public_send(name), :frozen? }
  end

  def test_later_changes_to_the_document_do_not_reach_the_metadata
    @document = document("token_endpoint" => +"https://idp.test/o/token")
    metadata = @discovery.metadata
    @document["token_endpoint"] << "/moved"

    assert_equal "https://idp.test/o/token", metadata.token_endpoint
    assert_equal "https://idp.test/o/token", @discovery.metadata.token_endpoint
  end

  def test_nothing_is_fetched_before_the_first_lookup
    assert_equal 0, @fetches
  end

  def test_metadata_is_fetched_once_and_cached
    5.times { @discovery.metadata }

    assert_equal 1, @fetches
  end

  def test_metadata_is_fetched_again_after_the_ttl
    @discovery.metadata

    @now += TTL - 1
    @discovery.metadata
    assert_equal 1, @fetches

    @now += 1
    @discovery.metadata
    assert_equal 2, @fetches

    @discovery.metadata
    assert_equal 2, @fetches
  end

  def test_default_ttl_is_an_hour
    discovery = SnucseId::Discovery.new(issuer: ISSUER, fetch: method(:fetch), clock: -> { @now })
    discovery.metadata

    @now += 3599
    discovery.metadata
    assert_equal 1, @fetches

    @now += 1
    discovery.metadata
    assert_equal 2, @fetches
  end

  def test_default_clock_caches_too
    discovery = SnucseId::Discovery.new(issuer: ISSUER, fetch: method(:fetch))

    3.times { discovery.metadata }

    assert_equal 1, @fetches
  end

  def test_refreshed_document_replaces_the_old_one
    @discovery.metadata
    @document = document("token_endpoint" => "https://idp.test/o/token2", "jwks_uri" => "https://idp.test/keys/jwks")
    @now += TTL

    metadata = @discovery.metadata

    assert_equal "https://idp.test/o/token2", metadata.token_endpoint
    assert_equal "https://idp.test/keys/jwks", metadata.jwks_uri
    assert_equal 2, @fetches
  end

  # OpenID Connect Discovery 4.3: the issuer in the document must be exactly
  # the one the document was asked of.
  def test_document_naming_another_issuer_raises
    others = [
      "https://idp.test/o/", "https://idp.test", "https://idp.test/O", "https://IDP.test/o", "http://idp.test/o",
      "https://idp.test:443/o", "https://idp.test/o?", "https://idp.test/o#", "https://evil.test/o",
      "https://idp.test/o/../o", " https://idp.test/o", "", nil, 1, true, [ISSUER], { "issuer" => ISSUER }
    ]

    others.each do |issuer|
      @document = document("issuer" => issuer)
      @now += INTERVAL

      assert_unavailable(/\Athe provider metadata names another issuer\z/)
    end

    @document = document.except("issuer")
    @now += INTERVAL
    assert_unavailable(/names another issuer/)
  end

  def test_endpoint_that_is_not_a_well_formed_absolute_url_raises
    unusable = [
      "/o/x", "o/x", "idp.test/o/x", "//idp.test/o/x", "https://", "https:///o/x", "https:idp.test/o/x",
      "ftp://idp.test/o/x", "javascript:alert(1)", "https://idp.test/o/x#fragment", "https://idp.test/o/x#",
      "https://user@idp.test/o/x", "https://user:pass@idp.test/o/x", "https://idp.test/o x", " https://idp.test/o/x",
      "https://idp.test/o/x\n", "https://idp.test/o/x\r\nHost: evil.test", "https://idp.test/o/auth?a=%",
      "https://idp.test/o/auth?x=%z", "https://idp.test/o/auth?%|", "https://idp.test/o/auth?a=%4",
      "https://idp.test/o/auth?a=%4&b=1", "https://idp.test/o/%zz", "", nil, 1, true, ["https://idp.test/o/x"],
      { "url" => "https://idp.test/o/x" }
    ]

    ENDPOINTS.each do |name|
      unusable.each do |value|
        @document = document(name => value)
        @now += INTERVAL

        error = assert_unavailable(/\Athe provider metadata has no usable #{name}\z/)
        refute_includes error.message, "evil.test"
      end

      @document = document.except(name)
      @now += INTERVAL
      assert_unavailable(/has no usable #{name}/)
    end
  end

  # A document answered for another host must not move anything there.
  def test_endpoint_outside_the_issuers_origin_raises
    elsewhere = [
      "https://evil.test/o/x", "https://idp.test.evil.test/o/x", "https://evil.idp.test/o/x", "https://xidp.test/o/x",
      "https://idp.test./o/x", "https://idp%2Etest/o/x", "https://localhost/o/x", "https://127.0.0.1:6379/x",
      "https://169.254.169.254/latest", "https://[::1]/o/x", "https://idp.test:8443/o/x", "https://idp.test:80/o/x",
      "http://idp.test/o/x", "HTTP://idp.test/o/x", "http://idp.test:443/o/x"
    ]

    ENDPOINTS.each do |name|
      elsewhere.each do |value|
        @document = document(name => value)
        @now += INTERVAL

        error = assert_unavailable(/\Athe provider metadata places its #{name} outside the issuer's origin\z/)
        refute_includes error.message, "evil.test"
      end
    end

    @document = document(ENDPOINTS.to_h { |name| [name, "https://evil.test/o/#{name}"] })
    @now += INTERVAL
    assert_unavailable(/outside the issuer's origin/)
  end

  # RFC 6454 4: scheme and host compare without case, and a port left out is
  # the scheme's own.
  def test_endpoint_on_the_issuers_origin_may_spell_it_differently_and_carry_a_query
    @document = document(
      "authorization_endpoint" => "https://idp.test:443/auth?tenant=a%20b",
      "token_endpoint" => "HTTPS://IDP.Test/o/token?x=1",
      "jwks_uri" => "https://idp.test/keys?v=2"
    )

    metadata = @discovery.metadata

    assert_equal "https://idp.test:443/auth?tenant=a%20b", metadata.authorization_endpoint
    assert_equal "HTTPS://IDP.Test/o/token?x=1", metadata.token_endpoint
    assert_equal "https://idp.test/keys?v=2", metadata.jwks_uri
  end

  def test_origin_is_the_configured_issuers_whatever_its_spelling_and_port
    there = lambda do |issuer, origin, overrides = {}|
      document({ "issuer" => issuer, "authorization_endpoint" => "#{origin}/o/auth",
                 "token_endpoint" => "#{origin}/o/token", "jwks_uri" => "#{origin}/o/jwks" }.merge(overrides))
    end

    @document = there.call("https://[::1]:8443/o", "https://[::1]:8443")
    assert_equal "https://[::1]:8443/o/jwks", build("https://[::1]:8443/o").metadata.jwks_uri

    @document = there.call("https://[::1]:8443/o", "https://[::1]:8443", "jwks_uri" => "https://[::1]/o/jwks")
    assert_unavailable(/places its jwks_uri outside the issuer's origin/, build("https://[::1]:8443/o"))

    @document = there.call("HTTPS://IDP.Test:443/o", "https://idp.test")
    assert_equal "https://idp.test/o/token", build("HTTPS://IDP.Test:443/o").metadata.token_endpoint

    @document = there.call("HTTPS://IDP.Test:443/o", "https://idp.test", "token_endpoint" => "http://idp.test/o/token")
    assert_unavailable(/places its token_endpoint outside the issuer's origin/, build("HTTPS://IDP.Test:443/o"))
  end

  # A provider configured over plain http is a development setup; one
  # configured over https is never asked anything in the clear.
  def test_plain_http_endpoints_are_accepted_only_under_a_plain_http_issuer
    issuer = "http://localhost:3000/o"
    local = lambda do |overrides = {}|
      document({ "issuer" => issuer, "authorization_endpoint" => "http://localhost:3000/o/auth",
                 "token_endpoint" => "http://localhost:3000/o/token",
                 "jwks_uri" => "http://localhost:3000/o/jwks" }.merge(overrides))
    end

    @document = local.call
    metadata = build(issuer).metadata

    assert_equal "http://localhost:3000/o/auth", metadata.authorization_endpoint
    assert_equal "http://localhost:3000/o/token", metadata.token_endpoint
    assert_equal "http://localhost:3000/o/jwks", metadata.jwks_uri

    @document = local.call("jwks_uri" => "https://localhost:3000/o/jwks")
    assert_unavailable(/places its jwks_uri outside the issuer's origin/, build(issuer))

    @document = local.call("token_endpoint" => "ftp://localhost:3000/o/token")
    assert_unavailable(/has no usable token_endpoint/, build(issuer))

    ENDPOINTS.each do |name|
      @document = document(name => "http://idp.test/o/x")
      assert_unavailable(/places its #{name} outside the issuer's origin/, build(ISSUER))
    end
  end

  def test_document_that_is_not_an_object_raises
    [nil, "", "junk", 1, true, [], [document], JSON.generate(document)].each do |value|
      @document = value
      @now += INTERVAL

      assert_unavailable(/\Athe provider metadata is not a JSON object\z/)
    end
  end

  # The failure's message may quote what the provider answered.
  def test_fetch_failure_raises_naming_only_its_class
    [IOError.new("connection reset"), Timeout::Error.new("execution expired"), SocketError.new("getaddrinfo"),
     JSON::ParserError.new("unexpected token at 'response body'"), RuntimeError.new("answered 503: response body"),
     SnucseId::Error.new("answered 503: response body")].each do |failure|
      @failure = failure
      @now += INTERVAL

      error = assert_unavailable(/\Athe provider metadata could not be fetched \(#{Regexp.escape(failure.class.name)}\)\z/)
      refute_same failure, error
      refute_includes error.full_message(highlight: false), failure.message
    end
  end

  def test_failed_fetch_is_not_repeated_within_the_interval
    @failure = IOError.new("connection reset")

    assert_unavailable(/could not be fetched/)
    100.times { assert_unavailable(/\Athe provider metadata is not fetched again so soon after a failed fetch\z/) }
    assert_equal 1, @fetches

    @failure = nil
    @now += INTERVAL - 1
    assert_unavailable(/not fetched again/)
    assert_equal 1, @fetches

    @now += 1
    assert_equal "https://idp.test/o/token", @discovery.metadata.token_endpoint
    assert_equal 2, @fetches
  end

  def test_refused_document_is_not_fetched_again_within_the_interval
    @document = document("issuer" => "https://evil.test/o")

    assert_unavailable(/names another issuer/)
    assert_unavailable(/not fetched again/)
    assert_equal 1, @fetches

    @document = document("jwks_uri" => "https://evil.test/o/jwks")
    @now += INTERVAL
    assert_unavailable(/places its jwks_uri outside the issuer's origin/)
    assert_unavailable(/not fetched again/)
    assert_equal 2, @fetches

    @document = document("authorization_endpoint" => "https://idp.test/o/auth?a=%")
    @now += INTERVAL
    assert_unavailable(/has no usable authorization_endpoint/)
    assert_unavailable(/not fetched again/)
    assert_equal 3, @fetches
  end

  def test_successful_fetch_starts_no_hold
    discovery = SnucseId::Discovery.new(issuer: ISSUER, fetch: method(:fetch), ttl: 10, refetch_interval: INTERVAL,
                                        clock: -> { @now })
    discovery.metadata
    @now += 10
    discovery.metadata

    assert_equal 2, @fetches
  end

  def test_expired_metadata_is_not_served_when_the_refresh_fails
    @discovery.metadata
    @now += TTL
    @failure = IOError.new("connection reset")

    assert_unavailable(/could not be fetched/)
    assert_unavailable(/not fetched again/)
    assert_equal 2, @fetches

    @failure = nil
    @now += INTERVAL
    assert_equal "https://idp.test/o/token", @discovery.metadata.token_endpoint
    assert_equal 3, @fetches
  end

  def test_expired_metadata_is_not_served_when_the_refreshed_document_is_refused
    @discovery.metadata
    @now += TTL
    @document = document("issuer" => "https://evil.test/o", "token_endpoint" => "https://evil.test/token")

    assert_unavailable(/names another issuer/)
    assert_unavailable(/not fetched again/)

    @document = document
    @now += INTERVAL
    assert_equal "https://idp.test/o/token", @discovery.metadata.token_endpoint

    @now += TTL
    @document = document("jwks_uri" => "https://evil.test/o/jwks")
    assert_unavailable(/places its jwks_uri outside the issuer's origin/)
    assert_unavailable(/not fetched again/)
  end

  # An exception the caller is handling must not ride along as the cause.
  def test_refusals_carry_no_cause
    errors = []

    begin
      raise IOError, "in flight"
    rescue IOError
      @document = document("issuer" => "https://evil.test/o")
      errors << assert_unavailable(/names another issuer/)
      errors << assert_unavailable(/not fetched again/)
      @now += INTERVAL
      @document = document("token_endpoint" => nil)
      errors << assert_unavailable(/has no usable token_endpoint/)
      @now += INTERVAL
      @document = document("token_endpoint" => "https://evil.test/o/token")
      errors << assert_unavailable(/outside the issuer's origin/)
      @now += INTERVAL
      @document = nil
      errors << assert_unavailable(/not a JSON object/)
      @now += INTERVAL
      @failure = Timeout::Error.new("execution expired")
      errors << assert_unavailable(/could not be fetched/)
    end

    assert_equal [nil] * 6, errors.map(&:cause)
    errors.each { |error| refute_includes error.full_message(highlight: false), "in flight" }
  end

  def test_concurrent_lookups_share_one_fetch
    started = Queue.new
    found = document
    discovery = SnucseId::Discovery.new(issuer: ISSUER, fetch: lambda {
      started << true
      sleep 0.05
      found
    })

    endpoints = Array.new(8) { Thread.new { discovery.metadata.token_endpoint } }.map(&:value)

    assert_equal ["https://idp.test/o/token"] * 8, endpoints
    assert_equal 1, started.size
  end

  def test_concurrent_lookups_share_one_failed_fetch
    started = Queue.new
    discovery = SnucseId::Discovery.new(issuer: ISSUER, fetch: lambda {
      started << true
      sleep 0.05
      raise IOError, "connection reset"
    })

    outcomes = Array.new(8) do
      Thread.new do
        discovery.metadata
      rescue SnucseId::Error => e
        e.class
      end
    end.map(&:value)

    assert_equal [SnucseId::Discovery::Unavailable] * 8, outcomes
    assert_equal 1, started.size
  end
end
