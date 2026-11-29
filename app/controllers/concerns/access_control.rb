module AccessControl
  extend ActiveSupport::Concern

  # Raised by a check that refuses: it stops the action wherever the check is
  # called, and the user without access is answered as for a record that
  # does not exist.
  class Denied < StandardError; end

  included do
    rescue_from Denied do
      render json: {}, status: :not_found
    end
  end

  def check_profile(profile)
    return if @user.active?
    raise Denied if Follow.where(user_id: @user.id, profile_id: profile.id).empty?
  end

  def check_article(article)
    return if @user.active?
    raise Denied if (article.profiles & @user.profiles).empty?
  end

  def check_comment(comment)
    return if @user.active?
    check_article(comment.article)
  end
end
