Facet.migration 20261222165949, "create authors" do
  create_table :authors do |t|
    t.string :name, null: false
    t.text :bio
    t.integer :books_count, default: 0
    t.integer :comments_count, default: 0
    t.timestamps
  end
  add_index :authors, :name
end
