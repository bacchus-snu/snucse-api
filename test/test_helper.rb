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

  # Runs the block with the tables of `models` in the three-byte UTF-8 of a
  # database created with utf8mb3: for this connection each is shadowed by
  # a temporary table of the same name, columns, indexes and rows. Creating
  # and dropping a temporary table leaves the test's transaction open.
  def with_three_byte_tables(*models)
    connection = ActiveRecord::Base.lease_connection
    models.each do |model|
      table = connection.quote_table_name(model.table_name)
      rows = connection.quote_table_name("#{model.table_name}_rows")
      definition = connection.select_rows("SHOW CREATE TABLE #{table}").first.last
      connection.execute("CREATE TEMPORARY TABLE #{rows} SELECT * FROM #{table}")
      connection.execute(definition.sub(/\ACREATE TABLE/, "CREATE TEMPORARY TABLE")
                                   .gsub("utf8mb4_0900_ai_ci", "utf8mb3_general_ci").gsub("utf8mb4", "utf8mb3"))
      connection.execute("INSERT INTO #{table} SELECT * FROM #{rows}")
      connection.execute("DROP TEMPORARY TABLE #{rows}")
      model.reset_column_information
      raise "#{table} is not shadowed in utf8mb3" unless model.columns.filter_map(&:collation).uniq == ["utf8mb3_general_ci"]
    end
    yield
  ensure
    models.each do |model|
      connection.execute("DROP TEMPORARY TABLE IF EXISTS #{connection.quote_table_name("#{model.table_name}_rows")}")
      connection.execute("DROP TEMPORARY TABLE IF EXISTS #{connection.quote_table_name(model.table_name)}")
      model.reset_column_information
    end
  end

  # The statements the block sends to the database.
  def statements_during
    statements = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") { |event| statements << event.payload[:sql] }
    yield
    statements
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber)
  end
end
