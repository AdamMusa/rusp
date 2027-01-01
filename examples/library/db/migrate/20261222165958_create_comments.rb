Rusp.migration 20261222165958, "create comments" do
  create_table :comments do |t|
    t.text :body
    t.references :commentable, polymorphic: true, null: false
    t.timestamps
  end
end
