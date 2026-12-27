# ActiveRecord::Base.while_preventing_writes { ... } (or a model's): inside
# the block a write -- a save, insert_all, an INSERT/UPDATE/DELETE or DDL
# through execute -- raises ActiveRecord::ReadOnlyError; reads run.
# Loaded, with -D RUSP_PREVENT_WRITES=true (the check in DB.write and
# DB.execute), only for an app or gem that calls it (cli/rusp.rb).
module Rusp
  class ReadOnlyError < Error; end

  $rusp_preventing_writes = false

  module DB
    #: (String) -> void
    def self.refuse_write(sql)
      raise ReadOnlyError, "Write query attempted while in readonly mode: #{sql}"
    end
  end

  class Record
    def self.while_preventing_writes(enabled = true)
      was = $rusp_preventing_writes
      $rusp_preventing_writes = enabled
      begin
        yield
      ensure
        $rusp_preventing_writes = was
      end
    end

    def self.preventing_writes?
      $rusp_preventing_writes
    end
  end
end

module ActiveRecord
  ReadOnlyError = Rusp::ReadOnlyError
end
