Apipie.configure do |config|
  config.app_name                = "Snucse"
  config.api_base_url            = "/api"
  config.doc_base_url            = "/apipie"
  # where is your API defined?
  config.api_controllers_matcher = "#{Rails.root}/app/controllers/**/*_controller.rb"
end

# Apipie binds a validator when a parameter is declared, so the application's
# validators must be registered before any controller loads.
Rails.application.config.to_prepare { ParameterValidator }
