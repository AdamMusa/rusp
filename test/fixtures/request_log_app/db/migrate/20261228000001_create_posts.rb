Rusp.migration 20261228000001, "create posts" do
  create_table :posts do |t|
    t.string :title, null: false
    t.text :body
    t.string :password_digest
    t.timestamps
  end
end
