Facet.migration 20261224000000, "create notes" do
  create_table :notes do |t|
    t.string :title
    t.timestamps
  end
end
