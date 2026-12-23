class CreateAuthorsAndBooks < ActiveRecord::Migration[8.0]
  def change
    create_table :authors do |t|
      t.string :name, null: false
      t.string :email
      t.timestamps
    end
    add_index :authors, :name, unique: true
    create_table :books do |t|
      t.references :author, null: false, foreign_key: true
      t.string :title, null: false, limit: 100
      t.integer :pages
      t.bigint :big
      t.float :rating
      t.decimal :price, precision: 10, scale: 2
      t.boolean :in_print, default: false
      t.text :notes
      t.date :published_on
      t.datetime :released_at
      t.json :meta
      t.binary :cover
      t.timestamps
    end
  end
end
