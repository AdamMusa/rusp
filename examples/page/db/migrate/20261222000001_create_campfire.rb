# The schema bench/page/seed.rb creates (the app never migrates the
# benchmark database; this is what `rusp build` reads the columns from).
Rusp.migration 20261222000001, "create campfire" do
  create_table :users do |t|
    t.string :name, null: false
    t.timestamps
  end
  create_table :rooms do |t|
    t.string :name, null: false
    t.timestamps
  end
  create_table :messages do |t|
    t.references :room, null: false, foreign_key: { on_delete: :cascade }
    t.references :user, null: false, foreign_key: { on_delete: :cascade }
    t.text :body, null: false
    t.timestamps
  end
  add_index :messages, [:room_id, :created_at]
end
