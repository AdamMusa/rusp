Facet.migration 20261222165950, "create members" do
  create_table :members do |t|
    t.string :name
    t.datetime :deleted_at
    t.timestamps
  end
  add_index :members, :deleted_at
end
