class AddIdSubAndConsentToUsers < ActiveRecord::Migration[8.1]
  def change
    add_column :users, :id_sub, :string
    add_column :users, :privacy_consented_at, :datetime
    add_index :users, :id_sub, unique: true, algorithm: :inplace
  end
end
