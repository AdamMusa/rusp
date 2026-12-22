Facet.migration 20261222165958, "create comments" do
  create_table :comments do |t|
    t.text :body
    t.references :commentable, polymorphic: true
    t.timestamps
  end
end
