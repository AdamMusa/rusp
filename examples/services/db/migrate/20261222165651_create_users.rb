Facet.migration 20261222165651, "create users" do
  create_table :users do |t|
    t.string :email, null: false
    t.string :password_digest, null: false
    t.timestamps
  end
  add_index :users, :email, unique: true
end
