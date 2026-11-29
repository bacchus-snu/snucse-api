require "test_helper"

class SnucseIdSealedStoreTest < ActiveSupport::TestCase
  KEY = "oidc:ticket:#{'0' * 64}".freeze
  GRANT = { "api_key_id" => 7, "browser" => "f" * 64 }.freeze

  def store(kind = :ticket)
    SnucseId::SealedStore.new(kind)
  end

  def test_an_entry_opens_only_for_its_kind_and_key
    sealed = store.seal(KEY, GRANT, 60.seconds)

    assert_equal GRANT, store.unseal(KEY, sealed)
    assert_nil store(:state).unseal(KEY, sealed)
    assert_nil store.unseal("#{KEY}0", sealed)
    assert_nil store.unseal(KEY.sub("ticket", "state"), sealed)
  end

  def test_an_entry_opens_only_within_its_lifetime
    sealed = store.seal(KEY, GRANT, 60.seconds)

    travel(59.seconds) { assert_equal GRANT, store.unseal(KEY, sealed) }
    # travel drops fractions of a second, so a whole second more is past it.
    travel(61.seconds) { assert_nil store.unseal(KEY, sealed) }
  end

  def test_put_and_take_keep_the_lifetime_in_the_store_and_in_the_seal
    store.put(KEY, GRANT, 60.seconds)

    assert_includes 55..60, $redis.ttl(KEY)
    sealed = $redis.get(KEY)
    assert_equal GRANT, store.take(KEY)
    assert_nil $redis.get(KEY)
    assert_nil store.take(KEY)

    $redis.set(KEY, sealed)
    travel(61.seconds) { assert_nil store.take(KEY) }
  end

  # OpenSSL refuses an initialization vector of the wrong length by raising,
  # not by failing the tag; nothing that is not a sealed entry may raise.
  def test_nothing_that_is_not_a_sealed_entry_raises
    sealed = store.seal(KEY, GRANT, 60.seconds)
    data, iv, tag = sealed.split("--")
    join = ->(*parts) { parts.join("--") }
    malformed = {
      "nil" => nil, "a number" => 7, "an empty string" => "", "junk" => "junk", "plain JSON" => JSON.generate(GRANT),
      "an initialization vector of 0 bytes" => join.call(data, "", tag),
      "an initialization vector of 10 bytes" => join.call(data, "AAAAAAAAAAAAAA==", tag),
      "an initialization vector of 11 bytes" => join.call(data, "AAAAAAAAAAAAAAA=", tag),
      "an initialization vector of 13 bytes" => join.call(data, "AAAAAAAAAAAAAAAAAA==", tag),
      "an initialization vector of 16 bytes" => join.call(data, "AAAAAAAAAAAAAAAAAAAAAA==", tag),
      "another initialization vector of 12 bytes" => join.call(data, "AAAAAAAAAAAAAAAA", tag),
      "no ciphertext" => join.call("", iv, tag),
      "a ciphertext of a length base64 cannot have" => join.call("AAAAA", iv, tag),
      "padding inside the ciphertext" => join.call("AA==AA==", iv, tag),
      "no tag" => join.call(data, iv, ""),
      "a tag of 15 bytes" => join.call(data, iv, "AAAAAAAAAAAAAAAAAAAA"),
      "a tag of 17 bytes" => join.call(data, iv, "AAAAAAAAAAAAAAAAAAAAAAA="),
      "a tag of 18 bytes" => join.call(data, iv, "AAAAAAAAAAAAAAAAAAAAAAAA"),
      "another tag of 16 bytes" => join.call(data, iv, "AAAAAAAAAAAAAAAAAAAAAA=="),
      "two parts" => join.call(data, iv),
      "four parts" => join.call(data, iv, tag, tag),
      "the URL-safe alphabet" => join.call("#{data}-_", iv, tag),
      "a line break" => "#{data}\n--#{iv}--#{tag}",
      "bytes that are not UTF-8" => (+"\xFF\xFE--#{iv}--#{tag}").force_encoding(Encoding::UTF_8),
      "a NUL after it" => "#{sealed}\x00".b,
      "a megabyte of ciphertext" => join.call("A" * 1_048_576, iv, tag)
    }

    malformed.each do |name, value|
      assert_nil store.unseal(KEY, value), name
    end
  end
end
