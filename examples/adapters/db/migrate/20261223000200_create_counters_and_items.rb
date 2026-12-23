class CreateCountersAndItems < ActiveRecord::Migration[8.0]
  def change
    create_table :counters do |t|
      t.string :name
      t.integer :value, default: 0, null: false
      t.integer :lock_version, default: 0, null: false
      t.timestamps
    end
    create_table :items do |t|
      t.string :sku, null: false
      t.integer :qty, default: 0
      t.timestamps
    end
    add_index :items, :sku, unique: true
    create_table :job_logs do |t|
      t.string :message
      t.timestamps
    end
  end
end
