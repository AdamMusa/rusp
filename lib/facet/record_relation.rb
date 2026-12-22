# Facet::Relation -- a lazily built, chainable, immutable query.
#
#   Post.where(status: :published).where.not(author_id: nil)
#       .where(created_at: from..to).or(Post.where(pinned: true))
#       .joins(:author).includes(:tags).order(created_at: :desc).page(2).per(20)
#
# Every builder returns a new Relation; nothing runs until the records are
# needed (each/to_a/first/count/...).
module Facet
  class Relation
    include Enumerable

    # @rbs @loaded: Array[Facet::Record]?

    def initialize(klass)
      @klass = klass
      @wheres = [""]
      @wheres.clear
      @binds = []
      @order = ""
      @limit = -1
      @offset = -1
      @loaded = nil
      @eq_defaults = nil
      @joins = [""]
      @joins.clear
      @select = ""
      @distinct = false
      @group = ""
      @havings = [""]
      @havings.clear
      @having_binds = []
      @includes = [""]
      @includes.clear
      @page = 0
      @per = 0
      @rank = ""
      @total = -1
      @assoc = nil
      @owner = nil
      @shared = false
    end

    def klass;      @klass; end
    def model_name; @klass.name.to_s; end
    def binds;      @binds; end
    def wheres;     @wheres; end

    # ---- building ------------------------------------------------------------------

    # where(title: "x") / where("views > ?", 10) / where(id: [1, 2]) /
    # where(created_at: a..b) / where(author_id: Author.where(x).select(:id)) /
    # where(authors: { name: "Ann" }) (a joined table) / where.not(...)
    def where(cond = nil, *binds, **kw)
      r = spawn
      if cond.is_a?(String)
        r.add_where("(" + cond + ")", binds)
      elsif cond.is_a?(Hash)
        cond.each { |k, v| r.add_hash_cond(k.to_s, v, false) }
      end
      kw.each { |k, v| r.add_hash_cond(k.to_s, v, false) }
      r
    end

    # where.not(title: nil) / where.not(id: [1, 2]) / where.not(views: 0..9)
    def not(cond = nil, *binds, **kw)
      r = spawn
      if cond.is_a?(String)
        r.add_where("NOT (" + cond + ")", binds)
      elsif cond.is_a?(Hash)
        cond.each { |k, v| r.add_hash_cond(k.to_s, v, true) }
      end
      kw.each { |k, v| r.add_hash_cond(k.to_s, v, true) }
      r
    end

    # Replaces earlier conditions on the same columns.
    def rewhere(**kw)
      r = spawn
      kw.each_key do |k|
        q = r.qcol(k.to_s)
        r.drop_wheres_on(q)
      end
      r.where(**kw)
    end

    # Post.where(a: 1).or(Post.where(b: 2))  ->  WHERE (a = 1) OR (b = 2)
    def or(other)
      r = spawn
      left = @wheres.empty? ? "1=1" : @wheres.join(" AND ")
      right = other.wheres.empty? ? "1=1" : other.wheres.join(" AND ")
      b = @binds + other.binds
      r.replace_wheres(["((" + left + ") OR (" + right + "))"], b)
      r
    end

    def none
      r = spawn
      r.add_where("1=0", [])
      r
    end

    # order(:title) / order(created_at: :desc) / order("LOWER(title)") -- appends
    def order(spec = nil, **kw)
      r = spawn
      parts = []
      parts << @order unless @order.empty?
      parts << spec.to_s if spec.is_a?(String)
      parts << qcol(spec.to_s) + " ASC" if spec.is_a?(Symbol)
      kw.each { |k, v| parts << qcol(k.to_s) + (v.to_s.downcase == "desc" ? " DESC" : " ASC") }
      r.set_order(parts.join(", "))
      r
    end

    # Replaces the ordering.
    def reorder(spec = nil, **kw)
      r = spawn
      r.set_order("")
      r.order(spec, **kw)
    end

    def unordered
      r = spawn
      r.set_order("")
      r
    end

    def limit(n);  r = spawn; r.set_limit(n.nil? ? -1 : n.to_i); r; end
    def offset(n); r = spawn; r.set_offset(n.nil? ? -1 : n.to_i); r; end

    # select(:id, :title) / select("COUNT(*) AS n") / select { |b| ... } (loads, then filters)
    def select(*cols, &blk)
      return to_a.select(&blk) if blk
      r = spawn
      parts = []
      parts << @select unless @select.empty?
      cols.each { |c| parts << (c.is_a?(Symbol) ? qcol(c.to_s) : c.to_s) }
      r.set_select(parts.join(", "))
      r
    end

    def distinct(on = true)
      r = spawn
      r.set_distinct(on ? true : false)
      r
    end

    # Post.group(:status).count  ->  { "draft" => 2, "published" => 5 }
    def group(*cols)
      r = spawn
      exprs = [""]
      exprs.clear
      names = [""]
      names.clear
      cols.each do |c|
        if c.is_a?(Symbol)
          exprs << qcol(c.to_s)
          names << c.to_s
        else
          exprs << c.to_s
          names << c.to_s
        end
      end
      r.set_group(exprs.join(", "))
      GroupedRelation.new(r, exprs, names)
    end

    def having(cond, *binds)
      r = spawn
      r.add_having("(" + cond.to_s + ")", binds)
      r
    end

    # ---- loading ------------------------------------------------------------------

    #: () -> Array[Facet::Record]
    def to_a
      l = @loaded
      return l if l
      out = @klass.load_records(to_sql(select_clause), query_binds)
      Record.preload(out, @includes) unless @includes.empty?
      @loaded = out
      out
    end
    alias load to_a
    alias records to_a

    def loaded?
      !@loaded.nil?
    end

    def reset
      @loaded = nil
      @total = -1
      self
    end

    # (yield, not &block: the block's parameter keeps the records' type,
    # so calls on it in a template dispatch over the models only)
    def each
      to_a.each { |r| yield r }
      self
    end

    #: () -> Facet::Record?
    def first
      l = @loaded
      return l.first if l
      r = @order.empty? ? order(id: :asc) : self
      r.limit(1).to_a.first
    end

    def first!
      rec = first
      raise RecordNotFound, "Couldn't find #{model_name}" if rec.nil?
      rec
    end

    #: () -> Facet::Record?
    def take
      l = @loaded
      return l.first if l
      limit(1).to_a.first
    end

    #: () -> Facet::Record?
    def last
      l = @loaded
      return l.last if l
      r = @order.empty? ? order(id: :desc) : reverse_order
      r.limit(1).to_a.first
    end

    #: (untyped) -> Facet::Record
    def find(id)
      rec = where(id: id.to_i).first
      raise RecordNotFound, "Couldn't find #{model_name} with 'id'=#{id}" if rec.nil?
      rec
    end

    def find_by(**kw)
      where(**kw).first
    end

    def find_by!(**kw)
      rec = find_by(**kw)
      raise RecordNotFound, "Couldn't find #{model_name}" if rec.nil?
      rec
    end

    # ---- calculations --------------------------------------------------------------

    def count(col = nil, &blk)
      return to_a.count(&blk) if blk
      expr = "*"
      if !col.nil?
        expr = (@distinct ? "DISTINCT " : "") + (col.is_a?(Symbol) ? qcol(col.to_s) : col.to_s)
      elsif @distinct
        expr = "DISTINCT " + (@select.empty? ? qcol("id") : @select)
      end
      v = if @limit >= 0 || @offset >= 0 || @page > 0
            inner = to_sql(@distinct ? "DISTINCT " + (@select.empty? ? qcol("id") : @select) : "1", false)
            DB.value("SELECT COUNT(*) AS n FROM (" + inner + ")", query_binds)
          else
            DB.value(to_sql("COUNT(" + expr + ") AS n", false, false), query_binds)
          end
      v.to_i
    end

    # The loaded size when loaded (an eager-loaded association), else COUNT.
    def size
      l = @loaded
      return l.size if l
      count
    end

    def length
      to_a.size
    end

    def exists?(id = nil, **kw)
      return where(id: id).exists? unless id.nil?
      return where(**kw).exists? unless kw.empty?
      l = @loaded
      return !l.empty? if l
      !DB.value(to_sql("1 AS one", true, false, 1), query_binds).nil?
    end

    def empty?;   !exists?; end
    def any?;     exists?; end
    def none?;    !exists?; end
    def many?;    size > 1; end

    def sum(col = nil, &blk)
      return to_a.sum(&blk) if blk
      v = aggregate("SUM", col)
      v.nil? ? 0 : v
    end

    def average(col)
      v = aggregate("AVG", col)
      v.nil? ? nil : v.to_f
    end

    def minimum(col); aggregate("MIN", col); end
    def maximum(col); aggregate("MAX", col); end

    def aggregate(fn, col)
      e = col.is_a?(Symbol) ? qcol(col.to_s) : col.to_s
      e = "DISTINCT " + e if @distinct
      DB.value(to_sql(fn + "(" + e + ") AS v", false, false), query_binds)
    end

    # pluck(:title) -> ["a", "b"];  pluck(:id, :title) -> [[1, "a"], [2, "b"]]
    def pluck(*cols)
      exprs = [""]
      exprs.clear
      cols.each { |c| exprs << (c.is_a?(Symbol) ? qcol(c.to_s) : c.to_s) + " AS __p" + exprs.size.to_s }
      sel = (@distinct ? "DISTINCT " : "") + exprs.join(", ")
      rows = DB.execute(to_sql(sel, true, true, -1, false), query_binds)
      enums = cols.map { |c| c.is_a?(Symbol) ? Record.enum_for(@klass, c.to_s) : nil }
      if cols.size == 1
        e = enums[0]
        rows.map { |row| e ? e.label_for(row["__p0"]) : row["__p0"] }
      else
        rows.map do |row|
          vals = []
          cols.each_index do |i|
            e = enums[i]
            v = row["__p" + i.to_s]
            vals << (e ? e.label_for(v) : v)
          end
          vals
        end
      end
    end

    def pick(*cols)
      limit(1).pluck(*cols).first
    end

    def ids
      pluck(:id)
    end

    # ---- writing ------------------------------------------------------------------

    def delete_all
      DB.execute("DELETE FROM " + @klass.quoted_table + write_where_sql, @binds)
      DB.changes
    end

    # update_all(status: 1) / update_all("views = views + 1")
    def update_all(sets = nil, **kw)
      parts = [""]
      parts.clear
      vals = []
      parts << sets.to_s if sets.is_a?(String)
      if sets.is_a?(Hash)
        sets.each do |k, v|
          parts << DB.quote_name(k.to_s) + " = ?"
          vals << Record.to_db(map_enum(k.to_s, v))
        end
      end
      kw.each do |k, v|
        parts << DB.quote_name(k.to_s) + " = ?"
        vals << Record.to_db(map_enum(k.to_s, v))
      end
      return 0 if parts.empty?
      DB.execute("UPDATE " + @klass.quoted_table + " SET " + parts.join(", ") + write_where_sql, vals + @binds)
      DB.changes
    end

    def destroy_all
      to_a.each(&:destroy)
    end

    def new(attrs = nil, **kw)
      rec = @klass.new
      d = @eq_defaults
      d.each { |pair| rec.write_attribute(pair[0], pair[1]) } if d
      rec.assign_attributes(attrs) unless attrs.nil?
      rec.assign_attributes(kw) unless kw.empty?
      rec
    end
    alias build new

    def create(attrs = nil, **kw)
      rec = new(attrs, **kw)
      rec.save
      added(rec)
      rec
    end

    def create!(attrs = nil, **kw)
      rec = new(attrs, **kw)
      rec.save!
      added(rec)
      rec
    end

    # The block, if any, sets up a record that has to be created:
    #   Book.find_or_create_by(title: "Dune") { |b| b.pages = 412 }
    def find_or_create_by(**kw, &blk)
      rec = where(**kw).first
      return rec if rec
      rec = where(**kw).new
      blk.call(rec) if blk
      rec.save
      rec
    end

    def find_or_create_by!(**kw, &blk)
      rec = where(**kw).first
      return rec if rec
      rec = where(**kw).new
      blk.call(rec) if blk
      rec.save!
      rec
    end

    def find_or_initialize_by(**kw, &blk)
      rec = where(**kw).first
      return rec if rec
      rec = where(**kw).new
      blk.call(rec) if blk
      rec
    end

    # Tries the INSERT first; on a unique-constraint failure, finds.
    def create_or_find_by(**kw, &blk)
      rec = where(**kw).new
      blk.call(rec) if blk
      return rec if rec.save
      found = where(**kw).first
      found.nil? ? rec : found
    end

    # Post.where(slug: "x").first_or_create(title: "X")
    def first_or_create(**kw)
      rec = first
      return rec if rec
      create(**kw)
    end

    def first_or_create!(**kw)
      rec = first
      return rec if rec
      create!(**kw)
    end

    def first_or_initialize(**kw)
      rec = first
      return rec if rec
      new(**kw)
    end

    # ---- batches ------------------------------------------------------------------

    # Yields arrays of up to batch_size records, in id order, one query each.
    def find_in_batches(batch_size: 1000)
      base = reorder(id: :asc).limit(batch_size)
      last_id = 0
      started = false
      loop do
        rel = started ? base.where(qcol("id") + " > ?", last_id) : base
        recs = rel.to_a
        break if recs.empty?
        yield recs
        break if recs.size < batch_size
        last_id = recs.last.id.to_i
        started = true
      end
      nil
    end

    def find_each(batch_size: 1000)
      find_in_batches(batch_size: batch_size) { |recs| recs.each { |r| yield r } }
    end

    # Yields relations of up to `of` records (by id), for update_all/delete_all.
    def in_batches(of: 1000)
      base = reorder(id: :asc).limit(of)
      last_id = 0
      started = false
      loop do
        rel = started ? base.where(qcol("id") + " > ?", last_id) : base
        batch_ids = rel.pluck(:id)
        break if batch_ids.empty?
        yield @klass.unscoped.where(id: batch_ids)
        break if batch_ids.size < of
        last_id = batch_ids.last.to_i
        started = true
      end
      nil
    end

    # ---- pagination (Kaminari / Laravel style) --------------------------------------

    # Post.order(:id).page(params[:page]).per(20)
    def page(n = 1)
      page_at(n)
    end

    def page_at(n)
      r = spawn
      p = n.to_s.to_i
      r.set_page(p < 1 ? 1 : p)
      r.set_per(@per > 0 ? @per : @klass.default_per_page)
      r
    end

    def per(n)
      r = spawn
      v = n.to_s.to_i
      r.set_per(v < 1 ? @klass.default_per_page : v)
      r.set_page(1) if @page == 0
      r
    end

    # Post.paginate(page: params[:page], per_page: 20)
    def paginate(page: 1, per_page: nil)
      r = page_at(page)
      per_page.nil? ? r : r.per(per_page)
    end

    def current_page; @page > 0 ? @page : 1; end
    def limit_value;  @per > 0 ? @per : (@limit >= 0 ? @limit : @klass.default_per_page); end

    # Records matching the query, ignoring the page.
    def total_count
      return @total if @total >= 0
      r = spawn
      r.set_page(0)
      r.set_limit(-1)
      r.set_offset(-1)
      r.set_order("")
      @total = r.count
      @total
    end

    def total_pages
      pp = limit_value
      t = (total_count + pp - 1) / pp
      t < 1 ? 1 : t
    end

    def next_page
      current_page < total_pages ? current_page + 1 : nil
    end

    def prev_page
      current_page > 1 ? current_page - 1 : nil
    end

    def first_page?;   current_page == 1; end
    def last_page?;    current_page >= total_pages; end
    def out_of_range?; current_page > total_pages; end

    # For JSON responses: { "current_page" => 2, "per_page" => 20, "total" => 95, ... }
    def pagination
      { "current_page" => current_page, "per_page" => limit_value, "total" => total_count,
        "total_pages" => total_pages, "next_page" => next_page, "prev_page" => prev_page }
    end

    def as_json(only: nil, except: nil, include: nil)
      to_a.map { |r| r.as_json(only: only, except: except, include: include) }
    end

    def inspect
      "#<#{model_name}::Relation #{to_a.inspect}>"
    end

    def to_sql_string
      to_sql(select_clause)
    end

    # ---- internals ------------------------------------------------------------------

    # A copy to build on. Its condition lists are the parent's until it
    # first changes one (own_arrays): most builders (order, limit,
    # includes, page) never touch them.
    def spawn
      r = Relation.allocate
      r.copy_from(self)
      r
    end

    def copy_from(o)
      @klass = o.klass
      @wheres = o.wheres
      @binds = o.binds
      @order = o.order_sql
      @limit = o.limit_n
      @offset = o.offset_n
      @loaded = nil
      @eq_defaults = o.eq_defaults
      @joins = o.joins_list
      @select = o.select_sql
      @distinct = o.distinct?
      @group = o.group_sql
      @havings = o.havings
      @having_binds = o.having_binds
      @includes = o.includes_list
      @page = o.page_n
      @per = o.per_n
      @rank = o.rank_sql
      @total = -1
      @assoc = nil
      @owner = nil
      @shared = true
    end

    # Copies the lists shared with the relation this one was spawned from,
    # before the first change to any of them.
    def own_arrays
      return unless @shared
      @wheres = @wheres.dup
      @binds = @binds.dup
      @joins = @joins.dup
      @havings = @havings.dup
      @having_binds = @having_binds.dup
      @includes = @includes.dup
      d = @eq_defaults
      @eq_defaults = d.dup if d
      @shared = false
    end

    def order_sql;     @order; end
    def limit_n;       @limit; end
    def offset_n;      @offset; end
    def eq_defaults;   @eq_defaults; end
    def joins_list;    @joins; end
    def select_sql;    @select; end
    def distinct?;     @distinct; end
    def group_sql;     @group; end
    def havings;       @havings; end
    def having_binds;  @having_binds; end
    def includes_list; @includes; end
    def page_n;        @page; end
    def per_n;         @per; end
    def rank_sql;      @rank; end

    def set_order(o);    @order = o; end
    def set_limit(n);    @limit = n; end
    def set_offset(n);   @offset = n; end
    def set_select(s);   @select = s; end
    def set_distinct(d); @distinct = d; end
    def set_group(g);    @group = g; end
    def set_page(n);     @page = n; end
    def set_per(n);      @per = n; end
    def set_rank(s);     @rank = s; end
    def add_join(sql)
      return if @joins.include?(sql)
      own_arrays
      @joins << sql
    end

    def add_include(n)
      return if @includes.include?(n)
      own_arrays
      @includes << n
    end

    def replace_wheres(w, b)
      @wheres = w
      @binds = b
    end

    def drop_wheres_on(q)
      # Conditions whose binds we cannot separate are kept; rewhere is
      # meant for the hash conditions it replaces, which carry one bind.
      keep = [""]
      keep.clear
      kb = []
      bi = 0
      @wheres.each do |w|
        n = w.count("?")
        if w.start_with?(q + " ")
          bi += n
        else
          keep << w
          n.times { kb << @binds[bi]; bi += 1 }
        end
      end
      @wheres = keep
      @binds = kb
    end

    def add_where(sql, binds)
      own_arrays
      @wheres << sql
      binds.each { |b| @binds << Record.to_db(b) }
    end

    def add_having(sql, binds)
      own_arrays
      @havings << sql
      binds.each { |b| @having_binds << Record.to_db(b) }
    end

    def add_eq_default(col, v)
      own_arrays
      d = @eq_defaults
      if d.nil?
        d = []
        @eq_defaults = d
      end
      d << [col, v]
    end

    # A column name as SQL, qualified by its table: "posts"."title".
    def qcol(c)
      i = c.index(".")
      return DB.quote_name(c[0, i].to_s) + "." + DB.quote_name(c[(i + 1)..].to_s) if i
      @klass.quoted_table + "." + DB.quote_name(c)
    end

    def map_enum(col, v)
      return v if ENUMS.empty? || col.include?(".")
      e = Record.enum_for(@klass, col)
      return v if e.nil?
      v.is_a?(Array) ? v.map { |x| e.value_for(x) } : e.value_for(v)
    end

    def add_hash_cond(col, v, negate)
      if v.is_a?(Hash)
        # where(authors: { name: "Ann" }): a joined table, by association or table name.
        table = Record.table_for_reference(@klass, col)
        v.each { |k, x| add_cond(DB.quote_name(table) + "." + DB.quote_name(k.to_s), x, negate, "") }
        return
      end
      add_cond(qcol(col), map_enum(col, v), negate, col.include?(".") ? "" : col)
    end

    def add_cond(c, v, negate, plain)
      own_arrays
      if v.nil?
        @wheres << c + (negate ? " IS NOT NULL" : " IS NULL")
        add_eq_default(plain, nil) if !negate && !plain.empty?
      elsif v.is_a?(Array)
        if v.empty?
          @wheres << (negate ? "1=1" : "1=0")
        else
          @wheres << c + (negate ? " NOT IN (" : " IN (") + v.map { "?" }.join(", ") + ")"
          v.each { |x| @binds << Record.to_db(x) }
        end
      elsif v.is_a?(Range)
        lo = v.begin
        hi = v.end
        parts = [""]
        parts.clear
        unless lo.nil?
          parts << c + " >= ?"
          @binds << Record.to_db(lo)
        end
        unless hi.nil?
          parts << c + (v.exclude_end? ? " < ?" : " <= ?")
          @binds << Record.to_db(hi)
        end
        sql = parts.empty? ? "1=1" : parts.join(" AND ")
        @wheres << (negate ? "NOT (" + sql + ")" : sql)
      elsif v.is_a?(Relation)
        sub = v.subquery_sql
        @wheres << c + (negate ? " NOT IN (" : " IN (") + sub + ")"
        v.query_binds.each { |x| @binds << x }
      else
        @wheres << c + (negate ? " <> ?" : " = ?")
        @binds << Record.to_db(v)
        add_eq_default(plain, v) if !negate && !plain.empty?
      end
    end

    def subquery_sql
      to_sql(@select.empty? ? qcol("id") : @select)
    end

    def query_binds
      @having_binds.empty? ? @binds : @binds + @having_binds
    end

    def reverse_order
      r = spawn
      flipped = @order.split(",").map do |part|
        p = part.strip
        if p.end_with?(" DESC") then p[0, p.length - 5].to_s + " ASC"
        elsif p.end_with?(" ASC") then p[0, p.length - 4].to_s + " DESC"
        else p + " DESC"
        end
      end
      r.set_order(flipped.join(", "))
      r
    end

    def where_sql
      @wheres.empty? ? "" : " WHERE " + @wheres.join(" AND ")
    end

    # DELETE/UPDATE cannot join in SQLite: go through the ids.
    def write_where_sql
      return where_sql if @joins.empty?
      " WHERE " + @klass.quoted_table + ".\"id\" IN (" + to_sql(qcol("id"), false, false) + ")"
    end

    def select_clause
      s = @select
      if s.empty?
        s = @joins.empty? ? "*" : @klass.quoted_table + ".*"
      end
      @distinct ? "DISTINCT " + s : s
    end

    def to_sql(select, with_order = true, with_limit = true, force_limit = -1, with_group = true)
      sql = +"SELECT "
      sql << select << " FROM " << @klass.quoted_table
      @joins.each { |j| sql << " " << j }
      unless @wheres.empty?
        sql << " WHERE "
        i = 0
        @wheres.each do |w|
          sql << " AND " if i > 0
          sql << w
          i += 1
        end
      end
      if with_group || !@group.empty?
        sql << " GROUP BY " << @group unless @group.empty?
        sql << " HAVING " << @havings.join(" AND ") unless @havings.empty?
      end
      if with_order
        o = @order.empty? ? @rank : @order
        sql << " ORDER BY " << o unless o.empty?
      end
      if force_limit >= 0
        sql << " LIMIT " << force_limit.to_s
      elsif with_limit
        if @page > 0
          sql << " LIMIT " << @per.to_s << " OFFSET " << ((@page - 1) * @per).to_s
        else
          sql << " LIMIT " << @limit.to_s if @limit >= 0
          sql << " LIMIT -1" if @limit < 0 && @offset >= 0
          sql << " OFFSET " << @offset.to_s if @offset >= 0
        end
      end
      sql
    end
  end

  # What Relation#group returns: calculations come back as a Hash keyed by
  # the group value(s).
  #
  #   Post.group(:status).count                 # { "draft" => 2, "published" => 5 }
  #   Book.group(:author_id).sum(:pages)        # { 1 => 840, 2 => 312 }
  #   Post.joins(:comments).group("posts.id").having("COUNT(*) > ?", 2).count
  class GroupedRelation
    def initialize(rel, exprs, names)
      @rel = rel
      @exprs = exprs
      @names = names
    end

    def relation; @rel; end

    def where(cond = nil, *binds, **kw)
      GroupedRelation.new(@rel.where(cond, *binds, **kw), @exprs, @names)
    end

    def having(cond, *binds)
      GroupedRelation.new(@rel.having(cond, *binds), @exprs, @names)
    end

    def order(spec = nil, **kw)
      GroupedRelation.new(@rel.order(spec, **kw), @exprs, @names)
    end

    def limit(n)
      GroupedRelation.new(@rel.limit(n), @exprs, @names)
    end

    def count(col = nil)
      calc("COUNT", col.nil? ? "*" : @rel.qcol(col.to_s))
    end

    def sum(col);     calc("SUM", @rel.qcol(col.to_s)); end
    def average(col); calc("AVG", @rel.qcol(col.to_s)); end
    def minimum(col); calc("MIN", @rel.qcol(col.to_s)); end
    def maximum(col); calc("MAX", @rel.qcol(col.to_s)); end

    # The grouped rows as records (with whatever select() chose).
    def to_a
      @rel.to_a
    end

    def each(&block)
      to_a.each(&block)
    end

    def calc(fn, expr)
      parts = [""]
      parts.clear
      @exprs.each { |e| parts << e + " AS __g" + parts.size.to_s }
      sel = parts.join(", ") + ", " + fn + "(" + expr + ") AS __v"
      rows = DB.execute(@rel.to_sql(sel), @rel.query_binds)
      enums = @names.map { |n| Record.enum_for(@rel.klass, n) }
      out = {}
      rows.each do |row|
        if @exprs.size == 1
          e = enums[0]
          k = row["__g0"]
          out[e ? e.label_for(k) : k] = row["__v"]
        else
          key = []
          @exprs.each_index do |i|
            e = enums[i]
            k = row["__g" + i.to_s]
            key << (e ? e.label_for(k) : k)
          end
          out[key] = row["__v"]
        end
      end
      out
    end
  end
end
