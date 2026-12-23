class CreateDocumentsAndShelves < ActiveRecord::Migration[8.0]
  def change
    create_table :documents do |t|
      t.string :name
      t.boolean :archived, default: false
      t.timestamps
    end
    create_table :shelves do |t|
      t.string :name
      t.timestamps
    end
    create_table :books do |t|
      t.references :shelf, foreign_key: true
      t.string :title
      t.timestamps
    end
    create_table :lockers do |t|
      t.string :name
      t.timestamps
    end
    create_table :keys do |t|
      t.references :locker, foreign_key: true
      t.string :code
    end
  end
end
