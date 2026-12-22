# Reversible schema changes: each is undone automatically by db:rollback.
Facet.migration 20261222170000, "books isbn and defaults" do
  add_column :books, :isbn, :string
  add_index :books, :isbn, unique: true
  rename_column :authors, :bio, :biography
  change_column_default :books, :pages, from: nil, to: 100
  add_column :books, :editor_id, :integer
  add_foreign_key :books, :authors, column: :editor_id, on_delete: :nullify
end
