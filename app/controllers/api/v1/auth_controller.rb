class Api::V1::AuthController < Api::V1::ApiController
  include ActionController::Cookies

  # A browser takes a cookie with the __Host- prefix only over HTTPS, for the
  # path "/" and without a domain, so no other host of the domain can plant
  # one. A deletion is a cookie being set and needs the same attributes.
  STATE_COOKIE = "__Host-snucse_oidc_state".freeze
  BROWSER_COOKIE = "__Host-snucse_oidc_browser".freeze
  COOKIE_ATTRIBUTES = { path: "/", secure: true, httponly: true, same_site: :lax }.freeze
  STATE_TTL = 10.minutes
  SIGN_IN_TICKET_TTL = 60.seconds
  CONSENT_TICKET_TTL = 10.minutes
  # The browser's cookie outlives every ticket bound to it.
  BROWSER_TTL = CONSENT_TICKET_TTL
  RANDOM_BYTES = 32
  # What the login decision and the accounts read of an ID token. Nothing
  # else of the token is kept past the callback.
  IDENTITY_CLAIMS = %w[sub username name groups student_id email].freeze
  # The reasons of a refused decision that the page may be told.
  DECISION_REFUSALS = %w[idp taken not_major barred].freeze
  REPORTED_ERROR = /\A[\w.-]{1,64}\z/

  # Builds the client of a request; a seam for tests.
  class_attribute :client_factory, instance_accessor: false,
                                   default: -> { SnucseId::Client.new(settings: SnucseId.settings) }

  skip_before_action :check_api_key, only: [:oidc_start, :oidc_callback, :oidc_exchange]
  skip_before_action :check_user_level
  prepend_before_action :no_store

  api! "SNUCSE ID 로그인을 시작한다. SNUCSE ID의 인증 페이지로 이동시킨다."
  def oidc_start
    authorization = self.class.client_factory.call.authorization_request
    login = { nonce: authorization.fetch(:nonce), code_verifier: authorization.fetch(:code_verifier) }
    $redis.set(state_key(authorization.fetch(:state)), JSON.generate(login), ex: STATE_TTL.to_i)
    cookies.signed[STATE_COOKIE] = cookie(authorization.fetch(:state), STATE_TTL)
    redirect_to authorization.fetch(:url), allow_other_host: true
  rescue StandardError => e
    report(e)
    refuse("idp")
  end

  api! "SNUCSE ID가 인증 결과를 form_post로 전달하는 곳. 로그인 페이지로 이동시키며 URL fragment에 일회용 티켓(ticket, 동의가 필요하면 consent=1) 또는 거절 사유(error)를 담는다."
  def oidc_callback
    expected = cookies.signed[STATE_COOKIE]
    cookies.delete(STATE_COOKIE, **COOKIE_ATTRIBUTES)
    form = posted
    state = form["state"]
    return refuse("state") unless same?(state, expected)

    login = take(state_key(state))
    return refuse("state") unless login.is_a?(Hash) && text?(login["nonce"]) && text?(login["code_verifier"])
    return refuse_reported(form["error"]) if form.key?("error")

    client = self.class.client_factory.call
    id_token = client.exchange(code: form["code"], code_verifier: login["code_verifier"])
    claims = client.verify(id_token, nonce: login["nonce"]).slice(*IDENTITY_CLAIMS)
    decide(claims)
  rescue StandardError => e
    report(e)
    refuse("idp")
  end

  api! "일회용 티켓을 access token으로 교환한다. 요청 본문은 JSON이며 ticket(문자열)과, 신규 가입에 동의한 경우 consent: true를 담는다."
  error code: 400, desc: "신규 가입 티켓인데 consent가 true가 아닌 경우 ({\"error\": \"consent_required\"})"
  error code: 401, desc: "알 수 없거나 이미 사용했거나 만료된 티켓이거나, 티켓을 발급받은 브라우저의 쿠키 없이 요청한 경우"
  error code: 403, desc: "동의 시점에 가입이 거절된 경우 ({\"error\": \"taken\" | \"not_major\" | \"barred\" | \"idp\"})"
  example <<-EOS
  {
    "accessToken": "abcdef0123456789abcdef"
  }
  EOS
  def oidc_exchange
    form = posted
    ticket = form["ticket"]
    held = take(ticket_key(ticket)) if text?(ticket)
    return render_unauthorized unless held.is_a?(Hash)

    unless this_browser?(held["browser"])
      # Nobody was given the token of the key such a ticket names.
      ApiKey.where(id: held["api_key_id"]).delete_all if held["api_key_id"].is_a?(Integer)
      return render_unauthorized
    end

    grant = held.except("browser")
    if grant.keys == ["api_key_id"] && grant["api_key_id"].is_a?(Integer)
      hand_over(grant["api_key_id"])
    elsif grant.keys == ["claims"] && grant["claims"].is_a?(Hash)
      open_account(grant["claims"], form["consent"])
    else
      render_unauthorized
    end
  end

  api! "로그아웃한다. 요청에 사용한 access token을 폐기한다."
  error code: 401, desc: "유효하지 않거나 폐기되었거나 만료된 access token인 경우"
  def destroy_session
    api_key = authenticate_with_http_token { |token, _options| ApiKey.usable.find_by(access_token: token) }
    return render_unauthorized if api_key.nil?

    api_key.revoke!
    head :no_content
  end

  private

  def decide(claims)
    decision = SnucseId::LoginDecision.call(claims)
    case decision.outcome
    when :sign_in
      sign_in(decision.user, claims)
    when :consent
      send_ticket({ "claims" => claims }, CONSENT_TICKET_TTL, consent: 1)
    else
      reason = DECISION_REFUSALS.include?(decision.reason) ? decision.reason : "idp"
      logger.info("SNUCSE ID sign-in refused: #{reason}")
      refuse(reason)
    end
  end

  def sign_in(account, claims)
    SnucseId::Accounts.sync_profile_fields!(account, claims)
    api_key = ApiKey.create!(user: account)
    begin
      send_ticket({ "api_key_id" => api_key.id }, SIGN_IN_TICKET_TTL)
    rescue StandardError
      # Nothing leads to the key any more.
      api_key.destroy
      raise
    end
  end

  # The ticket is stored under its digest, so what the store holds redeems
  # nothing. It is bound to the browser that came back from the provider: a
  # ticket planted in another browser's address bar would sign that browser
  # in as someone else.
  def send_ticket(grant, ttl, fragment = {})
    ticket = SecureRandom.urlsafe_base64(RANDOM_BYTES)
    browser = browser_secret
    $redis.set(ticket_key(ticket), JSON.generate(grant.merge("browser" => digest(browser))), ex: ttl.to_i)
    cookies.signed[BROWSER_COOKIE] = cookie(browser, BROWSER_TTL)
    redirect_to spa_callback({ ticket: ticket }.merge(fragment)), allow_other_host: true
  end

  # Kept across logins, so that tickets of several logins in one browser stay
  # redeemable side by side.
  def browser_secret
    held = cookies.signed[BROWSER_COOKIE]
    text?(held) ? held : SecureRandom.urlsafe_base64(RANDOM_BYTES)
  end

  def this_browser?(expected)
    held = cookies.signed[BROWSER_COOKIE]
    text?(held) && same?(digest(held), expected)
  end

  def hand_over(api_key_id)
    api_key = ApiKey.find_by(id: api_key_id)
    return render_unauthorized unless api_key&.usable?

    render json: { accessToken: api_key.access_token }
  end

  # Called outside any transaction, as SnucseId::Accounts.create_member! asks.
  def open_account(claims, consent)
    return render json: { error: "consent_required" }, status: :bad_request unless consent == true

    account = SnucseId::Accounts.create_member!(claims, consented_at: Time.current)
    render json: { accessToken: ApiKey.create!(user: account).access_token }
  rescue SnucseId::Accounts::Refused => e
    render json: { error: DECISION_REFUSALS.include?(e.reason) ? e.reason : "idp" }, status: :forbidden
  rescue ActiveRecord::RecordNotFound, ActiveRecord::RecordInvalid => e
    report(e)
    render json: { error: "idp" }, status: :forbidden
  end

  # What the body of the request holds, never the query: a code, a state or a
  # ticket in a URL would reach logs and history. A body that cannot be parsed
  # holds nothing.
  def posted
    request.request_parameters
  rescue ActionDispatch::Http::Parameters::ParseError
    {}
  end

  def refuse(reason)
    redirect_to spa_callback(error: reason), allow_other_host: true
  end

  def refuse_reported(error)
    code = error.is_a?(String) && error.match?(REPORTED_ERROR) ? error : "an error"
    logger.warn("SNUCSE ID sign-in failed: the provider reported #{code}")
    refuse("idp")
  end

  # Only the message of a SnucseId::Error is known to be free of codes,
  # verifiers and tokens; of any other error the class and the first frame of
  # the application are named.
  def report(error)
    if error.is_a?(SnucseId::Error)
      logger.warn("SNUCSE ID sign-in failed: #{error.message}")
    else
      place = Rails.backtrace_cleaner.clean(error.backtrace.to_a).first || error.backtrace&.first
      logger.error("SNUCSE ID sign-in failed: #{error.class} at #{place}")
    end
  end

  # Reads and removes in one step: of several requests for one key, one at
  # most gets the entry.
  def take(key)
    value = $redis.getdel(key)
    JSON.parse(value) if value
  rescue JSON::ParserError
    nil
  end

  def state_key(state)
    "oidc:state:#{state}"
  end

  def ticket_key(ticket)
    "oidc:ticket:#{digest(ticket)}"
  end

  def digest(text)
    Digest::SHA256.hexdigest(text)
  end

  # The fragment never reaches a server, so neither does the ticket in it.
  def spa_callback(fragment)
    "#{SnucseId.settings.frontend_callback_url}##{URI.encode_www_form(fragment)}"
  end

  # The signed value carries the expiry as well, so a cookie kept beyond its
  # time is not accepted either.
  def cookie(value, ttl)
    COOKIE_ATTRIBUTES.merge(value: value, expires: ttl, max_age: ttl.to_i)
  end

  def text?(value)
    value.is_a?(String) && value.present?
  end

  def same?(given, expected)
    text?(given) && text?(expected) && ActiveSupport::SecurityUtils.secure_compare(given, expected)
  end
end
