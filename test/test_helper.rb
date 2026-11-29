ENV['RAILS_ENV'] ||= 'test'
require File.expand_path('../../config/environment', __FILE__)
# Taken before any test can load the module by reference.
VALIDATORS_REGISTERED_AT_BOOT = Object.autoload?(:ParameterValidator).nil?
require 'rails/test_help'

class ActiveSupport::TestCase
  # Setup all fixtures in test/fixtures/*.yml for all tests in alphabetical order.
  fixtures :all

  setup do
    $redis.flushdb
  end

  # Add more helper methods to be used by all tests here...
  def set_access_token(token="abcdef0123456789abcdef")
    @request.headers["Authorization"] = "Token token=\"#{token}\""
  end

  def set_incorrect_access_token
    set_access_token("0123456789abcdef")
  end

  def set_revoked_access_token
    set_access_token("fedcba9876543210fedcba")
  end

  def reset_search_index(model)
    model.__elasticsearch__.create_index!(force: true)
    model.find_each { |record| record.__elasticsearch__.index_document }
    model.__elasticsearch__.refresh_index!
  end
end
