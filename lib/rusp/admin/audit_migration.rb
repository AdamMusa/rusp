# The admin's audit log table (Rusp::Admin): its migration alone, which the
# db: tasks load without the rest of the admin.
module Rusp
  class CreateRuspAdminAudit < Migration
    def change
      create_table :rusp_admin_audit do |t|
        t.string :user_id
        t.string :user_label
        t.string :action, null: false
        t.string :resource, null: false
        t.string :record_id
        t.string :record_label
        t.text :changes
        t.string :ip
        t.datetime :created_at
      end
      add_index :rusp_admin_audit, [:resource, :record_id]
      add_index :rusp_admin_audit, :created_at
    end
  end
  MIGRATIONS << CreateRuspAdminAudit.new(130, "create rusp_admin_audit")
end
