class CreatePosts < ActiveRecord::Migration[8.0]
  def change
    create_table :posts do |t|
      t.references :author, foreign_key: true
      t.string :title, null: false, limit: 120
      t.text :body
      t.integer :status, default: 0
      t.boolean :published, default: false
      t.integer :comments_count, default: 0
      t.integer :views, default: 0
      t.integer :lock_version, default: 0
      t.datetime :published_at
      t.timestamps
    end
    add_index :posts, [:author_id, :title], unique: true
  end
end
