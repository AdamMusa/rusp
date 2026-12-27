class CreatePostsAndItems < ActiveRecord::Migration[8.0]
  def change
    create_table :posts do |t|
      t.string :title
      t.timestamps
    end
    create_table :items do |t|
      t.string :name
      t.integer :price_cents
      t.timestamps
    end
  end
end
