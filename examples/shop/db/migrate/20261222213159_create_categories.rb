Facet.migration 20261222213159, "create categories" do
  create_table :categories do |t|
    t.string :name
    t.text :description
    t.timestamps
  end
end
