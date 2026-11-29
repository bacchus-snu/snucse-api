class AddIdSubAndConsentToUsers < ActiveRecord::Migration[8.1]
  # MySQL commits each schema change by itself, so a run that failed halfway
  # is run again over what it did.
  def change
    add_column :users, :id_sub, :string, if_not_exists: true
    add_column :users, :privacy_consented_at, :datetime, if_not_exists: true
    add_index :users, :id_sub, unique: true, algorithm: :inplace, if_not_exists: true
  end
end
