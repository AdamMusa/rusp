Rusp.migration 20261222165954, "create reviews" do
  create_table :reviews do |t|
    t.references :book, null: false, foreign_key: { on_delete: :cascade }
    t.integer :rating
    t.text :body
    t.timestamps
  end
end
