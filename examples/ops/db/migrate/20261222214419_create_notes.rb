Facet.migration 20261222214419, "create notes" do
  create_table :notes do |t|
    t.string :title
    t.text :body
    t.timestamps
  end
end
