Rusp.migration 20261226000002, "create posts" do
  create_table :posts do |t|
    t.string :title
    t.text :body
    t.boolean :published
    t.references :author
    t.timestamps
  end
end
