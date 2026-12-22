Facet.migration 20261222165957, "create categories" do
  create_table :categories do |t|
    t.string :name
    t.timestamps
  end
  create_join_table :books, :categories
end
