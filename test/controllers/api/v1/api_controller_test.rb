require 'test_helper'

class Api::V1::ApiControllerTest < ActionDispatch::IntegrationTest
  ME = "/api/v1/users/me".freeze
  UNKNOWN_TOKEN = "0123456789abcdef".freeze
  # The routes that take no access token.
  PUBLIC_ROUTES = [
    "POST /api/v1/users/sign_in",
    "GET /api/v1/auth/oidc/start",
    "POST /api/v1/auth/oidc/callback",
    "POST /api/v1/auth/oidc/exchange"
  ].freeze

  # How the application answers an unrouted path when it serves requests.
  SERVED = { "action_dispatch.show_exceptions" => :all, "action_dispatch.show_detailed_exceptions" => false }.freeze
  SIGN_UP = [:post, "/api/v1/users/sign_up", { username: "newbie", password: "secret", name: "새내기" }].freeze

  def authorized(token)
    { "Authorization" => "Token token=\"#{token}\"" }
  end

  def answer
    [response.status, response.body, response.headers.to_h.transform_keys(&:downcase).except("x-request-id", "x-runtime")]
  end

  def refusal(token)
    get ME, headers: authorized(token)
    answer
  end

  # Tokens that no request may be served with, by what is wrong with them.
  def unusable_tokens
    orphaned = ApiKey.create!(user: users(:admin))
    orphaned.update_columns(user_id: 0)
    without_expiry = ApiKey.create!(user: users(:admin))
    without_expiry.update_columns(expires_at: nil)
    live = api_keys(:admin_key).access_token
    { unknown: UNKNOWN_TOKEN, expired: api_keys(:expired_key).access_token,
      revoked: api_keys(:revoked_key).access_token, orphaned: orphaned.access_token,
      without_expiry: without_expiry.access_token, upcased: live.upcase, accented: live.sub("a", "á"),
      beyond_u_ffff: "#{live}\u{1F600}", not_utf8: "#{live}\xFF".b }
  end

  # [label, verb, path] of every route of Api::V1, with 1 for each part of
  # the path that a request has to name.
  def api_routes
    Rails.application.routes.routes.select { |route| route.defaults[:controller].to_s.start_with?("api/v1/") }.flat_map do |route|
      path = route.format(route.required_parts.index_with { 1 })
      route.verb.split("|").map { |verb| ["#{verb} #{path}", verb.downcase.to_sym, path] }
    end.uniq
  end

  # The application's own settings win over the request's, so the process-wide
  # env_config is what is changed, and it is restored when the block ends,
  # failed or not. Tests run one at a time in a process, and workers forked
  # for parallel runs each hold their own copy, so no other test sees it.
  def serving_requests
    config = Rails.application.env_config
    kept = SERVED.keys.to_h { |key| [key, config.fetch(key, :unset)] }
    config.merge!(SERVED)
    yield
  ensure
    kept.each { |key, value| value == :unset ? config.delete(key) : config[key] = value }
  end

  def test_expired_token_answers_401
    get ME, headers: authorized(api_keys(:expired_key).access_token)

    assert_response :unauthorized
    assert_equal({}, JSON.parse(response.body))
  end

  def test_revoked_token_answers_401
    get ME, headers: authorized(api_keys(:revoked_key).access_token)

    assert_response :unauthorized
    assert_equal({}, JSON.parse(response.body))
  end

  def test_expired_and_revoked_tokens_are_refused_like_an_unknown_one
    unknown = refusal(UNKNOWN_TOKEN)

    assert_equal 401, unknown.first
    assert_equal unknown, refusal(api_keys(:expired_key).access_token)
    assert_equal unknown, refusal(api_keys(:revoked_key).access_token)

    key = ApiKey.create!(user: users(:admin))
    key.update_columns(expires_at: 1.second.ago, revoked_at: 1.hour.ago)
    assert_equal unknown, refusal(key.access_token)
  end

  def test_token_works_until_it_expires_and_not_after
    key = ApiKey.create!(user: users(:admin))
    expires_at = key.reload.expires_at
    assert_in_delta((Time.current + ApiKey::LIFETIME).to_f, expires_at.to_f, 10)

    travel_to(expires_at - 1.second) do
      get ME, headers: authorized(key.access_token)
      assert_response :success
    end

    travel_to(expires_at + 1.second) do
      get ME, headers: authorized(key.access_token)
      assert_response :unauthorized
      assert_equal({}, JSON.parse(response.body))
    end
  end

  def test_key_without_an_expiry_is_refused_like_an_unknown_one
    unknown = refusal(UNKNOWN_TOKEN)
    key = ApiKey.create!(user: users(:admin))
    key.update_columns(expires_at: nil)

    assert_equal unknown, refusal(key.access_token)
  end

  def test_usable_token_is_accepted
    get ME, headers: authorized(api_keys(:admin_key).access_token)

    assert_response :success
    assert_equal "admin", JSON.parse(response.body)["username"]
  end

  def test_token_of_a_user_who_is_gone_is_refused_like_an_unknown_one
    unknown = refusal(UNKNOWN_TOKEN)
    key = ApiKey.create!(user: users(:admin))
    key.update_columns(user_id: 0)

    assert_equal unknown, refusal(key.access_token)
  end

  def test_api_key_and_user_are_set_exactly_when_the_request_is_authenticated
    get ME, headers: authorized(api_keys(:admin_key).access_token)
    assert_response :success
    assert_equal api_keys(:admin_key), controller.instance_variable_get(:@api_key)
    assert_equal users(:admin), controller.instance_variable_get(:@user)

    unusable_tokens.each do |kind, token|
      get ME, headers: authorized(token)

      assert_response :unauthorized, kind.to_s
      assert_nil controller.instance_variable_get(:@api_key), kind.to_s
      assert_nil controller.instance_variable_get(:@user), kind.to_s
    end
  end

  # The column compares as its collation does, which takes another case or
  # accent of a token for the token.
  def test_token_spelled_differently_is_refused_like_an_unknown_one
    unknown = refusal(UNKNOWN_TOKEN)
    live = api_keys(:admin_key).access_token

    get ME, headers: authorized(live)
    assert_response :success
    [live.upcase, live.sub("a", "á"), live.sub("a", "ä")].each do |spelling|
      assert_not_equal live, spelling
      assert_equal unknown, refusal(spelling), spelling
    end
  end

  # A token is stored as it was issued, so text that the column cannot hold
  # is none. A request header comes as bytes, which the connection takes as
  # UTF-8.
  def test_token_the_column_cannot_hold_is_refused_unasked
    unknown = refusal(UNKNOWN_TOKEN)
    live = api_keys(:admin_key).access_token

    with_three_byte_tables(ApiKey) do
      ["#{live}\u{1F600}", "#{live}\u{1F600}".b, "\u{10000}", "#{live}\xFF".b, "\xFF".b, "#{live}\xF0\x9F".b].each do |token|
        statements = statements_during { assert_equal unknown, refusal(token), token.inspect }

        assert_empty statements.select { |sql| sql.b.include?(token.b) }, token.inspect
      end
      get ME, headers: authorized(live)
      assert_response :success
    end
  end

  # Whatever a route does, a token that is no longer or never was good must
  # not reach it, and must not get an answer an unknown token would not get.
  def test_no_api_route_takes_an_unusable_token
    routes = api_routes
    assert_empty PUBLIC_ROUTES - routes.map(&:first), "a public route is gone, or the list is stale"
    protected_routes = routes.reject { |label, _verb, _path| PUBLIC_ROUTES.include?(label) }
    assert_operator protected_routes.size, :>, 40

    refused = unusable_tokens
    protected_routes.each do |label, verb, path|
      process(verb, path)
      assert_equal 401, response.status, "#{label} without a token"

      answers = refused.transform_values do |token|
        process(verb, path, headers: authorized(token))
        answer
      end

      assert_equal 401, answers[:unknown].first, label
      answers.each { |kind, given| assert_equal answers[:unknown], given, "#{label}: #{kind}" }
    end
  end

  # Accounts are opened only through SNUCSE ID.
  def test_sign_up_is_gone
    verb, path, params = SIGN_UP
    assert_raises(ActionController::RoutingError) { Rails.application.routes.recognize_path(path, method: verb) }

    serving_requests do
      [{}, authorized(api_keys(:admin_key).access_token), authorized(UNKNOWN_TOKEN)].each do |headers|
        assert_no_difference ["User.count", "Profile.count", "Follow.count", "ApiKey.count"] do
          process(verb, path, params: params, headers: headers, as: :json)
        end

        assert_response :not_found, headers.empty? ? "no token" : headers["Authorization"]
      end
    end
    assert_nil User.find_by(username: "newbie")

    Rails.application.eager_load!
    methods = Apipie.resource_descriptions.values.flat_map(&:values).flat_map(&:method_descriptions)
    assert_not_includes methods.map { |method| method.method.to_s }, "sign_up"
    assert_no_match(%r{users/sign_up\b}, JSON.generate(Apipie.to_json))
    assert_not_includes Api::V1::UsersController.action_methods, "sign_up"
  end
end
