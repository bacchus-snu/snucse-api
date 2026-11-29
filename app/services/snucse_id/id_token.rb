module SnucseId
  # Verifies an ID token received from the token endpoint (OpenID Connect
  # Core 3.1.3.7).
  #
  # The token chooses nothing but which published key to try: its key ID. The
  # algorithm, the key type and the curve are fixed here. Claims are read only
  # after the signature over the exact received bytes has verified.
  module IdToken
    ALGORITHM = 'ES256'.freeze
    JWK_CURVE = 'P-256'.freeze
    OPENSSL_CURVE = 'prime256v1'.freeze
    # A JWS ES256 signature is R and S as two 32-byte integers (RFC 7518 3.4).
    SIGNATURE_BYTES = 64
    # How far the provider's clock may differ from this one, in seconds.
    CLOCK_SKEW = 60
    # The provider issues a token when its code is redeemed, moments before
    # it is verified here; one issued longer ago than this, in seconds, is not
    # the answer to that redemption.
    MAX_AGE = 600
    # Bounds the work spent on a token before its signature has been checked;
    # far above the size of any token a provider issues.
    MAX_BYTES = 16_384
    SEGMENT = /\A[A-Za-z0-9_-]+\z/

    class << self
      # Returns the token's claims, or raises SnucseId::Error when the token is
      # not one this provider issued to this client for the login that sent
      # `nonce`. A blank expected value or a clock that is not a Time is the
      # caller's fault and raises ArgumentError, whatever the token holds.
      def verify(raw, jwks:, issuer:, client_id:, nonce:, now: Time.now)
        { issuer: issuer, client_id: client_id, nonce: nonce }.each do |name, value|
          raise ArgumentError, "#{name} must be a non-empty string" unless value.is_a?(String) && !value.empty?
        end
        raise ArgumentError, 'now must be a Time' unless now.is_a?(Time)

        segments = split(raw)
        kid = check_header(parse(segments[0], 'header'))
        key = signature_key(jwks.keys_for(kid), kid)
        check_signature(segments, key)

        claims = parse(segments[1], 'payload')
        refuse('its issuer is not the expected one') unless claims['iss'] == issuer
        check_audience(claims, client_id)
        check_times(claims, now.to_f)
        refuse('its nonce is not the expected one') unless same?(claims['nonce'], nonce)
        %w[sub username].each { |name| refuse("it has no #{name}") unless text?(claims[name]) }
        claims
      end

      private

      def split(raw)
        refuse("it is larger than #{MAX_BYTES} bytes") if raw.is_a?(String) && raw.bytesize > MAX_BYTES
        segments = raw.b.split('.', -1) if raw.is_a?(String)
        refuse('it is not three base64url segments') unless segments&.size == 3 && segments.all?(SEGMENT)
        segments
      end

      # Strict base64url without padding; raises ArgumentError otherwise.
      def decode(segment)
        "#{segment.tr('-_', '+/')}#{'=' * (-segment.size % 4)}".unpack1('m0')
      end

      # A member given twice is refused: parsers disagree on which one counts.
      def parse(segment, part)
        object = begin
          text = decode(segment).force_encoding(Encoding::UTF_8)
          JSON.parse(text, allow_duplicate_key: false) if text.valid_encoding?
        rescue StandardError
          nil
        end
        refuse("its #{part} is not a JSON object") unless object.is_a?(Hash)
        object
      end

      def check_header(header)
        refuse("its algorithm is not #{ALGORITHM}") unless header['alg'] == ALGORITHM
        # RFC 7515 4.1.11: a critical parameter that is not understood refuses
        # the token, and none is understood here.
        refuse('it has critical header parameters') if header.key?('crit')
        kid = header['kid']
        refuse('it names no key ID') unless kid.is_a?(String) && !kid.empty?
        kid
      end

      # Keys of different types may be published under one key ID (RFC 7517
      # 4.5): the first that fits is the one to verify with.
      def signature_key(jwks, kid)
        Array(jwks).each do |jwk|
          key = public_key(jwk, kid)
          return key if key
        end
        refuse("its signing key is not a public #{ALGORITHM} signature key")
      end

      # `use` and `alg` bind the key only when the JWK states them. `key_ops`
      # is not consulted: a provider may publish the operations of its private
      # key with the public key. A key that comes with its private half is
      # known to everyone who can read the key set, so it proves nothing.
      def public_key(jwk, kid)
        return unless jwk.is_a?(JWT::JWK::EC) && jwk[:kid] == kid && jwk[:crv] == JWK_CURVE &&
                      [nil, 'sig'].include?(jwk[:use]) && [nil, ALGORITHM].include?(jwk[:alg])

        key = jwk.verify_key
        key if key.is_a?(OpenSSL::PKey::EC) && key.group.curve_name == OPENSSL_CURVE && !key.private?
      rescue StandardError
        nil
      end

      def check_signature(segments, key)
        valid = begin
          decode(segments[2]).bytesize == SIGNATURE_BYTES &&
            JWT::EncodedToken.new(segments.join('.')).valid_signature?(algorithm: ALGORITHM, key: key)
        rescue StandardError
          false
        end
        refuse('its signature does not verify') unless valid
      end

      # No audience but this client is trusted, so it must be the only one
      # (OpenID Connect Core 3.1.3.7, step 3).
      def check_audience(claims, client_id)
        audiences = claims['aud'].is_a?(Array) ? claims['aud'] : [claims['aud']]
        refuse('its audience is not this client alone') unless audiences == [client_id]
        return unless claims.key?('azp')

        refuse('its authorized party is not this client') unless claims['azp'] == client_id
      end

      def check_times(claims, now)
        exp, iat = claims.values_at('exp', 'iat')
        refuse('it has expired or states no expiry') unless time?(exp) && exp > now
        refuse('it was issued in the future or states no issue time') unless time?(iat) && iat <= now + CLOCK_SKEW
        refuse('it was issued too long ago') if iat < now - MAX_AGE - CLOCK_SKEW
        refuse('it expires before it was issued') if iat > exp
        return unless claims.key?('nbf')

        refuse('it is not valid yet') unless time?(claims['nbf']) && claims['nbf'] <= now + CLOCK_SKEW
      end

      def time?(value)
        value.is_a?(Numeric) && value.finite?
      end

      def same?(value, expected)
        value.is_a?(String) && OpenSSL.secure_compare(value, expected)
      end

      def text?(value)
        value.is_a?(String) && value.valid_encoding? && !value.strip.empty?
      end

      # The message states the reason only and no cause is attached, so nothing
      # of the token, nor of an exception the caller is handling, travels with
      # the refusal.
      def refuse(reason)
        raise Error, "ID token refused: #{reason}", cause: nil
      end
    end
  end
end
