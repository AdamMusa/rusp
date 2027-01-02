Rusp.migration 20261222165956, "create taggings" do
  create_table :taggings do |t|
    t.references :book, null: false, foreign_key: { on_delete: :cascade }
    t.references :tag, null: false, foreign_key: { on_delete: :cascade }
    t.timestamps
  end
  add_index :taggings, [:book_id, :tag_id], unique: true
end
