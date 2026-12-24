Facet.migration 20261223214608, "create projects" do
  create_table :projects do |t|
    t.string :name
    t.timestamps
  end
end
