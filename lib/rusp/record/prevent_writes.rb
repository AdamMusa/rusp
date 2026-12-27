# ActiveRecord::Base.while_preventing_writes { ... } (or a model's): inside
# the block a write -- a save, insert_all, an INSERT/UPDATE/DELETE or DDL
# through execute -- raises ActiveRecord::ReadOnlyError; reads run.
# Loaded only for an app or gem that calls it (cli/rusp.rb): every other
# program's write path has no check.
module Rusp
  class ReadOnlyError < Error; end

  $rusp_preventing_writes = false

  module DB
    class << self
      alias_method :rusp_write_unchecked, :write
      alias_method :rusp_write_rows_unchecked, :write_rows
      alias_method :rusp_execute_unchecked, :execute
    end

    def self.write(sql, binds)
      refuse_write(sql) if $rusp_preventing_writes
      rusp_write_unchecked(sql, binds)
    end

    def self.write_rows(sql, binds)
      refuse_write(sql) if $rusp_preventing_writes
      rusp_write_rows_unchecked(sql, binds) { |st| yield st }
    end

    #: (String, ?Array[untyped]) -> Array[Hash[String, untyped]]
    def self.execute(sql, binds = [])
      refuse_write(sql) if $rusp_preventing_writes && write_sql?(sql)
      rusp_execute_unchecked(sql, binds)
    end

    #: (String) -> void
    def self.refuse_write(sql)
      raise ReadOnlyError, "Write query attempted while in readonly mode: #{sql}"
    end

    #: (String) -> bool
    def self.write_sql?(sql)
      sql.match?(/\A\s*(INSERT|UPDATE|DELETE|REPLACE|UPSERT|CREATE|DROP|ALTER|TRUNCATE)\b/i)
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
