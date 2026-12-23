class CreateVehiclesAndEntries < ActiveRecord::Migration[8.0]
  def change
    create_table :vehicles do |t|
      t.string :type
      t.string :name
      t.integer :wheels, default: 4
      t.timestamps
    end
    create_table :entries do |t|
      t.references :entryable, polymorphic: true
      t.string :title
      t.timestamps
    end
    create_table :messages do |t|
      t.string :subject
    end
    create_table :photos do |t|
      t.string :url
    end
  end
end
