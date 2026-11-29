module SnucseId
  # The identity provider's answer could not be obtained or cannot be trusted.
  class Error < StandardError; end

  def self.settings
    @settings ||= Settings.from_config(Rails.application.config_for(:oidc))
  end
end
