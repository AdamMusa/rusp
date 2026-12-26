Rusp.migration 20261225000000, "create items" do
  create_table :items do |t|
    t.string :name
    t.timestamps
  end
end
