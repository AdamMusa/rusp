Rusp.migration 20261222213160, "create products" do
  create_table :products do |t|
    t.string :name
    t.text :description
    t.references :category, null: false, foreign_key: { on_delete: :cascade }
    t.float :price
    t.integer :status, default: 0
    t.boolean :featured, default: false
    t.date :released_on
    t.integer :stock
    t.string :sku
    t.integer :lock_version, default: 0
    t.timestamps
  end
end
