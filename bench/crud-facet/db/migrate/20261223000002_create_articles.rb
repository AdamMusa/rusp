Facet.migration 20261223000002, "create articles" do
  create_table :articles do |t|
    t.string :title, null: false, limit: 200
    t.text :body
    t.references :author, null: false, foreign_key: true
    t.boolean :published, null: false, default: false
    t.timestamps null: false
  end
end
