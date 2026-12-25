Facet.migration 20261224120000, "create todos" do
  create_table :todos do |t|
    t.string :title
    t.timestamps
  end
end
