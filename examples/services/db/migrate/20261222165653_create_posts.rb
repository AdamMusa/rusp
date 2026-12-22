Facet.migration 20261222165653, "create posts" do
  create_table :posts do |t|
    t.string :title
    t.text :body
    t.references :user
    t.timestamps
  end
end
