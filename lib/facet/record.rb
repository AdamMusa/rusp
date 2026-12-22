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
require "sqlite3"
require "securerandom"
require "openssl"

$facet_loading_row = false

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

  # One SQLite connection per process, opened lazily (so it is never shared
  # across a fork) and guarded by Facet.synchronize for multi-loop workers.
  module DB
    @@conn = nil
    @@pid = 0
    @@path = ""
    @@queries = 0
    @@depth = 0
    @@commit_records = []
    @@commit_kinds = []

    def self.path
      @@path.empty? ? (ENV["DATABASE_PATH"] || "db/#{ENV["FACET_ENV"] || "development"}.sqlite3") : @@path
    end

    def self.path=(p)
      @@path = p
    end

    def self.conn
      c = @@conn
      return c if c && @@pid == Native.facet_getpid
      dir = File.dirname(path)
      Dir.mkdir(dir) if !dir.empty? && dir != "." && !Dir.exist?(dir)
      c = SQLite3::Database.new(path)
      c.execute("PRAGMA journal_mode = WAL")
      c.execute("PRAGMA synchronous = NORMAL")
      c.execute("PRAGMA foreign_keys = ON")
      c.busy_timeout = 5000
      c.results_as_hash = true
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
      c.close if c
      @@conn = nil
      @@pid = 0
      @@depth = 0
    end

    def self.execute(sql, binds = [])
      @@queries += 1
      synchronize { conn.execute(sql, binds) }
    end

    # Schema lookups (PRAGMA, sqlite_master): not counted in query_count.
    def self.schema_query(sql, binds = [])
      synchronize { conn.execute(sql, binds) }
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
          c.execute("BEGIN IMMEDIATE")
        else
          c.execute("SAVEPOINT facet_sp_" + depth.to_s)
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
          c.execute("COMMIT")
          run_commit_callbacks
        else
          c.execute("RELEASE SAVEPOINT facet_sp_" + depth.to_s)
        end
        result
      end
    end

    def self.rollback_level(c, depth)
      if depth == 0
        c.execute("ROLLBACK")
        @@commit_records.clear
        @@commit_kinds.clear
      else
        c.execute("ROLLBACK TO SAVEPOINT facet_sp_" + depth.to_s)
        c.execute("RELEASE SAVEPOINT facet_sp_" + depth.to_s)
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

  # What a table looks like, read once per process from PRAGMA table_info.
  class TableInfo
    attr_reader :names, :types, :defaults, :bools, :lock, :created_at, :updated_at

    def initialize(table)
      @names = [""]
      @names.clear
      @types = { "" => "" }
      @types.delete("")
      @defaults = {}
      @bools = [""]
      @bools.clear
      DB.schema_query("PRAGMA table_info(#{DB.quote_name(table)})").each do |r|
        n = r["name"].to_s
        t = r["type"].to_s.upcase
        @names << n
        @types[n] = t
        @bools << n if t == "BOOLEAN"
        d = TableInfo.parse_default(r["dflt_value"])
        d = Record.truthy?(d) if t == "BOOLEAN" && !d.nil?
        @defaults[n] = d
      end
      @lock = @names.include?("lock_version")
      @created_at = @names.include?("created_at")
      @updated_at = @names.include?("updated_at")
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

    def self.table_info
      t = table_name
      i = TABLE_INFO[t]
      return i if i
      i = TableInfo.new(t)
      TABLE_INFO[t] = i unless i.names.empty?
      i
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

    def self.before_validation(*m); m.each { |x| RECORD_CALLBACKS << [name.to_s, "before_validation", x.to_sym] }; end
    def self.after_validation(*m);  m.each { |x| RECORD_CALLBACKS << [name.to_s, "after_validation", x.to_sym] }; end
    def self.before_save(*m);       m.each { |x| RECORD_CALLBACKS << [name.to_s, "before_save", x.to_sym] }; end
    def self.after_save(*m);        m.each { |x| RECORD_CALLBACKS << [name.to_s, "after_save", x.to_sym] }; end
    def self.before_create(*m);     m.each { |x| RECORD_CALLBACKS << [name.to_s, "before_create", x.to_sym] }; end
    def self.after_create(*m);      m.each { |x| RECORD_CALLBACKS << [name.to_s, "after_create", x.to_sym] }; end
    def self.before_update(*m);     m.each { |x| RECORD_CALLBACKS << [name.to_s, "before_update", x.to_sym] }; end
    def self.after_update(*m);      m.each { |x| RECORD_CALLBACKS << [name.to_s, "after_update", x.to_sym] }; end
    def self.before_destroy(*m);    m.each { |x| RECORD_CALLBACKS << [name.to_s, "before_destroy", x.to_sym] }; end
    def self.after_destroy(*m);     m.each { |x| RECORD_CALLBACKS << [name.to_s, "after_destroy", x.to_sym] }; end
    def self.after_touch(*m);       m.each { |x| RECORD_CALLBACKS << [name.to_s, "after_touch", x.to_sym] }; end
    # Run after the outermost transaction commits (never on rollback).
    def self.after_commit(*m);         m.each { |x| RECORD_CALLBACKS << [name.to_s, "after_commit", x.to_sym] }; end
    def self.after_create_commit(*m);  m.each { |x| RECORD_CALLBACKS << [name.to_s, "after_create_commit", x.to_sym] }; end
    def self.after_update_commit(*m);  m.each { |x| RECORD_CALLBACKS << [name.to_s, "after_update_commit", x.to_sym] }; end
    def self.after_destroy_commit(*m); m.each { |x| RECORD_CALLBACKS << [name.to_s, "after_destroy_commit", x.to_sym] }; end
    def self.after_rollback(*m);       m.each { |x| RECORD_CALLBACKS << [name.to_s, "after_rollback", x.to_sym] }; end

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
      DB.execute(sql, binds).map { |row| instantiate(row) }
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

    # A record from a row: only the row's columns (select(:id, :title)
    # gives records with those two), no column defaults to fill first.
    def self.instantiate(row)
      $facet_loading_row = true
      rec = new
      $facet_loading_row = false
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

    # Post.new(title: "x") / Post.new(post_params) / Post.new
    def initialize(attrs = nil, **kw)
      @attributes = {}
      @persisted = false
      @destroyed = false
      @errors = Errors.new
      @changed = [""]
      @changed.clear
      @original = {}
      @previous_changes = {}
      @assoc_cache = {}
      @snapshot = nil
      @snap_changed = nil
      @snap_original = nil
      return if $facet_loading_row
      info = self.class.table_info
      d = info.defaults
      info.names.each { |c| @attributes[c] = d[c] }
      assign_attributes(attrs) unless attrs.nil?
      assign_attributes(kw) unless kw.empty?
    end

    def load_row(row)
      @attributes.clear
      bools = self.class.boolean_columns
      row.each do |k, v|
        next unless k.is_a?(String)
        @attributes[k] = bools.include?(k) && !v.nil? ? Record.truthy?(v) : v
      end
      @persisted = true
      @changed.clear
      @original.clear
      @assoc_cache.clear
    end

    def assign_attributes(attrs)
      pairs = attrs.is_a?(Params) ? attrs.to_h : attrs
      pairs.each do |k, v|
        key = k.to_s
        # A model's own writer (`password=`, a virtual attribute, an
        # association writer) wins; `facet build` generates
        # facet_assign_virtual with a `case` over those writers.
        if @attributes.key?(key) || key.end_with?("_confirmation") || !facet_assign_virtual(key, v)
          write_attribute(key, v)
        end
      end
      self
    end

    # Overridden per model by `facet build` (a `case` over the model's own
    # writers). This fallback serves records that were not compiled by
    # `facet build` (framework models).
    def facet_assign_virtual(key, v)
      setter = (key + "=").to_sym
      return false unless respond_to?(setter)
      send(setter, v)
      true
    end

    # Overridden per model by `facet build`: `case name when :x then x end`
    # over the model's callback and `validate` methods. The fallback
    # serves framework models that were not compiled by `facet build`.
    def facet_run_callback(sym)
      send(sym)
    end
    alias attributes= assign_attributes

    def read_attribute(name)
      @attributes[name.to_s]
    end
    alias [] read_attribute

    # Casts the value to the column's type (as a form would send "42" for
    # an integer column), maps enum labels to their integers, and tracks
    # the change.
    def write_attribute(name, value)
      n = name.to_s
      v = value
      unless ENUMS.empty?
        e = Record.enum_for(self.class, n)
        v = e.value_for(value) if e
      end
      t = self.class.table_info.types[n]
      v = Record.cast(t, v) if t
      old = @attributes[n]
      if @changed.include?(n)
        if @original[n] == v && @attributes.key?(n)
          @changed.delete(n)
          @original.delete(n)
        end
      elsif old != v || !@attributes.key?(n) || v.nil? && !t
        @original[n] = old
        @changed << n
      end
      @attributes[n] = v
    end
    alias []= write_attribute

    def attributes;     @attributes; end
    def id;             @attributes["id"]; end
    def to_param;       id.to_s; end
    def errors;         @errors; end
    def persisted?;     @persisted && !@destroyed; end
    def new_record?;    !@persisted; end
    def destroyed?;     @destroyed; end
    def has_attribute?(n); @attributes.key?(n.to_s); end
    def attribute_names; @attributes.keys; end

    # ---- dirty tracking ------------------------------------------------------------

    def changed?;       !@changed.empty?; end
    def changed;        @changed.dup; end

    # { "title" => ["old", "new"] }
    def changes
      h = {}
      @changed.each { |n| h[n] = [@original[n], @attributes[n]] }
      h
    end

    def attribute_changed?(n)
      @changed.include?(n.to_s)
    end

    def attribute_was(n)
      k = n.to_s
      @changed.include?(k) ? @original[k] : @attributes[k]
    end

    def attribute_change(n)
      k = n.to_s
      @changed.include?(k) ? [@original[k], @attributes[k]] : nil
    end

    # What the last save wrote: { "title" => ["old", "new"] }
    def previous_changes
      @previous_changes
    end
    alias saved_changes previous_changes

    def saved_change_to_attribute?(n)
      @previous_changes.key?(n.to_s)
    end
    alias attribute_previously_changed? saved_change_to_attribute?

    def saved_change_to_attribute(n)
      @previous_changes[n.to_s]
    end

    def attribute_before_last_save(n)
      c = @previous_changes[n.to_s]
      c ? c[0] : @attributes[n.to_s]
    end

    def restore_attributes
      @changed.each { |n| @attributes[n] = @original[n] }
      @changed.clear
      @original.clear
      self
    end

    def ==(other)
      other.is_a?(Record) && other.class == self.class && !id.nil? && other.id == id
    end

    # post.title / post.title = "x" / post.comments / comment.post
    def method_missing(name, *args)
      n = name.to_s
      if n.end_with?("=") && args.size == 1
        key = n[0, n.length - 1]
        if @attributes.key?(key) || self.class.column_names.include?(key) || key.end_with?("_confirmation") || key == "password"
          return write_attribute(key, args[0])
        end
      elsif n.end_with?("?") && @attributes.key?(n[0, n.length - 1])
        return Record.truthy?(@attributes[n[0, n.length - 1]])
      elsif @attributes.key?(n)
        return @attributes[n]
      else
        assoc = Record.association_for(self.class, n)
        return association(assoc) if assoc
      end
      super
    end

    def respond_to_missing?(name, include_private = false)
      n = name.to_s.chomp("=").chomp("?")
      @attributes.key?(n) || !Record.association_for(self.class, n).nil? || super
    end

    def valid?
      run_callbacks("before_validation")
      @errors.clear
      chain = Record.chain(self.class)
      VALIDATIONS.each do |v|
        next unless chain.include?(v.owner)
        validate_one(v)
      end
      run_callbacks("after_validation")
      @errors.empty?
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
      rescue SQLite3::ConstraintException => e
        restore_snapshot(creating)
        @errors.add("base", e.message)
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
        vals << Record.to_db(@attributes[k])
        @changed.delete(k)
        @original.delete(k)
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
      @attributes[n] = @attributes[n].to_i + by.to_i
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
      names.each { |c| @attributes[c] = now }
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
      fresh = DB.execute("SELECT * FROM " + self.class.quoted_table + " WHERE id = ?", [id])
      raise RecordNotFound, "Couldn't find #{self.class.name} with 'id'=#{id}" if fresh.empty?
      load_row(fresh[0])
      self
    end

    def as_json(only: nil, except: nil, include: nil)
      h = {}
      @attributes.each do |k, v|
        next if only && !only.map(&:to_s).include?(k)
        next if except && except.map(&:to_s).include?(k)
        next if k.end_with?("_digest")
        h[k] = v
      end
      unless ENUMS.empty?
        chain = Record.chain(self.class)
        ENUMS.each do |e|
          h[e.attr] = e.label_for(@attributes[e.attr]) if chain.include?(e.owner) && h.key?(e.attr)
        end
      end
      include_json(h, include) unless include.nil?
      h
    end

    def to_json(*_a)
      JSON.generate(as_json)
    end

    def inspect
      "#<#{self.class.name} " + @attributes.map { |k, v| "#{k}: #{v.inspect}" }.join(", ") + ">"
    end

    # ---- internals ---------------------------------------------------------------

    def take_snapshot
      @snapshot = @attributes.dup
      @snap_changed = @changed.dup
      @snap_original = @original.dup
    end

    def restore_snapshot(creating)
      s = @snapshot
      @attributes = s if s
      c = @snap_changed
      @changed = c if c
      o = @snap_original
      @original = o if o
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
      @changed.clear
      @original.clear
      after_write_associations(creating)
      run_callbacks(creating ? "after_create" : "after_update")
      run_callbacks("after_save")
      true
    end

    def insert_row
      info = self.class.table_info
      now = Record.now
      write_attribute("updated_at", now) if info.updated_at && @attributes["updated_at"].nil?
      write_attribute("created_at", now) if info.created_at && @attributes["created_at"].nil?
      write_attribute("lock_version", 0) if info.lock && @attributes["lock_version"].nil?
      names = info.names.select { |c| c != "id" && @changed.include?(c) }
      names << "id" if @changed.include?("id") && !@attributes["id"].nil?
      if names.empty?
        DB.execute("INSERT INTO " + self.class.quoted_table + " DEFAULT VALUES")
      else
        DB.execute("INSERT INTO " + self.class.quoted_table + " (" + names.map { |c| DB.quote_name(c) }.join(", ") +
                   ") VALUES (" + names.map { "?" }.join(", ") + ")", names.map { |c| Record.to_db(@attributes[c]) })
      end
      new_id = DB.last_insert_row_id
      reloaded = DB.execute("SELECT * FROM " + self.class.quoted_table + " WHERE id = ?", [new_id])
      unless reloaded.empty?
        # Keep the change list (for previous_changes) across the reload.
        bools = info.bools
        reloaded[0].each do |k, v|
          next unless k.is_a?(String)
          @attributes[k] = bools.include?(k) && !v.nil? ? Record.truthy?(v) : v
        end
        @changed << "id" unless @changed.include?("id")
      end
      @persisted = true
    end

    def update_row
      info = self.class.table_info
      names = info.names.select { |c| c != "id" && c != "lock_version" && @changed.include?(c) }
      return if names.empty?
      if info.updated_at && !@changed.include?("updated_at")
        write_attribute("updated_at", Record.now)
        names << "updated_at"
      end
      vals = names.map { |c| Record.to_db(@attributes[c]) }
      sql = "UPDATE " + self.class.quoted_table + " SET " + names.map { |c| DB.quote_name(c) + " = ?" }.join(", ")
      if info.lock
        # Optimistic locking: the row must still have the version this
        # record was read with (or the one assigned, as a form sends it).
        expected = @attributes["lock_version"].to_i
        sql += ", \"lock_version\" = ? WHERE id = ? AND \"lock_version\" = ?"
        DB.execute(sql, vals + [expected + 1, id, expected])
        raise StaleObjectError, "Attempted to update a stale object: #{self.class.name}" if DB.changes == 0
        unless @changed.include?("lock_version")
          @original["lock_version"] = expected
          @changed << "lock_version"
        end
        @attributes["lock_version"] = expected + 1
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
      info = self.class.table_info
      if info.lock
        DB.execute("DELETE FROM " + self.class.quoted_table + " WHERE id = ? AND \"lock_version\" = ?", [id, @attributes["lock_version"].to_i])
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
      value = @attributes[v.attr]
      msg = v.opts.is_a?(Hash) ? v.opts[:message] : nil
      case v.kind
      when "presence"
        @errors.add(v.attr, msg || "can't be blank") if Record.blank?(value)
      when "length"
        s = value.to_s
        o = v.opts
        if o[:minimum] && s.length < o[:minimum].to_i
          @errors.add(v.attr, msg || "is too short (minimum is #{o[:minimum]} characters)")
        end
        if o[:maximum] && s.length > o[:maximum].to_i
          @errors.add(v.attr, msg || "is too long (maximum is #{o[:maximum]} characters)")
        end
        if o[:is] && s.length != o[:is].to_i
          @errors.add(v.attr, msg || "is the wrong length (should be #{o[:is]} characters)")
        end
      when "format"
        re = v.opts[:with]
        @errors.add(v.attr, msg || "is invalid") unless !Record.blank?(value) && re.match?(value.to_s)
      when "numericality"
        s = value.to_s
        ok = v.opts[:only_integer] ? s.match?(/\A[+-]?\d+\z/) : s.match?(/\A[+-]?\d+(\.\d+)?\z/)
        if !ok
          @errors.add(v.attr, msg || "is not a number")
        else
          o = v.opts
          f = s.to_f
          @errors.add(v.attr, "must be greater than #{o[:greater_than]}") if o[:greater_than] && !(f > o[:greater_than].to_f)
          @errors.add(v.attr, "must be greater than or equal to #{o[:greater_than_or_equal_to]}") if o[:greater_than_or_equal_to] && f < o[:greater_than_or_equal_to].to_f
          @errors.add(v.attr, "must be less than #{o[:less_than]}") if o[:less_than] && !(f < o[:less_than].to_f)
          @errors.add(v.attr, "must be less than or equal to #{o[:less_than_or_equal_to]}") if o[:less_than_or_equal_to] && f > o[:less_than_or_equal_to].to_f
        end
      when "inclusion"
        list = v.opts[:in]
        @errors.add(v.attr, msg || "is not included in the list") unless list.map(&:to_s).include?(value.to_s)
      when "uniqueness"
        rel = self.class.unscoped.where(v.attr => value)
        sc = v.opts[:scope]
        if sc
          (sc.is_a?(Array) ? sc : [sc]).each { |s| rel = rel.where(s.to_s => @attributes[s.to_s]) }
        end
        rel = rel.not(id: id) if persisted?
        @errors.add(v.attr, msg || "has already been taken") if !value.nil? && rel.exists?
      when "confirmation"
        conf = @attributes[v.attr + "_confirmation"]
        @errors.add(v.attr + "_confirmation", "doesn't match " + Record.humanize(v.attr)) if !conf.nil? && conf != value
      when "method"
        facet_run_callback(v.attr.to_sym)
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

  # has_secure_password: PBKDF2-HMAC-SHA256 digests in a `password_digest`
  # column. `include Facet::SecurePassword` in the model.
  module SecurePassword
    ITERATIONS = 120_000

    def password=(plain)
      @password_plain = plain.to_s
      return if plain.nil? || plain.to_s.empty?
      salt = SecureRandom.hex(16)
      dk = OpenSSL::PKCS5.pbkdf2_hmac(plain.to_s, salt, ITERATIONS, 32, "sha256").unpack1("H*")
      write_attribute("password_digest", "pbkdf2$#{ITERATIONS}$#{salt}$#{dk}")
    end

    def authenticate(plain)
      parts = read_attribute("password_digest").to_s.split("$")
      return false unless parts.size == 4 && parts[0] == "pbkdf2"
      dk = OpenSSL::PKCS5.pbkdf2_hmac(plain.to_s, parts[2], parts[1].to_i, 32, "sha256").unpack1("H*")
      OpenSSL.fixed_length_secure_compare(dk, parts[3]) ? self : false
    end
  end
end

require_relative "record_relation"
require_relative "record_associations"
require_relative "record_migration"
require_relative "record_search"
require_relative "validator"
