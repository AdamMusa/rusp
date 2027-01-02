# Migrations, rollback, seeds, schema dump/load and the db:* app commands.
#
# A migration is a class (db/migrate/20261222120000_create_books.rb):
#
#   class CreateBooks < ActiveRecord::Migration   # a version tag like [8.0] is accepted and ignored
#     def change                                            # reversible
#       create_table :books do |t|
#         t.string :title, null: false, limit: 120
#         t.references :author, foreign_key: true
#         t.decimal :price, precision: 8, scale: 2
#         t.virtual :slug, type: :string, as: "lower(title)", stored: true
#         t.check_constraint "price >= 0", name: "price_positive"
#         t.timestamps
#       end
#       change_table :authors do |t|
#         t.rename :bio, :biography
#         t.integer :rank, default: 0
#       end
#     end
#   end
#
#   class Backfill < ActiveRecord::Migration
#     def up; execute "UPDATE books SET status = 1"; end
#     def down; execute "UPDATE books SET status = 0"; end
#   end
#
# and Rusp's block form (Rusp.migration 20261222120000, "create books" do ... end).
#
#   ./bin/app db:migrate [VERSION=x] | db:rollback [STEP=n] | db:migrate:redo [STEP=n]
#   db:migrate:up VERSION=x | db:migrate:down VERSION=x | db:seed | db:migrate:status
#   db:schema:dump (db/schema.rb) | db:schema:load | db:structure:dump (db/structure.sql) | db:version
# `rusp build` makes two binaries for a database app. bin/<app> is the
# server, built with -D RUSP_DB_TASKS=false: no migration classes, no db:
# commands. bin/<app>-tasks has both. The server runs pending migrations
# at boot through the tasks binary, and execs it for any db: command.
RUSP_DB_TASKS = true unless defined?(RUSP_DB_TASKS)

module Rusp
  class IrreversibleMigration < Error; end

  # A DEFAULT given as SQL: default: -> { "CURRENT_TIMESTAMP" } (rusp build
  # rewrites the lambda in migrations to this).
  class SqlLiteral
    attr_reader :sql
    def initialize(sql)
      @sql = sql
    end

  end

  def self.sql_default(s)
    SqlLiteral.new(s)
  end

  class TableBuilder
    attr_reader :columns, :indexes, :index_uniques, :index_names, :index_wheres, :checks

    def initialize(table = "", id: true, primary_key: nil)
      @table = table.to_s
      @columns = [""]
      @columns.clear
      pk = primary_key.nil? ? "id" : primary_key.to_s
      if id == true || id.nil?
        @columns << DB.quote_name(pk) + " " + DB.pk_sql
      elsif id != false
        @columns << DB.quote_name(pk) + " " + TableBuilder.sql_type(id) + " PRIMARY KEY NOT NULL"
      end
      @indexes = [[""]]
      @indexes.clear
      @index_uniques = [false]
      @index_uniques.clear
      @index_names = [""]
      @index_names.clear
      @index_wheres = [""]
      @index_wheres.clear
      @checks = [""]
      @checks.clear
    end

    # t.column :name, :string, null: false, default: "x", limit: 40, index: true
    def column(name, type, null: true, default: :rusp_none, unique: false, index: false, limit: nil, precision: nil,
               scale: nil, collation: nil, comment: nil, primary_key: false, if_not_exists: false, **_o)
      sql = DB.quote_name(name) + " " + TableBuilder.sql_type(type, limit, precision, scale)
      sql += " PRIMARY KEY" if primary_key
      sql += " NOT NULL" unless null
      sql += " UNIQUE" if unique
      sql += " COLLATE " + collation.to_s unless collation.nil?
      sql += " DEFAULT " + TableBuilder.default_sql(type, default) unless default == :rusp_none || default.nil?
      @columns << sql
      if index
        if index.is_a?(Hash)
          self.index(name, unique: index[:unique] == true, name: index[:name])
        else
          self.index(name)
        end
      end
    end

    def string(*n, **o);    n.each { |x| column(x, :string, **o) }; end
    def text(*n, **o);      n.each { |x| column(x, :text, **o) }; end
    def integer(*n, **o);   n.each { |x| column(x, :integer, **o) }; end
    def bigint(*n, **o);    n.each { |x| column(x, :bigint, **o) }; end
    def float(*n, **o);     n.each { |x| column(x, :float, **o) }; end
    def decimal(*n, **o);   n.each { |x| column(x, :decimal, **o) }; end
    def numeric(*n, **o);   n.each { |x| column(x, :decimal, **o) }; end
    def boolean(*n, **o);   n.each { |x| column(x, :boolean, **o) }; end
    def datetime(*n, **o);  n.each { |x| column(x, :datetime, **o) }; end
    def timestamp(*n, **o); n.each { |x| column(x, :datetime, **o) }; end
    def date(*n, **o);      n.each { |x| column(x, :date, **o) }; end
    def time(*n, **o);      n.each { |x| column(x, :time, **o) }; end
    def json(*n, **o);      n.each { |x| column(x, :json, **o) }; end
    def jsonb(*n, **o);     n.each { |x| column(x, :jsonb, **o) }; end
    def binary(*n, **o);    n.each { |x| column(x, :binary, **o) }; end
    def blob(*n, **o);      n.each { |x| column(x, :binary, **o) }; end
    def uuid(*n, **o);      n.each { |x| column(x, :string, **o) }; end

    # t.virtual :full_name, type: :string, as: "first || ' ' || last", stored: true
    # (a SQLite generated column; read like any other, never written)
    def virtual(name, type: :string, as: "", stored: false, **_o)
      @columns << DB.quote_name(name) + " " + TableBuilder.sql_type(type) + " GENERATED ALWAYS AS (" + as.to_s + ")" +
                  (stored ? " STORED" : " VIRTUAL")
    end

    # t.check_constraint "price >= 0", name: "price_positive"
    def check_constraint(expr, name: nil, **_o)
      n = name.nil? ? "chk_" + @table + "_" + (@checks.size + 1).to_s : name.to_s
      @checks << "CONSTRAINT " + DB.quote_name(n) + " CHECK (" + expr.to_s + ")"
    end

    # t.foreign_key :active_storage_blobs, column: :blob_id (a constraint of the new table)
    def foreign_key(to_table, column: nil, on_delete: nil, name: nil, **_o)
      col = column.nil? ? Inflect.singularize(to_table.to_s) + "_id" : column.to_s
      n = name.nil? ? "fk_" + @table + "_" + col : name.to_s
      @checks << "CONSTRAINT " + DB.quote_name(n) + " FOREIGN KEY (" + DB.quote_name(col) + ")" + TableBuilder.references_sql(to_table.to_s, on_delete)
    end

    # t.references :author                      author_id INTEGER, indexed (no constraint)
    # t.references :author, null: false, foreign_key: true   ... NOT NULL REFERENCES authors (a parent
    #                                            with children cannot be deleted: InvalidForeignKey)
    # t.references :commentable, polymorphic: true   commentable_id + commentable_type, indexed together
    # t.references :editor, foreign_key: { to_table: :users, on_delete: :nullify }
    def references(n, null: true, foreign_key: false, polymorphic: false, index: true, to_table: nil, on_delete: nil,
                   type: nil, default: :rusp_none, **_o)
      col = n.to_s + "_id"
      if polymorphic
        @columns << DB.quote_name(n.to_s + "_type") + " " + TableBuilder.sql_type(:string) + (null ? "" : " NOT NULL")
        @columns << DB.quote_name(col) + " " + DB.fk_type + (null ? "" : " NOT NULL")
        index([n.to_s + "_type", col]) if index
        return
      end
      sql = DB.quote_name(col) + " " + (type.nil? ? DB.fk_type : TableBuilder.sql_type(type))
      sql += " NOT NULL" unless null
      sql += " DEFAULT " + TableBuilder.literal(default) unless default == :rusp_none || default.nil?
      if foreign_key
        target = to_table.nil? ? Inflect.pluralize(n.to_s) : to_table.to_s
        od = on_delete
        if foreign_key.is_a?(Hash)
          tt = foreign_key[:to_table]
          target = tt.to_s unless tt.nil?
          oo = foreign_key[:on_delete]
          od = oo unless oo.nil?
        end
        if DB.kind == 2
          # MySQL ignores REFERENCES in a column definition: a table constraint
          @checks << "CONSTRAINT " + DB.quote_name("fk_" + @table + "_" + col) + " FOREIGN KEY (" + DB.quote_name(col) + ")" + TableBuilder.references_sql(target, od)
        else
          sql += TableBuilder.references_sql(target, od)
        end
      end
      @columns << sql
      if index
        if index.is_a?(Hash)
          self.index(col, unique: index[:unique] == true, name: index[:name])
        else
          self.index(col)
        end
      end
    end
    alias belongs_to references

    def timestamps(null: false, precision: nil, default: :rusp_none, **_o)
      d = default == :rusp_none || default.nil? ? "" : " DEFAULT " + TableBuilder.literal(default)
      dt = TableBuilder.sql_type(:datetime, nil, precision)
      @columns << "\"created_at\" " + dt + (null ? "" : " NOT NULL") + d
      @columns << "\"updated_at\" " + dt + (null ? "" : " NOT NULL") + d
    end

    # t.index :email, unique: true / t.index [:a, :b], name: "x", where: "deleted_at IS NULL"
    def index(cols, unique: false, name: nil, where: nil, **_o)
      list = TableBuilder.names(cols)
      @indexes << list
      @index_uniques << (unique ? true : false)
      @index_names << (name.nil? ? TableBuilder.index_name(@table, list) : name.to_s)
      @index_wheres << (where.nil? ? "" : where.to_s)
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

    # The declared type of a column (what PRAGMA table_info reports and
    # the schema dump reads back): varchar, TEXT, INTEGER, REAL, BOOLEAN,
    # datetime(6), date, time, json, BLOB. A datetime keeps microseconds
    # unless declared with precision: 0 (a plain "datetime", as older
    # schemas have, stores whole seconds).
    def self.sql_type(t, limit = nil, precision = nil, scale = nil)
      return DB.native_type(t.to_s, limit, precision, scale) if DB.kind > 0
      case t.to_s
      when "boolean" then "BOOLEAN"
      when "integer", "references", "bigint", "primary_key" then "INTEGER"
      when "float", "decimal", "numeric" then "REAL"
      when "binary", "blob" then "BLOB"
      when "string", "uuid" then limit.nil? ? "varchar" : "varchar(" + limit.to_i.to_s + ")"
      when "datetime", "timestamp" then precision.nil? ? "datetime(6)" : (precision.to_i > 0 ? "datetime(" + precision.to_i.to_s + ")" : "datetime")
      when "date" then "date"
      when "time" then "time"
      when "json", "jsonb" then "json"
      else "TEXT"
      end
    end

    # A DEFAULT clause's value (MySQL wants an expression in parentheses
    # for TEXT, BLOB and JSON columns).
    def self.default_sql(type, v)
      lit = TableBuilder.literal(v)
      return "(" + lit + ")" if DB.kind == 2 && !lit.start_with?("(") && ["text", "json", "jsonb", "binary", "blob"].include?(type.to_s)
      lit
    end

    def self.literal(v)
      if v.is_a?(SqlLiteral) then "(" + v.sql + ")"
      elsif v == true then DB.kind == 1 ? "TRUE" : "1"
      elsif v == false then DB.kind == 1 ? "FALSE" : "0"
      elsif v.is_a?(Integer) || v.is_a?(Float) then v.to_s
      else "'" + v.to_s.gsub("'", "''") + "'"
      end
    end
  end

  # change_table :books do |t| ... end: each call is a migration operation
  # on the table (so the block is reversible when its operations are).
  class ChangeTableBuilder
    def initialize(migration, table)
      @m = migration
      @t = table
    end

    def column(name, type, **o);  @m.add_column(@t, name, type, **o); end
    def string(*n, **o);   n.each { |x| @m.add_column(@t, x, :string, **o) }; end
    def text(*n, **o);     n.each { |x| @m.add_column(@t, x, :text, **o) }; end
    def integer(*n, **o);  n.each { |x| @m.add_column(@t, x, :integer, **o) }; end
    def bigint(*n, **o);   n.each { |x| @m.add_column(@t, x, :integer, **o) }; end
    def float(*n, **o);    n.each { |x| @m.add_column(@t, x, :float, **o) }; end
    def decimal(*n, **o);  n.each { |x| @m.add_column(@t, x, :decimal, **o) }; end
    def boolean(*n, **o);  n.each { |x| @m.add_column(@t, x, :boolean, **o) }; end
    def datetime(*n, **o); n.each { |x| @m.add_column(@t, x, :datetime, **o) }; end
    def date(*n, **o);     n.each { |x| @m.add_column(@t, x, :date, **o) }; end
    def time(*n, **o);     n.each { |x| @m.add_column(@t, x, :time, **o) }; end
    def json(*n, **o);     n.each { |x| @m.add_column(@t, x, :json, **o) }; end
    def binary(*n, **o);   n.each { |x| @m.add_column(@t, x, :binary, **o) }; end
    def remove(*names, type: nil, **_o)
      names.each { |n| @m.remove_column(@t, n, type) }
    end
    def rename(from, to);                 @m.rename_column(@t, from, to); end
    def change(col, type, **o);           @m.change_column(@t, col, type, **o); end
    def change_default(col, v = nil, from: nil, to: nil); @m.change_column_default(@t, col, v, from: from, to: to); end
    def change_null(col, null, default = nil); @m.change_column_null(@t, col, null, default); end
    def index(cols, **o);                 @m.add_index(@t, cols, **o); end
    def remove_index(cols = nil, **o);    @m.remove_index(@t, cols, **o); end
    def rename_index(from, to);           @m.rename_index(@t, from, to); end
    def references(n, **o);               @m.add_reference(@t, n, **o); end
    alias belongs_to references
    def remove_references(n, **o);        @m.remove_reference(@t, n, **o); end
    alias remove_belongs_to remove_references
    def timestamps(**_o);                 @m.add_timestamps(@t); end
    def remove_timestamps(**_o);          @m.remove_timestamps(@t); end
    def check_constraint(expr, **o);      @m.add_check_constraint(@t, expr, **o); end
    def foreign_key(to_table, **o);       @m.add_foreign_key(@t, to_table, **o); end
    def remove_check_constraint(expr = nil, **o); @m.remove_check_constraint(@t, expr, **o); end
    def column_exists?(c, *_a);           @m.column_exists?(@t, c); end
    def index_exists?(c, **o);            @m.index_exists?(@t, c, **o); end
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

  # A column as PRAGMA table_xinfo and foreign_key_list describe it, for
  # the table rebuilds SQLite needs to change a column.
  class ColumnSpec
    attr_accessor :name, :type, :notnull, :default_sql, :pk, :unique, :ref_table, :on_delete, :generated

    def initialize(name, type)
      @name = name
      @type = type
      @notnull = false
      @default_sql = ""
      @pk = false
      @unique = false
      @ref_table = ""
      @on_delete = ""
      @generated = ""
    end

    def to_sql
      s = DB.quote_name(@name) + " " + (@type.empty? ? "TEXT" : @type)
      return s + " " + @generated unless @generated.empty?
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

  # A migration: a block (Rusp.migration) or a subclass with change, or
  # up and down (ActiveRecord::Migration).
  class Migration
    attr_reader :version, :name

    def initialize(version = 0, name = "", block = nil)
      @version = version
      @name = name
      @block = block
      @inner = block
      @recording = false
      @ops = [MigrationOp.new("", "")]
      @ops.clear
      @verbose = true
      @op_depth = 0
    end

    # ActiveRecord::Migration[x.y]: the version tag is accepted and ignored
    # (in code rusp build did not rewrite)
    def self.[](_v)
      self
    end

    def migration_name
      @name
    end

    def run
      @recording = false
      up
      nil
    end

    # Undoes the migration: `down`, which (unless the migration defines
    # its own) records the `change` operations and runs their inverses in
    # reverse order (with the `down` blocks).
    def rusp_rollback
      down
      nil
    end

    def reverting?
      @recording
    end

    # The reversible change (subclasses define it).
    def change
      nil
    end

    # up { ... } inside a migration; without a block, `up` runs `change`
    # (unless the subclass defines its own up).
    def up(&block)
      unless block.nil?
        run_block(block) unless @recording
        return nil
      end
      change
      nil
    end

    # down { ... } inside a migration; without a block, `down` reverts
    # `change` (unless the subclass defines its own down).
    def down(&block)
      unless block.nil?
        record_down(block) if @recording
        return nil
      end
      @ops.clear
      @recording = true
      begin
        change
      ensure
        @recording = false
      end
      @ops.reverse.each { |op| replay(op) }
      @ops.clear
      nil
    end

    # Blocks inside a migration (up/down/reversible): their self is the
    # migration already (they are written inside its methods; rusp build
    # turns `Rusp.migration ... do` files into classes too).
    def run_block(block)
      block.call
      nil
    end

    def reversible(&block)
      block.call(ReversibleDirection.new(self, @recording))
      nil
    end

    # revert { create_table ... } / revert OtherMigration: the inverse of
    # the block (or of the other migration's change) when migrating up; the
    # block itself when this migration is rolled back.
    def revert(other = nil, &block)
      if @recording
        @ops << MigrationOp.new(other.nil? ? "forward_block" : "forward_migration", "", "", "", nil, false, other, block)
        return nil
      end
      if other.nil?
        saved = @ops
        @ops = [MigrationOp.new("", "")]
        @ops.clear
        @recording = true
        begin
          run_block(block)
        ensure
          @recording = false
        end
        list = @ops
        @ops = saved
        list.reverse.each { |op| replay(op) }
      else
        other.rusp_rollback
      end
      nil
    end

    def record_down(block)
      @ops << MigrationOp.new("block", "", "", "", nil, false, nil, block)
    end

    def irreversible(what)
      raise IrreversibleMigration, "#{@version} #{@name}: #{what} cannot be reverted automatically; write up/down"
    end

    def replay(op)
      case op.kind
      when "block" then run_block(op.block)
      when "forward_block" then run_block(op.block)
      when "forward_migration" then op.value.run
      when "drop_table" then drop_table(op.table)
      when "create_table" then create_table(op.table, &op.block)
      when "remove_column" then remove_column(op.table, op.a)
      when "add_column"
        if op.value.is_a?(Hash)
          o = op.value
          add_column(op.table, op.a, op.b, null: o[:null] != false, default: o.key?(:default) ? o[:default] : :rusp_none,
                     limit: o[:limit])
        else
          add_column(op.table, op.a, op.b, null: !op.flag, default: op.value.nil? ? :rusp_none : op.value)
        end
      when "remove_index"
        al = Migration.op_algorithm(op.b)
        remove_index(op.table, name: op.a, algorithm: al[0].empty? ? nil : al[0], lock: al[1].empty? ? nil : al[1])
      when "add_index"
        al = Migration.op_algorithm(op.b)
        add_index(op.table, op.list, unique: op.flag, name: op.a, algorithm: al[0].empty? ? nil : al[0], lock: al[1].empty? ? nil : al[1])
      when "rename_index" then rename_index(op.table, op.a, op.b)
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
      when "remove_check_constraint" then remove_check_constraint(op.table, nil, name: op.a)
      when "add_check_constraint" then add_check_constraint(op.table, op.b, name: op.a)
      when "drop_join_table" then drop_join_table(op.a, op.b, table_name: op.table)
      when "create_join_table" then create_join_table(op.a, op.b, table_name: op.table)
      end
    end

    def record(op)
      @ops << op
      nil
    end

    # "concurrently:" / "inplace:none" (an index op's algorithm and lock,
    # recorded for its reversal) -> [algorithm, lock]
    #: (String) -> Array[String]
    def self.op_algorithm(b)
      i = b.index(":")
      return ["", ""] if i.nil?
      [b[0, i].to_s, b[(i + 1)..].to_s]
    end

    def schema_changed(table)
      Record.reset_table_infos
    end

    # ---- operations ----------------------------------------------------------------

    def create_table(name, id: true, primary_key: nil, force: false, if_not_exists: false, **_o, &block)
      return record(MigrationOp.new("drop_table", name.to_s)) if @recording
      said = rusp_op_begin("create_table(#{rusp_arg(name)})")
      begin
        t = TableBuilder.new(name.to_s, id: id, primary_key: primary_key)
        block.call(t) unless block.nil?
        DB.execute("DROP TABLE IF EXISTS " + DB.quote_name(name) + (DB.kind == 1 ? " CASCADE" : "")) if force
        # (a table that exists stops the migration: it was not written for
        # this database; if_not_exists: true leaves the table as it is)
        raise Error, "table \"#{name}\" already exists" if !force && !if_not_exists && DB.table_exists?(name.to_s)
        DB.execute("CREATE TABLE " + (if_not_exists ? "IF NOT EXISTS " : "") + DB.quote_name(name) + " (" + (t.columns + t.checks).join(", ") + ")")
        t.indexes.each_with_index do |cols, i|
          add_index(name, cols, unique: t.index_uniques[i], name: t.index_names[i], where: t.index_wheres[i].empty? ? nil : t.index_wheres[i])
        end
        schema_changed(name)
      ensure
        rusp_op_end(said)
      end
    end

    # change_table :books do |t| t.string :x; t.remove :y; t.rename :a, :b end
    def change_table(name, **_o)
      said = rusp_op_begin("change_table(#{rusp_arg(name)})")
      begin
        yield ChangeTableBuilder.new(self, name.to_s)
        nil
      ensure
        rusp_op_end(said)
      end
    end

    # create_join_table :books, :categories  -> books_categories (book_id, category_id)
    def create_join_table(a, b, table_name: nil, if_not_exists: false, **_o)
      ta = a.to_s
      tb = b.to_s
      jt = table_name.nil? ? [ta, tb].sort.join("_") : table_name.to_s
      create = if_not_exists ? "CREATE TABLE IF NOT EXISTS " : "CREATE TABLE "
      return record(MigrationOp.new("drop_join_table", jt, ta, tb)) if @recording
      said = rusp_op_begin("create_join_table(#{rusp_arg(a)}, #{rusp_arg(b)})")
      begin
        ca = Inflect.singularize(ta) + "_id"
        cb = Inflect.singularize(tb) + "_id"
        raise Error, "table \"#{jt}\" already exists" if !if_not_exists && DB.table_exists?(jt)
        if DB.kind == 2
          DB.execute(create + DB.quote_name(jt) + " (" +
                     DB.quote_name(ca) + " bigint NOT NULL, " + DB.quote_name(cb) + " bigint NOT NULL)")
        else
          DB.execute(create + DB.quote_name(jt) + " (" +
                     DB.quote_name(ca) + " " + DB.fk_type + " NOT NULL, " +
                     DB.quote_name(cb) + " " + DB.fk_type + " NOT NULL)")
        end
        add_index(jt, [ca, cb], unique: true)
        add_index(jt, cb)
        schema_changed(jt)
      ensure
        rusp_op_end(said)
      end
    end

    def drop_join_table(a, b, table_name: nil, **_o)
      jt = table_name.nil? || table_name.to_s.empty? ? [a.to_s, b.to_s].sort.join("_") : table_name.to_s
      return record(MigrationOp.new("create_join_table", jt, a.to_s, b.to_s)) if @recording
      said = rusp_op_begin("drop_join_table(#{rusp_arg(a)}, #{rusp_arg(b)})")
      begin
        DB.execute("DROP TABLE IF EXISTS " + DB.quote_name(jt))
        schema_changed(jt)
      ensure
        rusp_op_end(said)
      end
    end

    # drop_table :x is reversible only with the table's definition as a block.
    def drop_table(name, if_exists: true, force: nil, **_o, &block)
      if @recording
        irreversible("drop_table :#{name} without a block") if block.nil?
        return record(MigrationOp.new("create_table", name.to_s, "", "", nil, false, nil, block))
      end
      said = rusp_op_begin("drop_table(#{rusp_arg(name)})")
      begin
        DB.execute("DROP TABLE IF EXISTS " + DB.quote_name(name))
        schema_changed(name)
      ensure
        rusp_op_end(said)
      end
    end

    def rename_table(from, to, **_o)
      return record(MigrationOp.new("rename_table", to.to_s, from.to_s)) if @recording
      said = rusp_op_begin("rename_table(#{rusp_arg(from)}, #{rusp_arg(to)})")
      begin
        DB.execute("ALTER TABLE " + DB.quote_name(from) + " RENAME TO " + DB.quote_name(to))
        schema_changed(from)
        schema_changed(to)
      ensure
        rusp_op_end(said)
      end
    end

    # add_column :books, :isbn, :string, null: false, default: "", limit: 13, index: true
    def add_column(table, name, type, null: true, default: :rusp_none, index: false, if_not_exists: false, **o)
      if @recording
        return record(MigrationOp.new("remove_column", table.to_s, name.to_s))
      end
      said = rusp_op_begin("add_column(#{rusp_arg(table)}, #{rusp_arg(name)}, #{rusp_arg(type)})")
      begin
        return if if_not_exists && column_exists?(table, name)
        t = TableBuilder.new(table.to_s, id: false)
        t.column(name, type, null: null, default: default, **o)
        DB.execute("ALTER TABLE " + DB.quote_name(table) + " ADD COLUMN " + t.columns.last.to_s)
        add_index(table, name, unique: index.is_a?(Hash) && index[:unique] == true) if index
        schema_changed(table)
      ensure
        rusp_op_end(said)
      end
    end

    # remove_column :books, :subtitle, :string  (the type makes it reversible)
    def remove_column(table, name, type = nil, null: true, default: nil, if_exists: false, **o)
      if @recording
        irreversible("remove_column without a type") if type.nil?
        opts = { null: null }
        opts[:default] = default unless default.nil?
        opts[:limit] = o[:limit] if o[:limit]
        return record(MigrationOp.new("add_column", table.to_s, name.to_s, type.to_s, nil, !null, opts))
      end
      said = rusp_op_begin("remove_column(#{rusp_arg(table)}, #{rusp_arg(name)})")
      begin
        return if if_exists && !column_exists?(table, name)
        Migration.drop_column(table.to_s, name.to_s)
        schema_changed(table)
      ensure
        rusp_op_end(said)
      end
    end

    def remove_columns(table, *names, type: nil, **_o)
      names.each { |n| remove_column(table, n, type) }
    end

    def rename_column(table, from, to)
      return record(MigrationOp.new("rename_column", table.to_s, to.to_s, from.to_s)) if @recording
      said = rusp_op_begin("rename_column(#{rusp_arg(table)}, #{rusp_arg(from)}, #{rusp_arg(to)})")
      begin
        DB.execute("ALTER TABLE " + DB.quote_name(table) + " RENAME COLUMN " + DB.quote_name(from) + " TO " + DB.quote_name(to))
        schema_changed(table)
      ensure
        rusp_op_end(said)
      end
    end

    # add_index :books, :isbn, unique: true, name: "x", where: "isbn IS NOT NULL"
    # algorithm: :concurrently builds it without blocking writes
    # (PostgreSQL; the migration needs disable_ddl_transaction!);
    # algorithm: :inplace / :instant and lock: :none (MySQL).
    def add_index(table, cols, unique: false, name: nil, where: nil, if_not_exists: true, algorithm: nil, lock: nil, **_o)
      list = TableBuilder.names(cols)
      iname = name.nil? ? TableBuilder.index_name(table.to_s, list) : name.to_s
      alg = algorithm.nil? ? "" : algorithm.to_s
      lk = lock.nil? ? "" : lock.to_s
      return record(MigrationOp.new("remove_index", table.to_s, iname, alg + ":" + lk)) if @recording
      how = Migration.index_algorithm("add_index", alg, lk)
      said = rusp_op_begin("add_index(#{rusp_arg(table)}, #{rusp_arg(cols)})")
      begin
        if DB.kind == 2
          # MySQL: no IF NOT EXISTS and no partial indexes
          return nil if DB.index_list(table.to_s).any? { |ix| ix[0] == iname }
          DB.execute("CREATE " + (unique ? "UNIQUE " : "") + "INDEX " + DB.quote_name(iname) +
                     " ON " + DB.quote_name(table) + " (" + list.map { |c| DB.quote_name(c) }.join(", ") + ")" + how[1])
          return nil
        end
        DB.execute("CREATE " + (unique ? "UNIQUE " : "") + "INDEX " + how[0] + "IF NOT EXISTS " + DB.quote_name(iname) +
                   " ON " + DB.quote_name(table) + " (" + list.map { |c| DB.quote_name(c) }.join(", ") + ")" +
                   (where.nil? ? "" : " WHERE " + where.to_s))
      ensure
        rusp_op_end(said)
      end
    end

    # remove_index :books, :title / remove_index :books, name: "index_books_on_title" / column: [:a, :b]
    def remove_index(table, cols = nil, name: nil, column: nil, unique: false, if_exists: true, algorithm: nil, lock: nil, **_o)
      c = cols.nil? ? column : cols
      list = c.nil? ? nil : TableBuilder.names(c)
      iname = name.nil? ? TableBuilder.index_name(table.to_s, list.nil? ? [""] : list) : name.to_s
      alg = algorithm.nil? ? "" : algorithm.to_s
      lk = lock.nil? ? "" : lock.to_s
      if @recording
        irreversible("remove_index without columns") if list.nil?
        return record(MigrationOp.new("add_index", table.to_s, iname, alg + ":" + lk, list, unique))
      end
      how = Migration.index_algorithm("remove_index", alg, lk)
      said = rusp_op_begin("remove_index(#{rusp_arg(table)}, #{rusp_arg(iname)})")
      begin
        if DB.kind == 2
          DB.execute("DROP INDEX " + DB.quote_name(iname) + " ON " + DB.quote_name(table) + how[1]) if DB.index_list(table.to_s).any? { |ix| ix[0] == iname }
          return nil
        end
        DB.execute("DROP INDEX " + how[0] + "IF EXISTS " + DB.quote_name(iname))
      ensure
        rusp_op_end(said)
      end
    end

    def rename_index(table, from, to)
      return record(MigrationOp.new("rename_index", table.to_s, to.to_s, from.to_s)) if @recording
      said = rusp_op_begin("rename_index(#{rusp_arg(table)}, #{rusp_arg(from)}, #{rusp_arg(to)})")
      begin
        if DB.kind == 1
          DB.execute("ALTER INDEX " + DB.quote_name(from.to_s) + " RENAME TO " + DB.quote_name(to.to_s))
          return nil
        elsif DB.kind == 2
          DB.execute("ALTER TABLE " + DB.quote_name(table) + " RENAME INDEX " + DB.quote_name(from.to_s) + " TO " + DB.quote_name(to.to_s))
          return nil
        end
        row = DB.execute("SELECT sql FROM sqlite_master WHERE type = 'index' AND name = ?", [from.to_s]).first
        return if row.nil?
        sql = row["sql"].to_s.sub(DB.quote_name(from.to_s), DB.quote_name(to.to_s))
        DB.execute("DROP INDEX " + DB.quote_name(from.to_s))
        DB.execute(sql)
      ensure
        rusp_op_end(said)
      end
    end

    def index_exists?(table, cols, name: nil, unique: nil, **_o)
      list = TableBuilder.names(cols)
      iname = name.nil? ? TableBuilder.index_name(table.to_s, list) : name.to_s
      return DB.index_list(table.to_s).any? { |ix| ix[0] == iname } if DB.kind > 0
      !DB.execute("SELECT 1 FROM sqlite_master WHERE type = 'index' AND name = ?", [iname]).empty?
    end

    # add_reference :books, :publisher (publisher_id, indexed; foreign_key: true adds the constraint)
    def add_reference(table, ref, polymorphic: false, index: true, foreign_key: false, null: true, to_table: nil, type: nil,
                      on_delete: nil, **_o)
      return record(MigrationOp.new("remove_reference", table.to_s, ref.to_s, "", nil, polymorphic)) if @recording
      said = rusp_op_begin("add_reference(#{rusp_arg(table)}, #{rusp_arg(ref)})")
      begin
        col = ref.to_s + "_id"
        if polymorphic
          DB.execute("ALTER TABLE " + DB.quote_name(table) + " ADD COLUMN " + DB.quote_name(ref.to_s + "_type") + " " + TableBuilder.sql_type(:string))
          DB.execute("ALTER TABLE " + DB.quote_name(table) + " ADD COLUMN " + DB.quote_name(col) + " " + DB.fk_type)
          add_index(table, [ref.to_s + "_type", col]) if index
        else
          sql = DB.quote_name(col) + " " + DB.fk_type
          sql += " NOT NULL DEFAULT 0" unless null
          if foreign_key
            target = to_table.nil? ? Inflect.pluralize(ref.to_s) : to_table.to_s
            od = on_delete
            if foreign_key.is_a?(Hash)
              tt = foreign_key[:to_table]
              target = tt.to_s unless tt.nil?
              oo = foreign_key[:on_delete]
              od = oo unless oo.nil?
            end
            if DB.kind == 2
              DB.execute("ALTER TABLE " + DB.quote_name(table) + " ADD COLUMN " + sql)
              sql = ""
              DB.execute("ALTER TABLE " + DB.quote_name(table) + " ADD CONSTRAINT " + DB.quote_name("fk_" + table.to_s + "_" + col) +
                         " FOREIGN KEY (" + DB.quote_name(col) + ")" + TableBuilder.references_sql(target, od))
            elsif !null && DB.kind == 0
              # SQLite adds no NOT NULL column with a REFERENCES clause: the
              # column first, then the table rebuilt with its constraint
              DB.execute("ALTER TABLE " + DB.quote_name(table) + " ADD COLUMN " + sql)
              sql = ""
              add_foreign_key(table, target, column: col, on_delete: od)
            else
              sql += TableBuilder.references_sql(target, od)
            end
          end
          DB.execute("ALTER TABLE " + DB.quote_name(table) + " ADD COLUMN " + sql) unless sql.empty?
          add_index(table, col) if index
        end
        schema_changed(table)
      ensure
        rusp_op_end(said)
      end
    end
    alias add_belongs_to add_reference

    def remove_reference(table, ref, polymorphic: false, **_o)
      return record(MigrationOp.new("add_reference", table.to_s, ref.to_s, "", nil, polymorphic)) if @recording
      said = rusp_op_begin("remove_reference(#{rusp_arg(table)}, #{rusp_arg(ref)})")
      begin
        Migration.drop_column(table.to_s, ref.to_s + "_id")
        Migration.drop_column(table.to_s, ref.to_s + "_type") if polymorphic
        schema_changed(table)
      ensure
        rusp_op_end(said)
      end
    end
    alias remove_belongs_to remove_reference

    def add_timestamps(table, precision: nil, **_o)
      return record(MigrationOp.new("remove_timestamps", table.to_s)) if @recording
      said = rusp_op_begin("add_timestamps(#{rusp_arg(table)})")
      begin
        DB.execute("ALTER TABLE " + DB.quote_name(table) + " ADD COLUMN \"created_at\" " + TableBuilder.sql_type(:datetime, nil, precision))
        DB.execute("ALTER TABLE " + DB.quote_name(table) + " ADD COLUMN \"updated_at\" " + TableBuilder.sql_type(:datetime, nil, precision))
        schema_changed(table)
      ensure
        rusp_op_end(said)
      end
    end

    def remove_timestamps(table, **_o)
      return record(MigrationOp.new("add_timestamps", table.to_s)) if @recording
      said = rusp_op_begin("remove_timestamps(#{rusp_arg(table)})")
      begin
        Migration.drop_column(table.to_s, "created_at")
        Migration.drop_column(table.to_s, "updated_at")
        schema_changed(table)
      ensure
        rusp_op_end(said)
      end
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
      said = rusp_op_begin("change_column_default(#{rusp_arg(table)}, #{rusp_arg(col)})")
      begin
        if DB.kind > 0
          Migration.alter_column(table.to_s, col.to_s, "", value.nil? ? "DROP DEFAULT" : "SET DEFAULT " + TableBuilder.literal(value), value)
          return schema_changed(table)
        end
        Migration.rebuild_table(table.to_s) do |cols|
          cols.each { |c| c.default_sql = (value.nil? ? "" : TableBuilder.literal(value)) if c.name == col.to_s }
        end
        schema_changed(table)
      ensure
        rusp_op_end(said)
      end
    end

    def change_column_null(table, col, null, default = nil)
      return record(MigrationOp.new("change_column_null", table.to_s, col.to_s, "", nil, !null)) if @recording
      said = rusp_op_begin("change_column_null(#{rusp_arg(table)}, #{rusp_arg(col)}, #{null})")
      begin
        DB.execute("UPDATE " + DB.quote_name(table) + " SET " + DB.quote_name(col) + " = ? WHERE " + DB.quote_name(col) + " IS NULL", [Record.to_db(default)]) if !null && !default.nil?
        if DB.kind > 0
          Migration.alter_column(table.to_s, col.to_s, "", null ? "DROP NOT NULL" : "SET NOT NULL", nil)
          return schema_changed(table)
        end
        Migration.rebuild_table(table.to_s) do |cols|
          cols.each { |c| c.notnull = !null if c.name == col.to_s }
        end
        schema_changed(table)
      ensure
        rusp_op_end(said)
      end
    end

    # change_column :books, :pages, :integer, null: false  (not reversible)
    def change_column(table, col, type, null: nil, default: :rusp_none, limit: nil, **_o)
      irreversible("change_column") if @recording
      said = rusp_op_begin("change_column(#{rusp_arg(table)}, #{rusp_arg(col)}, #{rusp_arg(type)})")
      begin
        if DB.kind > 0
          Migration.change_column_remote(table.to_s, col.to_s, TableBuilder.sql_type(type, limit, _o[:precision], _o[:scale]), null, default)
          return schema_changed(table)
        end
        Migration.rebuild_table(table.to_s) do |cols|
          cols.each do |c|
            next unless c.name == col.to_s
            c.type = TableBuilder.sql_type(type, limit)
            c.notnull = !null unless null.nil?
            c.default_sql = (default.nil? ? "" : TableBuilder.literal(default)) unless default == :rusp_none
          end
        end
        schema_changed(table)
      ensure
        rusp_op_end(said)
      end
    end

    def change_column_comment(_t, _c, _comment = nil, **_o); nil; end
    def change_table_comment(_t, _comment = nil, **_o); nil; end

    # add_foreign_key :books, :authors  (column author_id; SQLite needs a table rebuild)
    def add_foreign_key(from, to, column: nil, on_delete: nil, **_o)
      col = column.nil? ? Inflect.singularize(to.to_s) + "_id" : column.to_s
      return record(MigrationOp.new("remove_foreign_key", from.to_s, col)) if @recording
      said = rusp_op_begin("add_foreign_key(#{rusp_arg(from)}, #{rusp_arg(to)})")
      begin
        od = case on_delete.to_s
             when "cascade" then "CASCADE"
             when "nullify" then "SET NULL"
             when "restrict" then "RESTRICT"
             else ""
             end
        if DB.kind > 0
          DB.execute("ALTER TABLE " + DB.quote_name(from) + " ADD CONSTRAINT " + DB.quote_name("fk_" + from.to_s + "_" + col) +
                     " FOREIGN KEY (" + DB.quote_name(col) + ") REFERENCES " + DB.quote_name(to) + " (\"id\")" + (od.empty? ? "" : " ON DELETE " + od))
          return schema_changed(from)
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
      ensure
        rusp_op_end(said)
      end
    end

    def remove_foreign_key(from, to = nil, column: nil, **_o)
      col = column.nil? ? Inflect.singularize(to.to_s) + "_id" : column.to_s
      if @recording
        irreversible("remove_foreign_key without the target table") if to.nil?
        return record(MigrationOp.new("add_foreign_key", from.to_s, to.to_s, col))
      end
      said = rusp_op_begin("remove_foreign_key(#{rusp_arg(from)}, #{rusp_arg(col)})")
      begin
        if DB.kind > 0
          Migration.drop_foreign_keys(from.to_s, col)
          return schema_changed(from)
        end
        Migration.rebuild_table(from.to_s) do |cols|
          cols.each { |c| c.ref_table = "" if c.name == col }
        end
        schema_changed(from)
      ensure
        rusp_op_end(said)
      end
    end

    def foreign_key_exists?(from, to = nil, column: nil, **_o)
      col = column.nil? ? Inflect.singularize(to.to_s) + "_id" : column.to_s
      DB.foreign_keys(from.to_s).any? { |r| r["from"].to_s == col }
    end

    # add_check_constraint :books, "price >= 0", name: "price_positive"
    # (SQLite adds a CHECK by rebuilding the table)
    def add_check_constraint(table, expr, name: nil, **_o)
      n = name.nil? ? "chk_" + table.to_s + "_" + Digest::SHA256.hexdigest(expr.to_s)[0, 10].to_s : name.to_s
      return record(MigrationOp.new("remove_check_constraint", table.to_s, n, expr.to_s)) if @recording
      said = rusp_op_begin("add_check_constraint(#{rusp_arg(table)}, #{rusp_arg(expr)})")
      begin
        if DB.kind > 0
          DB.execute("ALTER TABLE " + DB.quote_name(table) + " ADD CONSTRAINT " + DB.quote_name(n) + " CHECK (" + expr.to_s + ")")
          return schema_changed(table)
        end
        Migration.rebuild_table(table.to_s, "", n, expr.to_s) { |_c| nil }
        schema_changed(table)
      ensure
        rusp_op_end(said)
      end
    end

    def remove_check_constraint(table, expr = nil, name: nil, **_o)
      n = name.nil? ? "chk_" + table.to_s + "_" + Digest::SHA256.hexdigest(expr.to_s)[0, 10].to_s : name.to_s
      if @recording
        irreversible("remove_check_constraint without its expression") if expr.nil?
        return record(MigrationOp.new("add_check_constraint", table.to_s, n, expr.to_s))
      end
      said = rusp_op_begin("remove_check_constraint(#{rusp_arg(table)}, #{rusp_arg(n)})")
      begin
        if DB.kind > 0
          DB.execute("ALTER TABLE " + DB.quote_name(table) + (DB.kind == 2 ? " DROP CHECK " : " DROP CONSTRAINT ") + DB.quote_name(n))
          return schema_changed(table)
        end
        Migration.rebuild_table(table.to_s, "", "-" + n, "") { |_c| nil }
        schema_changed(table)
      ensure
        rusp_op_end(said)
      end
    end

    def check_constraints(table)
      return DB.remote.check_constraints(table.to_s).map { |c| c[0] } if DB.kind > 0
      Migration.table_checks(table.to_s).map { |c| c[0] }
    end

    def execute(sql)
      irreversible("execute") if @recording
      said = rusp_op_begin("execute(#{rusp_arg(sql)})")
      begin
        prev = $rusp_sql_multi
        $rusp_sql_multi = true # a migration may run several statements
        begin
          DB.execute(sql)
        ensure
          $rusp_sql_multi = prev
        end
      ensure
        rusp_op_end(said)
      end
    end

    # enable_extension "plpgsql" / "pgcrypto" (a PostgreSQL schema's first
    # lines): CREATE EXTENSION on PostgreSQL, nothing on SQLite and MySQL.
    def enable_extension(name, **_o)
      return nil unless DB.kind == 1
      n = name.to_s.split(".").last.to_s # ("pg_catalog.plpgsql" as a schema dump writes it)
      DB.execute("CREATE EXTENSION IF NOT EXISTS \"#{n.gsub("\"", "")}\"")
      nil
    end

    def disable_extension(name, **_o)
      return nil unless DB.kind == 1
      DB.execute("DROP EXTENSION IF EXISTS \"#{name.to_s.split(".").last.to_s.gsub("\"", "")}\"")
      nil
    end

    def exec_query(sql, *_a)
      irreversible("exec_query") if @recording
      Record.connection.exec_query(sql)
    end

    def select_value(sql)
      DB.value(sql)
    end

    def connection
      Record.connection
    end

    def table_exists?(name)
      DB.table_exists?(name)
    end

    def column_exists?(table, col, *_a)
      DB.columns(table.to_s).include?(col.to_s)
    end

    def columns(table)
      DB.columns(table.to_s)
    end

    def say(msg, sub = false)
      return nil unless @verbose
      line = (sub ? "   -> " : "-- ") + msg.to_s
      if $rusp_migrate_say
        puts(line)
        $stdout.flush
      else
        Rusp.log(line)
      end
      nil
    end

    def say_with_time(msg)
      say(msg)
      t0 = Time.now.to_f
      r = yield
      say(format("%.4fs", Time.now.to_f - t0), true)
      r
    end

    # A db: command's line for one operation, "-- create_table(:posts)",
    # and when it is done "   -> 0.0012s" (rusp_op_end). Only the
    # outermost operation prints: create_table's own add_index calls do not.
    # -1.0 when nothing was printed.
    #: (String) -> Float
    def rusp_op_begin(desc)
      @op_depth += 1
      return -1.0 if @op_depth > 1 || @recording || !@verbose || !$rusp_migrate_say
      puts "-- #{desc}"
      $stdout.flush
      Time.now.to_f
    end

    #: (Float) -> void
    def rusp_op_end(t0)
      @op_depth -= 1
      if t0 >= 0.0
        puts "   -> #{format("%.4f", Time.now.to_f - t0)}s"
        $stdout.flush
      end
      nil
    end

    # An argument as a migration writes it: :posts, "a SQL string", [:a, :b]
    # (a name is shown as a Symbol, also when the migration passed a String).
    def rusp_arg(v)
      return ":#{v}" if v.is_a?(Symbol)
      return (v.match?(/\A[A-Za-z_]\w*\z/) ? ":#{v}" : v.dump) if v.is_a?(String)
      v.inspect
    end

    def suppress_messages
      v = @verbose
      @verbose = false
      begin
        yield
      ensure
        @verbose = v
      end
    end

    # In the class body: the migration runs outside a transaction (its
    # statements commit one by one), for what PostgreSQL refuses inside
    # one -- add_index ..., algorithm: :concurrently. Not retried after a
    # lock timeout, since part of it may have run.
    def self.disable_ddl_transaction!
      NO_DDL_TRANSACTION[name.to_s] = true
      nil
    end

    #: () -> bool
    def rusp_ddl_transaction?
      !NO_DDL_TRANSACTION.key?(self.class.name.to_s)
    end

    # CONCURRENTLY (PostgreSQL) and the ALGORITHM= LOCK= clause (MySQL) of
    # add_index / remove_index: [the word after CREATE INDEX / DROP INDEX,
    # the clause after the statement]. SQLite has neither and builds the
    # index as it always does.
    #: (String, String, String) -> Array[String]
    def self.index_algorithm(what, algorithm, lock)
      if DB.kind == 1
        raise ArgumentError, "#{what}: lock: is MySQL's (PostgreSQL takes algorithm: :concurrently)" unless lock.empty?
        return ["", ""] if algorithm.empty?
        raise ArgumentError, "#{what}: algorithm: :#{algorithm} is not PostgreSQL's (algorithm: :concurrently)" unless algorithm == "concurrently"
        if DB.transaction_depth > 0
          raise Error, "#{what} with algorithm: :concurrently cannot run inside a transaction: " \
                       "call disable_ddl_transaction! in the migration's class"
        end
        return ["CONCURRENTLY ", ""]
      end
      if DB.kind == 2
        unless algorithm.empty? || %w[default copy inplace instant].include?(algorithm)
          raise ArgumentError, "#{what}: algorithm: :#{algorithm} is not MySQL's (:default, :copy, :inplace, :instant)"
        end
        unless lock.empty? || %w[default none shared exclusive].include?(lock)
          raise ArgumentError, "#{what}: lock: :#{lock} is not MySQL's (:default, :none, :shared, :exclusive)"
        end
        tail = +""
        tail << " ALGORITHM=" << algorithm.upcase unless algorithm.empty?
        tail << " LOCK=" << lock.upcase unless lock.empty?
        return ["", tail]
      end
      ["", ""]
    end

    # ---- SQLite table surgery ------------------------------------------------------

    # DROP COLUMN when SQLite allows it (after dropping the indexes that
    # use the column), a table rebuild when it does not (foreign keys,
    # unique constraints).
    def self.drop_column(table, col)
      if DB.kind > 0
        Migration.drop_foreign_keys(table, col) if DB.kind == 2
        DB.execute("ALTER TABLE " + DB.quote_name(table) + " DROP COLUMN " + DB.quote_name(col))
        return nil
      end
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
      if fks.include?(col) || !table_checks(table).empty?
        rebuild_table(table, col) { |_cols| nil }
      else
        DB.execute("ALTER TABLE " + DB.quote_name(table) + " DROP COLUMN " + DB.quote_name(col))
      end
    end

    # ---- PostgreSQL / MySQL: ALTER TABLE does it directly ---------------------------

    # The foreign keys of table.col dropped (by constraint name).
    def self.drop_foreign_keys(table, col)
      DB.foreign_keys(table).each do |fk|
        next unless fk["from"].to_s == col
        DB.execute("ALTER TABLE " + DB.quote_name(table) + (DB.kind == 2 ? " DROP FOREIGN KEY " : " DROP CONSTRAINT ") + DB.quote_name(fk["name"].to_s))
      end
      nil
    end

    # One column property changed: ALTER COLUMN (PostgreSQL) or MODIFY with
    # the column's whole definition (MySQL).
    def self.alter_column(table, col, _type, action, value)
      if DB.kind == 1
        DB.execute("ALTER TABLE " + DB.quote_name(table) + " ALTER COLUMN " + DB.quote_name(col) + " " + action)
        return nil
      end
      info = DB.table_xinfo(table).find { |r| r["name"].to_s == col }
      raise Error, "no column #{col} in #{table}" if info.nil?
      t = info["sql_type"].to_s
      notnull = info["notnull"].to_i == 1
      dflt = info["dflt_value"]
      if action.start_with?("SET DEFAULT ")
        dflt = TableBuilder.literal(value)
      elsif action == "DROP DEFAULT"
        dflt = nil
      elsif action == "SET NOT NULL"
        notnull = true
      elsif action == "DROP NOT NULL"
        notnull = false
      end
      Migration.mysql_modify(table, col, t, notnull, dflt.nil? ? "" : dflt.to_s)
    end

    def self.mysql_modify(table, col, type, notnull, dflt)
      text = type.match?(/text|blob|json/i)
      d = dflt.empty? ? "" : (" DEFAULT " + (text && !dflt.start_with?("(") ? "(" + dflt + ")" : dflt))
      DB.execute("ALTER TABLE " + DB.quote_name(table) + " MODIFY " + DB.quote_name(col) + " " + type + (notnull ? " NOT NULL" : " NULL") + d)
      nil
    end

    def self.change_column_remote(table, col, type, null, default)
      if DB.kind == 1
        q = DB.quote_name(table)
        c = DB.quote_name(col)
        DB.execute("ALTER TABLE " + q + " ALTER COLUMN " + c + " TYPE " + type + " USING " + c + "::" + type)
        DB.execute("ALTER TABLE " + q + " ALTER COLUMN " + c + (null ? " DROP NOT NULL" : " SET NOT NULL")) unless null.nil?
        unless default == :rusp_none
          DB.execute("ALTER TABLE " + q + " ALTER COLUMN " + c + (default.nil? ? " DROP DEFAULT" : " SET DEFAULT " + TableBuilder.literal(default)))
        end
        return nil
      end
      info = DB.table_xinfo(table).find { |r| r["name"].to_s == col }
      notnull = null.nil? ? (!info.nil? && info["notnull"].to_i == 1) : !null
      dflt = default == :rusp_none ? (info.nil? || info["dflt_value"].nil? ? "" : info["dflt_value"].to_s) : (default.nil? ? "" : TableBuilder.literal(default))
      Migration.mysql_modify(table, col, type, notnull, dflt)
    end

    # The table's CHECK constraints ([name, expression]) and generated
    # columns ([name, "GENERATED ALWAYS AS (...) STORED"]), read from its
    # CREATE TABLE statement.
    def self.table_checks(table)
      out = [[""]]
      out.clear
      sql = create_sql(table)
      pos = 0
      while (i = sql.index("CONSTRAINT \"", pos))
        j = sql.index("\"", i + 12)
        break if j.nil?
        n = sql[(i + 12)...j].to_s
        k = sql.index("CHECK (", j)
        break if k.nil?
        body = balanced(sql, k + 6)
        out << [n, body]
        pos = k + 6 + body.length
      end
      out
    end

    def self.create_sql(table)
      row = DB.execute("SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?", [table]).first
      row.nil? ? "" : row["sql"].to_s
    end

    # The text inside the parentheses that open at s[pos].
    def self.balanced(s, pos)
      depth = 0
      i = pos
      quote = ""
      while i < s.length
        ch = s[i].to_s
        if !quote.empty?
          quote = "" if ch == quote
        elsif ch == "'" || ch == "\""
          quote = ch
        elsif ch == "("
          depth += 1
        elsif ch == ")"
          depth -= 1
          return s[(pos + 1)...i].to_s if depth == 0
        end
        i += 1
      end
      s[(pos + 1)..].to_s
    end

    def self.generated_clause(sql, col)
      key = DB.quote_name(col) + " "
      i = sql.index(key)
      return "" if i.nil?
      g = sql.index("GENERATED ALWAYS AS (", i)
      return "" if g.nil?
      nxt = sql.index(",", i)
      return "" if !nxt.nil? && nxt < g && !sql[i...g].to_s.include?("(")
      body = balanced(sql, g + 20)
      rest = sql[(g + 21 + body.length + 1)..].to_s.lstrip
      kind = rest.start_with?("STORED") ? " STORED" : " VIRTUAL"
      "GENERATED ALWAYS AS (" + body + ")" + kind
    end

    # The 12-step procedure of https://sqlite.org/lang_altertable.html:
    # a new table with the changed definition, the rows copied, the old
    # table dropped, the new one renamed, indexes and triggers recreated
    # (CHECK constraints and generated columns kept; check: adds or, with
    # a leading "-", removes one). Runs with foreign keys off (migrations
    # turn them off).
    # A table rebuild (SQLite cannot alter most of a table): the column
    # specs, the caller's changes to them, then the copy. Kept as two plain
    # methods around a small yielding one: Spinel compiles a method that
    # yields into each caller, and seven callers each carried the whole
    # rebuild (~35 KB apiece in every database app's binary).
    def self.rebuild_table(table, drop = "", check_name = "", check_expr = "")
      specs = rebuild_specs(table)
      yield specs
      rebuild_with(table, specs, drop, check_name, check_expr)
    end

    def self.rebuild_specs(table)
      q = DB.quote_name(table)
      create = create_sql(table)
      specs = [ColumnSpec.new("", "")]
      specs.clear
      DB.execute("PRAGMA table_xinfo(#{q})").each do |r|
        hid = r["hidden"].to_i
        next if hid == 1
        c = ColumnSpec.new(r["name"].to_s, r["type"].to_s)
        c.notnull = r["notnull"].to_i == 1
        c.default_sql = r["dflt_value"].nil? ? "" : r["dflt_value"].to_s
        c.pk = r["pk"].to_i > 0
        c.generated = generated_clause(create, c.name) if hid >= 2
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
      specs
    end

    def self.rebuild_with(table, specs, drop, check_name, check_expr)
      q = DB.quote_name(table)
      checks = table_checks(table)
      specs = specs.reject { |c| c.name == drop } unless drop.empty?
      if check_name.start_with?("-")
        gone = check_name[1..].to_s
        checks = checks.reject { |c| c[0] == gone }
      elsif !check_name.empty?
        checks << [check_name, check_expr]
      end
      extras = DB.execute("SELECT sql FROM sqlite_master WHERE tbl_name = ? AND type IN ('index', 'trigger') AND sql IS NOT NULL", [table])
                 .map { |r| r["sql"].to_s }
      tmp = "rusp_rebuild_" + table
      DB.execute("DROP TABLE IF EXISTS " + DB.quote_name(tmp))
      defs = specs.map(&:to_sql) + checks.map { |c| "CONSTRAINT " + DB.quote_name(c[0].to_s) + " CHECK (" + c[1].to_s + ")" }
      DB.execute("CREATE TABLE " + DB.quote_name(tmp) + " (" + defs.join(", ") + ")")
      names = specs.select { |c| c.generated.empty? }.map { |c| DB.quote_name(c.name) }.join(", ")
      DB.execute("INSERT INTO " + DB.quote_name(tmp) + " (" + names + ") SELECT " + names + " FROM " + q)
      DB.execute("DROP TABLE " + q)
      DB.execute("ALTER TABLE " + DB.quote_name(tmp) + " RENAME TO " + q)
      extras.each do |sql|
        next if !drop.empty? && sql.include?(drop)
        begin
          DB.execute(sql)
        rescue SQLError => e
          raise unless e.code == 1 # (a constraint or a busy database is not this)
          nil # an index on a column that no longer exists
        end
      end
      Record.reset_table_infos
    end
  end

  # `Rusp.migration 2026..., "name" do |m| ... end` in code rusp build did
  # not rewrite: the block gets the migration (m.create_table ...). Files
  # in db/migrate (and single-file apps) are rewritten into classes, whose
  # bodies call the methods directly.
  class BlockMigration < Migration
    def initialize(version, name, block)
      super(version, name, block)
    end

    def change
      @block.call(self)
      nil
    end
  end

  # db/schema.rb: ActiveRecord::Schema[8.1].define(version: ...) do ... end.
  # rusp build compiles the file into the binary (as Rusp::Schema), so
  # `db:schema:load` loads the schema the app was built with.
  # (rusp build rewrites it as a class; define is for code it did not)
  class Schema < Migration
    DEFINITIONS = []

    def self.define(version: 0, **_o, &block)
      DEFINITIONS << BlockMigration.new(version.to_s.delete("_").to_i, "schema", block)
      nil
    end

    def self.[](_v)
      self
    end
  end

  MIGRATIONS = []
  NO_DDL_TRANSACTION = {} #: Hash[String, bool] -- migration classes that called disable_ddl_transaction!
  SEEDS = []

  # Rusp.migration 20261222_0001, "create posts" do
  #   create_table :posts do |t| t.string :title, null: false; t.timestamps end
  # end
  def self.migration(version, name, &block)
    MIGRATIONS << BlockMigration.new(version.to_i, name.to_s, block)
  end

  def self.ensure_schema_migrations
    DB.execute("CREATE TABLE IF NOT EXISTS schema_migrations (version INTEGER PRIMARY KEY)")
  end

  def self.applied_versions
    ensure_schema_migrations
    # (sorted as numbers: a table another tool made keeps them as strings, where "7000100" > "20251124131658")
    DB.execute("SELECT version FROM schema_migrations").map { |r| r["version"].to_i }.sort
  end

  def self.check_versions
    seen = {}
    MIGRATIONS.each do |m|
      raise BootError, "two migrations share version #{m.version} (#{seen[m.version]} and #{m.name})" if seen.key?(m.version)
      seen[m.version] = m.name
    end
  end

  # ---- migrating safely beside live traffic (PostgreSQL, MySQL) ---------------
  #
  # Every server of a fleet runs pending migrations at boot, so several may
  # try at once: a session lock serializes them (PostgreSQL advisory lock,
  # MySQL GET_LOCK, both per database), and whoever waited finds them applied.
  # While migrating, a DDL statement waits at most RUSP_MIGRATION_LOCK_TIMEOUT_MS
  # (5 s) for its table lock: ALTER TABLE queues behind a long transaction and
  # every query on that table queues behind the ALTER, so an unbounded wait
  # is an outage. On PostgreSQL (transactional DDL) a migration that timed out
  # is rolled back and retried RUSP_MIGRATION_LOCK_RETRIES times (3), after
  # 1, 2, 4 ... s; then it fails, and the boot with it.
  MIGRATION_LOCK_KEY = 7_365_412_906_183_512 # PostgreSQL advisory lock id ("rusp migrations")
  $rusp_migration_depth = 0

  #: (String, Integer) -> Integer
  def self.migration_env_i(name, default)
    v = ENV[name].to_s
    return default if v.empty?
    raise BootError, "#{name}=#{v.inspect} is not a whole number" unless v.match?(/\A\d+\z/)
    v.to_i
  end

  # Runs the block holding the migration lock, with the lock timeout set.
  def self.with_migration_lock
    if DB.kind == 0 || $rusp_migration_depth > 0
      return yield
    end
    wait_s = migration_env_i("RUSP_MIGRATION_LOCK_WAIT_S", 600)
    timeout_ms = migration_env_i("RUSP_MIGRATION_LOCK_TIMEOUT_MS", 5000)
    acquire_migration_lock(wait_s)
    $rusp_migration_depth += 1
    begin
      if timeout_ms > 0
        if DB.kind == 1
          DB.execute("SET lock_timeout = '#{timeout_ms}ms'")
        else
          DB.execute("SET SESSION lock_wait_timeout = #{(timeout_ms + 999) / 1000}")
        end
      end
      yield
    ensure
      $rusp_migration_depth -= 1
      begin
        if timeout_ms > 0
          DB.execute(DB.kind == 1 ? "RESET lock_timeout" : "SET SESSION lock_wait_timeout = DEFAULT")
        end
      ensure
        release_migration_lock
      end
    end
  end

  #: (Integer) -> void
  def self.acquire_migration_lock(wait_s)
    if DB.kind == 2
      got = DB.value("SELECT GET_LOCK(CONCAT('rusp_migrations:', DATABASE()), #{wait_s})")
      raise Error, "another server held the migration lock for #{wait_s} s (RUSP_MIGRATION_LOCK_WAIT_S)" unless got.to_s == "1"
      return nil
    end
    deadline = Time.now.to_f + wait_s
    said = false
    while true
      got = DB.value("SELECT CASE WHEN pg_try_advisory_lock(#{MIGRATION_LOCK_KEY}) THEN 1 ELSE 0 END")
      return nil if got.to_s == "1"
      if Time.now.to_f >= deadline
        raise Error, "another server held the migration lock for #{wait_s} s (RUSP_MIGRATION_LOCK_WAIT_S)"
      end
      unless said
        Rusp.log("another server is migrating this database; waiting for it")
        said = true
      end
      Kernel.sleep(0.25)
    end
  end

  def self.release_migration_lock
    if DB.kind == 2
      DB.value("SELECT RELEASE_LOCK(CONCAT('rusp_migrations:', DATABASE()))")
    else
      DB.value("SELECT pg_advisory_unlock(#{MIGRATION_LOCK_KEY})")
    end
    nil
  end

  # Applies the pending migrations (up to `target` when given; with a
  # target below the current version, rolls back to it -- VERSION=).
  def self.migrate!(target = -1)
    with_migration_lock { migrate_locked(target) }
  end

  def self.migrate_locked(target)
    check_versions
    done = applied_versions
    ran = 0
    if target >= 0
      done.reverse.each do |v|
        next unless v > target
        m = MIGRATIONS.find { |x| x.version == v }
        raise Error, "cannot roll back #{v}: no migration with that version in this build" if m.nil?
        run_announced(m, false)
      end
      done = applied_versions
    end
    MIGRATIONS.sort_by(&:version).each do |m|
      next if done.include?(m.version)
      next if target >= 0 && m.version > target
      run_announced(m, true)
      ran += 1
    end
    Record.reset_table_infos
    ran
  end

  # Reverts the last `steps` applied migrations, newest first.
  def self.rollback!(steps = 1)
    with_migration_lock { rollback_locked(steps) }
  end

  def self.rollback_locked(steps)
    done = applied_versions.reverse
    n = 0
    done.each do |v|
      break if n >= steps
      m = MIGRATIONS.find { |x| x.version == v }
      raise Error, "cannot roll back #{v}: no migration with that version in this build" if m.nil?
      run_announced(m, false)
      n += 1
    end
    Record.reset_table_infos
    n
  end

  # db:migrate:up / db:migrate:down VERSION=x: one migration.
  def self.migrate_one!(version, up)
    with_migration_lock { migrate_one_locked(version, up) }
  end

  def self.migrate_one_locked(version, up)
    m = MIGRATIONS.find { |x| x.version == version }
    raise Error, "no migration with version #{version}" if m.nil?
    done = applied_versions.include?(version)
    return 0 if done == up
    run_announced(m, up)
    Record.reset_table_infos
    1
  end

  # db: commands from the command line print each migration as it runs
  # (run_announced); the migrations a server runs at boot, and any run with
  # JSON logs, are logged instead.
  $rusp_migrate_say = ARGV.any? { |a| a.to_s.start_with?("db:") } && ENV["RUSP_LOG_FORMAT"] != "json"

  # One migration, up or down, between its banners:
  #   == 20261227015552 CreatePosts: migrating ===============================
  #   -- create_table(:posts)
  #      -> 0.0012s
  #   == 20261227015552 CreatePosts: migrated (0.0015s) ======================
  def self.run_announced(m, up)
    unless $rusp_migrate_say
      run_migration_quiet(m, up)
      Rusp.log((up ? "migrated " : "rolled back ") + "#{m.version} #{m.name}")
      return
    end
    title = m.name.tr("_", " ").split(" ").map(&:capitalize).join # "create rusp_admin_audit" -> CreateRuspAdminAudit
    migration_banner("#{m.version} #{title}: #{up ? "migrating" : "reverting"}")
    t0 = Time.now.to_f
    run_migration_quiet(m, up)
    migration_banner("#{m.version} #{title}: #{up ? "migrated" : "reverted"} (#{format("%.4f", Time.now.to_f - t0)}s)")
    puts ""
    $stdout.flush
  end

  # A migration without its statements' SQL log lines: the operation lines
  # ("-- create_table(:posts)") and the migrated line say what it did.
  # RUSP_LOG_SQL=1 logs them too.
  def self.run_migration_quiet(m, up)
    sql = $rusp_rl_sql
    $rusp_rl_sql = false unless ENV["RUSP_LOG_SQL"].to_s == "1"
    begin
      run_migration(m, up)
    ensure
      $rusp_rl_sql = sql
    end
  end

  # (Flushed: the statements' log lines go to standard error, unbuffered,
  # and come after their banner and operation lines.)
  #: (String) -> void
  def self.migration_banner(text)
    puts "== #{text} #{"=" * [0, 75 - text.length].max}"
    $stdout.flush
  end

  # [{ "version" => 2026..., "name" => "create books", "status" => "up" }, ...]
  def self.migration_status
    done = applied_versions
    MIGRATIONS.sort_by(&:version).map do |m|
      { "version" => m.version, "name" => m.name, "status" => done.include?(m.version) ? "up" : "down" }
    end
  end

  # One migration in one transaction, foreign keys off (as SQLite's table
  # rebuilds require) and checked before the commit. On PostgreSQL, one that
  # waited past the lock timeout is rolled back and tried again (see
  # with_migration_lock).
  def self.run_migration(m, up)
    tries = DB.kind == 1 && m.rusp_ddl_transaction? ? migration_env_i("RUSP_MIGRATION_LOCK_RETRIES", 3) : 0
    wait = 1
    while true
      begin
        return run_migration_once(m, up)
      rescue LockWaitTimeout => e
        raise e if tries <= 0
        Rusp.log("migration #{m.version} #{m.name} waited too long for a lock (#{e.message.to_s.split("\n").first.to_s.strip}); retrying in #{wait} s")
        tries -= 1
        Kernel.sleep(wait)
        wait *= 2
      end
    end
  end

  def self.run_migration_once(m, up)
    DB.execute("PRAGMA foreign_keys = OFF")
    begin
      if m.rusp_ddl_transaction?
        DB.transaction { run_migration_body(m, up) }
      else
        run_migration_body(m, up) # disable_ddl_transaction!: each statement commits on its own
      end
    ensure
      DB.execute("PRAGMA foreign_keys = ON")
    end
    Record.reset_table_infos
  end

  def self.run_migration_body(m, up)
    if up
      m.run
      DB.execute("INSERT INTO schema_migrations (version) VALUES (?)", [m.version])
    else
      m.rusp_rollback
      DB.execute("DELETE FROM schema_migrations WHERE version = ?", [m.version])
    end
    if DB.kind == 0
      bad = DB.execute("PRAGMA foreign_key_check")
      raise Error, "migration #{m.version} leaves foreign keys broken in #{bad[0]["table"]}" unless bad.empty?
    end
    nil
  end

  # db:schema:load: the db/schema.rb this binary was built with (every
  # table recreated), and the migrations up to its version marked as run.
  def self.load_schema!
    raise Error, "no db/schema.rb was compiled into this build (run db:schema:dump, then rusp build)" if Schema::DEFINITIONS.empty?
    s = Schema::DEFINITIONS.last
    DB.execute("PRAGMA foreign_keys = OFF")
    begin
      DB.transaction do
        s.run
        ensure_schema_migrations
        MIGRATIONS.each do |m|
          next if m.version > s.version
          DB.execute("INSERT OR IGNORE INTO schema_migrations (version) VALUES (?)", [m.version])
        end
      end
    ensure
      DB.execute("PRAGMA foreign_keys = ON")
    end
    Record.reset_table_infos
    s.version
  end

  # Rusp.seed do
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

  # The database's schema as SQL (what `db:structure:dump` writes to db/structure.sql).
  def self.schema_dump
    out = +"-- Generated by db:schema:dump from the migrated database. Do not edit.\n"
    out << "-- Migrations applied: #{applied_versions.join(", ")}\n\n"
    return Rusp.schema_dump_remote(out) if DB.kind > 0
    DB.execute("SELECT type, name, sql FROM sqlite_master WHERE sql IS NOT NULL AND name NOT LIKE 'sqlite_%' " \
               "ORDER BY CASE type WHEN 'table' THEN 0 WHEN 'index' THEN 1 ELSE 2 END, name").each do |r|
      out << r["sql"].to_s << ";\n\n"
    end
    out
  end

  # The type a schema.rb line names for a declared column type.
  def self.schema_type(decl)
    d = decl.downcase
    return ["string", d[8...(d.length - 1)].to_s] if d.start_with?("varchar(")
    return ["datetime", ""] if d.start_with?("datetime(")
    case d
    when "varchar" then ["string", ""]
    when "integer" then ["integer", ""]
    when "real" then ["float", ""]
    when "boolean" then ["boolean", ""]
    when "datetime" then ["datetime", ""]
    when "date" then ["date", ""]
    when "time" then ["time", ""]
    when "json" then ["json", ""]
    when "blob" then ["binary", ""]
    else ["text", ""]
    end
  end

  # A value as Ruby source in schema.rb.
  def self.schema_literal(dflt, type)
    return "nil" if dflt.nil?
    s = dflt.to_s
    return s if s.match?(/\A-?\d+(\.\d+)?\z/) && type != "boolean"
    return (s == "1" ? "true" : "false") if type == "boolean"
    return s[1, s.length - 2].to_s.gsub("''", "'").dump if s.start_with?("'") && s.end_with?("'")
    "-> { " + s.dump + " }"
  end

  # db/schema.rb, from the migrated database.
  def self.schema_rb
    versions = applied_versions
    v = versions.empty? ? 0 : versions.last
    out = +"# This file is auto-generated from the current state of the database. Instead\n"
    out << "# of editing this file, write a migration (rusp generate migration NAME) to\n"
    out << "# change your database incrementally; rusp db:migrate then writes this file again.\n#\n"
    out << "# This file is the source Rusp uses to define your schema when running `rusp\n"
    out << "# db:schema:load` (`rusp build` compiles it into the app). When creating a new\n"
    out << "# database, `rusp db:schema:load` tends to be faster and is potentially less\n"
    out << "# error prone than running all of your migrations from scratch.\n#\n"
    out << "# It's strongly recommended that you check this file into your version control system.\n\n"
    vs = v.to_s
    vs = vs[0, 4].to_s + "_" + vs[4, 2].to_s + "_" + vs[6, 2].to_s + "_" + vs[8..].to_s if vs.length == 14
    out << "ActiveRecord::Schema[8.1].define(version: #{vs}) do\n"
    return Rusp.schema_rb_remote(out) if DB.kind > 0
    fks = +""
    tables = DB.execute("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name <> 'schema_migrations' " \
                        "AND name NOT LIKE 'rusp_%' AND name NOT LIKE '%_fts%' AND sql NOT LIKE 'CREATE VIRTUAL%' ORDER BY name")
    first = true
    tables.each do |row|
      t = row["name"].to_s
      q = DB.quote_name(t)
      out << "\n" unless first
      first = false
      cols = DB.execute("PRAGMA table_xinfo(#{q})")
      create = Migration.create_sql(t)
      pk = cols.find { |c| c["pk"].to_i > 0 }
      opts = +""
      if pk.nil?
        opts << ", id: false"
      elsif pk["name"].to_s != "id"
        opts << ", primary_key: " + pk["name"].to_s.dump
      end
      out << "  create_table #{t.dump}#{opts}, force: :cascade do |t|\n"
      cols.each do |c|
        next if c["pk"].to_i > 0 || c["hidden"].to_i == 1
        n = c["name"].to_s
        ty = schema_type(c["type"].to_s)
        if c["hidden"].to_i >= 2
          g = Migration.generated_clause(create, n)
          expr = Migration.balanced(g, g.index("(").to_i)
          out << "    t.virtual #{n.dump}, type: :#{ty[0]}, as: #{expr.dump}, stored: #{g.end_with?("STORED")}\n"
          next
        end
        line = +"    t.#{ty[0]} #{n.dump}"
        line << ", limit: " + ty[1] unless ty[1].empty?
        line << ", precision: 0" if c["type"].to_s.downcase == "datetime" # (whole seconds: an older schema's datetime)
        line << ", default: " + schema_literal(c["dflt_value"], ty[0]) unless c["dflt_value"].nil?
        line << ", null: false" if c["notnull"].to_i == 1
        out << line << "\n"
      end
      DB.execute("PRAGMA index_list(#{q})").each do |ix|
        next unless ix["origin"].to_s == "c"
        iname = ix["name"].to_s
        icols = DB.execute("PRAGMA index_info(#{DB.quote_name(iname)})").map { |r| r["name"].to_s.dump }
        isql = DB.execute("SELECT sql FROM sqlite_master WHERE type = 'index' AND name = ?", [iname]).first
        where = ""
        if isql
          w = isql["sql"].to_s.index(" WHERE ")
          where = ", where: " + isql["sql"].to_s[(w + 7)..].to_s.dump if w
        end
        out << "    t.index [#{icols.join(", ")}], name: #{iname.dump}#{ix["unique"].to_i == 1 ? ", unique: true" : ""}#{where}\n"
      end
      Migration.table_checks(t).each do |ch|
        out << "    t.check_constraint #{ch[1].to_s.dump}, name: #{ch[0].to_s.dump}\n"
      end
      out << "  end\n"
      DB.execute("PRAGMA foreign_key_list(#{q})").each do |fk|
        line = +"  add_foreign_key #{t.dump}, #{fk["table"].to_s.dump}"
        col = fk["from"].to_s
        line << ", column: #{col.dump}" if col != Inflect.singularize(fk["table"].to_s) + "_id"
        od = fk["on_delete"].to_s
        line << ", on_delete: :cascade" if od == "CASCADE"
        line << ", on_delete: :nullify" if od == "SET NULL"
        line << ", on_delete: :restrict" if od == "RESTRICT"
        fks << line << "\n"
      end
    end
    out << "\n" << fks unless fks.empty?
    out << "end\n"
    out
  end

  # The db:* command on the command line, if any (db:migrate is handled by Rusp.run).
  def self.db_command
    ARGV.each { |a| return a.to_s if a.to_s.start_with?("db:") && a.to_s != "db:migrate" }
    ""
  end

  # VERSION=x on the command line (or in the environment), or -1.
  def self.version_arg
    a = ARGV.find { |x| x.to_s.start_with?("VERSION=") }
    s = a.nil? ? ENV["VERSION"].to_s : a.to_s.delete_prefix("VERSION=")
    s = s.delete("_")
    s.match?(/\A\d+\z/) ? s.to_i : -1
  end

  # db/schema.rb after migrations (ActiveRecord::Schema.define): in development and
  # from the app's directory (db/migrate is here; a deployed binary has no
  # source tree to keep it in). Written when migrations ran (`rusp
  # db:migrate`, rusp server applying one at boot) or when there is none yet.
  #: (Integer) -> bool
  def self.dump_schema_after_migration(ran)
    return false unless Rusp.env.development? && Dir.exist?("db/migrate")
    return false if ran == 0 && File.exist?("db/schema.rb")
    File.write("db/schema.rb", schema_rb)
    true
  end

  # What `rusp db:migrate` says when nothing was pending.
  #: () -> String
  def self.nothing_to_migrate
    done = applied_versions
    return "Nothing to migrate: the app has no migrations (rusp generate migration NAME writes one)" if done.empty? && MIGRATIONS.empty?
    last = MIGRATIONS.find { |m| m.version == done.last }
    s = +"Nothing to migrate: all #{done.size} migration(s) are applied"
    s << " (the latest: #{last.version} #{last.name})" if last
    s << ".\nA running `rusp server` applies a new migration itself when the file is saved." if Rusp.env.development?
    s
  end

  def self.boot_database(migrate)
    cmd = db_command
    unless cmd.empty?
      if RUSP_DB_TASKS
        run_db_command(cmd)
      else
        exec_db_tasks(ARGV)
      end
      exit(0)
    end
    return 0 if DB.readonly?
    n = 0
    if RUSP_DB_TASKS
      n = migrate!(ARGV.include?("db:migrate") ? version_arg : -1) if migrate && !MIGRATIONS.empty?
      dump_schema_after_migration(n) if migrate
    elsif migrate && tasks_pending?
      n = run_boot_tasks
    end
    Record.ensure_search_indexes! if migrate
    after_boot_database
    n
  end

  # The migration versions compiled into bin/<app>-tasks (in the server
  # binary, which has no migration classes; rusp build lists them).
  TASK_VERSIONS = [0]
  TASK_VERSIONS.clear

  # bin/<app>-tasks beside this binary ($0, or the directory of PATH it
  # was found in when started by name, as a container's CMD does).
  def self.tasks_binary
    me = $0.to_s
    return me + "-tasks" if me.include?("/")
    ENV["PATH"].to_s.split(":").each do |d|
      t = File.join(d.empty? ? "." : d, me + "-tasks")
      return t if File.exist?(t)
    end
    me + "-tasks"
  end

  # The server binary (RUSP_DB_TASKS=false) hands every db: command to
  # bin/<app>-tasks, the same arguments in the same process.
  def self.exec_db_tasks(argv)
    return nil if RUSP_DB_TASKS
    return nil unless argv.any? { |a| a.to_s.start_with?("db:") }
    t = tasks_binary
    unless File.exist?(t)
      $stderr.puts "#{File.basename($0.to_s)}: the db: commands are in #{t}, which is missing (rusp build makes it)"
      exit(1)
    end
    $stdout.flush
    $stderr.flush
    exec([t, t], *argv)
    nil
  end

  # Whether a migration of this build has not been applied.
  # (Framework parts register their own migrations as they load -- storage,
  # API tokens, notifications: those are in the server binary too.)
  def self.tasks_pending?
    return false if TASK_VERSIONS.empty? && MIGRATIONS.empty?
    done = applied_versions
    TASK_VERSIONS.any? { |v| !done.include?(v) } || MIGRATIONS.any? { |m| !done.include?(m.version) }
  end

  # Pending migrations at boot, in the server binary: run by
  # `bin/<app>-tasks db:migrate` (the same database, environment and log).
  def self.run_boot_tasks
    t = tasks_binary
    raise BootError, "migrations are pending and #{t}, which runs them, is missing (run rusp build)" unless File.exist?(t)
    $stdout.flush
    $stderr.flush
    raise BootError, "#{File.basename(t)} db:migrate failed" unless system(t, "db:migrate")
    Record.reset_table_infos
    1
  end

  def self.run_db_command(cmd)
    case cmd
    when "db:rollback"
      i = ARGV.index("db:rollback")
      arg = i ? ARGV[i + 1].to_s : ""
      steps = arg.match?(/\A\d+\z/) ? arg.to_i : (ENV["STEP"] || "1").to_i
      n = rollback!(steps)
      dump_schema_after_migration(n)
      puts "#{n} migration(s) rolled back" unless $rusp_migrate_say # (each one printed itself)
    when "db:seed"
      migrate!
      Record.ensure_search_indexes!
      n = seed!
      puts "#{n} seed block(s) run"
    when "db:setup", "db:prepare"
      n = migrate!
      dump_schema_after_migration(n)
      Record.ensure_search_indexes!
      s = seed!
      puts $rusp_migrate_say ? "#{s} seed block(s) run" : "#{n} migration(s) applied, #{s} seed block(s) run"
    when "db:migrate:status"
      migration_status.each { |h| puts "#{h["status"].to_s.ljust(5)} #{h["version"]}  #{h["name"]}" }
    when "db:schema:dump"
      Dir.mkdir("db") unless Dir.exist?("db")
      File.write("db/schema.sql", schema_dump)
      File.write("db/schema.rb", schema_rb)
      puts "wrote db/schema.rb and db/schema.sql"
    when "db:structure:dump"
      Dir.mkdir("db") unless Dir.exist?("db")
      File.write("db/structure.sql", schema_dump)
      puts "wrote db/structure.sql"
    else
      $stderr.puts "unknown command #{cmd} (db:migrate, db:rollback [STEPS], db:seed, db:setup, db:migrate:status, db:schema:dump)"
      exit(1)
    end
    $stdout.flush
  end

  def self.before_fork
    DB.disconnect!
    DB.checkpointer_forking
  end

  # A worker is one event loop, and a PostgreSQL/MySQL query blocks it
  # until the server answers (each worker has its own connection; the
  # others serve its connections meanwhile, shared connections). With the
  # database on this machine its backends need the same cores: one worker
  # per core, as more only queue the backends behind each other (24
  # workers on 8 cores: p99.9 2.5 times that of 8 at 15% more requests).
  # With the database on another machine a worker waits a round trip per
  # query, and more workers overlap those waits: up to
  # RUSP_DB_WORKERS_PER_CORE (3) per core, which the elastic controller
  # starts at one per core and grows a core's worth at a time only while
  # each step raises the rate by 10% without a worse p99 ($rusp_db_grow).
  # An explicit RUSP_DB_WORKERS_PER_CORE (or RUSP_WORKERS) is taken as it
  # is; RUSP_DB_LOCAL overrides where the database is thought to be. The database's max_connections must allow one connection per
  # worker.
  def self.default_workers
    if Rusp.dev_workers? # one web worker in development (lib/rusp.rb)
      $rusp_db_banner = "development: 1 worker (RUSP_WORKERS sets more)" unless DB.kind == 0
      return 1
    end
    n = Native.rusp_ncpu
    return n if DB.kind == 0
    given = ENV["RUSP_DB_WORKERS_PER_CORE"].to_s
    on_here = DB.on_this_machine? # (RUSP_DB_LOCAL overrides the address)
    local = given.empty? && on_here
    k = local ? 1 : (given.empty? ? 3 : given.to_i)
    k = 1 if k < 1
    # (at most 60, or one per core beyond that: the workers' shared board
    # keeps per-worker bits in 64-bit masks)
    cap = n > 60 ? n : 60
    w = n * k > cap ? cap : n * k
    $rusp_db_grow = given.empty? && !local && w > n
    mode = Rusp.park_requests? ? "queries parked and pipelined" : "queries block"
    mode += ", #{DB.turn_size} connections each" if !Rusp.park_requests? && DB.turn_size > 1
    $rusp_db_banner = if local
                        "database on this machine: #{w} workers, #{mode}"
                      elsif $rusp_db_grow
                        "remote database: elastic #{n}-#{w} workers, #{mode}"
                      else
                        "database #{on_here ? "on this machine" : "remote"}: #{w} workers (RUSP_DB_WORKERS_PER_CORE=#{k}), #{mode}"
                      end
    w
  end

  # (RUSP_WORKERS set: default_workers did not run, and did not say)
  #: (Rusp::Config) -> String
  def self.db_banner(cfg)
    return $rusp_db_banner if !$rusp_db_banner.empty? || DB.kind == 0
    mode = Rusp.park_requests? ? "queries parked and pipelined" : "queries block"
    where = DB.on_this_machine? ? "on this machine" : "remote"
    "database #{where}: #{cfg.workers} workers (RUSP_WORKERS), #{mode}"
  end

  def self.master_tick(now_ms)
    DB.master_checkpoint(now_ms)
  end

  def self.solo_tick(now_ms)
    DB.solo_checkpoint(now_ms)
  end

  # The supervision tree's checkpointer (lib/rusp/server/supervision.rb).
  def self.checkpointer?
    DB.master_checkpoints?
  end

  # RUSP_CHECKPOINTER=process: the checkpoints in a child of their own.
  def self.run_checkpointer
    DB.checkpointer_forking # (a process of its own: whether this database is checkpointed)
    until Rusp.stopping?
      DB.master_checkpoint(Native.rusp_now_ms)
      Memory.rusp_fd_wait(-1, 50)
    end
    nil
  end

  def self.checkpoint_wal
    DB.path + "-wal"
  end

  def self.checkpoint_ms
    DB.checkpoint_interval_ms
  end

  def self.request_begin(get)
    DB.request_begin(get)
  end

  def self.request_done
    DB.request_done
  end

  def self.child_exiting
    DB.disconnect!
  end
end
