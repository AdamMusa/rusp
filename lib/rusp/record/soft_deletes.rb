# Soft deletes: rows marked deleted_at instead of removed:
#
#   class Post < ApplicationRecord
#     soft_deletes                     # a nullable `deleted_at` datetime column
#     # soft_deletes column: :discarded_at
#   end
#
#   post.destroy            # UPDATE posts SET deleted_at = now (destroy callbacks run)
#   post.deleted?           # true (also trashed?)
#   Post.all / Post.find    # leave deleted rows out (a default scope)
#   Post.with_deleted       # every row;  Post.only_deleted: the deleted ones
#   post.restore            # deleted_at = NULL again (no callbacks, like update_column)
#   post.really_destroy!    # DELETE, with dependents
#
# `rusp build` expands the `soft_deletes` line of a model (see
# RuspCLI.expand_model_macros in cli/rusp.rb) into a default scope, an
# `include Rusp::SoftDeletes` and the class methods, so nothing here is
# looked up by name at run time.
module Rusp
  module SoftDeletes
    # Soft: stamps the column inside the destroy callbacks. A second destroy
    # of a deleted record does nothing (really_destroy! deletes the row).
    def destroy
      return super if @rusp_really_destroy == true
      raise ReadOnlyRecord, "#{self.class.name} is marked as readonly" if readonly?
      return self if deleted?
      col = soft_delete_column
      ok = false
      stamp = Record.now_for(self.class.table_info, col)
      DB.transaction do
        ok = rusp_callback_chain("destroy", "destroy") do
          DB.execute("UPDATE " + self.class.quoted_table + " SET " + DB.quote_name(col) + " = ? WHERE " + self.class.quoted_table + ".\"id\" = ?", [stamp, id])
          true
        end
        raise Rollback unless ok
      end
      return false unless ok
      set_loaded_value(col, stamp)
      DB.after_commit(self, "destroy")
      self
    end

    def destroy!
      raise RecordNotDestroyed.new("Failed to destroy #{self.class.name} with id=#{id}", self) if destroy == false
      self
    end

    # DELETE FROM, with `dependent:` associations and every destroy callback.
    def really_destroy!
      @rusp_really_destroy = true
      r = destroy
      raise RecordNotDestroyed.new("Failed to destroy #{self.class.name} with id=#{id}", self) if r == false
      self
    end

    alias force_destroy really_destroy!

    # Undeletes the row (no callbacks, like update_column).
    def restore
      return true unless deleted?
      DB.execute("UPDATE " + self.class.quoted_table + " SET " + DB.quote_name(soft_delete_column) + " = NULL WHERE " + self.class.quoted_table + ".\"id\" = ?", [id])
      set_loaded_value(soft_delete_column, nil)
      true
    end

    def deleted?
      v = read_attribute(soft_delete_column)
      !v.nil? && !v.to_s.empty?
    end

    def trashed?
      deleted?
    end
  end
end
