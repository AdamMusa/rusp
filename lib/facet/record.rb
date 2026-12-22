# Facet::Record -- an ActiveRecord-style ORM on SQLite.
#
#   class Post < ApplicationRecord
#     belongs_to :author, counter_cache: true
#     has_many :comments, as: :commentable, dependent: :destroy
#     has_many :tags, through: :taggings
#     enum :status, [:draft, :published]
#     scope :recent, -> { order(created_at: :desc) }
#     searchable :title, :body
#     validates :title, presence: true, length: { maximum: 120 }
#   end
#
#   Post.published.includes(:author, :tags).where(created_at: 1.week_ago..).page(2).per(20)
#
# Columns come from the table itself (as in Rails). `facet build` reads the
# migrations and the models and generates real methods for attributes,
# associations, scopes and enums (Spinel cannot define methods at run
# time), in build/attributes.rb.
#
# The pieces live in:
#   record.rb              connection, transactions, Errors, Record (persistence, dirty tracking)
#   record_relation.rb     Relation (query building), GroupedRelation, pagination, batches
#   record_associations.rb associations, eager loading, joins, counter caches, touch
#   record_migration.rb    migrations (reversible), rollback, seeds, schema dump, db:* commands
#   record_search.rb       full-text search (SQLite FTS5)
#   validator.rb           Facet::Validator (Laravel-style param validation)
require "securerandom"
require_relative "sqlite"

module Facet
  class RecordNotSaved < Error; end
  class RecordNotDestroyed < Error; end
  # Raised by an update or destroy of a record whose lock_version moved on.
  class StaleObjectError < Error; end
  # Raise inside a transaction block to roll it back silently.
  class Rollback < Error; end
  class RecordInvalid < Error
    attr_reader :record
    def initialize(record)
      @record = record
      super("Validation failed: " + record.errors.full_messages.join(", "))
    end
  end

  # One SQLite connection per process (Facet::SQLite, the vendored
  # engine), opened lazily (so it is never shared across a fork) and guarded
  # by Facet.synchronize for multi-loop workers. Statements are prepared
  # once per SQL text and cached for the life of the connection.
  module DB
    @@conn = nil
    @@pid = 0
    @@path = ""
    @@queries = 0
    @@depth = 0
    @@commit_records = []
    @@commit_kinds = []

    # Cached statements before the cache is flushed (IN lists of every
    # length and literal values would otherwise grow it without bound).
    STATEMENT_CACHE_LIMIT = 1000

    def self.path
      @@path.empty? ? (ENV["DATABASE_PATH"] || "db/#{ENV["FACET_ENV"] || "development"}.sqlite3") : @@path
    end

    def self.path=(p)
      @@path = p
    end

    @@readonly = false

    # A read-only database (opened without write access; never migrated).
    # Also DATABASE_READONLY=1.
    def self.readonly=(v)
      @@readonly = v ? true : false
    end

    def self.readonly?
      @@readonly || ENV["DATABASE_READONLY"] == "1"
    end

    #: () -> Facet::SQLite::Database
    def self.conn
      c = @@conn
      return c if c && @@pid == Native.facet_getpid
      p = path
      dir = File.dirname(p)
      Dir.mkdir(dir) if !dir.empty? && dir != "." && !Dir.exist?(dir) && !p.start_with?("file:")
      c = SQLite::Database.new(p, readonly: readonly?, busy_timeout: 5000)
      @@conn = c
      @@pid = Native.facet_getpid
      @@depth = 0
      c
    end

    def self.synchronize(&block)
      Facet.synchronize(&block)
    end

    def self.disconnect!
      c = @@conn
      # A connection inherited across fork belongs to the parent: forget it
      # without closing (closing would touch the parent's WAL locks).
      c.close if c && @@pid == Native.facet_getpid
      @@conn = nil
      @@pid = 0
      @@depth = 0
    end

    # Rows as Hashes keyed by column name (migrations, framework tables,
    # raw SQL). Models load through `query`, straight off the statement.
    #: (String, ?Array[untyped]) -> Array[Hash[String, untyped]]
    def self.execute(sql, binds = [])
      @@queries += 1
      synchronize { conn.execute(sql, binds) }
    end

    # Schema lookups (PRAGMA, sqlite_master): not counted in query_count.
    #: (String, ?Array[untyped]) -> Array[Hash[String, untyped]]
    def self.schema_query(sql, binds = [])
      synchronize { conn.execute(sql, binds) }
    end

    # Runs `sql` with `binds` and yields the bound, prepared statement for
    # the caller to step and read; the statement is reset afterwards.
    def self.query(sql, binds)
      @@queries += 1
      t0 = $facet_sql_watched ? Time.now.to_f : 0.0
      synchronize do
        c = conn
        st = c.prepare(sql)
        st.busy = true
        begin
          st.bind_all(binds) unless binds.empty?
          yield st
        ensure
          c.release(st)
        end
        c.trim_cache(STATEMENT_CACHE_LIMIT)
      end
      DB.sql_done(sql, t0) if $facet_sql_watched
      nil
    end

    # The first column of the first row, or nil.
    def self.value(sql, binds = [])
      @@queries += 1
      t0 = $facet_sql_watched ? Time.now.to_f : 0.0
      v = synchronize { conn.get_first_value(sql, binds) }
      DB.sql_done(sql, t0) if $facet_sql_watched
      v
    end

    # A query has run (`query`, `value`): facet/events replaces this to
    # publish sql.query events when something listens.
    def self.sql_done(sql, t0)
      nil
    end

    # Statements run by this process so far, schema lookups aside (tests
    # use it to catch N+1s).
    def self.query_count
      @@queries
    end

    # Rows changed by the last INSERT/UPDATE/DELETE.
    def self.changes
      synchronize { conn.changes }
    end

    def self.last_insert_row_id
      synchronize { conn.last_insert_row_id }
    end

    def self.columns(table)
      schema_query("PRAGMA table_info(#{quote_name(table)})").map { |r| r["name"].to_s }
    end

    def self.table_exists?(table)
      !schema_query("SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?", [table.to_s]).empty?
    end

    def self.transaction_depth
      @@depth
    end

    def self.in_transaction?
      @@depth > 0
    end

    # Runs the block in a transaction: committed when it returns, rolled
    # back when it raises (the exception propagates, except
    # Facet::Rollback, which only rolls back). Nested calls use
    # savepoints, so an inner failure undoes only the inner block.
    def self.transaction
      synchronize do
        c = conn
        depth = @@depth
        if depth == 0
          c.exec("BEGIN IMMEDIATE")
        else
          c.exec("SAVEPOINT facet_sp_" + depth.to_s)
        end
        @@depth = depth + 1
        result = nil
        begin
          result = yield
        rescue Rollback
          @@depth = depth
          rollback_level(c, depth)
          return nil
        rescue StandardError
          @@depth = depth
          rollback_level(c, depth)
          raise
        end
        @@depth = depth
        if depth == 0
          c.exec("COMMIT")
          run_commit_callbacks
        else
          c.exec("RELEASE SAVEPOINT facet_sp_" + depth.to_s)
        end
        result
      end
    end

    def self.rollback_level(c, depth)
      if depth == 0
        c.exec("ROLLBACK") unless c.autocommit?
        @@commit_records.clear
        @@commit_kinds.clear
      else
        c.exec("ROLLBACK TO SAVEPOINT facet_sp_" + depth.to_s)
        c.exec("RELEASE SAVEPOINT facet_sp_" + depth.to_s)
      end
    end

    # after_commit callbacks wait for the outermost transaction.
    def self.after_commit(rec, kind)
      if @@depth > 0
        @@commit_records << rec
        @@commit_kinds << kind
      else
        rec.run_commit_callbacks(kind)
      end
    end

    def self.run_commit_callbacks
      return if @@commit_records.empty?
      recs = @@commit_records.dup
      kinds = @@commit_kinds.dup
      @@commit_records.clear
      @@commit_kinds.clear
      i = 0
      while i < recs.size
        recs[i].run_commit_callbacks(kinds[i])
        i += 1
      end
    end

    def self.quote_name(n)
      "\"" + n.to_s.gsub("\"", "\"\"") + "\""
    end

    def self.quote(v)
      if v.nil? then "NULL"
      elsif v == true then "1"
      elsif v == false then "0"
      elsif v.is_a?(Integer) || v.is_a?(Float) then v.to_s
      else "'" + v.to_s.gsub("'", "''") + "'"
      end
    end
  end

  def self.transaction(&block)
    DB.transaction(&block)
  end

  # Validation errors, Rails-shaped. Also what Facet::Validator returns.
  class Errors
    def initialize
      @list = []
    end

    def add(attr, message)
      @list << [attr.to_s, message.to_s]
    end

    def [](attr)
      a = attr.to_s
      @list.select { |e| e[0] == a }.map { |e| e[1] }
    end

    def include?(attr)
      a = attr.to_s
      @list.any? { |e| e[0] == a }
    end
    alias key? include?

    def full_messages
      @list.map { |e| e[0] == "base" ? e[1] : Facet::Record.humanize(e[0]) + " " + e[1] }
    end

    def full_messages_for(attr)
      a = attr.to_s
      @list.select { |e| e[0] == a }.map { |e| a == "base" ? e[1] : Facet::Record.humanize(e[0]) + " " + e[1] }
    end

    def attribute_names
      @list.map { |e| e[0] }.uniq
    end

    def any?;   !@list.empty?; end
    def empty?; @list.empty?; end
    def size;   @list.size; end
    alias count size
    def clear;  @list.clear; end

    def to_h
      h = {}
      @list.each { |e| (h[e[0]] ||= []) << e[1] }
      h
    end
    alias messages to_h
    alias as_json to_h

    def to_json(*_a)
      JSON.generate(to_h)
    end
  end

  class Validation
    attr_reader :owner, :attr, :kind, :opts
    def initialize(owner, attr, kind, opts)
      @owner = owner
      @attr = attr
      @kind = kind
      @opts = opts
    end
  end

  # What a model's table looks like, read once per process from PRAGMA
  # table_info, and how its records lay their values out.
  #
  # A record keeps its column values in one Array of slots (no Hash per
  # row). For a model compiled by `facet build` the slots are the columns
  # in the order the migrations create them (`facet_columns`, generated),
  # so its generated readers index the Array directly; columns the
  # database has beyond those get slots after them. Framework models take
  # the database's order.
  class TableInfo
    attr_reader :names, :columns, :types, :defaults, :bools, :lock, :created_at, :updated_at, :serial, :id_slot,
                :find_sql, :by_ids_sql

    # @rbs @bool_at: Array[bool]
    # @rbs @present: Array[bool]

    @@serials = 0

    attr_reader :compiled_count, :fast_fill

    #: (String, Array[String], Array[Integer]) -> void
    def initialize(table, compiled, compiled_bools)
      @names = [""]   # slot names
      @names.clear
      @columns = [""] # the table's columns, in the database's order
      @columns.clear
      @types = [""]   # per slot: "INTEGER", "TEXT", ... ("" when not in the table)
      @types.clear
      @defaults = []  # per slot
      @bool_at = [false]
      @bool_at.clear
      @present = [false]
      @present.clear
      @bools = [""]
      @bools.clear
      @index = TableInfo.index_table
      compiled.each { |n| add_slot(n) }
      DB.schema_query("PRAGMA table_info(#{DB.quote_name(table)})").each do |r|
        n = r["name"].to_s
        t = r["type"].to_s.upcase
        s = @index[n] || add_slot(n)
        @columns << n
        @types[s] = t
        @present[s] = true
        if t == "BOOLEAN"
          @bools << n
          @bool_at[s] = true
        end
        d = TableInfo.parse_default(r["dflt_value"])
        d = Record.truthy?(d) if t == "BOOLEAN" && !d.nil?
        @defaults[s] = d
      end
      @lock = @index.key?("lock_version") && present?("lock_version")
      @created_at = present?("created_at")
      @updated_at = present?("updated_at")
      @id_slot = @index["id"] || -1
      @@serials += 1
      @serial = @@serials
      q = DB.quote_name(table)
      @find_sql = "SELECT * FROM " + q + " WHERE \"id\" = ? LIMIT 1"
      @by_ids_sql = "SELECT " + q + ".* FROM json_each(?) AS facet_ids CROSS JOIN " + q + " ON " + q + ".\"id\" = facet_ids.value"
      n = @names.size
      @full_mask = n >= 62 ? -1 : (1 << n) - 1
      @compiled_count = compiled.size
      # The generated fill (facet_fill_cols) reads columns by position and
      # casts the booleans the migrations declare: usable when the table is
      # exactly what the migrations made.
      ok = !compiled.empty? && @columns == compiled
      if ok
        i = 0
        while i < n
          ok = false if @bool_at[i] != compiled_bools.include?(i)
          i += 1
        end
      end
      @fast_fill = ok
    end

    #: () -> Hash[String, Integer]
    def self.index_table
      t = { "" => 0 }
      t.delete("")
      t
    end

    #: (String) -> Integer
    def add_slot(n)
      s = @names.size
      @names << n
      @types << ""
      @defaults << nil
      @bool_at << false
      @present << false
      @index[n] = s
      s
    end

    def slot_count
      @names.size
    end

    # The slot of a column, or -1.
    #: (String) -> Integer
    def slot(n)
      @index[n] || -1
    end

    #: (String) -> bool
    def present?(n)
      s = @index[n]
      s.nil? ? false : @present[s]
    end

    #: (Integer) -> bool
    def bool_at?(s)
      @bool_at[s]
    end

    #: (Integer) -> String
    def type_at(s)
      @types[s]
    end

    # The bit of every slot (a record loaded with SELECT *).
    def full_mask
      @full_mask
    end

    # The bit of slot s in a record's loaded-slots mask (-1 when the table
    # has too many columns to track: everything counts as loaded).
    #: (Integer) -> Integer
    def bit(s)
      s >= 62 ? -1 : 1 << s
    end

    # Per result column of `st`: its slot, or -1 for a value that is not
    # one of the table's columns (an alias, a joined table's column). Worked
    # out once per statement and model.
    #: (Facet::SQLite::Statement) -> Array[Integer]
    def load_map(st)
      m = st.load_map
      return m if m && st.load_key == @serial
      m = [0]
      m.clear
      names = st.columns
      seen = 0
      st.load_full = @fast_fill && names == @columns
      names.each do |n|
        s = @index[n] || -1
        # A column name that appears twice (SELECT *, joined.*) loads the first.
        if s >= 0 && s < 62
          b = 1 << s
          s = -1 if (seen & b) != 0
          seen |= b
        end
        m << s
      end
      st.load_map = m
      st.load_key = @serial
      m
    end

    def self.parse_default(v)
      return nil if v.nil?
      s = v.to_s
      if s.match?(/\A-?\d+\z/) then s.to_i
      elsif s.match?(/\A-?\d+\.\d+\z/) then s.to_f
      elsif s.start_with?("'") && s.end_with?("'") && s.length >= 2 then s[1, s.length - 2].to_s.gsub("''", "'")
      elsif s.start_with?("\"") && s.end_with?("\"") && s.length >= 2 then s[1, s.length - 2].to_s
      else nil
      end
    end
  end

  # Enum declarations: enum :status, [:draft, :published]
  class EnumDef
    attr_reader :owner, :attr, :names, :values
    def initialize(owner, attr)
      @owner = owner
      @attr = attr
      @names = [""]
      @names.clear
      @values = [0]
      @values.clear
    end

    def add(name, value)
      @names << name
      @values << value
    end

    # A label, symbol, numeric string or integer -> the stored integer.
    def value_for(v)
      return nil if v.nil?
      return v if v.is_a?(Integer) && @values.include?(v)
      s = v.to_s
      i = @names.index(s)
      return @values[i] if i
      if s.match?(/\A-?\d+\z/) && @values.include?(s.to_i)
        return s.to_i
      end
      return nil if s.empty?
      raise ArgumentError, "'#{s}' is not a valid #{@attr}"
    end

    def label_for(v)
      return nil if v.nil?
      i = @values.index(v.is_a?(Integer) ? v : v.to_s.to_i)
      i ? @names[i] : nil
    end

    def to_h
      h = { "" => 0 }
      h.delete("")
      @names.each_with_index { |n, i| h[n] = @values[i] }
      h
    end
  end

  VALIDATIONS = []
  RECORD_CALLBACKS = []
  TABLE_NAMES = {}
  TABLE_INFO = {}
  ENUMS = []
  SCOPE_NAMES = []
  SCOPE_STACK = []
  PER_PAGE = {}
  CHAINS = {}
  MODEL_CLASSES = {}
  NO_COLUMNS = [""]
  NO_COLUMNS.clear
  NO_INDEXES = [0]
  NO_INDEXES.clear
  # The slot Array of a record whose columns all live in generated ivars.
  NO_SLOTS = [nil]
  NO_SLOTS.clear

  class Record
    # ---- class-level DSL ----------------------------------------------------

    def self.table_name
      n = TABLE_NAMES[name.to_s]
      return n if n
      n = Inflect.pluralize(Record.underscore(name.to_s.split("::").last.to_s))
      TABLE_NAMES[name.to_s] = n
      n
    end

    def self.table_name=(n)
      TABLE_NAMES[name.to_s] = n.to_s
    end

    def self.quoted_table
      DB.quote_name(table_name)
    end

    # The model's TableInfo (kept once the table exists).
    def self.table_info
      k = name.to_s
      i = TABLE_INFO[k]
      return i if i
      i = TableInfo.new(table_name, facet_columns, facet_bool_slots)
      TABLE_INFO[k] = i unless i.columns.empty?
      i
    end

    # The columns `facet build` read from the migrations, in order (it
    # generates this method per model); a model it did not compile lays its
    # slots out in the database's order.
    def self.facet_columns
      NO_COLUMNS
    end

    # The slots (indexes into facet_columns) of its boolean columns
    # (generated too: the generated fill casts them).
    def self.facet_bool_slots
      NO_INDEXES
    end

    def self.boolean_columns
      table_info.bools
    end

    def self.column_names
      table_info.names
    end

    def self.reset_column_information
      TABLE_INFO.clear
    end

    def self.validates(*attrs, presence: nil, length: nil, format: nil, numericality: nil,
                       inclusion: nil, uniqueness: nil, confirmation: nil)
      attrs.each do |a|
        VALIDATIONS << Validation.new(name, a.to_s, "presence", {}) if presence
        VALIDATIONS << Validation.new(name, a.to_s, "length", length) if length
        VALIDATIONS << Validation.new(name, a.to_s, "format", { with: format[:with], message: format[:message] }) if format
        VALIDATIONS << Validation.new(name, a.to_s, "numericality", numericality.is_a?(Hash) ? numericality : {}) if numericality
        VALIDATIONS << Validation.new(name, a.to_s, "inclusion", inclusion) if inclusion
        VALIDATIONS << Validation.new(name, a.to_s, "uniqueness", uniqueness.is_a?(Hash) ? uniqueness : {}) if uniqueness
        VALIDATIONS << Validation.new(name, a.to_s, "confirmation", {}) if confirmation
      end
    end

    # validate :custom_check  (the method adds to errors)
    def self.validate(meth)
      VALIDATIONS << Validation.new(name, meth.to_s, "method", {})
    end

    def self.before_validation(*m); m.each { |x| RECORD_CALLBACKS << [name.to_s, "before_validation", x.to_s] }; end
    def self.after_validation(*m);  m.each { |x| RECORD_CALLBACKS << [name.to_s, "after_validation", x.to_s] }; end
    def self.before_save(*m);       m.each { |x| RECORD_CALLBACKS << [name.to_s, "before_save", x.to_s] }; end
    def self.after_save(*m);        m.each { |x| RECORD_CALLBACKS << [name.to_s, "after_save", x.to_s] }; end
    def self.before_create(*m);     m.each { |x| RECORD_CALLBACKS << [name.to_s, "before_create", x.to_s] }; end
    def self.after_create(*m);      m.each { |x| RECORD_CALLBACKS << [name.to_s, "after_create", x.to_s] }; end
    def self.before_update(*m);     m.each { |x| RECORD_CALLBACKS << [name.to_s, "before_update", x.to_s] }; end
    def self.after_update(*m);      m.each { |x| RECORD_CALLBACKS << [name.to_s, "after_update", x.to_s] }; end
    def self.before_destroy(*m);    m.each { |x| RECORD_CALLBACKS << [name.to_s, "before_destroy", x.to_s] }; end
    def self.after_destroy(*m);     m.each { |x| RECORD_CALLBACKS << [name.to_s, "after_destroy", x.to_s] }; end
    def self.after_touch(*m);       m.each { |x| RECORD_CALLBACKS << [name.to_s, "after_touch", x.to_s] }; end
    # Run after the outermost transaction commits (never on rollback).
    def self.after_commit(*m);         m.each { |x| RECORD_CALLBACKS << [name.to_s, "after_commit", x.to_s] }; end
    def self.after_create_commit(*m);  m.each { |x| RECORD_CALLBACKS << [name.to_s, "after_create_commit", x.to_s] }; end
    def self.after_update_commit(*m);  m.each { |x| RECORD_CALLBACKS << [name.to_s, "after_update_commit", x.to_s] }; end
    def self.after_destroy_commit(*m); m.each { |x| RECORD_CALLBACKS << [name.to_s, "after_destroy_commit", x.to_s] }; end
    def self.after_rollback(*m);       m.each { |x| RECORD_CALLBACKS << [name.to_s, "after_rollback", x.to_s] }; end

    # scope :published, -> { where(published: true) }
    # The scope's methods (Post.published, relation.published) are
    # generated by `facet build` from this line; at run time it only
    # registers the name.
    def self.scope(scope_name, body = nil)
      SCOPE_NAMES << name.to_s + "." + scope_name.to_s
      nil
    end

    # enum :status, [:draft, :published]          (stored as 0, 1)
    # enum :status, { draft: 0, published: 10 }
    # enum status: [:draft, :published]           (older form)
    # `facet build` generates post.published?, post.published!,
    # Post.published / Post.not_published and Post.statuses.
    def self.enum(attr = nil, values = nil, prefix: nil, suffix: nil, default: nil, **kw)
      if attr.nil?
        kw.each { |k, v| Record.register_enum(name.to_s, k.to_s, v) }
      else
        Record.register_enum(name.to_s, attr.to_s, values)
      end
      nil
    end

    def self.register_enum(owner, attr, values)
      e = EnumDef.new(owner, attr)
      if values.is_a?(Hash)
        values.each { |k, v| e.add(k.to_s, v.to_i) }
      elsif values.is_a?(Array)
        values.each_with_index { |k, i| e.add(k.to_s, i) }
      end
      ENUMS << e
    end

    def self.enum_for(klass, attr)
      return nil if ENUMS.empty?
      chain = Record.chain(klass)
      ENUMS.find { |e| e.attr == attr && chain.include?(e.owner) }
    end

    def self.enum_label(owner, attr, value)
      e = ENUMS.find { |x| x.owner == owner && x.attr == attr }
      e ? e.label_for(value) : value
    end

    def self.enum_mapping(owner, attr)
      e = ENUMS.find { |x| x.owner == owner && x.attr == attr }
      e ? e.to_h : EnumDef.new(owner, attr).to_h
    end

    # paginates_per 10  (the default for .page is 25)
    def self.paginates_per(n)
      PER_PAGE[name.to_s] = n.to_i
    end

    def self.default_per_page
      PER_PAGE[name.to_s] || 25
    end

    # ---- class-level queries ----------------------------------------------------

    # The relation every query starts from: inside a scope body called on
    # a relation (Post.where(x).published), that relation.
    def self.all
      s = Record.current_scope(self)
      s.nil? ? Relation.new(self) : s
    end

    def self.unscoped;                    Relation.new(self); end
    def self.none;                        all.none; end
    def self.where(cond = nil, *b, **kw); all.where(cond, *b, **kw); end
    def self.rewhere(**kw);               all.rewhere(**kw); end
    def self.order(spec = nil, **kw);     all.order(spec, **kw); end
    def self.reorder(spec = nil, **kw);   all.reorder(spec, **kw); end
    def self.limit(n);                    all.limit(n); end
    def self.offset(n);                   all.offset(n); end
    def self.select(*cols);               all.select(*cols); end
    def self.distinct;                    all.distinct; end
    def self.joins(*a, **kw);             all.joins(*a, **kw); end
    def self.left_joins(*a, **kw);        all.left_joins(*a, **kw); end
    def self.left_outer_joins(*a, **kw);  all.left_joins(*a, **kw); end
    def self.includes(*a, **kw);          all.includes(*a, **kw); end
    def self.preload(*a, **kw);           all.includes(*a, **kw); end
    def self.eager_load(*a, **kw);        all.includes(*a, **kw); end
    def self.group(*cols);                all.group(*cols); end
    def self.page(n = 1);                 all.page(n); end
    def self.paginate(page: 1, per_page: nil); all.paginate(page: page, per_page: per_page); end
    def self.first;                       all.first; end
    def self.first!;                      all.first!; end
    def self.last;                        all.last; end
    def self.take;                        all.take; end
    def self.count(col = nil);            all.count(col); end
    def self.sum(col);                    all.sum(col); end
    def self.average(col);                all.average(col); end
    def self.minimum(col);                all.minimum(col); end
    def self.maximum(col);                all.maximum(col); end
    def self.pluck(*cols);                all.pluck(*cols); end
    def self.pick(*cols);                 all.pick(*cols); end
    def self.ids;                         all.ids; end
    def self.find_by(**kw);               all.find_by(**kw); end
    def self.delete_all;                  all.delete_all; end
    def self.destroy_all;                 all.destroy_all; end
    def self.update_all(**kw);            all.update_all(**kw); end
    def self.find_each(batch_size: 1000, &b);       all.find_each(batch_size: batch_size, &b); end
    def self.find_in_batches(batch_size: 1000, &b); all.find_in_batches(batch_size: batch_size, &b); end
    def self.in_batches(of: 1000, &b);              all.in_batches(of: of, &b); end
    def self.find_or_create_by(**kw, &b);     all.find_or_create_by(**kw, &b); end
    def self.find_or_create_by!(**kw, &b);    all.find_or_create_by!(**kw, &b); end
    def self.find_or_initialize_by(**kw, &b); all.find_or_initialize_by(**kw, &b); end
    def self.create_or_find_by(**kw, &b);     all.create_or_find_by(**kw, &b); end
    def self.first_or_create(**kw);       all.first_or_create(**kw); end
    def self.first_or_initialize(**kw);   all.first_or_initialize(**kw); end

    def self.exists?(id = nil, **kw)
      return all.where(id: id).exists? unless id.nil?
      kw.empty? ? all.exists? : all.where(**kw).exists?
    end

    def self.find(id)
      if SCOPE_STACK.empty?
        # No scope to apply: one cached statement, no Relation.
        found = load_records(table_info.find_sql, [id.to_i])
        raise RecordNotFound, "Couldn't find #{name} with 'id'=#{id}" if found.empty?
        return found[0]
      end
      rec = all.where(id: id.to_i).first
      raise RecordNotFound, "Couldn't find #{name} with 'id'=#{id}" if rec.nil?
      rec
    end

    def self.find_by!(**kw)
      rec = find_by(**kw)
      raise RecordNotFound, "Couldn't find #{name}" if rec.nil?
      rec
    end

    # Post.find_by_sql("SELECT * FROM posts WHERE ...", [binds])
    def self.find_by_sql(sql, binds = [])
      load_records(sql, binds)
    end

    # Runs a query and builds a record from each row, reading the columns
    # straight off the statement into the records' slots.
    def self.load_records(sql, binds)
      info = table_info
      out = Record.record_list
      DB.query(sql, binds) do |st|
        map = info.load_map(st)
        mask = 0
        map.each { |s| mask |= info.bit(s) if s >= 0 }
        if st.load_full
          # SELECT * of a compiled model whose table matches its migrations
          while st.step
            rec = facet_blank(info)
            rec.facet_fill_cols(st)
            rec.facet_loaded(mask)
            out << rec
          end
        else
          while st.step
            rec = facet_blank(info)
            rec.facet_fill(st, map, mask, info)
            out << rec
          end
        end
      end
      out
    end

    #: () -> Array[Facet::Record]
    def self.record_list
      []
    end

    # A boolean column's value as a row holds it (0/1) -> true/false.
    def self.bool_cell(v)
      v.nil? ? nil : Record.truthy?(v)
    end

    # A value the association cache holds, as the record (or nil) it is.
    #: (untyped) -> Facet::Record?
    def self.as_record(v)
      v
    end

    # A record to fill from a row: no defaults, no attribute assignment
    # (and no `initialize`, which takes options a row does not need).
    def self.facet_blank(info)
      rec = allocate
      rec.facet_init(info)
      rec
    end

    def self.create(attrs = nil, **kw)
      rec = new(attrs, **kw)
      rec.save
      rec
    end

    def self.create!(attrs = nil, **kw)
      rec = new(attrs, **kw)
      rec.save!
      rec
    end

    # Writes straight to the table (no validations or callbacks).
    def self.update_counters(id, **counters)
      sets = counters.map { |k, v| DB.quote_name(k) + " = COALESCE(" + DB.quote_name(k) + ", 0) + " + v.to_i.to_s }.join(", ")
      DB.execute("UPDATE " + quoted_table + " SET " + sets + " WHERE id = ?", [id])
      nil
    end

    def self.increment_counter(col, id, by: 1)
      DB.execute("UPDATE " + quoted_table + " SET " + DB.quote_name(col) + " = COALESCE(" + DB.quote_name(col) + ", 0) + ? WHERE id = ?", [by.to_i, id])
      nil
    end

    def self.decrement_counter(col, id, by: 1)
      increment_counter(col, id, by: -by.to_i)
    end

    def self.transaction(&block)
      DB.transaction(&block)
    end

    # A record from a row Hash (DB.execute's form): only the row's columns
    # (select(:id, :title) gives records with those two).
    def self.instantiate(row)
      rec = facet_blank(table_info)
      rec.load_row(row)
      rec
    end

    # ---- scoping (used by generated scope methods) -------------------------------

    def self.current_scope(klass)
      return nil if SCOPE_STACK.empty?
      i = SCOPE_STACK.size - 1
      while i >= 0
        r = SCOPE_STACK[i]
        return r if r.klass == klass
        i -= 1
      end
      nil
    end

    def self.push_scope(rel)
      SCOPE_STACK << rel
    end

    def self.pop_scope
      SCOPE_STACK.pop
      nil
    end

    # ---- instance --------------------------------------------------------------
    #
    # Column values live in @vals, one slot per column (TableInfo), with
    # @mask saying which slots hold a loaded or assigned value; values that
    # are not columns (a joined column, a SELECT alias, password_confirmation)
    # go to @extra. Everything else a record may need (errors, dirty
    # tracking, the association cache) is made on first use, so loading a
    # row allocates the record and its slot Array, nothing more.

    # @rbs @info: Facet::TableInfo
    # @rbs @vals: Array[untyped]
    # @rbs @extra: Hash[String, untyped]?
    # @rbs @errors: Facet::Errors?
    # @rbs @changed: Array[String]?
    # @rbs @original: Hash[String, untyped]?
    # @rbs @previous_changes: Hash[String, untyped]?
    # @rbs @assoc_cache: Array[untyped]?
    # @rbs @assoc1_name: String?

    # Post.new(title: "x") / Post.new(post_params) / Post.new
    def initialize(attrs = nil, **kw)
      info = self.class.table_info
      facet_init(info)
      facet_defaults(info)
      assign_attributes(attrs) unless attrs.nil?
      assign_attributes(kw) unless kw.empty?
    end

    # Every ivar a record has, nothing assigned (Record.facet_blank and
    # initialize).
    #: (Facet::TableInfo) -> void
    def facet_init(info)
      @info = info
      # A model `facet build` compiled keeps its columns in ivars (its
      # generated read_slot/slot_set); the Array holds only the slots past
      # those (columns the database has beyond the migrations), or all of
      # them for a model it did not compile.
      @vals = info.compiled_count >= info.slot_count ? NO_SLOTS : Record.new_slots(info.slot_count)
      @mask = 0
      @extra = nil
      @persisted = false
      @destroyed = false
      @errors = nil
      @changed = nil
      @original = nil
      @previous_changes = nil
      clear_assoc_cache
      @snapshot = nil
      @snap_mask = 0
      @snap_extra = nil
      @snap_changed = nil
      @snap_original = nil
    end

    # The columns' defaults, as a new record starts.
    #: (Facet::TableInfo) -> void
    def facet_defaults(info)
      d = info.defaults
      cols = info.columns
      i = 0
      n = cols.size
      while i < n
        s = info.slot(cols[i])
        slot_set(s, d[s])
        @mask |= info.bit(s)
        i += 1
      end
    end

    # Slot s's value. `facet build` generates both of these per model,
    # with a `case` over the slots it keeps in ivars.
    #: (Integer) -> untyped
    def read_slot(s)
      @vals[s]
    end

    def slot_set(s, v)
      @vals[s] = v
    end

    # The whole row in the table's column order, straight into the
    # generated ivars (Record.load_records uses it when the statement's
    # columns are exactly the model's). Generated per model.
    def facet_fill_cols(st)
      nil
    end

    # Marks a record as loaded from a row (after facet_fill_cols).
    #: (Integer) -> void
    def facet_loaded(mask)
      @mask = mask
      @persisted = true
    end

    #: (Integer) -> Array[untyped]
    def self.new_slots(n)
      Array.new(n)
    end

    #: () -> Hash[String, untyped]
    def self.new_table
      h = { "" => nil }
      h.delete("")
      h
    end

    # Fills the record from the current row of a statement (Record.load_records).
    #: (Facet::SQLite::Statement, Array[Integer], Integer, Facet::TableInfo) -> void
    def facet_fill(st, map, mask, info)
      i = 0
      n = map.size
      while i < n
        s = map[i]
        if s >= 0
          v = st.value(i)
          v = Record.truthy?(v) if !v.nil? && info.bool_at?(s)
          slot_set(s, v)
        else
          extra_table[st.columns[i]] = st.value(i)
        end
        i += 1
      end
      @mask = mask
      @persisted = true
    end

    # From a row Hash (Record.instantiate).
    def load_row(row)
      info = @info
      i = 0
      n = info.slot_count
      while i < n
        slot_set(i, nil)
        i += 1
      end
      @mask = 0
      @extra = nil
      row.each do |k, v|
        next unless k.is_a?(String)
        s = info.slot(k)
        if s >= 0
          slot_set(s, !v.nil? && info.bool_at?(s) ? Record.truthy?(v) : v)
          @mask |= info.bit(s)
        else
          extra_table[k] = v
        end
      end
      @persisted = true
      @changed = nil
      @original = nil
      clear_assoc_cache
    end

    #: () -> Hash[String, untyped]
    def extra_table
      e = @extra
      return e if e
      e = Record.new_table
      @extra = e
      e
    end

    def table_info
      @info
    end

    # Slot s holds a loaded or assigned value.
    #: (Integer) -> bool
    def slot_present?(s)
      m = @info.bit(s)
      m == -1 || (@mask & m) != 0
    end

    def assign_attributes(attrs)
      pairs = attrs.is_a?(Params) ? attrs.to_h : attrs
      pairs.each do |k, v|
        key = k.to_s
        # A model's own writer (`password=`, a virtual attribute, an
        # association writer) wins; `facet build` generates
        # facet_assign_virtual with a `case` over those writers.
        if has_attribute?(key) || key.end_with?("_confirmation") || !facet_assign_virtual(key, v)
          write_attribute(key, v)
        end
      end
      self
    end
    alias attributes= assign_attributes

    # Generated per model by `facet build`: a `case` over the model's own
    # writers (virtual attributes, belongs_to writers, has_secure_password).
    # A model it did not compile has none.
    def facet_assign_virtual(key, v)
      false
    end

    # Generated per model by `facet build`: `case name when "x" then x end`
    # over the model's callback and `validate` methods (names are Strings:
    # no Symbol is made from a String anywhere in the data layer). A
    # framework model that declares callbacks writes its own.
    def facet_run_callback(name)
      raise Error, "#{self.class.name}: no callback method #{name} (callbacks need `facet build`)"
    end

    def read_attribute(name)
      n = name.to_s
      s = @info.slot(n)
      return read_slot(s) if s >= 0
      e = @extra
      e.nil? ? nil : e[n]
    end
    alias [] read_attribute

    # Casts the value to the column's type (as a form would send "42" for
    # an integer column), maps enum labels to their integers, and tracks
    # the change.
    def write_attribute(name, value)
      n = name.to_s
      write_slot(@info.slot(n), n, value)
    end
    alias []= write_attribute

    # write_attribute with the slot already known (generated writers pass it).
    def write_slot(s, n, value)
      v = value
      unless ENUMS.empty?
        e = Record.enum_for(self.class, n)
        v = e.value_for(value) if e
      end
      typed = false
      if s >= 0
        t = @info.type_at(s)
        unless t.empty?
          v = Record.cast(t, v)
          typed = true
        end
      end
      present = s >= 0 ? slot_present?(s) : (!@extra.nil? && extra_table.key?(n))
      old = s >= 0 ? read_slot(s) : (@extra.nil? ? nil : extra_table[n])
      ch = @changed
      if !ch.nil? && ch.include?(n)
        o = original_table
        if o[n] == v && present
          ch.delete(n)
          o.delete(n)
        end
      elsif old != v || !present || v.nil? && !typed
        original_table[n] = old
        changed_list << n
      end
      if s >= 0
        slot_set(s, v)
        @mask |= @info.bit(s)
      else
        extra_table[n] = v
      end
      v
    end

    #: () -> Array[String]
    def changed_list
      c = @changed
      return c if c
      c = [""]
      c.clear
      @changed = c
      c
    end

    #: () -> Hash[String, untyped]
    def original_table
      o = @original
      return o if o
      o = Record.new_table
      @original = o
      o
    end

    # { "id" => 1, "title" => "x", ... }: the loaded columns, then any
    # other values the record holds (a fresh Hash each call).
    def attributes
      h = Record.new_table
      info = @info
      names = info.names
      i = 0
      n = names.size
      while i < n
        h[names[i]] = read_slot(i) if slot_present?(i)
        i += 1
      end
      e = @extra
      e.each { |k, v| h[k] = v } if e
      h
    end

    def id
      s = @info.id_slot
      s >= 0 ? read_slot(s) : read_attribute("id")
    end

    def to_param;       id.to_s; end
    def persisted?;     @persisted && !@destroyed; end
    def new_record?;    !@persisted; end
    def destroyed?;     @destroyed; end

    def errors
      e = @errors
      return e if e
      e = Errors.new
      @errors = e
      e
    end

    def has_attribute?(n)
      k = n.to_s
      s = @info.slot(k)
      return slot_present?(s) if s >= 0
      e = @extra
      !e.nil? && e.key?(k)
    end

    def attribute_names
      attributes.keys
    end

    # ---- dirty tracking ------------------------------------------------------------

    def changed?
      c = @changed
      !c.nil? && !c.empty?
    end

    def changed
      c = @changed
      c.nil? ? [""].first(0) : c.dup
    end

    # { "title" => ["old", "new"] }
    def changes
      h = Record.new_table
      c = @changed
      return h if c.nil?
      o = original_table
      c.each { |n| h[n] = [o[n], read_attribute(n)] }
      h
    end

    def attribute_changed?(n)
      c = @changed
      !c.nil? && c.include?(n.to_s)
    end

    def attribute_was(n)
      k = n.to_s
      attribute_changed?(k) ? original_table[k] : read_attribute(k)
    end

    def attribute_change(n)
      k = n.to_s
      attribute_changed?(k) ? [original_table[k], read_attribute(k)] : nil
    end

    # What the last save wrote: { "title" => ["old", "new"] }
    def previous_changes
      p = @previous_changes
      return p if p
      p = Record.new_table
      @previous_changes = p
      p
    end
    alias saved_changes previous_changes

    def saved_change_to_attribute?(n)
      p = @previous_changes
      !p.nil? && p.key?(n.to_s)
    end
    alias attribute_previously_changed? saved_change_to_attribute?

    def saved_change_to_attribute(n)
      p = @previous_changes
      p.nil? ? nil : p[n.to_s]
    end

    def attribute_before_last_save(n)
      p = @previous_changes
      c = p.nil? ? nil : p[n.to_s]
      c ? c[0] : read_attribute(n.to_s)
    end

    def restore_attributes
      c = @changed
      if c
        o = original_table
        c.each { |n| restore_value(n, o[n]) }
        c.clear
        o.clear
      end
      self
    end

    # Puts a value back without tracking it as a change.
    def restore_value(n, v)
      s = @info.slot(n)
      if s >= 0
        slot_set(s, v)
      else
        extra_table[n] = v
      end
    end

    # Sets a value as loaded from the database (no dirty tracking, no cast).
    def set_loaded_value(n, v)
      s = @info.slot(n)
      if s >= 0
        slot_set(s, v)
        @mask |= @info.bit(s)
      else
        extra_table[n] = v
      end
    end

    def ==(other)
      other.is_a?(Record) && other.class == self.class && !id.nil? && other.id == id
    end

    def valid?
      run_callbacks("before_validation")
      errors.clear
      chain = Record.chain(self.class)
      VALIDATIONS.each do |v|
        next unless chain.include?(v.owner)
        validate_one(v)
      end
      run_callbacks("after_validation")
      errors.empty?
    end

    def invalid?; !valid?; end

    # Validations, then before_* callbacks, the INSERT/UPDATE, counter
    # caches and touches, after_* callbacks -- all in one transaction, so
    # an exception in an after_save undoes the write (and re-raises). A
    # before_* callback halts the save with `throw :abort`.
    def save(validate: true)
      return false if validate && !valid?
      creating = new_record?
      take_snapshot
      ok = false
      begin
        DB.transaction do
          ok = create_or_update(creating)
          raise Rollback unless ok
        end
      rescue ConstraintError => e
        restore_snapshot(creating)
        errors.add("base", e.message)
        run_callbacks("after_rollback")
        return false
      rescue StandardError
        restore_snapshot(creating)
        run_callbacks("after_rollback")
        raise
      end
      unless ok
        restore_snapshot(creating)
        return false
      end
      @snapshot = nil
      DB.after_commit(self, creating ? "create" : "update")
      true
    end

    def save!(validate: true)
      raise RecordInvalid.new(self) if validate && !valid?
      raise RecordNotSaved, "Failed to save the record" unless save(validate: false)
      true
    end

    def update(attrs = nil, **kw)
      assign_attributes(attrs) unless attrs.nil?
      assign_attributes(kw) unless kw.empty?
      save
    end

    def update!(attrs = nil, **kw)
      assign_attributes(attrs) unless attrs.nil?
      assign_attributes(kw) unless kw.empty?
      save!
    end

    # Saves one attribute, skipping validations (callbacks still run).
    def update_attribute(name, value)
      write_attribute(name.to_s, value)
      save(validate: false)
    end

    # Writes columns straight to the database: no validations, callbacks
    # or updated_at.
    def update_columns(attrs = nil, **kw)
      raise Error, "can't update a new record" if new_record?
      pairs = {}
      attrs.each { |k, v| pairs[k.to_s] = v } unless attrs.nil?
      kw.each { |k, v| pairs[k.to_s] = v }
      return true if pairs.empty?
      names = [""]
      names.clear
      vals = []
      pairs.each do |k, v|
        write_attribute(k, v)
        names << k
        vals << Record.to_db(read_attribute(k))
        c = @changed
        c.delete(k) if c
        o = @original
        o.delete(k) if o
      end
      DB.execute("UPDATE " + self.class.quoted_table + " SET " + names.map { |c| DB.quote_name(c) + " = ?" }.join(", ") + " WHERE id = ?", vals + [id])
      true
    end

    def update_column(name, value)
      h = { name.to_s => value }
      update_columns(h)
    end

    # post.increment!(:views) / post.increment!(:views, 5): an atomic
    # UPDATE ... SET views = views + 5 (no validations or callbacks).
    def increment!(attr, by = 1)
      n = attr.to_s
      DB.execute("UPDATE " + self.class.quoted_table + " SET " + DB.quote_name(n) + " = COALESCE(" + DB.quote_name(n) + ", 0) + ? WHERE id = ?", [by, id])
      set_loaded_value(n, read_attribute(n).to_i + by.to_i)
      self
    end

    def decrement!(attr, by = 1)
      increment!(attr, -by.to_i)
    end

    def increment(attr, by = 1)
      write_attribute(attr.to_s, read_attribute(attr.to_s).to_i + by.to_i)
      self
    end

    def decrement(attr, by = 1)
      increment(attr, -by.to_i)
    end

    def toggle(attr)
      write_attribute(attr.to_s, !Record.truthy?(read_attribute(attr.to_s)))
      self
    end

    # Flips a boolean and saves it, skipping validations.
    def toggle!(attr)
      toggle(attr)
      save(validate: false)
    end

    # Sets updated_at (and any given timestamp columns) to now without
    # validations or save callbacks; runs after_touch.
    def touch(*cols)
      raise Error, "can't touch a new record" if new_record?
      now = Record.now
      names = [""]
      names.clear
      names << "updated_at" if self.class.table_info.updated_at
      cols.each { |c| names << c.to_s }
      return false if names.empty?
      names.each { |c| set_loaded_value(c, now) }
      DB.execute("UPDATE " + self.class.quoted_table + " SET " + names.map { |c| DB.quote_name(c) + " = ?" }.join(", ") + " WHERE id = ?",
                 names.map { now } + [id])
      touch_parents
      run_callbacks("after_touch")
      true
    end

    def destroy
      ok = false
      begin
        DB.transaction do
          ok = destroy_row
          raise Rollback unless ok
        end
      rescue StandardError
        @destroyed = false
        run_callbacks("after_rollback")
        raise
      end
      return false unless ok
      DB.after_commit(self, "destroy")
      self
    end

    def destroy!
      raise RecordNotDestroyed, "Failed to destroy the record" if destroy == false
      self
    end

    # DELETE without callbacks or dependents.
    def delete
      DB.execute("DELETE FROM " + self.class.quoted_table + " WHERE id = ?", [id])
      @destroyed = true
      self
    end

    def reload
      found = self.class.load_records("SELECT * FROM " + self.class.quoted_table + " WHERE id = ?", [id])
      raise RecordNotFound, "Couldn't find #{self.class.name} with 'id'=#{id}" if found.empty?
      copy_row_from(found[0])
      self
    end

    # Takes another record's loaded values (reload).
    def copy_row_from(other)
      copy_slots_from(other)
      @mask = other.loaded_mask
      @extra = nil
      @persisted = true
      @changed = nil
      @original = nil
      clear_assoc_cache
    end

    # The other record's slot values (same model) into this one's.
    def copy_slots_from(other)
      i = 0
      n = @info.slot_count
      while i < n
        slot_set(i, other.read_slot(i))
        i += 1
      end
    end

    #: () -> Array[untyped]
    def slot_values
      out = []
      i = 0
      n = @info.slot_count
      while i < n
        out << read_slot(i)
        i += 1
      end
      out
    end

    def restore_slot_values(list)
      i = 0
      while i < list.size
        slot_set(i, list[i])
        i += 1
      end
    end

    # Removes and answers a non-column value (an alias a query added).
    def take_extra(n)
      e = @extra
      e.nil? ? nil : e.delete(n)
    end
    def loaded_mask; @mask; end

    def as_json(only: nil, except: nil, include: nil)
      h = Record.new_table
      attributes.each do |k, v|
        next if only && !only.map(&:to_s).include?(k)
        next if except && except.map(&:to_s).include?(k)
        next if k.end_with?("_digest")
        h[k] = v
      end
      unless ENUMS.empty?
        chain = Record.chain(self.class)
        ENUMS.each do |e|
          h[e.attr] = e.label_for(read_attribute(e.attr)) if chain.include?(e.owner) && h.key?(e.attr)
        end
      end
      include_json(h, include) unless include.nil?
      h
    end

    def inspect
      "#<#{self.class.name} " + attributes.map { |k, v| "#{k}: #{v.inspect}" }.join(", ") + ">"
    end

    # ---- internals ---------------------------------------------------------------

    def take_snapshot
      @snapshot = slot_values
      @snap_mask = @mask
      e = @extra
      @snap_extra = e.nil? ? nil : e.dup
      c = @changed
      @snap_changed = c.nil? ? nil : c.dup
      o = @original
      @snap_original = o.nil? ? nil : o.dup
    end

    def restore_snapshot(creating)
      s = @snapshot
      if s
        restore_slot_values(s)
        @mask = @snap_mask
        @extra = @snap_extra
        @changed = @snap_changed
        @original = @snap_original
      end
      @persisted = false if creating
      @snapshot = nil
    end

    def create_or_update(creating)
      aborted = true
      catch(:abort) do
        run_callbacks("before_save")
        run_callbacks(creating ? "before_create" : "before_update")
        aborted = false
      end
      return false if aborted
      if creating
        insert_row
      else
        update_row
      end
      @previous_changes = changes
      @changed = nil
      @original = nil
      after_write_associations(creating)
      run_callbacks(creating ? "after_create" : "after_update")
      run_callbacks("after_save")
      true
    end

    def insert_row
      info = @info
      now = Record.now
      write_attribute("updated_at", now) if info.updated_at && read_attribute("updated_at").nil?
      write_attribute("created_at", now) if info.created_at && read_attribute("created_at").nil?
      write_attribute("lock_version", 0) if info.lock && read_attribute("lock_version").nil?
      names = info.columns.select { |c| c != "id" && attribute_changed?(c) }
      names << "id" if attribute_changed?("id") && !read_attribute("id").nil?
      if names.empty?
        DB.execute("INSERT INTO " + self.class.quoted_table + " DEFAULT VALUES")
      else
        DB.execute("INSERT INTO " + self.class.quoted_table + " (" + names.map { |c| DB.quote_name(c) }.join(", ") +
                   ") VALUES (" + names.map { "?" }.join(", ") + ")", names.map { |c| Record.to_db(read_attribute(c)) })
      end
      new_id = DB.last_insert_row_id
      found = self.class.load_records("SELECT * FROM " + self.class.quoted_table + " WHERE id = ?", [new_id])
      unless found.empty?
        # Keep the change list (for previous_changes) across the reload.
        copy_slots_from(found[0])
        @mask |= found[0].loaded_mask
        changed_list << "id" unless attribute_changed?("id")
      end
      @persisted = true
    end

    def update_row
      info = @info
      names = info.columns.select { |c| c != "id" && c != "lock_version" && attribute_changed?(c) }
      return if names.empty?
      if info.updated_at && !attribute_changed?("updated_at")
        write_attribute("updated_at", Record.now)
        names << "updated_at"
      end
      vals = names.map { |c| Record.to_db(read_attribute(c)) }
      sql = "UPDATE " + self.class.quoted_table + " SET " + names.map { |c| DB.quote_name(c) + " = ?" }.join(", ")
      if info.lock
        # Optimistic locking: the row must still have the version this
        # record was read with (or the one assigned, as a form sends it).
        expected = read_attribute("lock_version").to_i
        sql += ", \"lock_version\" = ? WHERE id = ? AND \"lock_version\" = ?"
        DB.execute(sql, vals + [expected + 1, id, expected])
        raise StaleObjectError, "Attempted to update a stale object: #{self.class.name}" if DB.changes == 0
        unless attribute_changed?("lock_version")
          original_table["lock_version"] = expected
          changed_list << "lock_version"
        end
        set_loaded_value("lock_version", expected + 1)
      else
        DB.execute(sql + " WHERE id = ?", vals + [id])
      end
    end

    def destroy_row
      aborted = true
      catch(:abort) do
        run_callbacks("before_destroy")
        aborted = false
      end
      return false if aborted
      return false unless destroy_dependents
      info = @info
      if info.lock
        DB.execute("DELETE FROM " + self.class.quoted_table + " WHERE id = ? AND \"lock_version\" = ?", [id, read_attribute("lock_version").to_i])
        raise StaleObjectError, "Attempted to destroy a stale object: #{self.class.name}" if DB.changes == 0
      else
        DB.execute("DELETE FROM " + self.class.quoted_table + " WHERE id = ?", [id])
      end
      @destroyed = true
      after_destroy_associations
      run_callbacks("after_destroy")
      true
    end

    def run_callbacks(kind)
      chain = Record.chain(self.class)
      RECORD_CALLBACKS.each do |cb|
        facet_run_callback(cb[2]) if cb[1] == kind && chain.include?(cb[0])
      end
    end

    def run_commit_callbacks(kind)
      run_callbacks("after_" + kind + "_commit")
      run_callbacks("after_commit")
    end

    def validate_one(v)
      value = read_attribute(v.attr)
      errs = errors
      msg = v.opts.is_a?(Hash) ? v.opts[:message] : nil
      case v.kind
      when "presence"
        errs.add(v.attr, msg || "can't be blank") if Record.blank?(value)
      when "length"
        s = value.to_s
        o = v.opts
        if o[:minimum] && s.length < o[:minimum].to_i
          errs.add(v.attr, msg || "is too short (minimum is #{o[:minimum]} characters)")
        end
        if o[:maximum] && s.length > o[:maximum].to_i
          errs.add(v.attr, msg || "is too long (maximum is #{o[:maximum]} characters)")
        end
        if o[:is] && s.length != o[:is].to_i
          errs.add(v.attr, msg || "is the wrong length (should be #{o[:is]} characters)")
        end
      when "format"
        re = v.opts[:with]
        errs.add(v.attr, msg || "is invalid") unless !Record.blank?(value) && re.match?(value.to_s)
      when "numericality"
        s = value.to_s
        ok = v.opts[:only_integer] ? s.match?(/\A[+-]?\d+\z/) : s.match?(/\A[+-]?\d+(\.\d+)?\z/)
        if !ok
          errs.add(v.attr, msg || "is not a number")
        else
          o = v.opts
          f = s.to_f
          errs.add(v.attr, "must be greater than #{o[:greater_than]}") if o[:greater_than] && !(f > o[:greater_than].to_f)
          errs.add(v.attr, "must be greater than or equal to #{o[:greater_than_or_equal_to]}") if o[:greater_than_or_equal_to] && f < o[:greater_than_or_equal_to].to_f
          errs.add(v.attr, "must be less than #{o[:less_than]}") if o[:less_than] && !(f < o[:less_than].to_f)
          errs.add(v.attr, "must be less than or equal to #{o[:less_than_or_equal_to]}") if o[:less_than_or_equal_to] && f > o[:less_than_or_equal_to].to_f
        end
      when "inclusion"
        list = v.opts[:in]
        errs.add(v.attr, msg || "is not included in the list") unless list.map(&:to_s).include?(value.to_s)
      when "uniqueness"
        rel = self.class.unscoped.where(v.attr => value)
        sc = v.opts[:scope]
        if sc
          (sc.is_a?(Array) ? sc : [sc]).each { |s| rel = rel.where(s.to_s => read_attribute(s.to_s)) }
        end
        rel = rel.not(id: id) if persisted?
        errs.add(v.attr, msg || "has already been taken") if !value.nil? && rel.exists?
      when "confirmation"
        conf = read_attribute(v.attr + "_confirmation")
        errs.add(v.attr + "_confirmation", "doesn't match " + Record.humanize(v.attr)) if !conf.nil? && conf != value
      when "method"
        facet_run_callback(v.attr)
      end
    end

    # The class names a model inherits callbacks, validations and
    # associations from (["Post", "ApplicationRecord", "Facet::Record", ...]),
    # computed once per class.
    def self.chain(klass)
      key = klass.name.to_s
      cached = CHAINS[key]
      return cached if cached
      out = [""]
      out.clear
      c = klass
      while c
        out << c.name.to_s
        c = c.superclass
      end
      CHAINS[key] = out
      out
    end

    # Model classes by name. `facet build` writes the registry as literal
    # assignments (Facet::MODEL_CLASSES["Post"] = Post), so polymorphic
    # associations and lazily resolved class names need no const_get.
    def self.model_class(n)
      k = MODEL_CLASSES[n.to_s]
      raise Error, "unknown model #{n} (is it in app/models? run facet build)" if k.nil?
      k
    end

    def self.now
      Time.now.utc.strftime("%Y-%m-%d %H:%M:%S")
    end

    def self.to_db(v)
      if v == true then 1
      elsif v == false then 0
      elsif v.is_a?(Symbol) then v.to_s
      elsif v.is_a?(Time) then v.utc.strftime("%Y-%m-%d %H:%M:%S")
      else v
      end
    end

    # A value as the column of type `t` (from PRAGMA table_info) holds it.
    def self.cast(t, v)
      return v if v.nil?
      case t
      when "INTEGER"
        if v.is_a?(String)
          s = v.strip
          return nil if s.empty?
          return s.to_i if s.match?(/\A[+-]?\d+\z/)
        elsif v == true
          return 1
        elsif v == false
          return 0
        elsif v.is_a?(Float)
          return v.to_i if v == v.floor
        end
        v
      when "REAL"
        if v.is_a?(String)
          s = v.strip
          return nil if s.empty?
          return s.to_f if s.match?(/\A[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?\z/)
        elsif v.is_a?(Integer)
          return v.to_f
        end
        v
      when "BOOLEAN"
        return nil if v.is_a?(String) && v.strip.empty?
        Record.truthy?(v)
      else
        v.is_a?(Symbol) ? v.to_s : v
      end
    end
  end

  # has_secure_password lives in facet/bcrypt (bcrypt digests, with
  # verification of older pbkdf2 ones), in C, required below so the module
  # exists before any model includes it. It replaces an OpenSSL-based
  # version: Spinel's openssl package pulls in the threaded runtime.
end

require_relative "bcrypt"

require_relative "record_relation"
require_relative "record_associations"
require_relative "record_migration"
require_relative "record_search"
require_relative "record_json"
require_relative "validator"
