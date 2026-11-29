module SnucseId
  # The provider's published keys, looked up by key ID.
  #
  # A fetched key set is served for `ttl` seconds and then replaced as a whole,
  # so a key the provider withdrew stops being served. A lookup fetches at most
  # once: when no unexpired set is held, or when the held set lacks the key ID.
  # After a fetch that failed, or one made for a key ID the held set lacked,
  # nothing is fetched for `refetch_interval` seconds and a lookup that would
  # need to fetch raises instead; this bounds the fetch rate whatever key IDs
  # the tokens name. Lookups are serialized, so concurrent callers share one
  # fetch.
  #
  # A set that holds private key material anywhere is refused as a whole: the
  # key pair it belongs to can no longer vouch for anything, under whichever
  # entry or key ID its public half also appears.
  class Jwks
    # fetch: callable returning the parsed key set document. Anything it
    # raises counts as a failed fetch and is reported by its class alone, and
    # it must bound its own running time because every lookup waits for it.
    # clock: callable returning seconds that never run backwards.
    def initialize(fetch:, ttl: 3600, refetch_interval: 30,
                   clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
      @fetch = fetch
      @ttl = ttl
      @refetch_interval = refetch_interval
      @clock = clock
      @mutex = Mutex.new
      @keys = {}.freeze
      @fresh_until = nil
      @hold_until = nil
    end

    # Returns the JWT::JWKs published under kid, in published order and never
    # empty, or raises SnucseId::Error. Keys of different types may share a
    # key ID (RFC 7517 4.5), so choosing among them is the caller's.
    def keys_for(kid)
      refuse('the key ID is missing') unless kid.is_a?(String) && !kid.empty?

      @mutex.synchronize do
        if !fresh?
          refresh
        elsif !@keys.key?(kid)
          refresh(forced: true)
        end

        @keys.fetch(kid) { refuse('the key set has no key with this key ID') }
      end
    end

    private

    def fresh?
      !@fresh_until.nil? && @clock.call < @fresh_until
    end

    def refresh(forced: false)
      started = @clock.call
      if @hold_until && started < @hold_until
        refuse('the key set is not fetched again so soon after a failed fetch or a fetch for an unknown key ID')
      end

      begin
        keys = fetch_keys
      rescue Error
        hold
        raise
      end

      @keys = keys
      @fresh_until = started + @ttl
      hold if forced
    end

    def hold
      @hold_until = @clock.call + @refetch_interval
    end

    # Whatever the fetch raises is reported by its class alone: its message
    # may quote what the provider answered.
    def fetch_keys
      set = begin
        @fetch.call
      rescue StandardError => e
        refuse("the key set could not be fetched (#{e.class})")
      end
      index(set)
    rescue Error
      raise
    rescue StandardError => e
      refuse("the key set could not be read (#{e.class})")
    end

    def index(set)
      entries = set.transform_keys(&:to_s)['keys'] if set.is_a?(Hash)
      refuse('the key set is malformed') unless entries.is_a?(Array)

      entries.each_with_object({}) do |entry, keys|
        jwk, kid = import(entry)
        next unless jwk

        refuse('the key set holds private key material') if jwk.private?
        (keys[kid] ||= []) << jwk if kid.is_a?(String) && !kid.empty?
      end.each_value(&:freeze).freeze
    end

    # Returns the key and the key ID the entry states. RFC 7517 section 5: a
    # key that cannot be used is skipped; it does not invalidate the set.
    # Building the key here keeps the cached object read-only afterwards.
    def import(entry)
      entry = entry.transform_keys(&:to_s)
      [JWT::JWK.new(entry).tap(&:verify_key), entry['kid']]
    rescue StandardError
      nil
    end

    # No cause is attached: an error raised while the caller handles another
    # one has that one as its cause, and so would everything wrapping it.
    def refuse(reason)
      raise Error, reason, cause: nil
    end
  end
end
