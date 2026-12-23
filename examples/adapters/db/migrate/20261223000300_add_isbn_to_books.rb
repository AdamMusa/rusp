# The last migration: the test rolls it back and applies it again.
class AddIsbnToBooks < ActiveRecord::Migration[8.0]
  def change
    add_column :books, :isbn, :string, limit: 13
    add_index :books, :isbn, unique: true
    change_column_default :books, :pages, from: nil, to: 0
  end
end
