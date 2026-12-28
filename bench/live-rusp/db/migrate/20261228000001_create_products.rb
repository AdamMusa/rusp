Rusp.migration 20261228000001, "create products" do
  create_table :products do |t|
    t.string :name
    t.float :price
    t.timestamps
  end
end
