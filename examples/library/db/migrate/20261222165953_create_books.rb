Rusp.migration 20261222165953, "create books" do
  create_table :books do |t|
    t.string :title, null: false
    t.text :summary
    t.references :author, null: false, foreign_key: { on_delete: :cascade }
    t.integer :status, default: 0
    t.integer :pages
    t.float :price
    t.integer :views, default: 0
    t.boolean :featured, default: false
    t.integer :reviews_count, default: 0
    t.integer :comments_count, default: 0
    t.integer :lock_version, default: 0
    t.timestamps
  end
  add_index :books, :status
end
