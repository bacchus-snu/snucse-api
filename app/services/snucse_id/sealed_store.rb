module SnucseId
  # Keeps in Redis what a sign-in carries from one of its requests to the
  # next. Redis decides that an entry is taken once. What an entry says
  # counts only when this application sealed it for this kind of entry and
  # for the key it is read under, and only within its lifetime, which the
  # seal carries as well as Redis. The seal encrypts, so Redis holds nothing
  # it could tell about a member.
  class SealedStore
    CIPHER = "aes-256-gcm".freeze
    # What MessageEncryptor writes for this cipher: the ciphertext, the
    # 12-byte initialization vector and the 16-byte tag, each in base64.
    SEALED = %r{\A[A-Za-z0-9+/]+={0,2}--[A-Za-z0-9+/]{16}--[A-Za-z0-9+/]{22}==\z}

    def initialize(kind)
      secret = Rails.application.key_generator.generate_key("snucse_id sign-in #{kind}",
                                                            ActiveSupport::MessageEncryptor.key_len(CIPHER))
      @encryptor = ActiveSupport::MessageEncryptor.new(secret, cipher: CIPHER, serializer: :json)
    end

    def put(key, value, ttl)
      $redis.set(key, seal(key, value, ttl), ex: ttl.to_i)
    end

    # Reads and removes in one step: of several requests for one key, one at
    # most gets the entry.
    def take(key)
      unseal(key, $redis.getdel(key))
    end

    # An entry copied out of Redis and written back after `ttl` is not opened.
    def seal(key, value, ttl)
      @encryptor.encrypt_and_sign(value, purpose: key, expires_in: ttl)
    end

    # nil for anything this application did not seal for this kind and key,
    # or whose lifetime is over. OpenSSL refuses an initialization vector of
    # the wrong length by raising rather than by failing the tag, so the
    # shape is checked first.
    def unseal(key, sealed)
      return unless sealed.is_a?(String) && sealed.match?(SEALED)

      @encryptor.decrypt_and_verify(sealed, purpose: key)
    rescue ActiveSupport::MessageEncryptor::InvalidMessage, ArgumentError
      nil
    end
  end
end
