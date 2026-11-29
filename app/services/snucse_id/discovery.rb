module SnucseId
  # The provider's metadata (OpenID Connect Discovery 1.0, sections 3 and 4),
  # checked before anything is taken from it.
  #
  # The document must name the configured issuer, character for character,
  # and each endpoint taken from it must be an absolute URL on the issuer's
  # origin (scheme, host and port), without credentials or a fragment. The
  # issuer a document names does not vouch for the endpoints beside it: a
  # provider may state the one from its configuration and derive the others
  # from the request it answers. Held to the origin, a document answered for
  # another host cannot move the key set, the token request or the browser
  # there, and a provider configured over https is never asked anything in
  # the clear.
  #
  # A fetched document is served for `ttl` seconds and then fetched again; an
  # expired one is never served. After a fetch that failed, or one whose
  # document was refused, nothing is fetched for `refetch_interval` seconds
  # and a lookup raises instead, so callers queued behind an unreachable
  # provider do not each wait for their own timeout. Lookups are serialized,
  # so concurrent callers share one fetch.
  class Discovery
    # A class of its own because a caller may report nothing but the class.
    class Unavailable < Error; end

    Metadata = Data.define(:authorization_endpoint, :token_endpoint, :jwks_uri)
    # RFC 3986 2.1: a "%" stands only before two hexadecimal digits.
    BROKEN_ESCAPE = /%(?!\h\h)/

    # fetch: callable returning the parsed metadata document. Anything it
    # raises counts as a failed fetch and is reported by its class alone, and
    # it must bound its own running time because every lookup waits for it.
    # clock: callable returning seconds that never run backwards.
    def initialize(issuer:, fetch:, ttl: 3600, refetch_interval: 30,
                   clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
      @issuer = issuer
      @origin = origin(URI.parse(issuer))
      @fetch = fetch
      @ttl = ttl
      @refetch_interval = refetch_interval
      @clock = clock
      @mutex = Mutex.new
      @metadata = nil
      @fresh_until = nil
      @hold_until = nil
    end

    # Returns the Metadata, or raises Unavailable.
    def metadata
      @mutex.synchronize do
        refresh unless fresh?
        @metadata
      end
    end

    private

    def fresh?
      !@fresh_until.nil? && @clock.call < @fresh_until
    end

    def refresh
      started = @clock.call
      if @hold_until && started < @hold_until
        refuse('the provider metadata is not fetched again so soon after a failed fetch')
      end

      begin
        @metadata = read(fetch)
      rescue Error
        @hold_until = @clock.call + @refetch_interval
        raise
      end
      @fresh_until = started + @ttl
    end

    # Whatever the fetch raises is reported by its class alone: its message
    # may quote what the provider answered.
    def fetch
      @fetch.call
    rescue StandardError => e
      refuse("the provider metadata could not be fetched (#{e.class})")
    end

    def read(document)
      refuse('the provider metadata is not a JSON object') unless document.is_a?(Hash)
      refuse('the provider metadata names another issuer') unless document['issuer'] == @issuer

      Metadata.new(**Metadata.members.to_h { |name| [name, endpoint(document, name)] })
    end

    def endpoint(document, name)
      value = document[name.to_s]
      uri = begin
        URI.parse(value) if value.is_a?(String)
      rescue URI::InvalidURIError
        nil
      end
      unless uri.is_a?(URI::HTTP) && !uri.host.to_s.empty? && uri.userinfo.nil? && uri.fragment.nil? &&
             !value.match?(BROKEN_ESCAPE)
        refuse("the provider metadata has no usable #{name}")
      end
      refuse("the provider metadata places its #{name} outside the issuer's origin") unless origin(uri) == @origin

      value.dup.freeze
    end

    # RFC 6454 4: scheme, host and port, the first two compared without case.
    def origin(uri)
      [uri.scheme.to_s.downcase, uri.host.to_s.downcase, uri.port]
    end

    # The message states the reason only and no cause is attached, so nothing
    # of the document, nor of an exception the caller is handling, travels
    # with the refusal.
    def refuse(reason)
      raise Unavailable, reason, cause: nil
    end
  end
end
