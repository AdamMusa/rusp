Rusp.migration 20261222170223, "create products" do
  create_table :products do |t|
    t.string :name
    t.float :price
    t.references :category, null: false, foreign_key: { on_delete: :cascade }
    t.integer :size_bytes
    t.string :released_on
    t.string :kind
    t.text :description
    t.timestamps
  end
end
