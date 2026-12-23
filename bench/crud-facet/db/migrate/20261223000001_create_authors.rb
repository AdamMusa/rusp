Facet.migration 20261223000001, "create authors" do
  create_table :authors do |t|
    t.string :name, null: false
    t.timestamps null: false
  end
end
