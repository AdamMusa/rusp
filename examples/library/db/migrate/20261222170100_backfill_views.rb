# Data migration with explicit up/down blocks.
Facet.migration 20261222170100, "backfill views" do
  up do
    execute "UPDATE books SET views = 0 WHERE views IS NULL"
    create_table :audit_notes do |t|
      t.string :note
    end
  end
  down do
    drop_table :audit_notes
  end
end
