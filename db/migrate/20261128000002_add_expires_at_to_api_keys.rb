class AddExpiresAtToApiKeys < ActiveRecord::Migration[8.1]
  def change
    add_column :api_keys, :expires_at, :datetime

    # One set-based statement: existing keys get the lifetime new keys get, counted from their issue.
    # Reverting drops the column together with these values, so there is nothing further to undo.
    reversible do |dir|
      dir.up do
        execute "UPDATE api_keys SET expires_at = DATE_ADD(created_at, INTERVAL 30 DAY) WHERE expires_at IS NULL"
      end
    end

    add_index :api_keys, :expires_at, algorithm: :inplace
  end
end
