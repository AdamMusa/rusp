Rusp.migration 20261222165959, "create publishers" do
  create_table :publishers do |t|
    t.string :name
    t.timestamps
  end
  add_reference :books, :publisher, foreign_key: { on_delete: :nullify }
end
