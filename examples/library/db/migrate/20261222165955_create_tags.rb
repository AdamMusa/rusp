Facet.migration 20261222165955, "create tags" do
  create_table :tags do |t|
    t.string :name
    t.timestamps
  end
end
