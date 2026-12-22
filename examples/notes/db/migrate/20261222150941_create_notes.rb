Facet.migration 20261222150941, "create notes" do
  create_table :notes do |t|
    t.string :title
    t.text :body
    t.boolean :pinned
    t.timestamps
  end
end
