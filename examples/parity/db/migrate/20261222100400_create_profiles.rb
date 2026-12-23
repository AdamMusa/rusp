class CreateProfiles < ActiveRecord::Migration[8.0]
  def change
    create_table :profiles do |t|
      t.references :author, foreign_key: true
      t.string :bio
      t.timestamps
    end
    create_table :avatars do |t|
      t.references :profile, foreign_key: true
      t.string :url
    end
  end
end
