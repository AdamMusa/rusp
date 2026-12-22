Facet.migration 20261222165956, "create taggings" do
  create_table :taggings do |t|
    t.references :book
    t.references :tag
    t.timestamps
  end
  add_index :taggings, [:book_id, :tag_id], unique: true
end
