Facet.migration 20261222170224, "create messages" do
  create_table :messages do |t|
    t.string :body
    t.string :room
    t.timestamps
  end
end
