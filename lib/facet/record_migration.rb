# Migrations, rollback, seeds, schema dump and the db:* app commands.
#
#   Facet.migration 20261222120000, "create books" do      # a reversible `change`
#     create_table :books do |t|
#       t.string :title, null: false
#       t.references :author                                # author_id + FK + index
#       t.integer :status, default: 0
#       t.timestamps
#     end
#     add_index :books, :title
#   end
#
#   Facet.migration 20261222120100, "backfill" do           # explicit up/down
#     up   { execute "UPDATE books SET status = 1" }
#     down { execute "UPDATE books SET status = 0" }
#   end
#
#   ./bin/app db:migrate | db:rollback [STEPS] | db:seed | db:migrate:status | db:schema:dump
module Facet
  class IrreversibleMigration < Error; end

  class TableBuilder
    attr_reader :columns, :indexes, :index_uniques, :index_names

    def initialize(table = "", id: true)
      @table = table.to_s
      @columns = [""]
      @columns.clear
      @columns << "\"id\" INTEGER PRIMARY KEY AUTOINCREMENT" if id
      @indexes = [[""]]
      @indexes.clear
      @index_uniques = [false]
      @index_uniques.clear
      @index_names = [""]
      @index_names.clear
    end

    def column(name, type, null: true, default: nil, unique: false, index: false)
      sql = DB.quote_name(name) + " " + TableBuilder.sql_type(type)
      sql += " NOT NULL" unless null
      sql += " UNIQUE" if unique
      sql += " DEFAULT " + TableBuilder.literal(default) unless default.nil?
      @columns << sql
      index(name) if index
    end

    def string(*n, **o);   n.each { |x| column(x, :string, **o) }; end
    def text(*n, **o);     n.each { |x| column(x, :text, **o) }; end
    def integer(*n, **o);  n.each { |x| column(x, :integer, **o) }; end
    def bigint(*n, **o);   n.each { |x| column(x, :integer, **o) }; end
    def float(*n, **o);    n.each { |x| column(x, :float, **o) }; end
    def decimal(*n, **o);  n.each { |x| column(x, :decimal, **o) }; end
    def boolean(*n, **o);  n.each { |x| column(x, :boolean, **o) }; end
    def datetime(*n, **o); n.each { |x| column(x, :datetime, **o) }; end
    def date(*n, **o);     n.each { |x| column(x, :date, **o) }; end
    def time(*n, **o);     n.each { |x| column(x, :time, **o) }; end
    def json(*n, **o);     n.each { |x| column(x, :json, **o) }; end
    def binary(*n, **o);   n.each { |x| column(x, :binary, **o) }; end

    # t.references :author                      author_id INTEGER NOT NULL REFERENCES authors ON DELETE CASCADE, indexed
    # t.references :commentable, polymorphic: true   commentable_id + commentable_type, indexed together
    # t.references :editor, null: true, foreign_key: { to_table: :users }, on_delete: :nullify
    def references(n, null: false, foreign_key: true, polymorphic: false, index: true, to_table: nil, on_delete: :cascade)
      col = n.to_s + "_id"
      if polymorphic
        @columns << DB.quote_name(n.to_s + "_type") + " TEXT" + (null ? "" : " NOT NULL")
        @columns << DB.quote_name(col) + " INTEGER" + (null ? "" : " NOT NULL")
        index([n.to_s + "_type", col]) if index
        return
      end
      sql = DB.quote_name(col) + " INTEGER"
      sql += " NOT NULL" unless null
      if foreign_key
        target = to_table.nil? ? Inflect.pluralize(n.to_s) : to_table.to_s
        target = foreign_key[:to_table].to_s if foreign_key.is_a?(Hash) && foreign_key[:to_table]
        sql += TableBuilder.references_sql(target, on_delete)
      end
      @columns << sql
      index(col) if index
    end
    alias belongs_to references

    def timestamps(null: true)
      @columns << "\"created_at\" TEXT" + (null ? "" : " NOT NULL")
      @columns << "\"updated_at\" TEXT" + (null ? "" : " NOT NULL")
    end

    # t.index :email, unique: true / t.index [:a, :b]
    def index(cols, unique: false, name: nil)
      list = TableBuilder.names(cols)
      @indexes << list
      @index_uniques << (unique ? true : false)
      @index_names << (name.nil? ? TableBuilder.index_name(@table, list) : name.to_s)
    end

    def self.names(cols)
      out = [""]
      out.clear
      if cols.is_a?(Array)
        cols.each { |c| out << c.to_s }
      else
        out << cols.to_s
      end
      out
    end

    def self.index_name(table, list)
      "index_#{table}_on_#{list.join("_and_")}"
    end

    def self.references_sql(target, on_delete)
      s = " REFERENCES " + DB.quote_name(target) + "(\"id\")"
      case on_delete.to_s
      when "cascade" then s + " ON DELETE CASCADE"
      when "nullify" then s + " ON DELETE SET NULL"
      when "restrict" then s + " ON DELETE RESTRICT"
      else s
      end
    end

    def self.sql_type(t)
      case t.to_s
      when "boolean" then "BOOLEAN"
      when "integer", "references", "bigint" then "INTEGER"
      when "float", "decimal" then "REAL"
      when "binary" then "BLOB"
      else "TEXT"
      end
    end

    def self.literal(v)
      if v == true then "1"
      elsif v == false then "0"
      elsif v.is_a?(Integer) || v.is_a?(Float) then v.to_s
      else "'" + v.to_s.gsub("'", "''") + "'"
      end
    end
  end

  # One step to replay when a migration is reverted.
  class MigrationOp
    attr_reader :kind, :table, :a, :b, :list, :flag, :value, :block
    def initialize(kind, table, a = "", b = "", list = nil, flag = false, value = nil, block = nil)
      @kind = kind
      @table = table
      @a = a
      @b = b
      l = [""]
      l.clear
      list.each { |x| l << x } if list
      @list = l
      @flag = flag
      @value = value
      @block = block
    end
  end

  # A column as PRAGMA table_info and foreign_key_list describe it, for
  # the table rebuilds SQLite needs to change a column.
  class ColumnSpec
    attr_accessor :name, :type, :notnull, :default_sql, :pk, :unique, :ref_table, :on_delete
    def initialize(name, type)
      @name = name
      @type = type
      @notnull = false
      @default_sql = ""
      @pk = false
      @unique = false
      @ref_table = ""
      @on_delete = ""
    end

    def to_sql
      s = DB.quote_name(@name) + " " + (@type.empty? ? "TEXT" : @type)
      if @pk
        s += " PRIMARY KEY"
        s += " AUTOINCREMENT" if @type.upcase == "INTEGER"
        return s
      end
      s += " NOT NULL" if @notnull
      s += " UNIQUE" if @unique
      s += " DEFAULT " + @default_sql unless @default_sql.empty?
      unless @ref_table.empty?
        s += " REFERENCES " + DB.quote_name(@ref_table) + "(\"id\")"
        s += " ON DELETE " + @on_delete unless @on_delete.empty? || @on_delete == "NO ACTION"
      end
      s
    end
  end

  # reversible do |dir| dir.up { ... }; dir.down { ... } end
  class ReversibleDirection
    def initialize(migration, reverting)
      @migration = migration
      @reverting = reverting
    end

    def up(&block)
      @migration.run_block(block) unless @reverting
      nil
    end

    def down(&block)
      @migration.record_down(block) if @reverting
      nil
    end
  end

  class Migration
    attr_reader :version, :name

    def initialize(version, name, block)
      @version = version
      @name = name
      @block = block
      @inner = block
      @recording = false
      @ops = [MigrationOp.new("", "")]
      @ops.clear
    end

    def run
      @recording = false
      instance_eval(&@block)
    end

    # Undoes the migration: the `change` operations are recorded, then
    # their inverses run in reverse order (with the `down` blocks).
    def revert
      @ops.clear
      @recording = true
      begin
        instance_eval(&@block)
      ensure
        @recording = false
      end
      @ops.reverse.each { |op| replay(op) }
      @ops.clear
    end

    def reverting?
      @recording
    end

    def up(&block)
      run_block(block) unless @recording
      nil
    end

    # Blocks inside a migration (up/down/reversible) run with the
    # migration as self, like the migration's own block.
    def run_block(block)
      saved = @inner
      @inner = block
      begin
        instance_eval(&@inner)
      ensure
        @inner = saved
      end
      nil
    end

    def down(&block)
      record_down(block) if @recording
      nil
    end

    def reversible(&block)
      block.call(ReversibleDirection.new(self, @recording))
      nil
    end

    def record_down(block)
      @ops << MigrationOp.new("block", "", "", "", nil, false, nil, block)
    end

    def irreversible(what)
      raise IrreversibleMigration, "#{@version} #{@name}: #{what} cannot be reverted automatically; write up/down blocks"
    end

    def replay(op)
      case op.kind
      when "block" then run_block(op.block)
      when "drop_table" then drop_table(op.table)
      when "create_table" then create_table(op.table, &op.block)
      when "remove_column" then remove_column(op.table, op.a)
      when "add_column" then add_column(op.table, op.a, op.b, null: !op.flag, default: op.value)
      when "remove_index" then remove_index(op.table, name: op.a)
      when "add_index" then add_index(op.table, op.list, unique: op.flag, name: op.a)
      when "rename_column" then rename_column(op.table, op.a, op.b)
      when "rename_table" then rename_table(op.table, op.a)
      when "remove_reference" then remove_reference(op.table, op.a, polymorphic: op.flag)
      when "add_reference" then add_reference(op.table, op.a, polymorphic: op.flag)
      when "remove_timestamps" then remove_timestamps(op.table)
      when "add_timestamps" then add_timestamps(op.table)
      when "change_column_default" then change_column_default(op.table, op.a, op.value)
      when "change_column_null" then change_column_null(op.table, op.a, op.flag)
      when "remove_foreign_key" then remove_foreign_key(op.table, column: op.a)
      when "add_foreign_key" then add_foreign_key(op.table, op.a, column: op.b)
      end
    end

    def record(op)
      @ops << op
      nil
    end

    def schema_changed(table)
      TABLE_INFO.delete(table.to_s)
    end

    # ---- operations ----------------------------------------------------------------

    def create_table(name, id: true, force: false, &block)
      return record(MigrationOp.new("drop_table", name.to_s)) if @recording
      t = TableBuilder.new(name.to_s, id: id)
      block.call(t) if block
      DB.execute("DROP TABLE IF EXISTS " + DB.quote_name(name)) if force
      DB.execute("CREATE TABLE IF NOT EXISTS " + DB.quote_name(name) + " (" + t.columns.join(", ") + ")")
      t.indexes.each_with_index do |cols, i|
        add_index(name, cols, unique: t.index_uniques[i], name: t.index_names[i])
      end
      schema_changed(name)
    end

    # create_join_table :books, :categories  -> books_categories (book_id, category_id)
    def create_join_table(a, b, table_name: nil)
      ta = a.to_s
      tb = b.to_s
      jt = table_name.nil? ? [ta, tb].sort.join("_") : table_name.to_s
      return record(MigrationOp.new("drop_table", jt)) if @recording
      ca = Inflect.singularize(ta) + "_id"
      cb = Inflect.singularize(tb) + "_id"
      DB.execute("CREATE TABLE IF NOT EXISTS " + DB.quote_name(jt) + " (" +
                 DB.quote_name(ca) + " INTEGER NOT NULL" + TableBuilder.references_sql(ta, :cascade) + ", " +
                 DB.quote_name(cb) + " INTEGER NOT NULL" + TableBuilder.references_sql(tb, :cascade) + ")")
      add_index(jt, [ca, cb], unique: true)
      add_index(jt, cb)
      schema_changed(jt)
    end

    # drop_table :x is reversible only with the table's definition as a block.
    def drop_table(name, if_exists: true, &block)
      if @recording
        irreversible("drop_table :#{name} without a block") if block.nil?
        return record(MigrationOp.new("create_table", name.to_s, "", "", nil, false, nil, block))
      end
      DB.execute("DROP TABLE IF EXISTS " + DB.quote_name(name))
      schema_changed(name)
    end

    def rename_table(from, to)
      return record(MigrationOp.new("rename_table", to.to_s, from.to_s)) if @recording
      DB.execute("ALTER TABLE " + DB.quote_name(from) + " RENAME TO " + DB.quote_name(to))
      schema_changed(from)
      schema_changed(to)
    end

    def add_column(table, name, type, null: true, default: nil)
      return record(MigrationOp.new("remove_column", table.to_s, name.to_s)) if @recording
      t = TableBuilder.new(table.to_s, id: false)
      t.column(name, type, null: null, default: default)
      DB.execute("ALTER TABLE " + DB.quote_name(table) + " ADD COLUMN " + t.columns.last.to_s)
      schema_changed(table)
    end

    # remove_column :books, :subtitle, :string  (the type makes it reversible)
    def remove_column(table, name, type = nil, null: true, default: nil)
      if @recording
        irreversible("remove_column without a type") if type.nil?
        return record(MigrationOp.new("add_column", table.to_s, name.to_s, type.to_s, nil, !null, default))
      end
      Migration.drop_column(table.to_s, name.to_s)
      schema_changed(table)
    end

    def remove_columns(table, *names)
      names.each { |n| remove_column(table, n) }
    end

    def rename_column(table, from, to)
      return record(MigrationOp.new("rename_column", table.to_s, to.to_s, from.to_s)) if @recording
      DB.execute("ALTER TABLE " + DB.quote_name(table) + " RENAME COLUMN " + DB.quote_name(from) + " TO " + DB.quote_name(to))
      schema_changed(table)
    end

    def add_index(table, cols, unique: false, name: nil)
      list = TableBuilder.names(cols)
      iname = name.nil? ? TableBuilder.index_name(table.to_s, list) : name.to_s
      return record(MigrationOp.new("remove_index", table.to_s, iname)) if @recording
      DB.execute("CREATE " + (unique ? "UNIQUE " : "") + "INDEX IF NOT EXISTS " + DB.quote_name(iname) +
                 " ON " + DB.quote_name(table) + " (" + list.map { |c| DB.quote_name(c) }.join(", ") + ")")
    end

    # remove_index :books, :title / remove_index :books, name: "index_books_on_title"
    def remove_index(table, cols = nil, name: nil, unique: false)
      list = cols.nil? ? nil : TableBuilder.names(cols)
      iname = name.nil? ? TableBuilder.index_name(table.to_s, list.nil? ? [""] : list) : name.to_s
      if @recording
        irreversible("remove_index without columns") if list.nil?
        return record(MigrationOp.new("add_index", table.to_s, iname, "", list, unique))
      end
      DB.execute("DROP INDEX IF EXISTS " + DB.quote_name(iname))
    end

    # add_reference :books, :publisher (publisher_id, indexed; foreign_key: true adds the constraint)
    def add_reference(table, ref, polymorphic: false, index: true, foreign_key: false, null: true, to_table: nil)
      return record(MigrationOp.new("remove_reference", table.to_s, ref.to_s, "", nil, polymorphic)) if @recording
      col = ref.to_s + "_id"
      if polymorphic
        DB.execute("ALTER TABLE " + DB.quote_name(table) + " ADD COLUMN " + DB.quote_name(ref.to_s + "_type") + " TEXT")
        DB.execute("ALTER TABLE " + DB.quote_name(table) + " ADD COLUMN " + DB.quote_name(col) + " INTEGER")
        add_index(table, [ref.to_s + "_type", col]) if index
      else
        sql = DB.quote_name(col) + " INTEGER"
        sql += " NOT NULL DEFAULT 0" unless null
        if foreign_key
          target = to_table.nil? ? Inflect.pluralize(ref.to_s) : to_table.to_s
          sql += TableBuilder.references_sql(target, null ? :nullify : :cascade)
        end
        DB.execute("ALTER TABLE " + DB.quote_name(table) + " ADD COLUMN " + sql)
        add_index(table, col) if index
      end
      schema_changed(table)
    end
    alias add_belongs_to add_reference

    def remove_reference(table, ref, polymorphic: false)
      return record(MigrationOp.new("add_reference", table.to_s, ref.to_s, "", nil, polymorphic)) if @recording
      Migration.drop_column(table.to_s, ref.to_s + "_id")
      Migration.drop_column(table.to_s, ref.to_s + "_type") if polymorphic
      schema_changed(table)
    end
    alias remove_belongs_to remove_reference

    def add_timestamps(table)
      return record(MigrationOp.new("remove_timestamps", table.to_s)) if @recording
      DB.execute("ALTER TABLE " + DB.quote_name(table) + " ADD COLUMN \"created_at\" TEXT")
      DB.execute("ALTER TABLE " + DB.quote_name(table) + " ADD COLUMN \"updated_at\" TEXT")
      schema_changed(table)
    end

    def remove_timestamps(table)
      return record(MigrationOp.new("add_timestamps", table.to_s)) if @recording
      Migration.drop_column(table.to_s, "created_at")
      Migration.drop_column(table.to_s, "updated_at")
      schema_changed(table)
    end

    # change_column_default :books, :status, from: 0, to: 1   (reversible)
    # change_column_default :books, :status, 1                (not reversible)
    def change_column_default(table, col, default = nil, from: nil, to: nil)
      has_from_to = !from.nil? || !to.nil?
      value = has_from_to ? to : default
      if @recording
        irreversible("change_column_default without from:/to:") unless has_from_to
        return record(MigrationOp.new("change_column_default", table.to_s, col.to_s, "", nil, false, from))
      end
      Migration.rebuild_table(table.to_s) do |cols|
        cols.each { |c| c.default_sql = (value.nil? ? "" : TableBuilder.literal(value)) if c.name == col.to_s }
      end
      schema_changed(table)
    end

    def change_column_null(table, col, null, default = nil)
      return record(MigrationOp.new("change_column_null", table.to_s, col.to_s, "", nil, !null)) if @recording
      DB.execute("UPDATE " + DB.quote_name(table) + " SET " + DB.quote_name(col) + " = ? WHERE " + DB.quote_name(col) + " IS NULL", [Record.to_db(default)]) if !null && !default.nil?
      Migration.rebuild_table(table.to_s) do |cols|
        cols.each { |c| c.notnull = !null if c.name == col.to_s }
      end
      schema_changed(table)
    end

    # change_column :books, :pages, :integer  (not reversible)
    def change_column(table, col, type)
      irreversible("change_column") if @recording
      Migration.rebuild_table(table.to_s) do |cols|
        cols.each { |c| c.type = TableBuilder.sql_type(type) if c.name == col.to_s }
      end
      schema_changed(table)
    end

    # add_foreign_key :books, :authors  (column author_id; SQLite needs a table rebuild)
    def add_foreign_key(from, to, column: nil, on_delete: :cascade)
      col = column.nil? ? Inflect.singularize(to.to_s) + "_id" : column.to_s
      return record(MigrationOp.new("remove_foreign_key", from.to_s, col)) if @recording
      od = case on_delete.to_s
           when "cascade" then "CASCADE"
           when "nullify" then "SET NULL"
           when "restrict" then "RESTRICT"
           else ""
           end
      Migration.rebuild_table(from.to_s) do |cols|
        cols.each do |c|
          if c.name == col
            c.ref_table = to.to_s
            c.on_delete = od
          end
        end
      end
      schema_changed(from)
    end

    def remove_foreign_key(from, to = nil, column: nil)
      col = column.nil? ? Inflect.singularize(to.to_s) + "_id" : column.to_s
      if @recording
        irreversible("remove_foreign_key without the target table") if to.nil?
        return record(MigrationOp.new("add_foreign_key", from.to_s, to.to_s, col))
      end
      Migration.rebuild_table(from.to_s) do |cols|
        cols.each { |c| c.ref_table = "" if c.name == col }
      end
      schema_changed(from)
    end

    def execute(sql)
      irreversible("execute") if @recording
      DB.execute(sql)
    end

    def table_exists?(name)
      DB.table_exists?(name)
    end

    def column_exists?(table, col)
      DB.columns(table.to_s).include?(col.to_s)
    end

    # ---- SQLite table surgery ------------------------------------------------------

    # DROP COLUMN when SQLite allows it (after dropping the indexes that
    # use the column), a table rebuild when it does not (foreign keys,
    # unique constraints).
    def self.drop_column(table, col)
      fks = DB.execute("PRAGMA foreign_key_list(#{DB.quote_name(table)})").map { |r| r["from"].to_s }
      DB.execute("PRAGMA index_list(#{DB.quote_name(table)})").each do |ix|
        cols = DB.execute("PRAGMA index_info(#{DB.quote_name(ix["name"].to_s)})").map { |r| r["name"].to_s }
        next unless cols.include?(col)
        if ix["origin"].to_s == "c"
          DB.execute("DROP INDEX IF EXISTS " + DB.quote_name(ix["name"].to_s))
        else
          fks << col
        end
      end
      if fks.include?(col)
        rebuild_table(table, col) { |_cols| nil }
      else
        DB.execute("ALTER TABLE " + DB.quote_name(table) + " DROP COLUMN " + DB.quote_name(col))
      end
    end

    # The 12-step procedure of https://sqlite.org/lang_altertable.html:
    # a new table with the changed definition, the rows copied, the old
    # table dropped, the new one renamed, indexes and triggers recreated.
    # Runs with foreign keys off (migrations turn them off).
    def self.rebuild_table(table, drop = "")
      q = DB.quote_name(table)
      specs = [ColumnSpec.new("", "")]
      specs.clear
      DB.execute("PRAGMA table_info(#{q})").each do |r|
        c = ColumnSpec.new(r["name"].to_s, r["type"].to_s)
        c.notnull = r["notnull"].to_i == 1
        c.default_sql = r["dflt_value"].nil? ? "" : r["dflt_value"].to_s
        c.pk = r["pk"].to_i > 0
        specs << c
      end
      DB.execute("PRAGMA foreign_key_list(#{q})").each do |r|
        specs.each do |c|
          if c.name == r["from"].to_s
            c.ref_table = r["table"].to_s
            c.on_delete = r["on_delete"].to_s
          end
        end
      end
      DB.execute("PRAGMA index_list(#{q})").each do |ix|
        next unless ix["origin"].to_s == "u"
        cols = DB.execute("PRAGMA index_info(#{DB.quote_name(ix["name"].to_s)})").map { |r| r["name"].to_s }
        specs.each { |c| c.unique = true if cols.size == 1 && cols[0] == c.name }
      end
      yield specs
      specs = specs.reject { |c| c.name == drop } unless drop.empty?
      extras = DB.execute("SELECT sql FROM sqlite_master WHERE tbl_name = ? AND type IN ('index', 'trigger') AND sql IS NOT NULL", [table])
                 .map { |r| r["sql"].to_s }
      tmp = "facet_rebuild_" + table
      DB.execute("DROP TABLE IF EXISTS " + DB.quote_name(tmp))
      DB.execute("CREATE TABLE " + DB.quote_name(tmp) + " (" + specs.map(&:to_sql).join(", ") + ")")
      names = specs.map { |c| DB.quote_name(c.name) }.join(", ")
      DB.execute("INSERT INTO " + DB.quote_name(tmp) + " (" + names + ") SELECT " + names + " FROM " + q)
      DB.execute("DROP TABLE " + q)
      DB.execute("ALTER TABLE " + DB.quote_name(tmp) + " RENAME TO " + q)
      extras.each do |sql|
        next if !drop.empty? && sql.include?(drop)
        begin
          DB.execute(sql)
        rescue SQLite3::SQLException
          nil # an index on a column that no longer exists
        end
      end
      TABLE_INFO.delete(table)
    end
  end

  MIGRATIONS = []
  SEEDS = []

  # Facet.migration 20261222_0001, "create posts" do
  #   create_table :posts do |t| t.string :title, null: false; t.timestamps end
  # end
  def self.migration(version, name, &block)
    MIGRATIONS << Migration.new(version.to_i, name.to_s, block)
  end

  def self.ensure_schema_migrations
    DB.execute("CREATE TABLE IF NOT EXISTS schema_migrations (version INTEGER PRIMARY KEY)")
  end

  def self.applied_versions
    ensure_schema_migrations
    DB.execute("SELECT version FROM schema_migrations ORDER BY version").map { |r| r["version"].to_i }
  end

  def self.migrate!
    done = applied_versions
    ran = 0
    seen = {}
    MIGRATIONS.each do |m|
      raise BootError, "two migrations share version #{m.version} (#{seen[m.version]} and #{m.name})" if seen.key?(m.version)
      seen[m.version] = m.name
    end
    MIGRATIONS.sort_by(&:version).each do |m|
      next if done.include?(m.version)
      run_migration(m, true)
      Facet.log("migrated #{m.version} #{m.name}")
      ran += 1
    end
    TABLE_INFO.clear
    ran
  end

  # Reverts the last `steps` applied migrations, newest first.
  def self.rollback!(steps = 1)
    done = applied_versions.reverse
    n = 0
    done.each do |v|
      break if n >= steps
      m = MIGRATIONS.find { |x| x.version == v }
      raise Error, "cannot roll back #{v}: no migration with that version in this build" if m.nil?
      run_migration(m, false)
      Facet.log("rolled back #{m.version} #{m.name}")
      n += 1
    end
    TABLE_INFO.clear
    n
  end

  # [{ "version" => 2026..., "name" => "create books", "status" => "up" }, ...]
  def self.migration_status
    done = applied_versions
    MIGRATIONS.sort_by(&:version).map do |m|
      { "version" => m.version, "name" => m.name, "status" => done.include?(m.version) ? "up" : "down" }
    end
  end

  # One migration in one transaction, foreign keys off (as SQLite's table
  # rebuilds require) and checked before the commit.
  def self.run_migration(m, up)
    DB.execute("PRAGMA foreign_keys = OFF")
    begin
      DB.transaction do
        if up
          m.run
          DB.execute("INSERT INTO schema_migrations (version) VALUES (?)", [m.version])
        else
          m.revert
          DB.execute("DELETE FROM schema_migrations WHERE version = ?", [m.version])
        end
        bad = DB.execute("PRAGMA foreign_key_check")
        raise Error, "migration #{m.version} leaves foreign keys broken in #{bad[0]["table"]}" unless bad.empty?
      end
    ensure
      DB.execute("PRAGMA foreign_keys = ON")
    end
    TABLE_INFO.clear
  end

  # Facet.seed do
  #   admin = User.find_or_create_by(email: "admin@example.com") { ... }
  # end
  # Seeds live in db/seeds.rb and run with `./bin/app db:seed`; write
  # them with find_or_create_by so running them twice changes nothing.
  def self.seed(&block)
    SEEDS << block
  end

  def self.seed!
    SEEDS.each { |b| DB.transaction { b.call } }
    SEEDS.size
  end

  # The database's schema as SQL (what `db:schema:dump` writes to db/schema.sql).
  def self.schema_dump
    out = +"-- Generated by db:schema:dump from the migrated database. Do not edit.\n"
    out << "-- Migrations applied: #{applied_versions.join(", ")}\n\n"
    DB.execute("SELECT type, name, sql FROM sqlite_master WHERE sql IS NOT NULL AND name NOT LIKE 'sqlite_%' " \
               "ORDER BY CASE type WHEN 'table' THEN 0 WHEN 'index' THEN 1 ELSE 2 END, name").each do |r|
      out << r["sql"].to_s << ";\n\n"
    end
    out
  end

  # The db:* command on the command line, if any (db:migrate is handled by Facet.run).
  def self.db_command
    ARGV.each { |a| return a.to_s if a.to_s.start_with?("db:") && a.to_s != "db:migrate" }
    ""
  end

  def self.boot_database(migrate)
    cmd = db_command
    unless cmd.empty?
      run_db_command(cmd)
      exit(0)
    end
    n = 0
    n = migrate! if migrate && !MIGRATIONS.empty?
    Record.ensure_search_indexes! if migrate
    n
  end

  def self.run_db_command(cmd)
    case cmd
    when "db:rollback"
      i = ARGV.index("db:rollback")
      arg = i ? ARGV[i + 1].to_s : ""
      steps = arg.match?(/\A\d+\z/) ? arg.to_i : (ENV["STEP"] || "1").to_i
      migrate!
      n = rollback!(steps)
      puts "#{n} migration(s) rolled back"
    when "db:seed"
      migrate!
      Record.ensure_search_indexes!
      n = seed!
      puts "#{n} seed block(s) run"
    when "db:setup", "db:prepare"
      n = migrate!
      Record.ensure_search_indexes!
      s = seed!
      puts "#{n} migration(s) applied, #{s} seed block(s) run"
    when "db:migrate:status"
      migration_status.each { |h| puts "#{h["status"].to_s.ljust(5)} #{h["version"]}  #{h["name"]}" }
    when "db:schema:dump"
      migrate!
      Dir.mkdir("db") unless Dir.exist?("db")
      File.write("db/schema.sql", schema_dump)
      puts "wrote db/schema.sql"
    else
      $stderr.puts "unknown command #{cmd} (db:migrate, db:rollback [STEPS], db:seed, db:setup, db:migrate:status, db:schema:dump)"
      exit(1)
    end
    $stdout.flush
  end

  def self.before_fork
    DB.disconnect!
  end
end
