class CreateComments < ActiveRecord::Migration[8.0]
  def change
    create_table :comments do |t|
      t.references :post, foreign_key: true
      t.string :body, null: false
      t.boolean :approved, default: true
      t.timestamps
    end
  end
end
