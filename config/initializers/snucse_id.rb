# Loads and validates config/oidc.yml at boot so a missing or malformed key
# stops the process instead of failing the first sign-in.
Rails.application.config.to_prepare { SnucseId.settings }
