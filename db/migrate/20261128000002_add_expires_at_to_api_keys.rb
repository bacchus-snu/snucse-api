class AddExpiresAtToApiKeys < ActiveRecord::Migration[8.1]
  # MySQL commits each schema change by itself, so a run that failed halfway
  # is run again over what it did.
  def change
    add_column :api_keys, :expires_at, :datetime, if_not_exists: true

    # One set-based statement: existing keys get the lifetime new keys get, counted from their issue.
    # It writes only keys without an expiry, so a key that has one, from an earlier run or from issue, keeps it.
    # Reverting drops the column together with these values, so there is nothing further to undo.
    reversible do |dir|
      dir.up do
        execute "UPDATE api_keys SET expires_at = DATE_ADD(created_at, INTERVAL 30 DAY) WHERE expires_at IS NULL"
      end
    end

    add_index :api_keys, :expires_at, algorithm: :inplace, if_not_exists: true
  end
end
