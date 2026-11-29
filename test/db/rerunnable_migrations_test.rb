require "test_helper"
require Rails.root.join("db/migrate/20261128000001_add_id_sub_and_consent_to_users").to_s
require Rails.root.join("db/migrate/20261128000002_add_expires_at_to_api_keys").to_s

# MySQL commits each change of the schema by itself, so a migration that
# fails halfway keeps what it did before the failure. Each migration runs
# here twice, in a database of its own, over a schema that holds part of it.
class RerunnableMigrationsTest < ActiveSupport::TestCase
  # Schema changes end any open transaction.
  self.use_transactional_tests = false

  DATABASE = "snucse_test_migrations".freeze

  class Scratch < ActiveRecord::Base
    self.abstract_class = true
  end

  setup do
    ActiveRecord::Base.lease_connection.recreate_database(DATABASE, charset: "utf8mb4")
    Scratch.establish_connection(ActiveRecord::Base.connection_db_config.configuration_hash.merge(database: DATABASE))
    @connection = Scratch.lease_connection
  end

  teardown do
    Scratch.remove_connection
    ActiveRecord::Base.lease_connection.drop_database(DATABASE)
  end

  def migrate(migration, direction)
    instance = migration.new
    instance.suppress_messages { instance.exec_migration(@connection, direction) }
  end

  def indexes_on(table, column)
    @connection.indexes(table).select { |index| index.columns == [column] }
  end

  def test_the_users_migration_runs_again_over_what_it_did_before_failing
    done = {
      "nothing" => [],
      "the subject's column" => [-> { @connection.add_column :users, :id_sub, :string }],
      "both columns" => [-> { @connection.add_column :users, :id_sub, :string },
                         -> { @connection.add_column :users, :privacy_consented_at, :datetime }],
      "all of it" => [-> { @connection.add_column :users, :id_sub, :string },
                      -> { @connection.add_column :users, :privacy_consented_at, :datetime },
                      -> { @connection.add_index :users, :id_sub, unique: true }]
    }

    done.each do |name, steps|
      @connection.create_table(:users, id: :integer, force: true) do |t|
        t.string :username
        t.integer :level, default: 0
        t.timestamps precision: nil
      end
      steps.each(&:call)

      2.times { migrate(AddIdSubAndConsentToUsers, :up) }

      assert @connection.column_exists?(:users, :id_sub, :string), name
      assert @connection.column_exists?(:users, :privacy_consented_at, :datetime), name
      assert_equal [true], indexes_on(:users, "id_sub").map(&:unique), name
    end

    migrate(AddIdSubAndConsentToUsers, :down)

    assert_not @connection.column_exists?(:users, :id_sub)
    assert_not @connection.column_exists?(:users, :privacy_consented_at)
  end

  def test_the_token_migration_runs_again_over_what_it_did_before_failing
    backfill = "UPDATE api_keys SET expires_at = DATE_ADD(created_at, INTERVAL 30 DAY) WHERE expires_at IS NULL"
    done = {
      "nothing" => [],
      "the column" => [-> { @connection.add_column :api_keys, :expires_at, :datetime }],
      "the column and its values" => [-> { @connection.add_column :api_keys, :expires_at, :datetime },
                                      -> { @connection.execute(backfill) }],
      "all of it" => [-> { @connection.add_column :api_keys, :expires_at, :datetime },
                      -> { @connection.execute(backfill) },
                      -> { @connection.add_index :api_keys, :expires_at }]
    }

    done.each do |name, steps|
      @connection.create_table(:api_keys, id: :integer, force: true) do |t|
        t.integer :user_id
        t.string :access_token
        t.datetime :revoked_at, precision: nil
        t.timestamps precision: nil
      end
      @connection.execute("INSERT INTO api_keys (user_id, access_token, created_at, updated_at) VALUES " \
                          "(1, 'old', '2026-09-01 10:00:00', '2026-09-01 10:00:00'), " \
                          "(2, 'recent', '2026-11-27 10:00:00', '2026-11-27 10:00:00')")
      steps.each(&:call)
      if @connection.column_exists?(:api_keys, :expires_at)
        # A key issued by the new code between the two runs.
        @connection.execute("INSERT INTO api_keys (user_id, access_token, expires_at, created_at, updated_at) " \
                            "VALUES (3, 'issued', '2026-12-28 09:00:00', '2026-11-28 09:00:00', '2026-11-28 09:00:00')")
      end

      2.times { migrate(AddExpiresAtToApiKeys, :up) }

      expiries = @connection.select_rows("SELECT access_token, DATE_FORMAT(expires_at, '%Y-%m-%d %H:%i:%s') " \
                                         "FROM api_keys ORDER BY id").to_h
      expected = { "old" => "2026-10-01 10:00:00", "recent" => "2026-12-27 10:00:00" }
      expected["issued"] = "2026-12-28 09:00:00" if expiries.key?("issued")
      assert_equal expected, expiries, name
      assert_equal [false], indexes_on(:api_keys, "expires_at").map(&:unique), name
    end

    migrate(AddExpiresAtToApiKeys, :down)

    assert_not @connection.column_exists?(:api_keys, :expires_at)
  end
end
