Rusp.migration 20261222155102, "create messages" do
  create_table :messages do |t|
    t.string :room
    t.text :body
    t.references :user, null: false, foreign_key: { on_delete: :cascade }
    t.timestamps
  end
end
