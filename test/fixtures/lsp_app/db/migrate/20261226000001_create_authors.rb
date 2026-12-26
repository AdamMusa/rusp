Rusp.migration 20261226000001, "create authors" do
  create_table :authors do |t|
    t.string :name
    t.timestamps
  end
end
