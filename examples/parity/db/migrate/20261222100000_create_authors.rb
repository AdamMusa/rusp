class CreateAuthors < ActiveRecord::Migration
  def change
    create_table :authors do |t|
      t.string :name, null: false
      t.string :email
      t.integer :posts_count, default: 0
      t.timestamps
    end
    add_index :authors, :email, unique: true
  end
end
