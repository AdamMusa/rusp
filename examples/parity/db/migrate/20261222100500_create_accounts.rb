class CreateAccounts < ActiveRecord::Migration[8.0]
  def change
    create_table :accounts do |t|
      t.string :email, null: false
      t.string :password_digest
      t.string :auth_token
      t.string :ssn
      t.string :nickname
      t.text :preferences
      t.text :settings
      t.integer :price_cents
      t.string :plan, default: "free"
      t.integer :role, default: 0
      t.string :terms_version
      t.date :starts_on
      t.date :ends_on
      t.integer :age
      t.timestamps
    end
    add_index :accounts, :email, unique: true
    add_index :accounts, :auth_token, unique: true
  end
end
