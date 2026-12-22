# Facet::Record -- an ActiveRecord-style ORM on SQLite.
#
#   class Post < Facet::Record
#     has_many :comments
#     validates :title, presence: true, length: { maximum: 120 }
#     before_save :normalize_title
#   end
#
#   Post.create(title: "Hello")
#   Post.where(published: true).order(created_at: :desc).limit(10).each { |p| p.title }
#
# Columns come from the table itself (as in Rails), so a model declares
# nothing it does not need. Attribute reads and writes (`post.title`,
# `post.title = ...`) go through method_missing, which Spinel compiles.
require "sqlite3"
require "securerandom"
require "openssl"

module Facet
  class RecordNotSaved < Error; end
  class RecordInvalid < Error
    attr_reader :record
    def initialize(record)
      @record = record
      super("Validation failed: " + record.errors.full_messages.join(", "))
    end
  end

  # One SQLite connection per process, opened lazily (so it is never shared
  # across a fork) and guarded by a Mutex for multi-loop workers.
  module DB
    @@conn = nil
    @@pid = 0
    @@path = ""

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
    end

    def self.execute(sql, binds = [])
      synchronize { conn.execute(sql, binds) }
    end

    def self.columns(table)
      synchronize { conn.execute("PRAGMA table_info(#{quote_name(table)})").map { |r| r["name"].to_s } }
    end

    def self.transaction(&block)
      synchronize { conn.transaction(&block) }
    end

    def self.quote_name(n)
      "\"" + n.to_s.gsub("\"", "\"\"") + "\""
    end
  end

  # Validation errors, Rails-shaped.
  class Errors
    def initialize
      @list = []
    end

    def add(attr, message)
      @list << [attr.to_s, message]
    end

    def [](attr)
      a = attr.to_s
      @list.select { |e| e[0] == a }.map { |e| e[1] }
    end

    def full_messages
      @list.map { |e| e[0] == "base" ? e[1] : Facet::Record.humanize(e[0]) + " " + e[1] }
    end

    def any?;   !@list.empty?; end
    def empty?; @list.empty?; end
    def size;   @list.size; end
    def clear;  @list.clear; end
    def to_h
      h = {}
      @list.each { |e| (h[e[0]] ||= []) << e[1] }
      h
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

  class Association
    attr_reader :owner, :name, :kind, :class_name, :foreign_key
    def initialize(owner, name, kind, class_name, foreign_key)
      @owner = owner
      @name = name
      @kind = kind
      @class_name = class_name
      @foreign_key = foreign_key
    end
  end

  VALIDATIONS = []
  ASSOCIATIONS = []
  RECORD_CALLBACKS = []
  TABLE_NAMES = {}
  COLUMN_CACHE = {}
  BOOL_CACHE = {}

  # A lazily built, chainable query.
  class Relation
    include Enumerable

    def initialize(klass)
      @klass = klass
      @wheres = []
      @binds = []
      @order = ""
      @limit = -1
      @offset = -1
      @loaded = nil
    end

    def where(cond = nil, *binds, **kw)
      r = spawn
      if cond.is_a?(String)
        r.add_where("(" + cond + ")", binds)
      elsif cond.is_a?(Hash)
        cond.each { |k, v| r.add_eq(k.to_s, v) }
      end
      kw.each { |k, v| r.add_eq(k.to_s, v) }
      r
    end

    def not(**kw)
      r = spawn
      kw.each do |k, v|
        if v.nil?
          r.add_where(DB.quote_name(k) + " IS NOT NULL", [])
        else
          r.add_where(DB.quote_name(k) + " <> ?", [Record.to_db(v)])
        end
      end
      r
    end

    def order(spec = nil, **kw)
      r = spawn
      parts = []
      parts << spec.to_s if spec.is_a?(String)
      parts << DB.quote_name(spec) + " ASC" if spec.is_a?(Symbol)
      kw.each { |k, v| parts << DB.quote_name(k) + (v.to_s.downcase == "desc" ? " DESC" : " ASC") }
      r.set_order(parts.join(", "))
      r
    end

    def limit(n);  r = spawn; r.set_limit(n.to_i); r; end
    def offset(n); r = spawn; r.set_offset(n.to_i); r; end

    def to_a
      l = @loaded
      return l if l
      rows = DB.execute(to_sql("*"), @binds)
      out = rows.map { |row| @klass.instantiate(row) }
      @loaded = out
      out
    end
    alias load to_a
    alias records to_a

    def each(&block)
      to_a.each(&block)
    end

    def first
      return to_a.first if @loaded
      r = @order.empty? ? order(id: :asc) : self
      r.limit(1).to_a.first
    end

    def last
      r = @order.empty? ? order(id: :desc) : reverse_order
      r.limit(1).to_a.first
    end

    def count
      rows = DB.execute(to_sql("COUNT(*) AS n"), @binds)
      rows[0]["n"].to_i
    end
    alias size count

    def exists?;  count > 0; end
    def empty?;   !exists?; end
    def any?;     exists?; end

    def pluck(col)
      DB.execute(to_sql(DB.quote_name(col)), @binds).map { |row| row[col.to_s] }
    end

    def ids
      pluck(:id)
    end

    def find_by(**kw)
      where(**kw).first
    end

    def delete_all
      sql = "DELETE FROM " + DB.quote_name(@klass.table_name) + where_sql
      DB.execute(sql, @binds)
      nil
    end

    def update_all(**kw)
      sets = kw.keys.map { |k| DB.quote_name(k) + " = ?" }.join(", ")
      vals = kw.values.map { |v| Record.to_db(v) }
      DB.execute("UPDATE " + DB.quote_name(@klass.table_name) + " SET " + sets + where_sql, vals + @binds)
      nil
    end

    def destroy_all
      to_a.each(&:destroy)
    end

    def new(attrs = nil, **kw)
      rec = @klass.new
      @eq_defaults.to_a.each { |pair| rec.write_attribute(pair[0], pair[1]) } if @eq_defaults
      rec.assign_attributes(attrs) unless attrs.nil?
      rec.assign_attributes(kw) unless kw.empty?
      rec
    end
    alias build new

    def create(attrs = nil, **kw)
      rec = new(attrs, **kw)
      rec.save
      rec
    end

    def as_json
      to_a.map(&:as_json)
    end

    def inspect
      "#<#{@klass.name}::Relation #{to_a.inspect}>"
    end

    # ---- internals ----

    def spawn
      r = Relation.new(@klass)
      r.copy_from(@wheres, @binds, @order, @limit, @offset, @eq_defaults)
      r
    end

    def copy_from(wheres, binds, order, limit, offset, eqd)
      @wheres = wheres.dup
      @binds = binds.dup
      @order = order
      @limit = limit
      @offset = offset
      @eq_defaults = eqd ? eqd.dup : nil
    end

    def add_where(sql, binds)
      @wheres << sql
      binds.each { |b| @binds << Record.to_db(b) }
    end

    def add_eq(col, v)
      if v.nil?
        @wheres << DB.quote_name(col) + " IS NULL"
      elsif v.is_a?(Array)
        marks = v.map { "?" }.join(", ")
        @wheres << DB.quote_name(col) + " IN (" + marks + ")"
        v.each { |x| @binds << Record.to_db(x) }
      else
        @wheres << DB.quote_name(col) + " = ?"
        @binds << Record.to_db(v)
        (@eq_defaults ||= []) << [col, v]
      end
    end

    def set_order(o);  @order = o; end
    def set_limit(n);  @limit = n; end
    def set_offset(n); @offset = n; end

    def reverse_order
      r = spawn
      flipped = @order.split(",").map do |part|
        p = part.strip
        if p.end_with?(" DESC") then p[0, p.length - 5] + " ASC"
        elsif p.end_with?(" ASC") then p[0, p.length - 4] + " DESC"
        else p + " DESC"
        end
      end
      r.set_order(flipped.join(", "))
      r
    end

    def where_sql
      @wheres.empty? ? "" : " WHERE " + @wheres.join(" AND ")
    end

    def to_sql(select)
      sql = "SELECT " + select + " FROM " + DB.quote_name(@klass.table_name) + where_sql
      sql += " ORDER BY " + @order unless @order.empty?
      sql += " LIMIT " + @limit.to_s if @limit >= 0
      sql += " LIMIT -1" if @limit < 0 && @offset >= 0
      sql += " OFFSET " + @offset.to_s if @offset >= 0
      sql
    end
  end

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

    def self.boolean_columns
      t = table_name
      c = BOOL_CACHE[t]
      return c if c
      c = DB.execute("PRAGMA table_info(#{DB.quote_name(t)})").select { |r| r["type"].to_s.upcase == "BOOLEAN" }.map { |r| r["name"].to_s }
      BOOL_CACHE[t] = c
      c
    end

    def self.column_names
      t = table_name
      c = COLUMN_CACHE[t]
      return c if c
      c = DB.columns(t)
      COLUMN_CACHE[t] = c unless c.empty?
      c
    end

    def self.validates(*attrs, presence: nil, length: nil, format: nil, numericality: nil,
                       inclusion: nil, uniqueness: nil, confirmation: nil)
      attrs.each do |a|
        VALIDATIONS << Validation.new(name, a.to_s, "presence", {}) if presence
        VALIDATIONS << Validation.new(name, a.to_s, "length", length) if length
        VALIDATIONS << Validation.new(name, a.to_s, "format", { with: format[:with], message: format[:message] }) if format
        VALIDATIONS << Validation.new(name, a.to_s, "numericality", numericality.is_a?(Hash) ? numericality : {}) if numericality
        VALIDATIONS << Validation.new(name, a.to_s, "inclusion", inclusion) if inclusion
        VALIDATIONS << Validation.new(name, a.to_s, "uniqueness", {}) if uniqueness
        VALIDATIONS << Validation.new(name, a.to_s, "confirmation", {}) if confirmation
      end
    end

    # validate :custom_check  (the method adds to errors)
    def self.validate(meth)
      VALIDATIONS << Validation.new(name, meth.to_s, "method", {})
    end

    def self.has_many(assoc, class_name: nil, foreign_key: nil, dependent: nil)
      cn = class_name || Inflect.camelize(Inflect.singularize(assoc.to_s))
      fk = foreign_key || Record.underscore(name.to_s.split("::").last.to_s) + "_id"
      ASSOCIATIONS << Association.new(name, assoc.to_s, dependent ? "has_many_dependent" : "has_many", cn.to_s, fk.to_s)
    end

    def self.has_one(assoc, class_name: nil, foreign_key: nil)
      cn = class_name || Inflect.camelize(assoc.to_s)
      fk = foreign_key || Record.underscore(name.to_s.split("::").last.to_s) + "_id"
      ASSOCIATIONS << Association.new(name, assoc.to_s, "has_one", cn.to_s, fk.to_s)
    end

    def self.belongs_to(assoc, class_name: nil, foreign_key: nil, optional: false)
      cn = class_name || Inflect.camelize(assoc.to_s)
      fk = foreign_key || assoc.to_s + "_id"
      ASSOCIATIONS << Association.new(name, assoc.to_s, "belongs_to", cn.to_s, fk.to_s)
      VALIDATIONS << Validation.new(name, fk.to_s, "presence", { message: "must exist" }) unless optional
    end

    def self.before_validation(*m); m.each { |x| RECORD_CALLBACKS << [name.to_s, "before_validation", x.to_sym] }; end
    def self.before_save(*m);       m.each { |x| RECORD_CALLBACKS << [name.to_s, "before_save", x.to_sym] }; end
    def self.after_save(*m);        m.each { |x| RECORD_CALLBACKS << [name.to_s, "after_save", x.to_sym] }; end
    def self.before_create(*m);     m.each { |x| RECORD_CALLBACKS << [name.to_s, "before_create", x.to_sym] }; end
    def self.after_create(*m);      m.each { |x| RECORD_CALLBACKS << [name.to_s, "after_create", x.to_sym] }; end
    def self.before_update(*m);     m.each { |x| RECORD_CALLBACKS << [name.to_s, "before_update", x.to_sym] }; end
    def self.after_update(*m);      m.each { |x| RECORD_CALLBACKS << [name.to_s, "after_update", x.to_sym] }; end
    def self.before_destroy(*m);    m.each { |x| RECORD_CALLBACKS << [name.to_s, "before_destroy", x.to_sym] }; end
    def self.after_destroy(*m);     m.each { |x| RECORD_CALLBACKS << [name.to_s, "after_destroy", x.to_sym] }; end

    # ---- class-level queries ----------------------------------------------------

    def self.all;                         Relation.new(self); end
    def self.where(cond = nil, *b, **kw); all.where(cond, *b, **kw); end
    def self.order(spec = nil, **kw);     all.order(spec, **kw); end
    def self.limit(n);                    all.limit(n); end
    def self.first;                       all.first; end
    def self.last;                        all.last; end
    def self.count;                       all.count; end
    def self.exists?(**kw);               kw.empty? ? all.exists? : all.where(**kw).exists?; end
    def self.pluck(col);                  all.pluck(col); end
    def self.find_by(**kw);               all.find_by(**kw); end
    def self.delete_all;                  all.delete_all; end
    def self.destroy_all;                 all.destroy_all; end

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

    def self.transaction(&block)
      DB.transaction(&block)
    end

    def self.instantiate(row)
      rec = new
      rec.load_row(row)
      rec
    end

    # ---- instance --------------------------------------------------------------

    # Post.new(title: "x") / Post.new(post_params) / Post.new
    def initialize(attrs = nil, **kw)
      @attributes = {}
      @persisted = false
      @destroyed = false
      @errors = Errors.new
      @changed = []
      self.class.column_names.each { |c| @attributes[c] = nil }
      assign_attributes(attrs) unless attrs.nil?
      assign_attributes(kw) unless kw.empty?
    end

    def load_row(row)
      bools = self.class.boolean_columns
      row.each do |k, v|
        next unless k.is_a?(String)
        @attributes[k] = bools.include?(k) && !v.nil? ? Record.truthy?(v) : v
      end
      @persisted = true
      @changed = []
    end

    def assign_attributes(attrs)
      pairs = attrs.is_a?(Params) ? attrs.to_h : attrs
      pairs.each do |k, v|
        key = k.to_s
        setter = (key + "=").to_sym
        # A model's own writer (`password=`, a virtual attribute) wins.
        if !@attributes.key?(key) && respond_to?(setter) && !key.end_with?("_confirmation")
          send(setter, v)
        else
          write_attribute(key, v)
        end
      end
      self
    end
    alias attributes= assign_attributes

    def read_attribute(name)
      @attributes[name.to_s]
    end
    alias [] read_attribute

    def write_attribute(name, value)
      n = name.to_s
      @changed << n unless @changed.include?(n)
      @attributes[n] = value
    end
    alias []= write_attribute

    def attributes;     @attributes; end
    def id;             @attributes["id"]; end
    def to_param;       id.to_s; end
    def errors;         @errors; end
    def persisted?;     @persisted && !@destroyed; end
    def new_record?;    !@persisted; end
    def destroyed?;     @destroyed; end
    def changed?;       !@changed.empty?; end
    def changed;        @changed; end
    def has_attribute?(n); @attributes.key?(n.to_s); end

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
      @errors.empty?
    end

    def invalid?; !valid?; end

    def save(validate: true)
      return false if validate && !valid?
      creating = new_record?
      run_callbacks("before_save")
      run_callbacks(creating ? "before_create" : "before_update")
      now = Time.now.utc.strftime("%Y-%m-%d %H:%M:%S")
      cols = self.class.column_names
      write_attribute("updated_at", now) if cols.include?("updated_at")
      write_attribute("created_at", now) if creating && cols.include?("created_at") && @attributes["created_at"].nil?
      if creating
        names = cols.select { |c| c != "id" && @changed.include?(c) }
        if names.empty?
          DB.execute("INSERT INTO " + DB.quote_name(self.class.table_name) + " DEFAULT VALUES")
        else
          DB.execute("INSERT INTO " + DB.quote_name(self.class.table_name) + " (" + names.map { |c| DB.quote_name(c) }.join(", ") +
                     ") VALUES (" + names.map { "?" }.join(", ") + ")", names.map { |c| Record.to_db(@attributes[c]) })
        end
        new_id = DB.synchronize { DB.conn.last_insert_row_id }
        reloaded = DB.execute("SELECT * FROM " + DB.quote_name(self.class.table_name) + " WHERE id = ?", [new_id])
        load_row(reloaded[0]) unless reloaded.empty?
        @persisted = true
      else
        names = cols.select { |c| c != "id" && @changed.include?(c) }
        unless names.empty?
          DB.execute("UPDATE " + DB.quote_name(self.class.table_name) + " SET " + names.map { |c| DB.quote_name(c) + " = ?" }.join(", ") +
                     " WHERE id = ?", names.map { |c| Record.to_db(@attributes[c]) } + [id])
        end
      end
      @changed = []
      run_callbacks(creating ? "after_create" : "after_update")
      run_callbacks("after_save")
      true
    rescue SQLite3::ConstraintException => e
      @errors.add("base", e.message)
      false
    end

    def save!
      raise RecordInvalid.new(self) unless save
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

    def destroy
      run_callbacks("before_destroy")
      ASSOCIATIONS.each do |a|
        next unless a.owner == self.class.name.to_s && a.kind == "has_many_dependent"
        association(a).each(&:destroy)
      end
      DB.execute("DELETE FROM " + DB.quote_name(self.class.table_name) + " WHERE id = ?", [id])
      @destroyed = true
      run_callbacks("after_destroy")
      self
    end

    def reload
      fresh = DB.execute("SELECT * FROM " + DB.quote_name(self.class.table_name) + " WHERE id = ?", [id])
      raise RecordNotFound, "Couldn't find #{self.class.name} with 'id'=#{id}" if fresh.empty?
      load_row(fresh[0])
      self
    end

    def as_json(only: nil, except: nil)
      h = {}
      @attributes.each do |k, v|
        next if only && !only.map(&:to_s).include?(k)
        next if except && except.map(&:to_s).include?(k)
        next if k.end_with?("_digest")
        h[k] = v
      end
      h
    end

    def to_json(*_a)
      JSON.generate(as_json)
    end

    def inspect
      "#<#{self.class.name} " + @attributes.map { |k, v| "#{k}: #{v.inspect}" }.join(", ") + ">"
    end

    # ---- internals ---------------------------------------------------------------

    def association(a)
      klass = Object.const_get(a.class_name)
      case a.kind
      when "belongs_to"
        fk = @attributes[a.foreign_key]
        fk.nil? ? nil : klass.find_by(id: fk)
      when "has_one"
        klass.where(a.foreign_key => id).first
      else
        klass.where(a.foreign_key => id)
      end
    end

    def run_callbacks(kind)
      chain = Record.chain(self.class)
      RECORD_CALLBACKS.each do |cb|
        send(cb[2]) if cb[1] == kind && chain.include?(cb[0])
      end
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
        @errors.add(v.attr, msg || "is not a number") unless ok
      when "inclusion"
        list = v.opts[:in]
        @errors.add(v.attr, msg || "is not included in the list") unless list.map(&:to_s).include?(value.to_s)
      when "uniqueness"
        rel = self.class.where(v.attr => value)
        rel = rel.not(id: id) if persisted?
        @errors.add(v.attr, msg || "has already been taken") if !value.nil? && rel.exists?
      when "confirmation"
        conf = @attributes[v.attr + "_confirmation"]
        @errors.add(v.attr + "_confirmation", "doesn't match " + Record.humanize(v.attr)) if !conf.nil? && conf != value
      when "method"
        send(v.attr.to_sym)
      end
    end

    def self.association_for(klass, n)
      chain = chain(klass)
      ASSOCIATIONS.find { |a| a.name == n && chain.include?(a.owner) }
    end

    def self.chain(klass)
      out = []
      c = klass
      while c
        out << c.name.to_s
        c = c.superclass
      end
      out
    end

    def self.to_db(v)
      if v == true then 1
      elsif v == false then 0
      elsif v.is_a?(Symbol) then v.to_s
      else v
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

  # ---- migrations ----------------------------------------------------------------

  class TableBuilder
    attr_reader :columns

    def initialize
      @columns = ["\"id\" INTEGER PRIMARY KEY AUTOINCREMENT"]
      @indexes = []
    end

    def column(name, type, null: true, default: nil, unique: false)
      sql = DB.quote_name(name) + " " + TableBuilder.sql_type(type)
      sql += " NOT NULL" unless null
      sql += " UNIQUE" if unique
      sql += " DEFAULT " + TableBuilder.literal(default) unless default.nil?
      @columns << sql
    end

    def string(n, **o);   column(n, :string, **o); end
    def text(n, **o);     column(n, :text, **o); end
    def integer(n, **o);  column(n, :integer, **o); end
    def float(n, **o);    column(n, :float, **o); end
    def boolean(n, **o);  column(n, :boolean, **o); end
    def datetime(n, **o); column(n, :datetime, **o); end

    def references(n, null: false, foreign_key: true)
      col = n.to_s + "_id"
      sql = DB.quote_name(col) + " INTEGER"
      sql += " NOT NULL" unless null
      sql += " REFERENCES " + DB.quote_name(Inflect.pluralize(n.to_s)) + "(\"id\") ON DELETE CASCADE" if foreign_key
      @columns << sql
    end
    alias belongs_to references

    def timestamps
      @columns << "\"created_at\" TEXT"
      @columns << "\"updated_at\" TEXT"
    end

    def self.sql_type(t)
      case t.to_s
      when "boolean" then "BOOLEAN"
      when "integer", "references" then "INTEGER"
      when "float", "decimal" then "REAL"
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

  class Migration
    attr_reader :version, :name

    def initialize(version, name, block)
      @version = version
      @name = name
      @block = block
    end

    def run
      instance_eval(&@block)
    end

    def create_table(name, &block)
      t = TableBuilder.new
      block.call(t)
      DB.execute("CREATE TABLE IF NOT EXISTS " + DB.quote_name(name) + " (" + t.columns.join(", ") + ")")
      COLUMN_CACHE.delete(name.to_s)
      BOOL_CACHE.delete(name.to_s)
    end

    def drop_table(name)
      DB.execute("DROP TABLE IF EXISTS " + DB.quote_name(name))
      COLUMN_CACHE.delete(name.to_s)
      BOOL_CACHE.delete(name.to_s)
    end

    def add_column(table, name, type, null: true, default: nil)
      t = TableBuilder.new
      t.column(name, type, null: null, default: default)
      DB.execute("ALTER TABLE " + DB.quote_name(table) + " ADD COLUMN " + t.columns.last)
      COLUMN_CACHE.delete(table.to_s)
      BOOL_CACHE.delete(table.to_s)
    end

    def remove_column(table, name)
      DB.execute("ALTER TABLE " + DB.quote_name(table) + " DROP COLUMN " + DB.quote_name(name))
      COLUMN_CACHE.delete(table.to_s)
      BOOL_CACHE.delete(table.to_s)
    end

    def add_index(table, cols, unique: false)
      list = cols.is_a?(Array) ? cols.map(&:to_s) : [cols.to_s]
      iname = "index_#{table}_on_#{list.join("_and_")}"
      DB.execute("CREATE " + (unique ? "UNIQUE " : "") + "INDEX IF NOT EXISTS " + DB.quote_name(iname) +
                 " ON " + DB.quote_name(table) + " (" + list.map { |c| DB.quote_name(c) }.join(", ") + ")")
    end

    def execute(sql)
      DB.execute(sql)
    end
  end

  MIGRATIONS = []

  # Facet.migration 20261222_0001, "create posts" do
  #   create_table :posts do |t| t.string :title, null: false; t.timestamps end
  # end
  def self.migration(version, name, &block)
    MIGRATIONS << Migration.new(version.to_i, name.to_s, block)
  end

  def self.migrate!
    DB.execute("CREATE TABLE IF NOT EXISTS schema_migrations (version INTEGER PRIMARY KEY)")
    done = DB.execute("SELECT version FROM schema_migrations").map { |r| r["version"].to_i }
    ran = 0
    seen = {}
    MIGRATIONS.each do |m|
      raise BootError, "two migrations share version #{m.version} (#{seen[m.version]} and #{m.name})" if seen.key?(m.version)
      seen[m.version] = m.name
    end
    MIGRATIONS.sort_by(&:version).each do |m|
      next if done.include?(m.version)
      DB.transaction do
        m.run
        DB.conn.execute("INSERT INTO schema_migrations (version) VALUES (?)", [m.version])
      end
      Facet.log("migrated #{m.version} #{m.name}")
      ran += 1
    end
    COLUMN_CACHE.clear
    BOOL_CACHE.clear
    ran
  end

  def self.boot_database(migrate)
    return 0 if MIGRATIONS.empty? || !migrate
    migrate!
  end

  def self.before_fork
    DB.disconnect!
  end
end
