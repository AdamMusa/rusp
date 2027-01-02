Rusp.migration 20261222165652, "create sessions" do
  create_table :sessions do |t|
    t.references :user, null: false, foreign_key: { on_delete: :cascade }
    t.string :token, null: false
    t.string :ip_address
    t.string :user_agent
    t.timestamps
  end
  add_index :sessions, :token, unique: true
end
