Facet.migration 20261222165954, "create reviews" do
  create_table :reviews do |t|
    t.references :book
    t.integer :rating
    t.text :body
    t.timestamps
  end
end
