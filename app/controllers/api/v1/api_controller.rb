class Api::V1::ApiController < ApplicationController
  include ActionController::HttpAuthentication::Token::ControllerMethods
  before_action :check_api_key, :check_user_level

  # An expired, revoked or unknown token, or one of a user who is gone, gets
  # the same answer; the client signs in again on a 401. @api_key and @user are
  # set exactly when the request is authenticated.
  def check_api_key
    authenticate_or_request_with_http_token do |token, options|
      # A token is stored as it was issued, so text that its column cannot
      # hold is none, and a lookup carrying it would fail or look for
      # something other than it.
      api_key = ApiKey.find_by(access_token: token) if ApiKey.fits_column?("access_token", token)
      # The column compares as its collation does, so another case or accent of
      # a token finds its key; only the exact bytes are the token.
      user = api_key.user if api_key&.usable? && ActiveSupport::SecurityUtils.secure_compare(api_key.access_token, token)
      render_unauthorized and return if user.nil?

      @api_key = api_key
      @user = user
    end
  end

  def check_user_level
    render json: {}, status: :forbidden unless @user and @user.active?
  end

  def render_unauthorized
    render json: {}, status: :unauthorized
  end

  rescue_from Apipie::ParamMissing do |exception|
    json = {
      exception.param.name => "required"
    }
    render status: :bad_request, json: {
      errors: json
    }
  end

  rescue_from Apipie::ParamMultipleMissing do |exception|
    errors = exception.params.to_h { |param| [param.name, "required"] }
    render status: :bad_request, json: { errors: errors }
  end

  rescue_from Apipie::ParamInvalid do |exception|
    json = {
      exception.param.to_s => "invalid"
    }
    render status: :bad_request, json: {
      errors: json
    }
  end

  rescue_from ActiveRecord::RecordNotFound do |exception|
    render status: :not_found, json: {}
  end

  rescue_from ActiveRecord::RecordInvalid do |exception|
    render status: :bad_request, json: {
      errors: exception.record.errors.messages
    }
  end
end
