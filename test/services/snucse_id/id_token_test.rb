require "minitest/autorun"
require "json"
require "openssl"
require "jwt"
# The namespace file goes first, as the autoloader loads it: a Rails boot later
# in the same process keeps a namespace it finds defined and skips that file.
require_relative "../../../app/services/snucse_id"
require_relative "../../../app/services/snucse_id/jwks"
require_relative "../../../app/services/snucse_id/id_token"

class SnucseIdTokenTest < Minitest::Test
  ISSUER = "https://id.snucse.org/o".freeze
  CLIENT_ID = "snucse".freeze
  NONCE = "n-0S6_WzA2Mj-4cCmmQyB1yV9kq0d9aXbLKzOnA8M1A".freeze
  KID = "key-1".freeze
  NOW = Time.at(1_795_000_000)

  # Hands out fixed keys whatever the key ID, to present keys a key set
  # lookup would never return for that ID.
  class StaticKeys
    def initialize(*keys)
      @keys = keys
    end

    def keys_for(_kid)
      @keys
    end
  end

  def setup
    @key = ec_key
    @published = [jwk(@key)]
    @fetches = 0
    @jwks = SnucseId::Jwks.new(fetch: -> { @fetches += 1; { "keys" => @published } })
  end

  def ec_key(curve = "prime256v1")
    OpenSSL::PKey::EC.generate(curve)
  end

  def b64(bytes)
    [bytes].pack("m0").tr("+/", "-_").delete("=")
  end

  # The public JWK as a parsed key set document would hold it.
  def jwk(key, members = {})
    point = key.public_key.to_octet_string(:uncompressed)
    size = (point.bytesize - 1) / 2
    {
      "kty" => "EC", "crv" => "P-256", "kid" => KID, "use" => "sig", "alg" => "ES256",
      "x" => b64(point[1, size]), "y" => b64(point[1 + size, size])
    }.merge(members).compact
  end

  def header(overrides = {})
    { "alg" => "ES256", "typ" => "JWT", "kid" => KID }.merge(overrides)
  end

  def claims(overrides = {})
    {
      "iss" => ISSUER, "aud" => CLIENT_ID, "sub" => "4242", "username" => "gildong",
      "name" => "Hong Gildong", "student_id" => "2020-12345", "email" => "gildong@snu.ac.kr",
      "groups" => ["major"], "nonce" => NONCE, "iat" => NOW.to_i - 5, "exp" => NOW.to_i + 3600
    }.merge(overrides)
  end

  # JWS ES256 signature: R and S as two 32-byte big-endian integers.
  def es256(key, input, bytes = 32)
    OpenSSL::ASN1.decode(key.sign("SHA256", input)).value.map { |n| n.value.to_s(2).rjust(bytes, "\0") }.join
  end

  def signing_input(header, payload)
    [header, payload].map { |part| b64(part.is_a?(String) ? part : JSON.generate(part)) }.join(".")
  end

  # header and payload are hashes, or strings to place exact JSON text.
  def token(payload: claims, header: self.header, key: @key)
    input = signing_input(header, payload)
    "#{input}.#{b64(es256(key, input))}"
  end

  def verify(raw, **overrides)
    arguments = { jwks: @jwks, issuer: ISSUER, client_id: CLIENT_ID, nonce: NONCE, now: NOW }.merge(overrides)
    SnucseId::IdToken.verify(raw, **arguments)
  end

  def assert_refused(raw, reason, **overrides)
    error = assert_raises(SnucseId::Error) { verify(raw, **overrides) }
    assert_match reason, error.message
    error
  end

  def test_valid_token_returns_claims
    result = verify(token)

    assert_equal claims, result
    assert_equal "4242", result["sub"]
    assert_equal "gildong", result["username"]
    assert(result.keys.all? { |key| key.is_a?(String) })
  end

  def test_default_clock_is_the_current_time
    current = Time.now.to_i

    assert_equal "gildong", SnucseId::IdToken.verify(
      token(payload: claims("iat" => current, "exp" => current + 300)),
      jwks: @jwks, issuer: ISSUER, client_id: CLIENT_ID, nonce: NONCE
    )["username"]
    assert_raises(SnucseId::Error) do
      SnucseId::IdToken.verify(
        token(payload: claims("iat" => current - 600, "exp" => current - 300)),
        jwks: @jwks, issuer: ISSUER, client_id: CLIENT_ID, nonce: NONCE
      )
    end
  end

  def test_wrong_issuer_raises
    [
      "https://evil.example/o", "#{ISSUER}/", ISSUER.upcase, "https://id.snucse.org", [ISSUER], 1, nil
    ].each do |issuer|
      assert_refused token(payload: claims("iss" => issuer)), /issuer/
    end
    assert_refused token(payload: claims.except("iss")), /issuer/
  end

  def test_wrong_audience_raises
    [
      "other", "snucse2", "SNUCSE", %w[other another], [], [nil], ["snucse", 1], { "snucse" => true }, 1, nil
    ].each do |audience|
      assert_refused token(payload: claims("aud" => audience)), /audience/
    end
    assert_refused token(payload: claims.except("aud")), /audience/
  end

  def test_audience_array_holding_only_the_client_is_accepted
    assert_equal ["snucse"], verify(token(payload: claims("aud" => ["snucse"])))["aud"]
  end

  def test_additional_audience_raises_whatever_the_authorized_party
    [%w[snucse other], %w[other snucse], %w[snucse snucse], %w[snucse snucse other], ["snucse", ""]].each do |several|
      assert_refused token(payload: claims("aud" => several)), /audience/
      assert_refused token(payload: claims("aud" => several, "azp" => "snucse")), /audience/
      assert_refused token(payload: claims("aud" => several, "azp" => "other")), /audience/
    end
  end

  def test_foreign_azp_raises
    ["other", "SNUCSE", "", ["snucse"], 1, nil].each do |party|
      assert_refused token(payload: claims("azp" => party)), /authorized party/
      assert_refused token(payload: claims("aud" => ["snucse"], "azp" => party)), /authorized party/
    end
  end

  def test_own_azp_is_accepted
    assert_equal "snucse", verify(token(payload: claims("azp" => "snucse")))["azp"]
    assert_equal "snucse", verify(token(payload: claims("aud" => ["snucse"], "azp" => "snucse")))["azp"]
  end

  def test_expired_raises
    assert_refused token(payload: claims("exp" => NOW.to_i - 1)), /expir/
    assert_refused token(payload: claims("exp" => NOW.to_i)), /expir/
    assert_refused token(payload: claims("exp" => NOW.to_i + 1)), /expir/, now: NOW + 1
    assert_equal NOW.to_i + 1, verify(token(payload: claims("exp" => NOW.to_i + 1)))["exp"]
  end

  def test_expiry_is_compared_within_the_second
    second = NOW.to_i
    half_past = Time.at(second + Rational(1, 2))

    assert_refused token(payload: claims("exp" => second)), /expir/, now: half_past
    assert_refused token(payload: claims("exp" => second + 0.25)), /expir/, now: half_past
    assert_refused token(payload: claims("exp" => second + 0.5)), /expir/, now: half_past
    assert_equal second + 0.75, verify(token(payload: claims("exp" => second + 0.75)), now: half_past)["exp"]
    assert_equal second + 1, verify(token(payload: claims("exp" => second + 1)), now: half_past)["exp"]
    assert_equal second + 0.5, verify(token(payload: claims("exp" => second + 0.5)))["exp"]
  end

  def test_expiry_must_be_a_finite_number
    [(NOW.to_i + 3600).to_s, true, nil, [NOW.to_i + 3600], {}].each do |expiry|
      assert_refused token(payload: claims("exp" => expiry)), /expir/
    end
    assert_refused token(payload: claims.except("exp")), /expir/
    assert_refused token(payload: JSON.generate(claims.except("exp")).sub(/\}\z/, ',"exp":1e999}')), /expir/
  end

  def test_iat_in_future_raises
    assert_refused token(payload: claims("iat" => NOW.to_i + 61)), /issued in the future/
    assert_refused token(payload: claims("iat" => NOW.to_i + 86_400)), /issued in the future/
    assert_equal NOW.to_i + 60, verify(token(payload: claims("iat" => NOW.to_i + 60)))["iat"]
  end

  def test_iat_is_compared_within_the_second
    second = NOW.to_i
    half_past = Time.at(second + Rational(1, 2))

    assert_refused token(payload: claims("iat" => second + 60.5)), /issued in the future/
    assert_refused token(payload: claims("iat" => second + 60.75)), /issued in the future/, now: half_past
    assert_equal second + 60.5, verify(token(payload: claims("iat" => second + 60.5)), now: half_past)["iat"]
    assert_refused token(payload: claims("iat" => second - 660)), /issued too long ago/, now: half_past
    assert_equal second - 659.5, verify(token(payload: claims("iat" => second - 659.5)), now: half_past)["iat"]
  end

  # A login lasts at most ten minutes, and the provider's clock may be a minute off.
  def test_iat_too_long_ago_raises
    assert_equal NOW.to_i - 660, verify(token(payload: claims("iat" => NOW.to_i - 660)))["iat"]
    [NOW.to_i - 661, NOW.to_i - 3600, 0, -1, -10**400].each do |issued|
      assert_refused token(payload: claims("iat" => issued)), /issued too long ago/
    end
  end

  def test_iat_after_exp_raises
    soon = NOW.to_i + 30

    assert_refused token(payload: claims("iat" => soon, "exp" => soon - 1)), /expires before it was issued/
    assert_refused token(payload: claims("iat" => soon, "exp" => soon - 0.5)), /expires before it was issued/
    assert_refused token(payload: claims("iat" => NOW.to_i + 60, "exp" => NOW.to_i + 1)), /expires before it was issued/
    assert_equal soon, verify(token(payload: claims("iat" => soon, "exp" => soon)))["exp"]
  end

  def test_iat_must_be_a_finite_number
    [(NOW.to_i - 5).to_s, true, nil, []].each do |issued|
      assert_refused token(payload: claims("iat" => issued)), /issued in the future/
    end
    assert_refused token(payload: claims.except("iat")), /issued in the future/
    assert_refused token(payload: JSON.generate(claims.except("iat")).sub(/\}\z/, ',"iat":-1e999}')), /issued in the future/
  end

  def test_nbf_in_future_raises
    assert_refused token(payload: claims("nbf" => NOW.to_i + 61)), /not valid yet/
    ["0", true, nil, []].each do |not_before|
      assert_refused token(payload: claims("nbf" => not_before)), /not valid yet/
    end
    assert_equal NOW.to_i + 60, verify(token(payload: claims("nbf" => NOW.to_i + 60)))["nbf"]
    assert_equal NOW.to_i - 5, verify(token(payload: claims("nbf" => NOW.to_i - 5)))["nbf"]
  end

  def test_nonce_mismatch_raises
    assert_refused token, /nonce/, nonce: "another-nonce"
    assert_refused token(payload: claims("nonce" => "#{NONCE}x")), /nonce/
    assert_refused token(payload: claims("nonce" => NONCE[0..-2])), /nonce/
    assert_refused token(payload: claims("nonce" => NONCE.swapcase)), /nonce/
  end

  def test_missing_nonce_raises
    ["", [NONCE], 1, true, nil].each do |nonce|
      assert_refused token(payload: claims("nonce" => nonce)), /nonce/
    end
    assert_refused token(payload: claims.except("nonce")), /nonce/
  end

  def test_blank_expected_values_are_a_caller_error
    nonceless = token(payload: claims.except("nonce"))

    [nil, "", 1, [NONCE]].each do |blank|
      assert_raises(ArgumentError) { verify(nonceless, nonce: blank) }
      assert_raises(ArgumentError) { verify(token(payload: claims("nonce" => "")), nonce: blank) }
      assert_raises(ArgumentError) { verify(token(payload: claims.except("iss")), issuer: blank) }
      assert_raises(ArgumentError) { verify(token(payload: claims.except("aud")), client_id: blank) }
    end
  end

  # nil.to_f is 0.0, at which no token has expired.
  def test_clock_that_is_not_a_time_is_a_caller_error
    [nil, 0, NOW.to_i, NOW.to_f, NOW.to_s, false].each do |clock|
      assert_raises(ArgumentError) { verify(token, now: clock) }
    end
  end

  # Timing cannot be asserted, so the test pins the primitive: both nonces go
  # through OpenSSL.secure_compare.
  def test_nonce_is_compared_in_constant_time
    compared = []
    original = OpenSSL.method(:secure_compare)
    openssl = OpenSSL.singleton_class
    openssl.send(:remove_method, :secure_compare)
    openssl.send(:define_method, :secure_compare) do |left, right|
      compared << [left, right]
      original.call(left, right)
    end

    begin
      verify(token)
      assert_refused token(payload: claims("nonce" => "another-nonce")), /nonce/
    ensure
      openssl.send(:remove_method, :secure_compare)
      openssl.send(:define_method, :secure_compare, original)
    end

    assert_equal [[NONCE, NONCE], ["another-nonce", NONCE].sort], compared.map(&:sort)
    assert OpenSSL.secure_compare(NONCE, NONCE.dup)
  end

  def test_alg_none_raises
    input = signing_input(header("alg" => "none"), claims)

    assert_refused "#{input}.", /three base64url segments/
    %w[none None NONE nOnE].each do |algorithm|
      assert_refused token(header: header("alg" => algorithm)), /algorithm/
    end
  end

  def test_hs256_raises
    input = signing_input(header("alg" => "HS256"), claims)
    point = @key.public_key.to_octet_string(:uncompressed)
    secrets = [@key.public_to_pem, @key.public_to_der, point, point[1, 32], JSON.generate(jwk(@key)), ""]

    secrets.each do |secret|
      assert_refused "#{input}.#{b64(OpenSSL::HMAC.digest('SHA256', secret, input))}", /algorithm/
    end
  end

  def test_rs256_raises
    rsa = OpenSSL::PKey::RSA.generate(2048)
    input = signing_input(header("alg" => "RS256"), claims)

    assert_refused "#{input}.#{b64(rsa.sign('SHA256', input))}", /algorithm/
  end

  def test_algorithm_is_fixed_whatever_the_header_says
    ["es256", "Es256", "ES256 ", "ES256K", "ES384", "ES512", "PS256", "EdDSA", "", ["ES256"], 256, nil].each do |algorithm|
      assert_refused token(header: header("alg" => algorithm)), /algorithm/
    end
    assert_refused token(header: header.except("alg")), /algorithm/
  end

  def test_symmetric_signature_under_an_es256_header_raises
    input = signing_input(header, claims)

    [@key.public_to_pem, @key.public_to_der].each do |secret|
      assert_refused "#{input}.#{b64(OpenSSL::HMAC.digest('SHA512', secret, input))}", /signature/
      assert_refused "#{input}.#{b64(OpenSSL::HMAC.digest('SHA256', secret, input))}", /signature/
    end
  end

  def test_tampered_payload_raises
    encoded_header, _, signature = token.split(".")
    forged = b64(JSON.generate(claims("sub" => "1", "username" => "admin")))

    assert_refused [encoded_header, forged, signature].join("."), /signature/
  end

  def test_tampered_header_raises
    _, encoded_payload, signature = token.split(".")
    forged = b64(JSON.generate(header("typ" => "at+jwt")))

    assert_refused [forged, encoded_payload, signature].join("."), /signature/
  end

  def test_tampered_signature_raises
    encoded_header, encoded_payload, signature = token.split(".")
    bytes = signature.tr("-_", "+/").then { |text| "#{text}==".unpack1("m") }
    flipped = bytes.dup.tap { |copy| copy.setbyte(40, copy.getbyte(40) ^ 1) }

    assert_refused [encoded_header, encoded_payload, b64(flipped)].join("."), /signature/
    assert_refused [encoded_header, encoded_payload, b64("\0" * 64)].join("."), /signature/
    assert_refused [encoded_header, encoded_payload, b64(bytes[32, 32] + bytes[0, 32])].join("."), /signature/
  end

  def test_signature_from_another_key_raises
    assert_refused token(key: ec_key), /signature/
  end

  def test_signature_must_be_two_32_byte_integers
    input = signing_input(header, claims)
    raw = es256(@key, input)

    assert_equal "gildong", verify("#{input}.#{b64(raw)}")["username"]
    assert_refused "#{input}.#{b64(@key.sign('SHA256', input))}", /signature/
    assert_refused "#{input}.#{b64("#{raw}\0")}", /signature/
    assert_refused "#{input}.#{b64("#{raw[0, 32]}\0#{raw[32, 32]}")}", /signature/
    assert_refused "#{input}.#{b64(raw[0, 63])}", /signature/
    assert_refused "#{input}.#{b64(raw[0, 32])}", /signature/
  end

  def test_key_embedded_in_the_header_is_ignored
    attacker = ec_key
    embedded = header("jwk" => jwk(attacker), "jku" => "https://evil.example/jwks", "x5u" => "https://evil.example/cert")

    assert_refused token(header: embedded, key: attacker), /signature/
    assert_equal 1, @fetches
  end

  def test_critical_header_parameters_raise
    [["exp"], ["b64"], [], "exp", nil].each do |critical|
      assert_refused token(header: header("crit" => critical)), /critical/
    end
  end

  def test_missing_kid_raises
    ["", 1, [KID], true, nil].each do |kid|
      assert_refused token(header: header("kid" => kid)), /key ID/
    end
    assert_refused token(header: header.except("kid")), /key ID/
    assert_equal 0, @fetches
  end

  def test_key_set_is_not_asked_before_the_header_passes
    asked = []
    keys = Object.new
    keys.define_singleton_method(:keys_for) { |kid| asked << kid }

    assert_refused token(header: header.except("kid")), /names no key ID/, jwks: keys
    assert_refused token(header: header("kid" => "")), /names no key ID/, jwks: keys
    assert_refused token(header: header("alg" => "HS256")), /algorithm/, jwks: keys
    assert_refused token(header: header("crit" => ["exp"])), /critical/, jwks: keys
    assert_empty asked
  end

  def test_malformed_tokens_raise
    valid = token
    encoded_header, encoded_payload, signature = valid.split(".")

    [
      nil, 1, :token, [valid], "", "junk", ".", "..", "a.b", "#{encoded_header}.#{encoded_payload}",
      "#{valid}.", ".#{valid}", "#{valid}.#{signature}", "#{encoded_header}..#{signature}",
      ".#{encoded_payload}.#{signature}", "#{valid}\n", "\n#{valid}", " #{valid}", "#{valid} ", "#{valid}=", "#{valid}==",
      "#{encoded_header}=.#{encoded_payload}.#{signature}", "#{encoded_header}.#{encoded_payload}=.#{signature}",
      valid.tr("-_", "+/").sub(/\z/, "+"), "#{encoded_header}.#{encoded_payload}.#{signature}\0",
      "#{encoded_header}\xFF.#{encoded_payload}.#{signature}", "Bearer #{valid}",
      [encoded_header, encoded_payload, signature, signature, signature].join(".")
    ].each do |raw|
      assert_refused raw, /three base64url segments/
    end
  end

  # A correctly signed token of exactly the given size.
  def token_of(bytes)
    ["JWT", "JWT ", "JWT  "].each do |type|
      head = header("typ" => type)
      room = bytes - token(payload: claims("pad" => ""), header: head).bytesize
      (room * 3 / 4 - 4..room * 3 / 4 + 4).each do |length|
        next if length.negative?

        candidate = token(payload: claims("pad" => "p" * length), header: head)
        return candidate if candidate.bytesize == bytes
      end
    end
    flunk "no token of #{bytes} bytes"
  end

  def test_oversized_token_raises
    limit = SnucseId::IdToken::MAX_BYTES

    assert_equal 16_384, limit
    assert_equal "gildong", verify(token_of(limit))["username"]
    assert_equal 1, @fetches

    assert_refused token_of(limit + 1), /larger than 16384 bytes/
    assert_refused token_of(limit * 2), /larger than 16384 bytes/
    assert_refused "a" * (limit + 1), /larger than 16384 bytes/
    assert_refused "#{'a' * limit}.b.c", /larger than 16384 bytes/
    assert_refused "a" * limit, /three base64url segments/
  end

  def test_oversized_token_is_refused_before_the_key_set_is_asked
    assert_refused token_of(SnucseId::IdToken::MAX_BYTES + 1), /larger than/
    assert_equal 0, @fetches
  end

  def test_segments_that_are_not_canonical_base64url_raise
    encoded_header, encoded_payload, signature = token.split(".")

    assert_refused ["#{encoded_header}A", encoded_payload, signature].join("."), /header/
    assert_refused [encoded_header, "#{encoded_payload}A", signature].join("."), /signature/
    assert_refused [encoded_header, encoded_payload, "#{signature}A"].join("."), /signature/
  end

  # The last character of a segment may carry bits that no byte uses; they must be zero.
  def test_segments_with_stray_trailing_bits_raise
    alphabet = [*"A".."Z", *"a".."z", *"0".."9", "-", "_"]
    sloppy = ->(segment) { segment[0..-2] + alphabet[alphabet.index(segment[-1]) | 1] }
    encoded_header, encoded_payload, signature = token.split(".")

    refute_equal 0, JSON.generate(header).bytesize % 3
    refute_equal encoded_header, sloppy.call(encoded_header)
    refute_equal signature, sloppy.call(signature)
    assert_refused [sloppy.call(encoded_header), encoded_payload, signature].join("."), /header/
    assert_refused [encoded_header, encoded_payload, sloppy.call(signature)].join("."), /signature/
  end

  def test_header_that_is_not_a_json_object_raises
    ['["ES256"]', '"ES256"', "1", "null", "{", "junk", "{\"alg\":\"ES256\",\"kid\":\"#{KID}\"} x",
     "{\"alg\":\"ES256\",\"kid\":\"\xFF\"}".b].each do |text|
      assert_refused token(header: text), /header/
    end
  end

  def test_duplicate_header_members_raise
    assert_refused token(header: "{\"alg\":\"none\",\"alg\":\"ES256\",\"kid\":\"#{KID}\"}"), /header/
    assert_refused token(header: "{\"alg\":\"ES256\",\"kid\":\"other\",\"kid\":\"#{KID}\"}"), /header/
    assert_refused token(header: "{\"alg\":\"ES256\",\"\\u0061lg\":\"none\",\"kid\":\"#{KID}\"}"), /header/
  end

  def test_payload_that_is_not_a_json_object_raises
    body = JSON.generate(claims)

    ["[#{body}]", JSON.generate(body), "1", "null", "true", "{", "junk", "#{body} x", "#{body}#{body}",
     body.b.sub("gildong".b, "gil\xFFdong".b)].each do |text|
      assert_refused token(payload: text), /payload/
    end
  end

  def test_duplicate_claims_raise
    body = JSON.generate(claims)

    assert_refused token(payload: body.sub(/\}\z/, ',"sub":"1"}')), /payload/
    assert_refused token(payload: body.sub(/\A\{/, '{"username":"admin",')), /payload/
  end

  def test_missing_username_raises
    ["", " ", "\t\n", 1, ["gildong"], { "value" => "gildong" }, true, nil].each do |username|
      assert_refused token(payload: claims("username" => username)), /username/
    end
    assert_refused token(payload: claims.except("username")), /username/
  end

  def test_missing_sub_raises
    ["", " ", 4242, ["4242"], true, nil].each do |subject|
      assert_refused token(payload: claims("sub" => subject)), /sub/
    end
    assert_refused token(payload: claims.except("sub")), /sub/
  end

  def test_key_must_carry_the_key_id_of_the_token
    keys = StaticKeys.new(JWT::JWK.new(jwk(@key, "kid" => "key-2")))

    assert_refused token, /signing key/, jwks: keys
  end

  def test_key_stated_for_another_use_or_algorithm_raises
    [{ "use" => "enc" }, { "use" => "SIG" }, { "use" => "" }, { "alg" => "ES384" }, { "alg" => "ECDH-ES" },
     { "alg" => "HS256" }, { "alg" => "es256" }, { "alg" => "none" }].each do |members|
      assert_refused token, /signing key/, jwks: StaticKeys.new(JWT::JWK.new(jwk(@key, members)))
    end
  end

  def test_key_that_states_neither_use_nor_algorithm_is_accepted
    keys = StaticKeys.new(JWT::JWK.new(jwk(@key, "use" => nil, "alg" => nil)))

    assert_equal "gildong", verify(token, jwks: keys)["username"]
  end

  # A provider may publish the key_ops of its private key with the public key.
  def test_key_published_with_sign_only_key_ops_is_accepted
    @published = [jwk(@key, "key_ops" => ["sign"])]

    assert_equal "gildong", verify(token)["username"]
  end

  def test_key_that_cannot_be_built_raises
    off_curve = JWT::JWK.new(jwk(@key, "y" => jwk(@key)["x"]))

    assert_raises(JWT::JWKError) { off_curve.verify_key }
    assert_refused token, /signing key/, jwks: StaticKeys.new(off_curve)
  end

  def test_key_on_another_curve_raises
    other = ec_key("secp384r1")
    input = signing_input(header, claims)
    signed = "#{input}.#{b64(es256(other, input, 48))}"
    keys = StaticKeys.new(JWT::JWK.new(jwk(other, "crv" => "P-384", "alg" => nil)))

    assert_refused signed, /signing key/, jwks: keys
    assert_refused token, /signing key/, jwks: keys
  end

  def test_key_of_another_type_raises
    rsa = OpenSSL::PKey::RSA.generate(2048)
    secret = @key.public_to_pem
    input = signing_input(header, claims)
    candidates = [
      [JWT::JWK.new(rsa, kid: KID, use: "sig"), "#{input}.#{b64(rsa.sign('SHA256', input))}"],
      [JWT::JWK.new(secret, kid: KID), "#{input}.#{b64(OpenSSL::HMAC.digest('SHA512', secret, input))}"],
      [@key, token],
      [jwk(@key), token],
      [nil, token]
    ]

    candidates.each do |key, raw|
      assert_refused raw, /signing key/, jwks: StaticKeys.new(key)
    end
  end

  def test_key_that_only_looks_like_an_ec_jwk_raises
    public_key = JWT::JWK.new(jwk(@key)).verify_key
    lookalike = Struct.new(:members, :verify_key) do
      def [](name)
        members[name]
      end
    end.new({ kid: KID, crv: "P-256", use: "sig", alg: "ES256" }, public_key)

    assert_equal "gildong", verify(token, jwks: StaticKeys.new(JWT::JWK.new(jwk(@key))))["username"]
    assert_refused token, /signing key/, jwks: StaticKeys.new(lookalike)
  end

  # Keys of different types may share a key ID (RFC 7517 4.5).
  def test_other_keys_published_first_under_the_key_id_are_passed_over
    rsa = JWT::JWK.new(OpenSSL::PKey::RSA.generate(2048), kid: KID, use: "sig").export.transform_keys(&:to_s)
    signing = jwk(@key)
    others = [
      [rsa], [jwk(@key, "use" => "enc", "alg" => "ECDH-ES")], [jwk(ec_key("secp384r1"), "crv" => "P-384", "alg" => "ES384")],
      [rsa, jwk(@key, "use" => "enc", "alg" => nil), jwk(@key, "alg" => "ES384")]
    ]

    others.each do |before|
      published = before + [signing]
      keys = SnucseId::Jwks.new(fetch: -> { { "keys" => published } })

      assert_equal "gildong", verify(token, jwks: keys)["username"]
    end
  end

  def test_only_other_keys_published_under_the_key_id_raises
    rsa = JWT::JWK.new(OpenSSL::PKey::RSA.generate(2048), kid: KID, use: "sig").export.transform_keys(&:to_s)
    @published = [rsa, jwk(@key, "use" => "enc")]

    assert_refused token, /signing key/
  end

  def test_first_fitting_key_published_under_the_key_id_is_the_one_used
    second = ec_key
    @published = [jwk(@key), jwk(second)]

    assert_equal "gildong", verify(token)["username"]
    assert_refused token(key: second), /signature/
  end

  def private_jwk(key, members = {})
    jwk(key, { "d" => b64(key.private_key.to_s(2).rjust(32, "\0")) }.merge(members))
  end

  # Tokens signed with a published private key verify against its public
  # half, wherever that half is published.
  def test_key_set_holding_private_key_material_raises
    rsa = JWT::JWK.new(OpenSSL::PKey::RSA.generate(2048), kid: "rsa").export(include_private: true).transform_keys(&:to_s)
    leaks = [
      [private_jwk(@key)],
      [private_jwk(@key), jwk(@key)],
      [jwk(@key), private_jwk(@key)],
      [jwk(@key), private_jwk(@key, "kid" => "key-2")],
      [jwk(@key), private_jwk(@key, "kid" => nil)],
      [jwk(@key), private_jwk(ec_key, "kid" => "key-2")],
      [jwk(@key), rsa],
      [jwk(@key), { "kty" => "oct", "kid" => "secret", "k" => b64("a shared secret") }]
    ]

    leaks.each do |published|
      keys = SnucseId::Jwks.new(fetch: -> { { "keys" => published } })

      assert_refused token, /private key material/, jwks: keys
    end
  end

  def test_key_handed_over_with_its_private_half_raises
    leaked = JWT::JWK.new(private_jwk(@key))

    assert leaked.private?
    assert_refused token, /signing key/, jwks: StaticKeys.new(leaked)
    assert_equal "gildong", verify(token, jwks: StaticKeys.new(JWT::JWK.new(jwk(@key))))["username"]
  end

  def test_unknown_kid_refetches_once
    verify(token)
    assert_equal 1, @fetches

    rotated = ec_key
    @published = [jwk(rotated, "kid" => "key-2")]
    result = verify(token(header: header("kid" => "key-2"), key: rotated))

    assert_equal 2, @fetches
    assert_equal "gildong", result["username"]
  end

  def test_unknown_kid_after_refetch_raises
    verify(token)
    assert_equal 1, @fetches

    assert_refused token(header: header("kid" => "key-2"), key: ec_key), /no key with this key ID/
    assert_equal 2, @fetches
  end

  def test_signature_by_another_published_key_raises
    other = ec_key
    @published = [jwk(@key), jwk(other, "kid" => "key-2")]

    assert_refused token(key: other), /signature/
    assert_refused token(header: header("kid" => "key-2")), /signature/
    assert_equal "gildong", verify(token(header: header("kid" => "key-2"), key: other))["username"]
  end

  def test_key_withdrawn_from_the_key_set_is_refused_after_the_refetch
    old = token
    verify(old)

    rotated = ec_key
    @published = [jwk(rotated, "kid" => "key-2")]
    verify(token(header: header("kid" => "key-2"), key: rotated))

    assert_refused old, /key set/
  end

  def test_tokens_naming_random_key_ids_do_not_fetch_per_token
    verify(token)

    50.times do |index|
      assert_refused token(header: header("kid" => "random-#{index}"), key: ec_key), /key set/
    end

    assert_equal 2, @fetches
    assert_equal "gildong", verify(token)["username"]
  end

  def test_key_set_failure_raises
    failing = SnucseId::Jwks.new(fetch: -> { raise IOError, "connection reset" })

    assert_refused token, /key set/, jwks: failing
  end

  def test_errors_never_carry_the_token
    valid = token
    rsa = OpenSSL::PKey::RSA.generate(2048)
    failures = [
      [valid, { nonce: "another-nonce" }],
      [valid, { issuer: "https://evil.example/o" }],
      [valid, { client_id: "other" }],
      [valid, { now: NOW + 7200 }],
      [valid, { jwks: StaticKeys.new(JWT::JWK.new(rsa, kid: KID)) }],
      [valid, { jwks: SnucseId::Jwks.new(fetch: -> { raise IOError, "connection reset" }) }],
      [token(key: ec_key), {}],
      [token(header: header("kid" => "key-2")), {}],
      [token(header: header("alg" => "HS256")), {}],
      [token(payload: claims.except("username")), {}],
      [token(payload: "#{JSON.generate(claims)} trailing"), {}],
      [token(header: "#{JSON.generate(header)} trailing"), {}],
      [token(payload: '{"username":gildong}'), {}],
      [token(header: '{"alg":gildong}'), {}],
      ["#{valid}.", {}],
      [valid.sub(".", ".."), {}]
    ]

    failures.each do |raw, overrides|
      error = assert_raises(SnucseId::Error) { verify(raw, **overrides) }
      texts = [error.message, error.inspect, error.full_message(highlight: false), error.detailed_message]
      assert_nil error.cause

      texts.each do |text|
        [raw, *raw.split(".").reject(&:empty?), NONCE, "gildong", "2020-12345", "another-nonce"].each do |secret|
          refute_includes text, secret
        end
      end
    end
  end

  # An exception the caller is handling must not ride along as the cause.
  def test_refusals_carry_no_cause
    valid = token
    errors = []

    begin
      raise IOError, "response body: #{valid}"
    rescue IOError
      errors << assert_raises(SnucseId::Error) { verify(valid, nonce: "another-nonce") }
      errors << assert_raises(SnucseId::Error) { verify(token(payload: "junk")) }
      errors << assert_raises(SnucseId::Error) { verify(token(key: ec_key)) }
      errors << assert_raises(SnucseId::Error) { verify("#{valid}.") }
      errors << assert_refused(token(header: header("kid" => "key-2")), /no key with this key ID/)
      errors << assert_refused(token(header: header("kid" => "key-3")), /not fetched again/)
      errors << assert_refused(valid, /malformed/, jwks: SnucseId::Jwks.new(fetch: -> { { "keys" => nil } }))
      errors << assert_refused(valid, /private key material/,
                               jwks: SnucseId::Jwks.new(fetch: -> { { "keys" => [private_jwk(@key)] } }))
      errors << assert_refused(valid, /could not be fetched \(IOError\)/,
                               jwks: SnucseId::Jwks.new(fetch: -> { raise IOError, "answered 502: #{valid}" }))
      errors << assert_refused(valid, /could not be fetched \(SnucseId::Error\)/,
                               jwks: SnucseId::Jwks.new(fetch: -> { raise SnucseId::Error, "answered 502: #{valid}" }))
    end

    assert_equal 10, errors.size
    errors.each do |error|
      assert_nil error.cause
      refute_includes error.full_message(highlight: false), valid
    end
  end
end
