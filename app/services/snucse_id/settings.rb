module SnucseId
  # Immutable. client_secret is reachable only through its reader; inspect,
  # to_s and as_json leave it out.
  class Settings
    class ConfigurationError < StandardError; end

    KEYS = %i[issuer client_id client_secret redirect_uri frontend_callback_url].freeze
    URL_KEYS = %i[issuer redirect_uri frontend_callback_url].freeze

    attr_reader(*KEYS)

    # The only way to build one. Raises ConfigurationError when a key is blank
    # or a URL is not absolute http(s) (https only when require_https) without
    # a fragment (the issuer also without a query); messages name keys, never
    # values.
    def self.from_config(config, require_https: Rails.env.production?)
      config = config.to_h.symbolize_keys
      values = KEYS.to_h { |key| [key, config[key].to_s.strip] }

      missing = values.select { |_, value| value.empty? }.keys
      unless missing.empty?
        raise ConfigurationError, "config/oidc.yml is missing: #{missing.join(', ')}"
      end

      bad = URL_KEYS.reject { |key| valid_url?(key, values[key], require_https) }
      unless bad.empty?
        scheme = require_https ? 'https' : 'http(s)'
        raise ConfigurationError,
              "config/oidc.yml must hold absolute #{scheme} URLs without a fragment " \
              "(the issuer also without a query) for: #{bad.join(', ')}"
      end

      new(**values)
    end

    def self.valid_url?(key, value, require_https)
      uri = URI.parse(value)
      uri.is_a?(require_https ? URI::HTTPS : URI::HTTP) && !uri.host.to_s.empty? &&
        uri.fragment.nil? && (key != :issuer || uri.query.nil?)
    rescue URI::InvalidURIError
      false
    end
    private_class_method :valid_url?, :new

    def initialize(**values)
      KEYS.each { |key| instance_variable_set(:"@#{key}", values.fetch(key).dup.freeze) }
      freeze
    end

    # OpenID Connect Discovery 4: a terminating "/" of the issuer is removed
    # before the well-known path is appended; #issuer itself stays exact for
    # the token's `iss` comparison.
    def discovery_url
      "#{issuer.chomp('/')}/.well-known/openid-configuration"
    end

    def inspect
      fields = public_values.map { |key, value| "#{key}=#{value.inspect}" }.join(' ')
      "#<#{self.class.name} #{fields}>"
    end
    alias_method :to_s, :inspect

    def as_json(*)
      public_values.stringify_keys
    end

    private

    def public_values
      (KEYS - %i[client_secret]).to_h { |key| [key, public_send(key)] }
    end
  end
end
