# `revert` undoes a block (here: a table that is created and reverted in one go).
class RevertExample < ActiveRecord::Migration
  def change
    create_table :scratch_notes do |t|
      t.string :note
    end
    revert do
      create_table :scratch_notes do |t|
        t.string :note
      end
    end
  end
end
