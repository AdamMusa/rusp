Facet.migration 20261222155102, "create messages" do
  create_table :messages do |t|
    t.string :room
    t.text :body
    t.references :user
    t.timestamps
  end
end
