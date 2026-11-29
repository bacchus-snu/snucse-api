module SnucseId
  def self.settings
    @settings ||= Settings.from_config(Rails.application.config_for(:oidc))
  end
end
