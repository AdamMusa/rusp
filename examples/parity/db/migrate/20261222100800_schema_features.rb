# change_table, check constraints, a generated column, reversible and up/down.
class SchemaFeatures < ActiveRecord::Migration[8.0]
  def change
    change_table :authors do |t|
      t.string :nickname
      t.integer :rank, default: 0
      t.index :nickname
    end
    create_table :products do |t|
      t.string :name, null: false
      t.integer :price, default: 0
      t.integer :quantity, default: 1
      t.virtual :total, type: :integer, as: "price * quantity", stored: true
      t.check_constraint "price >= 0", name: "price_not_negative"
      t.timestamps
    end
    add_check_constraint :books, "length(title) > 0", name: "title_present"
    # "rank" quoted: a reserved word in MySQL 8
    reversible do |dir|
      dir.up { execute 'UPDATE authors SET "rank" = 1' }
      dir.down { }
    end
  end
end
