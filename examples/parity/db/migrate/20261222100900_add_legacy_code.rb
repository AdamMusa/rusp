class AddLegacyCode < ActiveRecord::Migration[8.0]
  def up
    add_column :tags, :legacy_code, :string, default: "none"
  end

  def down
    remove_column :tags, :legacy_code
  end
end
