# Be sure to restart your server when you modify this file.

# Configure sensitive parameters which will be filtered from the log file.
Rails.application.config.filter_parameters += [
  :password, :code, :state, :nonce, :ticket, :id_token, :access_token, :code_verifier
]

# The target of a redirect is logged with the values of its query filtered as
# above and its fragment as it is. A target that carries one of these, in
# either part, is not logged at all.
Rails.application.config.filter_redirect << /[?&#](?:state|nonce|ticket)=/
