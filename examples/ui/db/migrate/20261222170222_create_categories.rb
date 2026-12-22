Facet.migration 20261222170222, "create categories" do
  create_table :categories do |t|
    t.string :name
    t.timestamps
  end
end
