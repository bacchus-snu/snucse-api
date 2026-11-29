require 'test_helper'

class SnucseIdSettingsTest < ActiveSupport::TestCase
  SECRET = 'a-very-secret-value'.freeze

  def valid_config(overrides = {})
    {
      issuer: 'https://id.snucse.org/o',
      client_id: 'snucse',
      client_secret: SECRET,
      redirect_uri: 'https://www.snucse.org/api/v1/auth/oidc/callback',
      frontend_callback_url: 'https://www.snucse.org/login/callback'
    }.merge(overrides)
  end

  test "the process settings come from config/oidc.yml" do
    conf = Rails.application.config_for(:oidc)
    settings = SnucseId.settings

    assert_instance_of SnucseId::Settings, settings
    assert_same settings, SnucseId.settings
    assert_equal conf[:issuer], settings.issuer
    assert_equal conf[:client_id], settings.client_id
    assert_equal conf[:client_secret], settings.client_secret
    assert_equal conf[:redirect_uri], settings.redirect_uri
    assert_equal conf[:frontend_callback_url], settings.frontend_callback_url
  end

  test "settings are frozen all the way down" do
    settings = SnucseId::Settings.from_config(valid_config)

    assert_predicate settings, :frozen?
    SnucseId::Settings::KEYS.each { |key| assert_predicate settings.public_send(key), :frozen? }
  end

  test "keys given as strings are accepted" do
    settings = SnucseId::Settings.from_config(valid_config.stringify_keys)

    assert_equal 'snucse', settings.client_id
  end

  test "discovery_url hangs the well-known path off the issuer" do
    settings = SnucseId::Settings.from_config(valid_config)

    assert_equal 'https://id.snucse.org/o/.well-known/openid-configuration', settings.discovery_url
  end

  test "discovery_url drops a terminating slash and issuer stays exact" do
    settings = SnucseId::Settings.from_config(valid_config(issuer: 'https://id.snucse.org/o/'))

    assert_equal 'https://id.snucse.org/o/', settings.issuer
    assert_equal 'https://id.snucse.org/o/.well-known/openid-configuration', settings.discovery_url
  end

  test "a missing key fails with the key names" do
    error = assert_raises(SnucseId::Settings::ConfigurationError) do
      SnucseId::Settings.from_config(valid_config.except(:client_secret, :issuer), require_https: true)
    end

    assert_includes error.message, 'issuer'
    assert_includes error.message, 'client_secret'
    assert_not_includes error.message, 'client_id'
  end

  test "a blank key counts as missing" do
    [nil, '', '   '].each do |blank|
      error = assert_raises(SnucseId::Settings::ConfigurationError) do
        SnucseId::Settings.from_config(valid_config(client_secret: blank))
      end

      assert_includes error.message, 'client_secret'
    end
  end

  test "an empty section fails" do
    assert_raises(SnucseId::Settings::ConfigurationError) { SnucseId::Settings.from_config({}) }
  end

  test "URLs must be absolute and https in production" do
    %i[issuer redirect_uri frontend_callback_url].each do |key|
      ['/relative/path', 'not a url', 'ftp://id.snucse.org/o', 'https://', 'http://id.snucse.org/o'].each do |bad|
        error = assert_raises(SnucseId::Settings::ConfigurationError, "#{key}: #{bad}") do
          SnucseId::Settings.from_config(valid_config(key => bad), require_https: true)
        end

        assert_includes error.message, key.to_s
      end
    end
  end

  test "a fragment is refused on every URL and a query on the issuer" do
    %i[issuer redirect_uri frontend_callback_url].each do |key|
      base = valid_config[key]
      ["#{base}#frag", "#{base}#"].each do |bad|
        error = assert_raises(SnucseId::Settings::ConfigurationError, "#{key}: #{bad}") do
          SnucseId::Settings.from_config(valid_config(key => bad))
        end

        assert_includes error.message, key.to_s
      end
    end

    ['https://id.snucse.org/o?a=b', 'https://id.snucse.org/o?'].each do |bad|
      assert_raises(SnucseId::Settings::ConfigurationError, bad) do
        SnucseId::Settings.from_config(valid_config(issuer: bad))
      end
    end
  end

  test "a query is accepted on the redirect and callback URLs" do
    settings = SnucseId::Settings.from_config(
      valid_config(redirect_uri: 'https://www.snucse.org/cb?a=b', frontend_callback_url: 'https://www.snucse.org/login?a=b')
    )

    assert_equal 'https://www.snucse.org/cb?a=b', settings.redirect_uri
    assert_equal 'https://www.snucse.org/login?a=b', settings.frontend_callback_url
  end

  test "only from_config builds settings" do
    assert_raises(NoMethodError) { SnucseId::Settings.new(**valid_config) }
  end

  test "https is required by default in production only" do
    http = valid_config(issuer: 'http://id.snucse.org/o')
    original = Rails.env

    begin
      Rails.env = 'production'
      error = assert_raises(SnucseId::Settings::ConfigurationError) { SnucseId::Settings.from_config(http) }
      assert_includes error.message, 'issuer'
      assert_equal 'https://id.snucse.org/o', SnucseId::Settings.from_config(valid_config).issuer
    ensure
      Rails.env = original
    end

    assert_predicate Rails.env, :test?
    assert_equal 'http://id.snucse.org/o', SnucseId::Settings.from_config(http).issuer
  end

  test "http URLs are accepted outside production" do
    settings = SnucseId::Settings.from_config(valid_config(issuer: 'http://localhost:3000/o'), require_https: false)

    assert_equal 'http://localhost:3000/o', settings.issuer
  end

  test "a configuration error never carries the secret" do
    error = assert_raises(SnucseId::Settings::ConfigurationError) do
      SnucseId::Settings.from_config(valid_config(issuer: 'nope'))
    end

    assert_not_includes error.message, SECRET
  end

  test "the secret stays out of every string form" do
    settings = SnucseId::Settings.from_config(valid_config)

    assert_equal SECRET, settings.client_secret
    [
      settings.inspect,
      settings.to_s,
      "#{settings}",
      PP.pp(settings, +''),
      settings.to_json,
      settings.as_json.to_s,
      [settings].inspect,
      { settings: settings }.to_s
    ].each { |text| assert_not_includes text, SECRET }
  end

  test "the string forms still identify the endpoint" do
    settings = SnucseId::Settings.from_config(valid_config)

    assert_includes settings.inspect, 'https://id.snucse.org/o'
    assert_includes settings.inspect, 'snucse'
  end

  test "the example file holds the production values and builds settings" do
    path = Rails.root.join('config', 'oidc.yml.example')
    section = YAML.safe_load(ERB.new(path.read).result, aliases: true).fetch('production')
    settings = SnucseId::Settings.from_config(section, require_https: true)

    assert_equal 'https://id.snucse.org/o', settings.issuer
    assert_equal 'snucse', settings.client_id
    assert_equal 'https://www.snucse.org/api/v1/auth/oidc/callback', settings.redirect_uri
    assert_equal 'https://www.snucse.org/login/callback', settings.frontend_callback_url
  end

  test "the sign-in parameters are filtered from logs" do
    filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)
    params = %w[password code state ticket id_token access_token code_verifier].to_h { |key| [key, 'secret'] }

    assert_equal params.keys.to_h { |key| [key, '[FILTERED]'] }, filter.filter(params)
    assert_equal({ 'id' => '1' }, filter.filter('id' => '1'))
  end

  test "cookies are available and no session store is mounted" do
    middleware = Rails.application.middleware

    assert_includes middleware, ActionDispatch::Cookies
    assert_not_includes middleware, ActionDispatch::Session::CookieStore
  end
end
