require "minitest/autorun"
require "json"
require "openssl"
require "timeout"
require "jwt"
# The namespace file goes first, as the autoloader loads it: a Rails boot later
# in the same process keeps a namespace it finds defined and skips that file.
require_relative "../../../app/services/snucse_id"
require_relative "../../../app/services/snucse_id/jwks"

class SnucseIdJwksTest < Minitest::Test
  TTL = 3600
  INTERVAL = 30

  def setup
    @now = 1000.0
    @fetches = 0
    @failure = nil
    @key = OpenSSL::PKey::EC.generate("prime256v1")
    @set = { "keys" => [jwk(@key, "key-1")] }
    @jwks = SnucseId::Jwks.new(fetch: method(:fetch), ttl: TTL, refetch_interval: INTERVAL, clock: -> { @now })
  end

  def fetch
    @fetches += 1
    raise @failure if @failure

    @set
  end

  def b64(bytes)
    [bytes].pack("m0").tr("+/", "-_").delete("=")
  end

  def jwk(key, kid, members = {})
    point = key.public_key.to_octet_string(:uncompressed)
    {
      "kty" => "EC", "crv" => "P-256", "kid" => kid, "use" => "sig", "alg" => "ES256",
      "x" => b64(point[1, 32]), "y" => b64(point[33, 32])
    }.merge(members).compact
  end

  def rotate(kid)
    OpenSSL::PKey::EC.generate("prime256v1").tap { |key| @set = { "keys" => [jwk(key, kid)] } }
  end

  def kids(kid)
    @jwks.keys_for(kid).map { |key| key[:kid] }
  end

  def assert_unavailable(kid, reason)
    error = assert_raises(SnucseId::Error) { @jwks.keys_for(kid) }
    assert_match reason, error.message
    error
  end

  def test_returns_the_key_published_under_the_key_id
    found = @jwks.keys_for("key-1")

    assert_equal 1, found.size
    assert_predicate found, :frozen?
    found = found.first
    assert_kind_of JWT::JWK::EC, found
    assert_equal "key-1", found[:kid]
    assert_equal "sig", found[:use]
    assert_equal "ES256", found[:alg]
    assert_equal @key.public_to_der, found.verify_key.public_to_der
    refute found.verify_key.private?
  end

  def test_nothing_is_fetched_before_the_first_lookup
    assert_equal 0, @fetches
  end

  def test_key_set_is_fetched_once_and_cached
    5.times { @jwks.keys_for("key-1") }

    assert_equal 1, @fetches
  end

  def test_key_set_is_fetched_again_after_the_ttl
    @jwks.keys_for("key-1")

    @now += TTL - 1
    @jwks.keys_for("key-1")
    assert_equal 1, @fetches

    @now += 1
    @jwks.keys_for("key-1")
    assert_equal 2, @fetches

    @jwks.keys_for("key-1")
    assert_equal 2, @fetches
  end

  def test_default_ttl_is_an_hour
    jwks = SnucseId::Jwks.new(fetch: method(:fetch), clock: -> { @now })
    jwks.keys_for("key-1")

    @now += 3599
    jwks.keys_for("key-1")
    assert_equal 1, @fetches

    @now += 1
    jwks.keys_for("key-1")
    assert_equal 2, @fetches
  end

  def test_default_clock_caches_too
    jwks = SnucseId::Jwks.new(fetch: method(:fetch))

    3.times { jwks.keys_for("key-1") }

    assert_equal 1, @fetches
  end

  def test_refreshed_key_set_replaces_the_old_one
    @jwks.keys_for("key-1")
    rotate("key-2")
    @now += TTL

    assert_equal ["key-2"], kids("key-2")
    assert_equal 2, @fetches
    assert_unavailable "key-1", /no key with this key ID/
  end

  def test_unknown_kid_refetches_once
    @jwks.keys_for("key-1")
    rotate("key-2")

    assert_equal ["key-2"], kids("key-2")
    assert_equal 2, @fetches
  end

  def test_unknown_kid_after_refetch_raises
    @jwks.keys_for("key-1")

    assert_unavailable "key-2", /no key with this key ID/
    assert_equal 2, @fetches
  end

  def test_unknown_kid_on_the_first_fetch_does_not_fetch_twice
    assert_unavailable "key-2", /no key with this key ID/
    assert_equal 1, @fetches
  end

  def test_unknown_kid_right_after_a_ttl_refresh_does_not_fetch_twice
    @jwks.keys_for("key-1")
    @now += TTL

    assert_unavailable "key-2", /no key with this key ID/
    assert_equal 2, @fetches
  end

  def test_unknown_kids_refetch_once_per_interval
    @jwks.keys_for("key-1")

    100.times { |index| assert_unavailable "random-#{index}", /key set/ }
    assert_equal 2, @fetches

    @now += INTERVAL - 1
    assert_unavailable "random-late", /not fetched again/
    assert_equal 2, @fetches

    @now += 1
    assert_unavailable "random-later", /no key with this key ID/
    assert_equal 3, @fetches

    100.times { |index| assert_unavailable "random-again-#{index}", /not fetched again/ }
    assert_equal 3, @fetches
  end

  def test_refetch_that_finds_the_key_also_starts_the_interval
    @jwks.keys_for("key-1")
    rotate("key-2")
    @jwks.keys_for("key-2")

    100.times { |index| assert_unavailable "random-#{index}", /not fetched again/ }
    assert_equal 2, @fetches
  end

  def test_known_kid_is_served_while_refetching_is_held_off
    @jwks.keys_for("key-1")
    assert_unavailable "key-2", /no key with this key ID/

    assert_equal ["key-1"], kids("key-1")
    assert_equal 2, @fetches
  end

  def test_key_rotated_in_during_the_interval_is_found_afterwards
    @jwks.keys_for("key-1")
    assert_unavailable "key-2", /no key with this key ID/
    rotate("key-2")

    assert_unavailable "key-2", /not fetched again/
    @now += INTERVAL
    assert_equal ["key-2"], kids("key-2")
    assert_equal 3, @fetches
  end

  # The failure's message may quote what the provider answered.
  def test_fetch_failure_raises_naming_only_its_class
    [IOError.new("connection reset"), Timeout::Error.new("execution expired"), SocketError.new("getaddrinfo"),
     JSON::ParserError.new("unexpected token at 'response body'"), RuntimeError.new("answered 503: response body"),
     SnucseId::Error.new("key set endpoint answered 503: response body")].each do |failure|
      @failure = failure
      @now += INTERVAL

      error = assert_unavailable("key-1", /\Athe key set could not be fetched \(#{Regexp.escape(failure.class.name)}\)\z/)
      refute_same failure, error
      assert_nil error.cause
      refute_includes error.full_message(highlight: false), failure.message
    end
  end

  def test_failed_fetch_is_not_repeated_within_the_interval
    @failure = IOError.new("connection reset")

    assert_unavailable "key-1", /could not be fetched/
    100.times { assert_unavailable "key-1", /not fetched again/ }
    assert_equal 1, @fetches

    @failure = nil
    @now += INTERVAL - 1
    assert_unavailable "key-1", /not fetched again/
    assert_equal 1, @fetches

    @now += 1
    assert_equal ["key-1"], kids("key-1")
    assert_equal 2, @fetches
  end

  def test_expired_key_set_is_not_served_when_the_refresh_fails
    @jwks.keys_for("key-1")
    @now += TTL
    @failure = IOError.new("connection reset")

    assert_unavailable "key-1", /could not be fetched/
    assert_unavailable "key-1", /not fetched again/
    assert_equal 2, @fetches

    @failure = nil
    @now += INTERVAL
    assert_equal ["key-1"], kids("key-1")
    assert_equal 3, @fetches
  end

  def test_failed_refetch_keeps_the_cached_key_set
    @jwks.keys_for("key-1")
    @failure = IOError.new("connection reset")

    assert_unavailable "key-2", /could not be fetched/
    assert_equal ["key-1"], kids("key-1")
    assert_equal 2, @fetches
  end

  def test_malformed_key_sets_raise
    [nil, "", "junk", 1, true, [], [jwk(@key, "key-1")], {}, { "keys" => nil }, { "keys" => {} },
     { "keys" => "key-1" }, { "keys" => jwk(@key, "key-1") }, { "key" => [jwk(@key, "key-1")] }].each do |set|
      @set = set
      @now += INTERVAL

      assert_unavailable "key-1", /malformed/
    end
  end

  def test_key_set_that_cannot_be_read_raises
    name = Object.new
    name.define_singleton_method(:to_s) { raise TypeError, "no name" }
    @set = { name => [jwk(@key, "key-1")] }

    error = assert_unavailable("key-1", /\Athe key set could not be read \(TypeError\)\z/)
    assert_nil error.cause
    assert_unavailable "key-1", /not fetched again/
  end

  def test_malformed_key_set_is_not_fetched_again_within_the_interval
    @set = { "keys" => nil }

    assert_unavailable "key-1", /malformed/
    assert_unavailable "key-1", /not fetched again/
    assert_equal 1, @fetches
  end

  def test_malformed_refresh_does_not_replace_the_cached_key_set
    @jwks.keys_for("key-1")
    good = @set
    @set = { "keys" => nil }

    assert_unavailable "key-2", /malformed/
    assert_equal ["key-1"], kids("key-1")

    @set = good
    @now += TTL
    assert_equal ["key-1"], kids("key-1")
  end

  def test_unusable_entries_are_skipped
    good = jwk(@key, "key-1")
    unusable = {
      "no-kid" => good.except("kid"),
      "blank-kid" => good.merge("kid" => ""),
      "numeric-kid" => good.merge("kid" => 7),
      "no-kty" => good.merge("kid" => "no-kty").except("kty"),
      "okp" => { "kty" => "OKP", "crv" => "Ed25519", "kid" => "okp", "x" => good["x"] },
      "unknown-curve" => good.merge("kid" => "unknown-curve", "crv" => "P-999"),
      "no-x" => good.merge("kid" => "no-x").except("x"),
      "numeric-x" => good.merge("kid" => "numeric-x", "x" => 5),
      "off-curve" => good.merge("kid" => "off-curve", "y" => good["x"]),
      "short-point" => good.merge("kid" => "short-point", "x" => b64("\1" * 16)),
      "bad-base64" => good.merge("kid" => "bad-base64", "x" => "*" * 43)
    }
    unreadable = Object.new
    unreadable.define_singleton_method(:to_s) { raise TypeError, "no name" }
    @set = { "keys" => [nil, "key-1", 1, [], { unreadable => "EC" }, *unusable.values, good] }

    assert_equal ["key-1"], kids("key-1")
    @now += INTERVAL
    generated = JWT::JWK.new(good.except("kid"))[:kid]
    (unusable.keys + ["7", "", generated]).each do |kid|
      assert_raises(SnucseId::Error, kid) { @jwks.keys_for(kid) }
    end
  end

  def test_empty_key_set_has_no_keys
    @set = { "keys" => [] }

    assert_unavailable "key-1", /no key with this key ID/
    assert_equal 1, @fetches
  end

  # Keys of different types may share a key ID (RFC 7517 4.5).
  def test_every_entry_published_under_a_key_id_is_returned_in_order
    other = OpenSSL::PKey::EC.generate("prime256v1")
    rsa = OpenSSL::PKey::RSA.generate(2048)
    rsa_entry = JWT::JWK.new(rsa, kid: "key-1").export.transform_keys(&:to_s)
    @set = { "keys" => [rsa_entry, jwk(@key, "key-1", "use" => "enc"), jwk(other, "key-2"), jwk(other, "key-1")] }

    found = @jwks.keys_for("key-1")

    assert_equal [JWT::JWK::RSA, JWT::JWK::EC, JWT::JWK::EC], found.map(&:class)
    assert_equal [rsa.public_to_der, @key.public_to_der, other.public_to_der], found.map { |key| key.verify_key.public_to_der }
    assert_equal ["enc", "sig"], found.last(2).map { |key| key[:use] }
    assert_equal [other.public_to_der], @jwks.keys_for("key-2").map { |key| key.verify_key.public_to_der }
    assert_equal 1, @fetches
  end

  def private_jwk(key, kid)
    jwk(key, kid, "d" => b64(key.private_key.to_s(2).rjust(32, "\0")))
  end

  # The key pair is void wherever its public half is published.
  def test_key_set_holding_private_key_material_raises
    other = OpenSSL::PKey::EC.generate("prime256v1")
    rsa = JWT::JWK.new(OpenSSL::PKey::RSA.generate(2048), kid: "rsa").export(include_private: true).transform_keys(&:to_s)
    good = jwk(@key, "key-1")
    leaks = [
      [private_jwk(@key, "key-1")],
      [good, private_jwk(@key, "key-1")],
      [private_jwk(@key, "key-2"), good],
      [good, private_jwk(@key, nil)],
      [good, private_jwk(other, "key-2")],
      [good, rsa],
      [good, { "kty" => "oct", "kid" => "secret", "k" => b64("a shared secret") }]
    ]

    leaks.each do |entries|
      @set = { "keys" => entries }
      @now += INTERVAL

      assert_unavailable "key-1", /private key material/
    end
  end

  def test_key_set_holding_private_key_material_is_not_fetched_again_within_the_interval
    @set = { "keys" => [jwk(@key, "key-1"), private_jwk(@key, "key-2")] }

    assert_unavailable "key-1", /private key material/
    assert_unavailable "key-1", /not fetched again/
    assert_equal 1, @fetches
  end

  def test_refresh_holding_private_key_material_ends_the_cached_key_set_with_its_ttl
    assert_equal ["key-1"], kids("key-1")
    @set = { "keys" => [private_jwk(@key, "key-1")] }

    assert_unavailable "key-2", /private key material/
    assert_equal ["key-1"], kids("key-1")

    @now += TTL
    assert_unavailable "key-1", /private key material/
  end

  # An exception the caller is handling must not ride along as the cause, not
  # even behind the error of a fetch that failed meanwhile.
  def test_refusals_carry_no_cause
    errors = []

    begin
      raise IOError, "in flight"
    rescue IOError
      errors << assert_unavailable(nil, /key ID is missing/)
      errors << assert_unavailable("key-2", /no key with this key ID/)
      errors << assert_unavailable("key-3", /no key with this key ID/)
      errors << assert_unavailable("key-4", /not fetched again/)
      @now += INTERVAL
      @set = { "keys" => nil }
      errors << assert_unavailable("key-5", /malformed/)
      @now += INTERVAL
      @set = { "keys" => [private_jwk(@key, "key-1")] }
      errors << assert_unavailable("key-6", /private key material/)
      @now += INTERVAL
      @failure = Timeout::Error.new("execution expired")
      errors << assert_unavailable("key-7", /could not be fetched/)
      refute_nil @failure.cause
    end

    assert_equal [nil] * 7, errors.map(&:cause)
    errors.each { |error| refute_includes error.full_message(highlight: false), "in flight" }
  end

  def test_key_set_with_symbol_names_is_read
    @set = { keys: [jwk(@key, "key-1").transform_keys(&:to_sym)] }

    assert_equal ["key-1"], kids("key-1")
  end

  def test_blank_kid_raises_without_fetching
    [nil, "", 1, :"key-1", ["key-1"]].each do |kid|
      assert_unavailable kid, /key ID is missing/
    end
    assert_equal 0, @fetches
  end

  def test_concurrent_lookups_share_one_fetch
    started = Queue.new
    set = @set
    jwks = SnucseId::Jwks.new(fetch: lambda {
      started << true
      sleep 0.05
      set
    })

    found = Array.new(8) { Thread.new { jwks.keys_for("key-1").map { |key| key[:kid] } } }.map(&:value)

    assert_equal [["key-1"]] * 8, found
    assert_equal 1, started.size
  end

  def test_concurrent_lookups_share_one_failed_fetch
    started = Queue.new
    jwks = SnucseId::Jwks.new(fetch: lambda {
      started << true
      sleep 0.05
      raise IOError, "connection reset"
    })

    outcomes = Array.new(8) do
      Thread.new do
        jwks.keys_for("key-1")
      rescue SnucseId::Error => e
        e.class
      end
    end.map(&:value)

    assert_equal [SnucseId::Error] * 8, outcomes
    assert_equal 1, started.size
  end
end
