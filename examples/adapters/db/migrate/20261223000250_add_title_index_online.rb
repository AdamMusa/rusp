# An index built while the table takes writes: outside a transaction
# (disable_ddl_transaction!), CONCURRENTLY on PostgreSQL, ALGORITHM=INPLACE
# LOCK=NONE on MySQL; SQLite builds it as usual.
class AddTitleIndexOnline < ActiveRecord::Migration
  disable_ddl_transaction!

  def change
    if Rusp::DB.postgresql?
      add_index :books, :title, algorithm: :concurrently
    elsif Rusp::DB.mysql?
      add_index :books, :title, algorithm: :inplace, lock: :none
    else
      add_index :books, :title
    end
  end
end
