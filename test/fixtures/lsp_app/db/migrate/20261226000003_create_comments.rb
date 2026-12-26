Rusp.migration 20261226000003, "create comments" do
  create_table :comments do |t|
    t.references :post
    t.text :body
    t.timestamps
  end
end
