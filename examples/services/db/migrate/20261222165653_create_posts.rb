Rusp.migration 20261222165653, "create posts" do
  create_table :posts do |t|
    t.string :title
    t.text :body
    t.references :user, null: false, foreign_key: { on_delete: :cascade }
    t.timestamps
  end
end
