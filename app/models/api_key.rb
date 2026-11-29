class ApiKey < ApplicationRecord
  LIFETIME = 30.days

  belongs_to :user
  before_create :generate_access_token, :set_expiry

  # A key without an expiry is never usable.
  scope :usable, -> { where(revoked_at: nil).where("api_keys.expires_at > ?", Time.current) }

  def revoked?
    self.revoked_at != nil
  end

  def usable?
    revoked_at.nil? && !expires_at.nil? && expires_at.future?
  end

  def revoke!
    self.update(revoked_at: Time.now)
  end

private

  def generate_access_token
    begin
      self.access_token = SecureRandom.hex
    end while self.class.exists?(access_token: access_token)
  end

  def set_expiry
    self.expires_at = Time.current + LIFETIME
  end
end
