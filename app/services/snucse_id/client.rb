require 'net/http'

module SnucseId
  # The relying party's side of the authorization code flow with PKCE
  # (RFC 6749 4.1, RFC 7636, OpenID Connect Core 3.1) with one provider.
  #
  # A client is cheap to build and keeps nothing it learned: the provider's
  # metadata and key set are held once per process, so all clients share one
  # fetch of each for as long as it stays valid.
  #
  # Whatever keeps the provider's answer from being obtained or trusted raises
  # SnucseId::Error. No error carries the client secret, an authorization
  # code or a code verifier, and of what the provider answered none carries
  # more than the status code. Nothing is logged here.
  class Client
    SCOPE = 'openid profile email'.freeze
    # Random bytes behind each of state, nonce and code verifier (RFC 7636
    # 4.1 recommends this size for the verifier).
    RANDOM_BYTES = 32
    METADATA_LIMIT = 64 * 1024
    TOKEN_LIMIT = 64 * 1024
    JWKS_LIMIT = 256 * 1024
    # Far above the size of any code a provider issues; bounds what a browser
    # can make this client send to the provider.
    MAX_CODE_BYTES = 4096

    # What is held of one provider for the life of the process.
    class Provider
      @known = {}
      @lock = Mutex.new

      # One per issuer and HTTP implementation, whoever asks.
      def self.shared(settings, http)
        @lock.synchronize { @known[[settings.issuer, http]] ||= new(settings.issuer, settings.discovery_url, http) }
      end

      attr_reader :transport, :discovery, :jwks

      def initialize(issuer, discovery_url, http)
        @transport = Transport.new(http)
        @discovery = Discovery.new(issuer: issuer, fetch: -> { @transport.get(discovery_url, limit: METADATA_LIMIT) })
        @jwks = Jwks.new(fetch: -> { @transport.get(@discovery.metadata.jwks_uri, limit: JWKS_LIMIT) })
      end
    end
    private_constant :Provider

    def initialize(settings:, http: Net::HTTP)
      @settings = settings
      @provider = Provider.shared(settings, http)
    end

    # Returns the URL to send the browser to and the values to keep until it
    # comes back: `state` and `nonce` to compare, `code_verifier` to redeem
    # the code with.
    def authorization_request
      endpoint = @provider.discovery.metadata.authorization_endpoint
      state, nonce, code_verifier = Array.new(3) { SecureRandom.urlsafe_base64(RANDOM_BYTES) }
      query = URI.encode_www_form(
        response_type: 'code', response_mode: 'form_post', scope: SCOPE,
        client_id: @settings.client_id, redirect_uri: @settings.redirect_uri,
        state: state, nonce: nonce,
        code_challenge: challenge(code_verifier), code_challenge_method: 'S256'
      )
      { url: with_query(endpoint, query), state: state, nonce: nonce, code_verifier: code_verifier }
    end

    # Returns the raw ID token issued for `code`. The code is what the browser
    # delivered, so an unusable one is refused like any other answer that
    # cannot be trusted; a blank `code_verifier` is the caller's fault and
    # raises ArgumentError.
    def exchange(code:, code_verifier:)
      unless code_verifier.is_a?(String) && !code_verifier.empty?
        raise ArgumentError, 'code_verifier must be a non-empty string'
      end
      unless code.is_a?(String) && !code.empty? && code.bytesize <= MAX_CODE_BYTES
        refuse('the authorization code is missing or too long')
      end

      endpoint = @provider.discovery.metadata.token_endpoint
      form = { grant_type: 'authorization_code', code: code, redirect_uri: @settings.redirect_uri,
               code_verifier: code_verifier }
      answer = begin
        @provider.transport.post_form(endpoint, form, authorization: credentials, limit: TOKEN_LIMIT)
      rescue Transport::BadResponse => e
        refuse("the code could not be exchanged: #{e.message}")
      rescue StandardError => e
        refuse("the code could not be exchanged (#{e.class})")
      end

      id_token = answer['id_token']
      refuse('the token endpoint answered without an ID token') unless id_token.is_a?(String) && !id_token.empty?
      id_token
    end

    # Returns the claims of an ID token this provider issued to this client
    # for the login that sent `nonce`, or raises as IdToken.verify does.
    def verify(raw, nonce:)
      IdToken.verify(raw, jwks: @provider.jwks, issuer: @settings.issuer, client_id: @settings.client_id, nonce: nonce)
    end

    # Names the client only: the default would print whatever is reachable
    # from it.
    def inspect
      "#<#{self.class.name} issuer=#{@settings.issuer.inspect} client_id=#{@settings.client_id.inspect}>"
    end

    private

    def challenge(code_verifier)
      [OpenSSL::Digest.digest('SHA256', code_verifier)].pack('m0').tr('+/', '-_').delete('=')
    end

    # RFC 6749 3.1: a query the endpoint already carries is kept.
    def with_query(endpoint, query)
      uri = URI.parse(endpoint)
      uri.query = [uri.query, query].reject { |part| part.to_s.empty? }.join('&')
      uri.to_s
    end

    # client_secret_basic. RFC 6749 2.3.1: identifier and secret are
    # form-encoded before they are joined, so a ":" in either cannot move the
    # boundary between them.
    def credentials
      pair = [@settings.client_id, @settings.client_secret].map { |part| URI.encode_www_form_component(part) }
      "Basic #{[pair.join(':')].pack('m0')}"
    end

    # The message states the reason only and no cause is attached: the cause
    # may quote what the provider answered.
    def refuse(reason)
      raise Error, reason, cause: nil
    end
  end
end
