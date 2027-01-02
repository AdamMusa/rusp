Rusp.migration 20261222213161, "create reviews" do
  create_table :reviews do |t|
    t.references :product, null: false, foreign_key: { on_delete: :cascade }
    t.string :author_name
    t.integer :rating
    t.text :body
    t.timestamps
  end
end
