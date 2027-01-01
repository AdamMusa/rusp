# Rusp::Relation -- a lazily built, chainable, immutable query
# (ActiveRecord::Relation).
#
#   Post.where(status: :published).where.not(author_id: nil)
#       .where(created_at: from..to).or(Post.where(pinned: true))
#       .joins(:author).includes(:tags).order(created_at: :desc).page(2).per(20)
#
# Every builder returns a new Relation; nothing runs until the records are
# needed (each/to_a/first/count/...).
#
# The class is defined as ActiveRecord::Relation (the name its inspect, a
# NoMethodError's message and `rel.class.name` show); Rusp::Relation is the
# same class.
module ActiveRecord
  class Relation
  end
end

module Rusp
  Relation = ::ActiveRecord::Relation

  # SQL the app vouches for: Arel.sql("LOWER(title)") / Rusp.sql(...).
  # `order` and `pluck` take a plain String only when it is column names
  # (with ASC/DESC/NULLS FIRST|LAST): anything else
  # raises UnknownAttributeReference, so order(params[:sort]) cannot inject
  # SQL (on MySQL a whole second statement).
  class SqlFragment
    attr_reader :sql #: String

    #: (String) -> void
    def initialize(sql)
      @sql = sql
    end

    def to_s
      @sql
    end
  end

  def self.sql(s)
    SqlFragment.new(s.to_s)
  end

  module Arel
    def self.sql(s, *_binds)
      SqlFragment.new(s.to_s)
    end

    def self.star
      "*"
    end
  end

  # The rarely used parts of a relation.
  class RelationMore
    attr_accessor :none, :flags, :prefix, :from, :pre_binds, :annotation, :create_with, :lock_sql,
                  :eager, :preloads, :refs

    # (eager_load's and preload's paths and the tables references() named:
    # never changed in place, replaced by a new list)
    EMPTY = [""].first(0)

    def initialize
      @eager = EMPTY
      @preloads = EMPTY
      @refs = EMPTY
      @none = false
      @flags = 0
      @prefix = ""
      @from = ""
      @pre_binds = []
      @annotation = ""
      @create_with = nil
      @lock_sql = ""
    end

    def copy(o)
      @eager = o.eager
      @preloads = o.preloads
      @refs = o.refs
      @none = o.none
      @flags = o.flags
      @prefix = o.prefix
      @from = o.from
      @pre_binds = o.pre_binds
      @annotation = o.annotation
      @create_with = o.create_with
      @lock_sql = o.lock_sql
    end
  end

  class Relation
    # First in the class body, before any of its statements run, so a
    # relation has this inspect from the moment one can exist (defined
    # later, every relation would carry the order its variables were set
    # in, for the default inspect, the whole run).
    #
    # #<ActiveRecord::Relation [#<Post id: 1, ...>, ...]>: at most ten
    # records and "..." past them. A relation not loaded reads
    # eleven (one LIMIT query, annotated "loading for inspect") and stays
    # not loaded; an association's is a CollectionProxy.
    def inspect
      l = @loaded
      if l.nil?
        n = @limit
        r = limit(n < 0 || n > 11 ? 11 : n)
        r.set_annotation(annotation + " /* loading for inspect */")
        l = r.to_a
      end
      out = @owner.nil? ? +"#<ActiveRecord::Relation [" : +"#<ActiveRecord::Associations::CollectionProxy ["
      i = 0
      while i < l.size && i < 10
        out << ", " if i > 0
        out << l[i].inspect
        i += 1
      end
      out << ", ..." if l.size > 10
      out << "]>"
    end

    include Enumerable

    # @rbs @loaded: Array[Rusp::Record]?
    # @rbs @limit: Integer
    # @rbs @offset: Integer

    # The empty lists a new relation starts with, shared (never changed:
    # a relation copies a list before its first change, own_arrays).
    NO_STRS = [""].first(0)
    NO_VALS = []

    # Which of a relation's lists are still shared (own_arrays).
    SHARE_WHERE = 1    # wheres, binds, eq_defaults
    SHARE_JOINS = 2
    SHARE_HAVING = 4   # havings, having_binds
    SHARE_INCLUDES = 8
    SHARE_ALL = 15

    #: (singleton(Rusp::Record)) -> void
    def initialize(klass)
      @klass = klass
      @wheres = NO_STRS
      @binds = NO_VALS
      @order = ""
      @limit = -1
      @offset = -1
      @loaded = nil
      @eq_defaults = nil
      @joins = NO_STRS
      @select = ""
      @distinct = false
      @group = ""
      @havings = NO_STRS
      @having_binds = NO_VALS
      @includes = NO_STRS
      @page = 0
      @per = 0
      @rank = ""
      @total = -1
      @assoc = nil
      @owner = nil
      @shared = SHARE_ALL
      @more = nil
      @memo = nil
    end

    FLAG_READONLY = 1
    FLAG_STRICT = 2

    def klass;      @klass; end
    def model;      @klass; end
    def model_name; @klass.name.to_s; end
    def binds;      @binds; end
    def wheres;     @wheres; end
    def table_name; @klass.table_name; end

    # ---- building ------------------------------------------------------------------

    # where(title: "x") / where("views > ?", 10) / where("a = :a", a: 1) /
    # where(["views > ?", 10]) / where(id: [1, 2]) / where(created_at: a..b) /
    # where(author: author) (an association) / where(author_id: Author.where(x).select(:id)) /
    # where(authors: { name: "Ann" }) (a joined table) / where.not(...) / where.missing(:x)
    def where(cond = nil, *binds, **kw)
      r = spawn
      r.where!(cond, binds, kw)
      r
    end

    # The conditions of a where call, added to this relation.
    def where!(cond, binds, kw)
      if cond.is_a?(String)
        if !kw.empty? && binds.empty?
          sql_b = Record.named_binds(cond, kw)
          add_where("(" + sql_b[0].to_s + ")", sql_b[1])
        else
          sql_b = Record.expand_binds(cond, binds)
          add_where("(" + sql_b[0].to_s + ")", sql_b[1])
        end
        return self
      elsif cond.is_a?(Array)
        unless cond.empty?
          rest = cond[1..].to_a
          if rest.size == 1 && rest[0].is_a?(Hash)
            sql_b = Record.named_binds(cond[0].to_s, rest[0])
          else
            sql_b = Record.expand_binds(cond[0].to_s, rest)
          end
          add_where("(" + sql_b[0].to_s + ")", sql_b[1])
        end
        return self
      elsif cond.is_a?(Hash)
        cond.each { |k, v| add_hash_cond(k.to_s, v, false) }
      elsif cond.is_a?(Relation)
        merge_wheres(cond)
      end
      kw.each { |k, v| add_hash_cond(k.to_s, v, false) }
      self
    end

    # where.not(title: nil) -> IS NOT NULL, where.not(id: [1, 2]) -> NOT IN,
    # where.not(published: true) -> != TRUE; several conditions (a: 1, b: 2)
    # -> NOT (a = 1 AND b = 2); a String -> NOT (its SQL).
    def not(cond = nil, *binds, **kw)
      tmp = Relation.new(@klass)
      tmp.where!(cond, binds, kw)
      r = spawn
      return r if tmp.wheres.empty?
      if tmp.wheres.size == 1 && binds.empty?
        h = cond.is_a?(Hash) ? cond : kw
        if (cond.nil? || cond.is_a?(Hash)) && (cond.is_a?(Hash) ? kw.empty? : true) && h.size == 1
          k = h.keys[0].to_s
          v = h.values[0]
          unless v.is_a?(Hash)
            r.add_hash_cond(k, v, true)
            return r
          end
        end
        w = tmp.wheres[0]
        r.add_where(cond.is_a?(String) || cond.is_a?(Array) ? "NOT " + w : "NOT (" + w + ")", tmp.binds)
        return r
      end
      r.add_where("NOT (" + tmp.wheres.join(" AND ") + ")", tmp.binds)
      r
    end

    # where.missing(:author): no associated row (LEFT JOIN ... IS NULL).
    def missing(*names)
      r = left_joins(*names)
      names.each do |n|
        a = Record.association_for!(@klass, n.to_s)
        r = r.where(DB.quote_name(a.target.table_name) + ".\"id\" IS NULL")
      end
      r
    end

    # where.associated(:author): an associated row exists (INNER JOIN ... IS NOT NULL).
    def associated(*names)
      r = joins(*names)
      names.each do |n|
        a = Record.association_for!(@klass, n.to_s)
        r = r.where(DB.quote_name(a.target.table_name) + ".\"id\" IS NOT NULL")
      end
      r
    end

    # Replaces earlier conditions on the same columns.
    def rewhere(cond = nil, **kw)
      r = spawn
      h = cond.is_a?(Hash) ? cond : {}
      h.each_key { |k| r.drop_wheres_on(r.qcol(k.to_s)) }
      kw.each_key { |k| r.drop_wheres_on(r.qcol(k.to_s)) }
      r.where!(cond, [], kw)
      r
    end

    # Post.where(a: 1).or(Post.where(b: 2))  ->  WHERE (a = 1 OR b = 2)
    def or(other)
      r = spawn
      left = @wheres.empty? ? "1=1" : @wheres.join(" AND ")
      right = other.wheres.empty? ? "1=1" : other.wheres.join(" AND ")
      b = @binds + other.binds
      r.replace_wheres(["(" + left + " OR " + right + ")"], b)
      r
    end

    # Both relations' conditions.
    def and(other)
      r = spawn
      r.merge_wheres(other)
      r
    end

    # Another relation's conditions, order, joins, includes, limit and
    # offset; its equality conditions replace ours on the same columns.
    def merge(other)
      return self if other.nil?
      return where(other) if other.is_a?(Hash)
      r = spawn
      r.merge_wheres(other)
      other.joins_list.each { |j| r.add_join(j) }
      other.includes_list.each { |i| r.add_include(i) }
      o = other.order_sql
      r.set_order(@order.empty? ? o : @order + ", " + o) unless o.empty?
      r.set_limit(other.limit_n) if other.limit_n >= 0
      r.set_offset(other.offset_n) if other.offset_n >= 0
      r.set_select(other.select_sql) unless other.select_sql.empty?
      r.set_distinct(true) if other.distinct?
      r.add_flags(other.flags)
      r
    end

    def merge_wheres(other)
      ws = other.wheres
      bs = other.binds
      own_arrays
      bi = 0
      ws.each do |w|
        n = w.count("?")
        m = w.match(/\A("[^"]+"\."[^"]+") (=|IN|IS) /)
        drop_wheres_on(m[1].to_s) if m && other.klass == @klass
        @wheres << w
        n.times do
          @binds << bs[bi]
          bi += 1
        end
      end
      nil
    end

    # Post.excluding(post) / .without(a, b): all but those records.
    def excluding(*recs)
      list = recs.flatten
      return spawn if list.empty?
      where.not(id: list.map { |x| x.is_a?(Record) ? x.id : x })
    end
    alias without excluding

    # The opposite of the conditions so far.
    def invert_where
      r = spawn
      return r if @wheres.empty?
      r.replace_wheres(["NOT (" + @wheres.join(" AND ") + ")"], @binds.dup)
      r
    end

    def none
      r = spawn
      r.add_where("1=0", [])
      r.set_none
      r
    end

    def none?(&blk)
      return to_a.none?(&blk) if blk
      !exists?
    end

    # order(:title) / order(created_at: :desc) / order("LOWER(title)") / order(:a, b: :desc) -- appends
    def order(*specs, **kw)
      r = spawn
      parts = [""]
      parts.clear
      parts << @order unless @order.empty?
      specs.each { |spec| order_part(spec, parts) }
      kw.each { |k, v| parts << qcol(k.to_s) + Relation.direction(v) }
      r.set_order(parts.join(", "))
      r
    end

    ORDER_SAFE = /\A\s*(?:"?\w+"?\.){0,2}"?\w+"?(?:\s+(?:asc|desc))?(?:\s+nulls\s+(?:first|last))?\s*\z/i
    PLUCK_SAFE = /\A\s*(?:"?\w+"?\.)?(?:"?\w+"?|\*)\s*\z/

    def order_part(spec, parts)
      if spec.is_a?(String)
        return if spec.empty?
        spec.split(",").each do |piece|
          next if piece.match?(ORDER_SAFE)
          raise UnknownAttributeReference, "Dangerous query method (order) called with non-attribute argument(s): " \
                                           "#{spec[0, 100].inspect}; wrap known-safe SQL in Arel.sql()"
        end
        parts << spec
      elsif spec.is_a?(SqlFragment)
        parts << spec.to_s
      elsif spec.is_a?(Symbol)
        parts << qcol(spec.to_s) + " ASC"
      elsif spec.is_a?(Hash)
        spec.each { |k, v| parts << qcol(k.to_s) + Relation.direction(v) }
      elsif spec.is_a?(Array)
        spec.each { |x| order_part(x, parts) }
      end
    end

    # :desc / "DESC" / "desc nulls last" -> " DESC" ...
    def self.direction(v)
      return " DESC" if v == :desc
      return " ASC" if v == :asc
      s = v.to_s.downcase
      out = s.start_with?("desc") ? " DESC" : " ASC"
      out += " NULLS LAST" if s.include?("nulls last")
      out += " NULLS FIRST" if s.include?("nulls first")
      out
    end

    # Replaces the ordering.
    def reorder(*specs, **kw)
      r = spawn
      r.set_order("")
      r.order(*specs, **kw)
    end

    def unordered
      r = spawn
      r.set_order("")
      r
    end

    # Post.in_order_of(:status, ["published", "draft"]): only those values,
    # in that order (filter: false keeps the others, last).
    def in_order_of(col, values, filter: true)
      c = qcol(Record.resolve_alias(@klass, col.to_s))
      vals = values.map { |v| map_enum(col.to_s, v) }
      r = filter ? where(col.to_s => vals) : spawn
      cases = +"CASE"
      vals.each_with_index { |v, i| cases << " WHEN " << c << " = " << DB.quote(Record.to_db(v)) << " THEN " << i.to_s }
      cases << " ELSE " << vals.size.to_s << " END"
      o = r.order_sql
      r.set_order(o.empty? ? cases + " ASC" : o + ", " + cases + " ASC")
      r
    end

    # (limit and offset keep a site relation's StreamMemo: its SQL stops before them)
    def limit(n);  r = spawn; r.set_limit(n.nil? ? -1 : (n.is_a?(String) ? Integer(n) : n)); r.rusp_memo = @memo; r; end
    def offset(n); r = spawn; r.set_offset(n.nil? ? -1 : (n.is_a?(String) ? Integer(n) : n)); r.rusp_memo = @memo; r; end
    # (a String parsed as an Integer literal, "10" -> 10; an Integer as it is,
    # so a caller's Integer stays a plain one in @limit/@offset -- n.to_i on
    # a value Spinel cannot type would box it, every class's to_i being a
    # candidate)

    # select(:id, :title) / select("COUNT(*) AS n") / select { |b| ... } (loads, then filters)
    def select(*cols, &blk)
      return to_a.select(&blk) if blk
      r = spawn
      parts = [""]
      parts.clear
      parts << @select unless @select.empty?
      cols.each { |c| select_part(c, parts) }
      r.set_select(parts.join(", "))
      r
    end

    def select_part(c, parts)
      if c.is_a?(Symbol)
        n = c.to_s
        a = Record.resolve_alias(@klass, n)
        parts << (a == n ? qcol(n) : qcol(a) + " AS " + DB.quote_name(n))
      elsif c.is_a?(Array)
        c.each { |x| select_part(x, parts) }
      elsif c.is_a?(Hash)
        c.each { |k, v| parts << qcol(k.to_s) + " AS " + DB.quote_name(v.to_s) }
      else
        parts << c.to_s
      end
    end

    # Replaces the selected columns.
    def reselect(*cols)
      r = spawn
      r.set_select("")
      r.select(*cols)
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
      cols.flatten.each do |c|
        if c.is_a?(Symbol)
          exprs << qcol(Record.resolve_alias(@klass, c.to_s))
          names << c.to_s
        else
          exprs << c.to_s
          names << c.to_s
        end
      end
      r.set_group(exprs.join(", "))
      GroupedRelation.new(r, exprs, names)
    end
    alias regroup group

    def having(cond, *binds)
      r = spawn
      sql_b = Record.expand_binds(cond.to_s, binds)
      r.add_having("(" + sql_b[0].to_s + ")", sql_b[1])
      r
    end

    # unscope(:where, :order, :limit, :offset, :select, :group, :having,
    # :joins, :includes, :readonly) / unscope(where: :status)
    def unscope(*parts, **kw)
      r = spawn
      parts.each { |p| r.unscope_part(p.to_s) }
      kw.each do |k, v|
        next unless k.to_s == "where"
        Record.names_of(v).each { |c| r.drop_wheres_on(r.qcol(c)) }
      end
      r
    end

    def unscope_part(p)
      case p
      when "where"
        own_arrays
        @wheres = [""].first(0)
        @binds = []
        @eq_defaults = nil
      when "order" then @order = ""
      when "limit" then @limit = -1
      when "offset" then @offset = -1
      when "select" then @select = ""
      when "group" then @group = ""
      when "having"
        own_arrays
        @havings = [""].first(0)
        @having_binds = []
      when "joins", "left_outer_joins", "left_joins"
        own_arrays
        @joins = [""].first(0)
      when "includes", "preload", "eager_load"
        own_arrays
        @includes = [""].first(0)
      when "readonly" then clear_flag(FLAG_READONLY)
      when "distinct" then @distinct = false
      end
    end

    # Only the given parts: Post.where(a: 1).order(:b).limit(2).only(:where)
    def only(*parts)
      keep = parts.map(&:to_s)
      r = spawn
      %w[where order limit offset select group having joins includes].each { |p| r.unscope_part(p) unless keep.include?(p) }
      r
    end

    # annotate("from the dashboard"): a /* comment */ in the SQL.
    def annotate(*comments)
      r = spawn
      add = comments.map { |c| " /* " + c.to_s.gsub("*/", "* /") + " */" }.join
      r.set_annotation(annotation + add)
      r
    end

    # Records it loads are readonly (save raises Rusp::ReadOnlyRecord).
    def readonly(v = true)
      r = spawn
      if v
        r.add_flags(FLAG_READONLY)
      else
        r.clear_flag(FLAG_READONLY)
      end
      r
    end

    # Records it loads raise Rusp::StrictLoadingViolationError when an
    # association is read lazily (includes it instead).
    def strict_loading(v = true)
      r = spawn
      if v
        r.add_flags(FLAG_STRICT)
      else
        r.clear_flag(FLAG_STRICT)
      end
      r
    end

    # SQLite has no row locks (SELECT ... FOR UPDATE): a write transaction
    # (BEGIN IMMEDIATE, what Rusp.transaction starts) holds the database's
    # write lock, so lock is accepted and changes nothing. On PostgreSQL and
    # MySQL it is SELECT ... FOR UPDATE, or the clause given
    # (lock("FOR SHARE SKIP LOCKED")).
    def lock(v = true)
      r = spawn
      return r if DB.kind == 0 || v == false || v.nil?
      r.more_w.lock_sql = v == true ? " FOR UPDATE" : " " + v.to_s
      r
    end

    # Attributes for records this relation creates (find_or_create_by, new).
    def create_with(attrs)
      r = spawn
      r.set_create_with(attrs)
      r
    end

    # FROM a subquery or another source: Post.from(Post.where(x), :posts) /
    # from("posts AS p").
    def from(src, name = nil)
      r = spawn
      if src.is_a?(Relation)
        alias_name = name.nil? ? @klass.table_name : name.to_s
        r.set_from("(" + src.select_sql_for_sub + ") AS " + DB.quote_name(alias_name), src.query_binds)
      else
        r.set_from(src.to_s + (name.nil? ? "" : " AS " + DB.quote_name(name.to_s)), [])
      end
      r
    end

    # Common table expressions: Post.with(recent: Post.where(...)).from("recent AS posts")
    def with(**ctes)
      with_ctes(ctes, false)
    end

    def with_recursive(**ctes)
      with_ctes(ctes, true)
    end

    def with_ctes(ctes, recursive)
      r = spawn
      parts = [""]
      parts.clear
      bs = []
      ctes.each do |k, v|
        if v.is_a?(Relation)
          parts << DB.quote_name(k.to_s) + " AS (" + v.select_sql_for_sub + ")"
          v.query_binds.each { |b| bs << b }
        elsif v.is_a?(Array)
          subs = v.map do |x|
            if x.is_a?(Relation)
              x.query_binds.each { |b| bs << b }
              x.select_sql_for_sub
            else
              x.to_s
            end
          end
          parts << DB.quote_name(k.to_s) + " AS (" + subs.join(" UNION ALL ") + ")"
        else
          parts << DB.quote_name(k.to_s) + " AS (" + v.to_s + ")"
        end
      end
      r.set_with((recursive ? "WITH RECURSIVE " : "WITH ") + parts.join(", ") + " ", bs)
      r
    end

    def extending(*_mods)
      raise NotSupported, "extending adds methods to a relation at run time, which Spinel cannot compile (write a scope or class method)"
    end

    # references(:authors): an includes of that table's association is
    # loaded with a LEFT OUTER JOIN (as when a where names the table).
    def references(*tables)
      r = spawn
      tables.each { |t| r.add_ref(t.to_s) }
      r
    end

    def eager_paths;   m = @more; m.nil? ? RelationMore::EMPTY : m.eager; end
    def preload_paths; m = @more; m.nil? ? RelationMore::EMPTY : m.preloads; end
    def ref_tables;    m = @more; m.nil? ? RelationMore::EMPTY : m.refs; end

    def add_ref(t)
      return if ref_tables.include?(t)
      m = more_w
      m.refs = m.refs + [t]
    end

    def add_eager(p)
      return if eager_paths.include?(p)
      m = more_w
      m.eager = m.eager + [p]
    end

    def add_preload(p)
      return if preload_paths.include?(p)
      m = more_w
      m.preloads = m.preloads + [p]
    end

    # The associations to load in the records' own query (eager_load's,
    # and an includes' whose table a where or references() names), one per
    # name, as Rails decides between its two strategies.
    def eager_heads
      heads = Record.association_list
      return heads if @includes.empty?
      eg = eager_paths
      refs = ref_tables
      pre = preload_paths
      return heads if eg.empty? && refs.empty?
      @includes.each do |p|
        d = p.index(".")
        h = d ? p[0, d].to_s : p
        a = Record.association_for!(@klass, h)
        next if heads.include?(a) || a.polymorphic || !a.through.to_s.empty? || a.kind == "habtm"
        heads << a if eg.include?(p) || (!pre.include?(p) && refs.include?(a.target.table_name))
      end
      heads
    end

    def optimizer_hints(*_h)
      spawn
    end

    # Post.where(x).scoping { Post.all ... }: queries of the model inside
    # the block start from this relation.
    def scoping(**_o)
      Record.push_scope(self)
      begin
        yield
      ensure
        Record.pop_scope
      end
    end

    # ---- loading ------------------------------------------------------------------

    #: () -> Array[Rusp::Record]
    def to_a
      l = @loaded
      return l if l
      if none_flag
        out = Record.record_list
        @loaded = out
        return out
      end
      heads = @includes.empty? ? Record.association_list : eager_heads
      if !heads.empty?
        out = Record.load_eager(self, heads)
      else
        # (an includes' plain belongs_to comes in the records' own query
        # when nothing can read differently with its table joined: the
        # same records as a second query, in one)
        heads = join_includes unless @includes.empty?
        if heads.empty?
          out = Record.rusp_load_records_of(@klass, build_sql(select_clause), query_binds)
          Record.rusp_preload(out, @includes) unless @includes.empty?
        else
          out = Record.load_joined(self, heads)
        end
      end
      fl = flags
      if fl != 0
        ro = (fl & FLAG_READONLY) != 0
        st = (fl & FLAG_STRICT) != 0
        out.each { |x| x.rusp_flags(ro, st) }
      end
      o = @owner
      a = @assoc
      if o && a
        rusp_loaded_association(out)
      end
      @loaded = out
      out
    end
    alias load to_a
    alias records to_a
    alias load_async to_a

    def loaded?
      !@loaded.nil?
    end

    # The includes this relation loads in its own query (Record.load_joined:
    # one LEFT OUTER JOIN per association, as hand-written SQL would):
    # plain belongs_to associations not named by preload, and only when nothing in the relation
    # could read differently with another table joined (a select list,
    # GROUP BY, joins, FROM, a condition or ordering that names a column
    # without its table). Empty: preload every include, as before.
    #: () -> Array[Rusp::Association]
    def join_includes
      heads = Record.association_list
      return heads unless @select.empty? && !@distinct && @group.empty? && @havings.empty? && @joins.empty?
      m = @more
      return heads unless m.nil? || (m.prefix.empty? && m.from.empty? && m.lock_sql.empty?)
      return heads if @klass.table_info.type_slot >= 0
      return heads unless Relation.qualified_sql?(@order.empty? ? @rank : @order)
      i = 0
      while i < @wheres.size
        return heads unless Relation.qualified_sql?(@wheres[i])
        i += 1
      end
      cols = @klass.table_info.columns
      pre = preload_paths
      @includes.each do |p|
        d = p.index(".")
        h = d ? p[0, d].to_s : p
        next if pre.include?(h)
        a = Record.association_for!(@klass, h)
        heads << a if Record.joinable?(a, cols) && !heads.include?(a)
      end
      heads
    end

    # [offset, limit] of the rows this relation reads (limit -1: all of
    # them; page(n) counts as its offset and per).
    #: () -> Array[Integer]
    def rusp_window
      return [(@page - 1) * @per, @per] if @page > 0
      [@offset < 0 ? 0 : @offset, @limit]
    end

    SQL_WORDS = ["AND", "OR", "NOT", "IN", "IS", "NULL", "BETWEEN", "LIKE", "GLOB", "ESCAPE", "ASC", "DESC",
                 "NULLS", "FIRST", "LAST", "TRUE", "FALSE", "COLLATE", "NOCASE", "BINARY", "RTRIM"].freeze

    # Does this WHERE / ORDER BY fragment name every column with its table
    # ("posts"."title", as the hash forms write them)? Then a joined table
    # cannot make it ambiguous. Literals, numbers, operators, ? and a few
    # keywords may appear; any other word, or a quoted name on its own,
    # answers false.
    #: (String) -> bool
    def self.qualified_sql?(s)
      return true if s.empty?
      k = QUALIFIED[s]
      return k == 1 unless k.nil?
      ok = Relation.scan_qualified(s)
      # (remembered: the same fragments come back on every request; bounded,
      # since a fragment can hold values)
      QUALIFIED[s] = ok ? 1 : 0 if QUALIFIED.size < 1024
      ok
    end

    QUALIFIED = { "" => 1 }

    #: (String) -> bool
    def self.scan_qualified(s)
      n = s.bytesize
      i = 0
      while i < n
        c = s.getbyte(i)
        if c == 34 || c == 96
          j = Relation.past_quoted(s, i, c)
          return false if j + 1 >= n || s.getbyte(j) != 46 || s.getbyte(j + 1) != c
          i = Relation.past_quoted(s, j + 1, c)
        elsif c == 39
          i = Relation.past_quoted(s, i, c)
        elsif (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95
          j = i + 1
          while j < n
            d = s.getbyte(j)
            break unless (d >= 65 && d <= 90) || (d >= 97 && d <= 122) || d == 95 || (d >= 48 && d <= 57)
            j += 1
          end
          return false unless Relation.sql_word?(s, i, j - i)
          i = j
        elsif c >= 48 && c <= 57
          # a number (and any letters glued to it, 1e5 or 0x1f)
          i += 1
          while i < n
            d = s.getbyte(i)
            break unless (d >= 65 && d <= 90) || (d >= 97 && d <= 122) || d == 95 || (d >= 48 && d <= 57) || d == 46
            i += 1
          end
        else
          i += 1
        end
      end
      true
    end

    # Is the word of s at i (len bytes) one of SQL_WORDS, in any case?
    #: (String, Integer, Integer) -> bool
    def self.sql_word?(s, i, len)
      x = 0
      while x < SQL_WORDS.size
        w = SQL_WORDS[x]
        if w.bytesize == len
          k = 0
          k += 1 while k < len && (s.getbyte(i + k) & 0xdf) == w.getbyte(k)
          return true if k == len
        end
        x += 1
      end
      false
    end

    # The index just past the quoted token that opens at i (a doubled
    # quote inside it is part of it); the end of s when it is not closed.
    #: (String, Integer, Integer) -> Integer
    def self.past_quoted(s, i, q)
      n = s.bytesize
      j = i + 1
      while j < n
        if s.getbyte(j) == q
          return j + 1 unless j + 1 < n && s.getbyte(j + 1) == q
          j += 2
        else
          j += 1
        end
      end
      n
    end

    def reset
      @loaded = nil
      @total = -1
      self
    end

    def reload
      reset
      to_a
      self
    end

    # (yield, not &block: the block's parameter keeps the records' type,
    # so calls on it in a template dispatch over the models only)
    def each
      to_a.each { |r| yield r }
      self
    end

    # The first record (by id unless ordered), or nil; first(3) -> an Array.
    def first(n = nil)
      return first_record if n.nil?
      l = @loaded
      return l.first(n.to_i) if l
      r = @order.empty? ? order(id: :asc) : self
      r.limit(n.to_i).to_a
    end

    #: () -> Rusp::Record?
    def first_record
      l = @loaded
      return l.first if l
      r = @order.empty? ? order(id: :asc) : self
      r.limit(1).to_a.first
    end

    # The message of a finder! that found nothing: "Couldn't find Post
    # with [WHERE "posts"."title" = ?]" (the conditions, placeholders kept).
    def not_found_message
      w = @wheres
      return "Couldn't find " + model_name if w.empty?
      "Couldn't find " + model_name + " with [WHERE " + w.join(" AND ") + "]"
    end

    def first!
      rec = first_record
      raise RecordNotFound, not_found_message if rec.nil?
      rec
    end

    # The nth record (0-based) in order, or nil.
    #: (Integer) -> Rusp::Record?
    def nth(i)
      l = @loaded
      return l[i] if l
      r = @order.empty? ? order(id: :asc) : self
      off = @offset >= 0 ? @offset + i : i
      r.offset(off).limit(1).to_a.first
    end

    def second;    nth(1); end
    def third;     nth(2); end
    def fourth;    nth(3); end
    def fifth;     nth(4); end
    def forty_two; nth(41); end

    def second!
      rec = nth(1)
      raise RecordNotFound, not_found_message if rec.nil?
      rec
    end

    #: (Integer) -> Rusp::Record?
    def nth_to_last(i)
      l = @loaded
      return (l.size >= i ? l[l.size - i] : nil) if l
      r = @order.empty? ? order(id: :desc) : reverse_order
      r.offset(i - 1).limit(1).to_a.first
    end

    def second_to_last; nth_to_last(2); end
    def third_to_last;  nth_to_last(3); end

    def take(n = nil)
      return take_record if n.nil?
      l = @loaded
      return l.first(n.to_i) if l
      limit(n.to_i).to_a
    end

    #: () -> Rusp::Record?
    def take_record
      l = @loaded
      return l.first if l
      limit(1).to_a.first
    end

    def take!
      rec = take_record
      raise RecordNotFound, not_found_message if rec.nil?
      rec
    end

    # The last record (by id unless ordered), or nil; last(3) -> an Array (in order).
    def last(n = nil)
      return last_record if n.nil?
      l = @loaded
      return l.last(n.to_i) if l
      r = @order.empty? ? order(id: :desc) : reverse_order
      r.limit(n.to_i).to_a.reverse
    end

    #: () -> Rusp::Record?
    def last_record
      l = @loaded
      return l.last if l
      r = @order.empty? ? order(id: :desc) : reverse_order
      r.limit(1).to_a.first
    end

    def last!
      rec = last_record
      raise RecordNotFound, not_found_message if rec.nil?
      rec
    end

    # The only record: Rusp::RecordNotFound when none,
    # Rusp::SoleRecordExceeded when more than one.
    def sole
      found = limit(2).to_a
      raise RecordNotFound, not_found_message if found.empty?
      raise SoleRecordExceeded, "Wanted only one #{model_name}" if found.size > 1
      found[0]
    end

    def find_sole_by(cond = nil, *binds, **kw)
      where(cond, *binds, **kw).sole
    end

    # find(5) -> a record (Rusp::RecordNotFound if missing);
    # find(1, 2) / find([1, 2]) -> the records, in that order.
    def find(id = nil, *more, &blk)
      return to_a.find(&blk) if blk && id.nil?
      if more.empty? && !id.is_a?(Array)
        raise RecordNotFound, "Couldn't find #{model_name} without an ID" if id.nil?
        rec = where(id: Record.id_value(id)).first_record
        raise RecordNotFound, "Couldn't find #{model_name} with 'id'=#{id}" if rec.nil?
        return rec
      end
      ids = (id.is_a?(Array) ? id : [id] + more).map { |x| Record.id_value(x) }
      found = where(id: ids).to_a
      if found.size < ids.uniq.size
        raise RecordNotFound, "Couldn't find all #{Inflect.pluralize(model_name)} with 'id': (#{ids.join(", ")}) (found #{found.size} results, but was looking for #{ids.uniq.size})."
      end
      by = {}
      found.each { |r| by[r.id] = r }
      ids.map { |x| by[x] }
    end

    def find_by(cond = nil, *binds, **kw)
      where(cond, *binds, **kw).take_record
    end

    def find_by!(cond = nil, *binds, **kw)
      r = where(cond, *binds, **kw)
      rec = r.take_record
      raise RecordNotFound, r.not_found_message if rec.nil?
      rec
    end

    # ---- calculations --------------------------------------------------------------

    # count / count(:col) / count(:all) / distinct.count(:col) / count("DISTINCT col")
    def count(col = nil, &blk)
      return to_a.count(&blk) if blk
      return 0 if none_flag
      expr = "*"
      if !col.nil? && col.to_s != "all"
        expr = (@distinct ? "DISTINCT " : "") + (col.is_a?(Symbol) ? qcol(Record.resolve_alias(@klass, col.to_s)) : col.to_s)
      elsif @distinct
        expr = "DISTINCT " + (@select.empty? ? qcol("id") : @select)
      end
      v = if @limit >= 0 || @offset >= 0 || @page > 0
            inner = build_sql(@distinct ? "DISTINCT " + (@select.empty? ? qcol("id") : @select) : "1 AS one", false)
            DB.value(prefix_sql + "SELECT COUNT(*) FROM (" + inner.delete_prefix(prefix_sql) + ") AS subquery_for_count", query_binds)
          else
            DB.value(build_sql("COUNT(" + expr + ")", false, false), query_binds)
          end
      v.to_i
    end

    # calculate(:sum, :pages) / calculate(:count, :all)
    def calculate(op, col = nil)
      case op.to_s
      when "count" then count(col)
      when "sum" then sum(col)
      when "average", "avg" then average(col)
      when "minimum", "min" then minimum(col)
      when "maximum", "max" then maximum(col)
      else raise ArgumentError, "unknown calculation #{op}"
      end
    end

    # The loaded size when loaded (an eager-loaded association), else COUNT.
    def size
      l = @loaded
      return l.size if l
      o = @owner
      a = @assoc
      return count + o.rusp_pending_for(a.name).count { |r| r.new_record? } if o && a
      count
    end

    def length
      to_a.size
    end

    # exists? / exists?(5) / exists?(title: "x") / exists?(["pages > ?", 10])
    def exists?(cond = NO_ARG, **kw)
      return false if cond == false || cond.nil?
      return where(**kw).exists? unless kw.empty?
      unless (cond.is_a?(String) && cond == NO_ARG)
        return where(cond).exists? if cond.is_a?(Hash) || cond.is_a?(Array)
        return where(id: Record.id_value(cond)).exists?
      end
      return false if none_flag
      l = @loaded
      return !l.empty? if l
      !DB.value(build_sql("1 AS one", true, false, 1), query_binds).nil?
    end

    def empty?;   !exists?; end
    alias blank? empty?
    def present?; exists?; end

    def any?(&blk)
      return to_a.any?(&blk) if blk
      exists?
    end

    def many?(&blk)
      return to_a.count(&blk) > 1 if blk
      @loaded ? @loaded.size > 1 : limit(2).count > 1
    end

    def one?(&blk)
      return to_a.count(&blk) == 1 if blk
      @loaded ? @loaded.size == 1 : limit(2).count == 1
    end

    def presence
      exists? ? self : nil
    end

    def sum(col = nil, &blk)
      return to_a.sum(&blk) if blk
      return 0 if none_flag
      v = aggregate("SUM", col)
      v.nil? ? 0 : v
    end

    def average(col)
      Relation.average_value(aggregate("AVG", col))
    end

    # An average as average answers it: a BigDecimal (0.925e1) when the app
    # calls average (lib/rusp/record/average.rb, which `rusp build` adds
    # then); a Float otherwise.
    def self.average_value(v)
      v.nil? ? nil : v.to_f
    end

    def minimum(col); aggregate("MIN", col); end
    def maximum(col); aggregate("MAX", col); end

    def aggregate(fn, col)
      return nil if none_flag
      e = col.is_a?(Symbol) ? qcol(Record.resolve_alias(@klass, col.to_s)) : col.to_s
      e = "DISTINCT " + e if @distinct
      DB.value(build_sql(fn + "(" + e + ")", false, false), query_binds)
    end

    # pluck(:title) -> ["a", "b"];  pluck(:id, :title) -> [[1, "a"], [2, "b"]]
    def pluck(*cols)
      return [] if none_flag
      exprs = [""]
      exprs.clear
      cols.each do |c|
        e = c.is_a?(Symbol) ? qcol(Record.resolve_alias(@klass, c.to_s)) : c.to_s
        if c.is_a?(String) && !c.match?(PLUCK_SAFE)
          raise UnknownAttributeReference, "Dangerous query method (pluck) called with non-attribute argument(s): " \
                                           "#{c[0, 100].inspect}; wrap known-safe SQL in Arel.sql()"
        end
        exprs << e
      end
      sel = (@distinct ? "DISTINCT " : "") + exprs.join(", ")
      rows = DB.value_rows(build_sql(sel, true, true, -1, false), query_binds)
      enums = cols.map { |c| c.is_a?(Symbol) ? Record.enum_for(@klass, c.to_s) : nil }
      specs = cols.map { |c| c.is_a?(Symbol) ? Record.attr_spec_for(@klass, c.to_s) : nil }
      if cols.size == 1
        e = enums[0]
        sp = specs[0]
        rows.map { |row| Record.plucked(@klass, e, sp, row[0]) }
      else
        rows.map do |row|
          vals = []
          cols.each_index do |i|
            vals << Record.plucked(@klass, enums[i], specs[i], row[i])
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

    # One DELETE (no callbacks); answers the number of rows.
    def delete_all
      return 0 if none_flag
      a = @assoc
      o = @owner
      return Record.association_delete_all(a, o, self) if a && o
      DB.execute("DELETE FROM " + @klass.quoted_table + write_where_sql, query_binds_for_write)
      reset
      DB.changes
    end

    # update_all(status: 1) / update_all("views = views + 1") / update_all(["views = ?", 0])
    def update_all(sets = nil, *sbinds, **kw)
      return 0 if none_flag
      parts = [""]
      parts.clear
      vals = []
      if sets.is_a?(String)
        sql_b = Record.expand_binds(sets, sbinds)
        parts << sql_b[0].to_s
        sql_b[1].each { |b| vals << b }
      elsif sets.is_a?(Array)
        sql_b = Record.expand_binds(sets[0].to_s, sets[1..].to_a)
        parts << sql_b[0].to_s
        sql_b[1].each { |b| vals << b }
      elsif sets.is_a?(Hash)
        sets.each do |k, v|
          c = Record.resolve_alias(@klass, k.to_s)
          parts << DB.quote_name(c) + " = ?"
          vals << update_value(c, v)
        end
      end
      kw.each do |k, v|
        c = Record.resolve_alias(@klass, k.to_s)
        parts << DB.quote_name(c) + " = ?"
        vals << update_value(c, v)
      end
      return 0 if parts.empty?
      DB.execute("UPDATE " + @klass.quoted_table + " SET " + parts.join(", ") + write_where_sql, vals + query_binds_for_write)
      reset
      DB.changes
    end

    def update_value(c, v)
      return v if v == true || v == false # (bound as they are: the log shows TRUE and FALSE)
      x = map_enum(c, v)
      s = Record.attr_spec_for(@klass, c)
      x = Record.serialize_spec(@klass, s, Record.cast_spec(s, x)) if s && s.save_hook?
      Record.to_db(x)
    end

    # Sets updated_at (and the given columns) of every matching row.
    def touch_all(*cols, time: nil)
      now = time.nil? ? Record.now(@klass.table_info.usec_stamps?) : Record.to_db(time)
      h = {}
      h["updated_at"] = now if @klass.table_info.updated_at
      cols.each { |c| h[c.to_s] = now }
      update_all(h)
    end

    # Loads and destroys each (callbacks run); answers the records.
    def destroy_all
      list = to_a
      list.each(&:destroy)
      reset
      list
    end

    def delete_by(cond = nil, **kw)
      where(cond, **kw).delete_all
    end

    def destroy_by(cond = nil, **kw)
      where(cond, **kw).destroy_all
    end

    # relation.update(attrs): each record, through save (validations and callbacks).
    def update(attrs = nil, **kw)
      to_a.each { |r| r.update(attrs, **kw) }
    end

    def update!(attrs = nil, **kw)
      to_a.each { |r| r.update!(attrs, **kw) }
    end

    def new(attrs = nil, **kw, &blk)
      rec = @klass.new
      cw = create_with_attrs
      rec.assign_attributes(cw) unless cw.nil?
      d = @eq_defaults
      d.each { |pair| rec.write_attribute(pair[0], pair[1]) } if d
      rec.assign_attributes(attrs) unless attrs.nil? || attrs.is_a?(Array)
      rec.assign_attributes(kw) unless kw.empty?
      a = @assoc
      o = @owner
      Record.attach_built(a, o, rec) if a && o
      blk.call(rec) if blk
      rec
    end
    alias build new

    def create(attrs = nil, **kw, &blk)
      return attrs.map { |x| create(x, &blk) } if attrs.is_a?(Array)
      rec = new(attrs, **kw, &blk)
      rusp_save_built(rec, false)
      rec
    end

    def create!(attrs = nil, **kw, &blk)
      return attrs.map { |x| create!(x, &blk) } if attrs.is_a?(Array)
      rec = new(attrs, **kw, &blk)
      rusp_save_built(rec, true)
      rec
    end

    # The block, if any, sets up a record that has to be created:
    #   Book.find_or_create_by(title: "Dune") { |b| b.pages = 412 }
    def find_or_create_by(attrs = nil, **kw, &blk)
      rec = where(attrs, **kw).take_record
      return rec if rec
      where(attrs, **kw).create(&blk)
    end

    def find_or_create_by!(attrs = nil, **kw, &blk)
      rec = where(attrs, **kw).take_record
      return rec if rec
      where(attrs, **kw).create!(&blk)
    end

    def find_or_initialize_by(attrs = nil, **kw, &blk)
      rec = where(attrs, **kw).take_record
      return rec if rec
      where(attrs, **kw).new(&blk)
    end

    # Tries the INSERT first; on a unique-constraint failure, finds.
    def create_or_find_by(attrs = nil, **kw, &blk)
      begin
        Rusp.transaction(requires_new: true) { where(attrs, **kw).create(&blk) }
      rescue RecordNotUnique
        where(attrs, **kw).take!
      end
    end

    def create_or_find_by!(attrs = nil, **kw, &blk)
      begin
        Rusp.transaction(requires_new: true) { where(attrs, **kw).create!(&blk) }
      rescue RecordNotUnique
        where(attrs, **kw).take!
      end
    end

    # Post.where(slug: "x").first_or_create(title: "X")
    def first_or_create(attrs = nil, **kw, &blk)
      rec = first_record
      return rec if rec
      create(attrs, **kw, &blk)
    end

    def first_or_create!(attrs = nil, **kw, &blk)
      rec = first_record
      return rec if rec
      create!(attrs, **kw, &blk)
    end

    def first_or_initialize(attrs = nil, **kw, &blk)
      rec = first_record
      return rec if rec
      new(attrs, **kw, &blk)
    end

    # ---- batches ------------------------------------------------------------------

    # Yields arrays of up to batch_size records, in id order, one query each.
    def find_in_batches(batch_size: 1000, start: nil, finish: nil, order: :asc)
      desc = order.to_s == "desc"
      base = desc ? reorder(id: :desc) : reorder(id: :asc)
      base = base.rusp_where_sql(qcol("id") + (desc ? " <= ?" : " >= ?"), start) unless start.nil?
      base = base.rusp_where_sql(qcol("id") + (desc ? " >= ?" : " <= ?"), finish) unless finish.nil?
      base = base.limit(batch_size)
      last_id = 0
      started = false
      loop do
        rel = started ? base.rusp_where_sql(qcol("id") + (desc ? " < ?" : " > ?"), last_id) : base
        recs = rel.to_a
        break if recs.empty?
        yield recs
        break if recs.size < batch_size
        last_id = recs.last.id.to_i
        started = true
      end
      nil
    end

    # A condition the framework writes ("posts"."id" > ?), kept as it is
    # (a String from the app's where() is wrapped in parentheses).
    def rusp_where_sql(sql, bind)
      r = spawn
      r.add_where(sql, [bind])
      r
    end

    # ... col IN (?, ?, ...) with these values, kept as it is.
    def rusp_where_in(col, vals)
      r = spawn
      r.add_where(col + " IN (" + vals.map { "?" }.join(", ") + ")", vals)
      r
    end

    def find_each(batch_size: 1000, start: nil, finish: nil, order: :asc)
      find_in_batches(batch_size: batch_size, start: start, finish: finish, order: order) { |recs| recs.each { |r| yield r } }
    end

    # Yields relations of up to `of` records (by id), for update_all/delete_all.
    def in_batches(of: 1000, start: nil, finish: nil, order: :asc)
      desc = order.to_s == "desc"
      base = desc ? reorder(id: :desc) : reorder(id: :asc)
      base = base.rusp_where_sql(qcol("id") + (desc ? " <= ?" : " >= ?"), start) unless start.nil?
      base = base.rusp_where_sql(qcol("id") + (desc ? " >= ?" : " <= ?"), finish) unless finish.nil?
      base = base.limit(of)
      last_id = 0
      started = false
      loop do
        rel = started ? base.rusp_where_sql(qcol("id") + (desc ? " < ?" : " > ?"), last_id) : base
        batch_ids = rel.pluck(:id)
        break if batch_ids.empty?
        yield @klass.unscoped.where(id: batch_ids)
        break if batch_ids.size < of
        last_id = batch_ids.last.to_i
        started = true
      end
      nil
    end

    # ---- pagination (page / per) ----------------------------------------------------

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

    def as_json(only: nil, except: nil, include: nil, methods: nil, **_o)
      to_a.map { |r| r.as_json(only: only, except: except, include: include, methods: methods) }
    end

    # The SELECT this relation runs, with its values inlined (for logs and tests).
    def to_sql
      Record.inline_binds(build_sql(select_clause), query_binds)
    end

    def to_sql_string
      to_sql
    end

    # SQLite's EXPLAIN QUERY PLAN for this query (PostgreSQL's and MySQL's
    # EXPLAIN, one line per row, on those).
    def explain(*_o)
      if DB.kind > 0
        rows = DB.execute("EXPLAIN " + build_sql(select_clause), query_binds)
        return "EXPLAIN QUERY PLAN " + to_sql + "\n" + rows.map { |r| r.values.map { |v| v.to_s }.join(" | ") }.join("\n")
      end
      rows = DB.execute("EXPLAIN QUERY PLAN " + build_sql(select_clause), query_binds)
      "EXPLAIN QUERY PLAN " + to_sql + "\n" + rows.map { |r| "|--" + r["detail"].to_s }.join("\n")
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
      @assoc = o.association_info
      @owner = o.association_owner
      @shared = SHARE_ALL
      @more = o.relation_more
      @memo = nil # a builder changes the shape: nothing memoized carries over
    end

    # Copies the lists shared with the relation this one was spawned from
    # (or the empty ones it started with), before the first change to any
    # of them; own_wheres/own_joins/own_includes copy only the ones they
    # change.
    def own_arrays
      return if @shared == 0
      own_wheres
      own_joins
      own_includes
      if (@shared & SHARE_HAVING) != 0
        @havings = @havings.dup
        @having_binds = @having_binds.dup
      end
      @shared = 0
    end

    def own_wheres
      return if (@shared & SHARE_WHERE) == 0
      @wheres = @wheres.dup
      @binds = @binds.dup
      d = @eq_defaults
      @eq_defaults = d.dup if d
      @shared &= ~SHARE_WHERE
    end

    def own_joins
      return if (@shared & SHARE_JOINS) == 0
      @joins = @joins.dup
      @shared &= ~SHARE_JOINS
    end

    def own_includes
      return if (@shared & SHARE_INCLUDES) == 0
      @includes = @includes.dup
      @shared &= ~SHARE_INCLUDES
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
    # The rarely used parts (none, readonly/strict flags, WITH, FROM,
    # annotations, create_with) live in one object, shared until changed.
    #: () -> Rusp::RelationMore?
    def relation_more; @more; end
    def none_flag;     m = @more; !m.nil? && m.none; end
    def flags;         m = @more; m.nil? ? 0 : m.flags; end
    def prefix_sql;    m = @more; m.nil? ? "" : m.prefix; end
    def from_sql;      m = @more; m.nil? ? "" : m.from; end
    def annotation;    m = @more; m.nil? ? "" : m.annotation; end
    def create_with_attrs; m = @more; m.nil? ? nil : m.create_with; end
    def readonly_value; (flags & FLAG_READONLY) != 0; end
    def strict_loading_value; (flags & FLAG_STRICT) != 0; end

    #: () -> Array[untyped]
    def pre_binds
      m = @more
      m.nil? ? [] : m.pre_binds
    end

    # A copy of the extras to change (the parent keeps its own).
    #: () -> Rusp::RelationMore
    def more_w
      m = RelationMore.new
      o = @more
      m.copy(o) unless o.nil?
      @more = m
      m
    end

    def set_order(o);    @order = o; end
    def set_limit(n);    @limit = n; end
    def set_offset(n);   @offset = n; end
    def set_select(s);   @select = s; end
    def set_distinct(d); @distinct = d; end
    def set_group(g);    @group = g; end
    def set_page(n);     @page = n; end
    def set_per(n);      @per = n; end
    def set_rank(s);     @rank = s; end
    def set_none;        more_w.none = true; end
    def add_flags(f);    m = more_w; m.flags = m.flags | f; end
    def clear_flag(f);   m = more_w; m.flags = m.flags & ~f; end
    def set_annotation(a); more_w.annotation = a; end
    def set_create_with(h); more_w.create_with = h; end

    def set_from(sql, binds)
      m = more_w
      m.from = sql
      m.pre_binds = m.pre_binds + binds
    end

    def set_with(sql, binds)
      m = more_w
      m.prefix = sql
      m.pre_binds = binds + m.pre_binds
    end

    def add_join(sql)
      return if @joins.include?(sql)
      own_joins
      @joins << sql
    end

    def add_include(n)
      return if @includes.include?(n)
      own_includes
      @includes << n
    end

    def replace_wheres(w, b)
      own_arrays
      @wheres = w
      @binds = b
    end

    def drop_wheres_on(q)
      # Conditions whose binds we cannot separate are kept; rewhere is
      # meant for the hash conditions it replaces, which carry one bind.
      own_arrays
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
      d = @eq_defaults
      if d
        col = q.split(".").last.to_s.delete("\"")
        @eq_defaults = d.reject { |pair| pair[0] == col }
      end
    end

    def add_where(sql, binds)
      own_wheres
      @wheres << sql
      binds.each { |b| @binds << Relation.cond_bind(b) }
    end

    def add_having(sql, binds)
      own_arrays
      @havings << sql
      binds.each { |b| @having_binds << Record.to_db(b) }
    end

    def add_eq_default(col, v)
      own_wheres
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
      @klass.table_info.qualified(@klass.quoted_table, c)
    end

    def map_enum(col, v)
      return v if ENUMS.empty? || col.include?(".")
      e = Record.enum_for(@klass, col)
      return v if e.nil?
      return v.map { |x| e.value_for(x) } if v.is_a?(Array)
      return v if v.is_a?(Range) || v.nil?
      e.value_for(v)
    end

    def add_hash_cond(key, v, negate)
      if v.is_a?(Hash)
        # where(authors: { name: "Ann" }): a joined table, by association or table name.
        table = Record.table_for_reference(@klass, key)
        add_ref(table)
        v.each { |k, x| add_cond(DB.quote_name(table) + "." + DB.quote_name(k.to_s), x, negate, "") }
        return
      end
      col = Record.resolve_alias(@klass, key)
      if !col.include?(".") && @klass.table_info.slot(col) < 0
        # where(author: author) / where(commentable: post): through the association
        a = Record.association_for(@klass, col)
        if a && a.kind == "belongs_to"
          add_association_cond(a, v, negate)
          return
        end
      end
      x = map_enum(col, v)
      x = Record.query_value(@klass, col, x) unless ATTR_SPECS.empty? || x.is_a?(Array) || x.is_a?(Range) || x.is_a?(Relation)
      add_cond(qcol(col), x, negate, col.include?(".") ? "" : col)
    end

    def add_association_cond(a, v, negate)
      fk = a.foreign_key
      if a.polymorphic
        list = v.is_a?(Array) ? v : [v]
        if list.size == 1 && !list[0].nil?
          rec = list[0]
          add_cond(qcol(a.type_column), rec.class.base_class.name.to_s, negate, a.type_column)
          add_cond(qcol(fk), rec.id, negate, fk)
          return
        end
      end
      ids = v.is_a?(Array) ? v.map { |r| r.is_a?(Record) ? r.id : r } : (v.is_a?(Record) ? v.id : v)
      add_cond(qcol(fk), ids, negate, fk)
    end

    def add_cond(c, v, negate, plain)
      own_wheres
      if v.nil?
        @wheres << c + (negate ? " IS NOT NULL" : " IS NULL")
        add_eq_default(plain, nil) if !negate && !plain.empty?
      elsif v.is_a?(Array)
        vals = v.map { |x| x.is_a?(Record) ? x.id : x }
        has_nil = vals.include?(nil)
        vals = vals.compact if has_nil
        if vals.empty?
          @wheres << (has_nil ? c + (negate ? " IS NOT NULL" : " IS NULL") : (negate ? "1=1" : "1=0"))
        else
          one = vals.size == 1
          if has_nil
            # (c = 1 OR c IS NULL), NOT (... OR c IS NULL)
            sql = "(" + c + (one ? " = ?" : " IN (" + vals.map { "?" }.join(", ") + ")") + " OR " + c + " IS NULL)"
            @wheres << (negate ? "NOT " + sql : sql)
          elsif one
            @wheres << c + (negate ? " != ?" : " = ?")
          else
            @wheres << c + (negate ? " NOT IN (" : " IN (") + vals.map { "?" }.join(", ") + ")"
          end
          vals.each { |x| @binds << Relation.cond_bind(x) }
        end
      elsif v.is_a?(Range)
        lo = v.begin
        hi = v.end
        sql = ""
        if !lo.nil? && !hi.nil? && !v.exclude_end?
          sql = c + " BETWEEN ? AND ?"
          @binds << Record.to_db(lo)
          @binds << Record.to_db(hi)
        else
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
        end
        @wheres << (negate ? "NOT (" + sql + ")" : sql)
      elsif v.is_a?(Relation)
        sub = v.subquery_sql
        @wheres << c + (negate ? " NOT IN (" : " IN (") + sub + ")"
        v.query_binds.each { |x| @binds << x }
      else
        @wheres << c + (negate ? " != ?" : " = ?")
        @binds << Relation.cond_bind(v)
        add_eq_default(plain, v) if !negate && !plain.empty?
      end
    end

    # A condition's value as bound: true and false as they are (the
    # drivers bind them; the log shows TRUE and FALSE), the rest as stored.
    def self.cond_bind(v)
      return v if v == true || v == false
      Record.to_db(v)
    end

    def subquery_sql
      build_sql(@select.empty? ? qcol("id") : @select)
    end

    # The whole SELECT (for from/with subqueries).
    def select_sql_for_sub
      build_sql(select_clause)
    end

    #: () -> Array[untyped]
    def query_binds
      m = @more
      b = m.nil? || m.pre_binds.empty? ? @binds : m.pre_binds + @binds
      @having_binds.empty? ? b : b + @having_binds
    end

    # DELETE/UPDATE go through the id subquery when there are joins (its
    # binds include the CTE/FROM ones); else the plain conditions.
    def query_binds_for_write
      return @binds if @joins.empty? && @more.nil?
      query_binds
    end

    def reverse_order
      r = spawn
      return r.order(id: :desc) if @order.empty?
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
      return where_sql if @joins.empty? && prefix_sql.empty? && from_sql.empty?
      " WHERE " + @klass.quoted_table + ".\"id\" IN (" + build_sql(qcol("id"), false, false) + ")"
    end

    def select_clause
      s = @select
      if s.empty?
        s = @klass.quoted_table + ".*"
      end
      @distinct ? "DISTINCT " + s : s
    end

    def build_sql(select, with_order = true, with_limit = true, force_limit = -1, with_group = true, extra_join = "")
      sql = +""
      m = @more
      sql << m.prefix unless m.nil? || m.prefix.empty?
      sql << "SELECT " << select << " FROM "
      if m.nil? || m.from.empty?
        sql << @klass.quoted_table
      else
        sql << m.from
      end
      @joins.each { |j| sql << " " << j }
      sql << extra_join unless extra_join.empty?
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
      sql << m.annotation unless m.nil? || m.annotation.empty? # (before ORDER BY and LIMIT)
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
          sql << DB.no_limit_sql if @limit < 0 && @offset >= 0
          sql << " OFFSET " << @offset.to_s if @offset >= 0
        end
      end
      sql << m.lock_sql if with_order && !m.nil? && !m.lock_sql.empty?
      sql
    end
  end

  # The relations of the scoping blocks being run (Relation#scoping,
  # Model.unscoped { }), innermost last (typed by its first entry).
  SCOPE_STACK = [Relation.allocate]
  SCOPE_STACK.clear

  class Record
    # "a = ? AND b IN (?)" with [1, [2, 3]] -> ["a = ? AND b IN (?, ?)", [1, 2, 3]]
    def self.expand_binds(sql, binds)
      return [sql, binds] unless binds.any? { |b| b.is_a?(Array) || b.is_a?(Relation) }
      out = +""
      flat = []
      bi = 0
      sql.each_char do |ch|
        if ch == "?" && bi < binds.size
          b = binds[bi]
          bi += 1
          if b.is_a?(Array)
            if b.empty?
              out << "NULL"
            else
              # one ? per value (a loop rather than map + join: with a class
              # in the program that includes Enumerable, map over this
              # untyped value generated C that did not compile)
              k = 0
              b.each do |x|
                out << (k == 0 ? "?" : ", ?")
                k += 1
                flat << x
              end
            end
          elsif b.is_a?(Relation)
            out << b.subquery_sql
            b.query_binds.each { |x| flat << x }
          else
            out << "?"
            flat << b
          end
        else
          out << ch
        end
      end
      [out, flat]
    end

    # "a = :a AND b IN (:list)" with { a: 1, list: [2, 3] } -> positional
    def self.named_binds(sql, h)
      flat = []
      out = sql.gsub(/(?<!:):([a-zA-Z_]\w*)/) do |m|
        name = $1.to_s
        found = false
        v = nil
        h.each do |k, x|
          if k.to_s == name
            v = x
            found = true
          end
        end
        if !found
          m
        elsif v.is_a?(Array)
          v.each { |x| flat << x }
          v.empty? ? "NULL" : v.map { "?" }.join(", ")
        else
          flat << v
          "?"
        end
      end
      [out, flat]
    end

    # The SQL with its ? placeholders replaced by quoted values.
    def self.inline_binds(sql, binds)
      out = +""
      bi = 0
      quote = false
      sql.each_char do |ch|
        if ch == "'"
          quote = !quote
          out << ch
        elsif ch == "?" && !quote && bi < binds.size
          out << DB.quote(binds[bi])
          bi += 1
        else
          out << ch
        end
      end
      out
    end

    # A plucked value as the attribute reads (enum label, deserialized).
    def self.plucked(klass, e, spec, v)
      return e.label_for(v) if e
      return v if spec.nil?
      v = decrypt_value(klass, spec.name, v) if spec.encrypted
      return deserialize_json(spec, v) unless spec.coder.empty?
      return spec.type_obj.deserialize(v) unless spec.type_obj.nil?
      v
    end
  end

  # What Relation#group returns: calculations come back as a Hash keyed by
  # the group value(s); everything else works as on a relation.
  #
  #   Post.group(:status).count                 # { "draft" => 2, "published" => 5 }
  #   Book.group(:author_id).sum(:pages)        # { 1 => 840, 2 => 312 }
  #   Post.joins(:comments).group("posts.id").having("COUNT(*) > ?", 2).count
  #   Post.group(:status).order("count_all DESC").count
  class GroupedRelation
    include Enumerable

    def initialize(rel, exprs, names)
      @rel = rel
      @exprs = exprs
      @names = names
    end

    def relation; @rel; end
    def klass; @rel.klass; end

    def wrap(r)
      GroupedRelation.new(r, @exprs, @names)
    end

    def where(cond = nil, *binds, **kw); wrap(@rel.where(cond, *binds, **kw)); end
    def not(cond = nil, *binds, **kw);   wrap(@rel.not(cond, *binds, **kw)); end
    def having(cond, *binds);            wrap(@rel.having(cond, *binds)); end
    def order(*specs, **kw);             wrap(@rel.order(*specs, **kw)); end
    def reorder(*specs, **kw);           wrap(@rel.reorder(*specs, **kw)); end
    def limit(n);                        wrap(@rel.limit(n)); end
    def offset(n);                       wrap(@rel.offset(n)); end
    def joins(*a, **kw);                 wrap(@rel.joins(*a, **kw)); end
    def left_joins(*a, **kw);            wrap(@rel.left_joins(*a, **kw)); end
    def includes(*a, **kw);              wrap(@rel.includes(*a, **kw)); end
    def select(*cols);                   wrap(@rel.select(*cols)); end
    def distinct(on = true);             wrap(@rel.distinct(on)); end
    def unscope(*a, **kw);               wrap(@rel.unscope(*a, **kw)); end

    def group(*cols)
      g = @rel.group(*cols)
      GroupedRelation.new(g.relation.tap { |r| r.set_group((@exprs + g.exprs).join(", ")) }, @exprs + g.exprs, @names + g.names)
    end

    def regroup(*cols)
      @rel.group(*cols)
    end

    def exprs; @exprs; end
    def names; @names; end

    def count(col = nil)
      return calc("COUNT", "*", "count_all") if col.nil? || col.to_s == "all"
      c = col.to_s
      e = col.is_a?(Symbol) || c.match?(/\A\w+\.\w+\z/) ? @rel.qcol(c) : c
      calc("COUNT", (@rel.distinct? ? "DISTINCT " : "") + e, "count_" + Relation.alias_part(c))
    end

    def sum(col);     calc("SUM", @rel.qcol(col.to_s), "sum_" + Relation.alias_part(col.to_s)); end
    def average(col); calc("AVG", @rel.qcol(col.to_s), "average_" + Relation.alias_part(col.to_s)); end
    def minimum(col); calc("MIN", @rel.qcol(col.to_s), "minimum_" + Relation.alias_part(col.to_s)); end
    def maximum(col); calc("MAX", @rel.qcol(col.to_s), "maximum_" + Relation.alias_part(col.to_s)); end

    def calculate(op, col = nil)
      case op.to_s
      when "count" then count(col)
      when "sum" then sum(col)
      when "average" then average(col)
      when "minimum" then minimum(col)
      else maximum(col)
      end
    end

    def pluck(*cols); @rel.pluck(*cols); end
    def pick(*cols);  @rel.pick(*cols); end
    def ids; @rel.ids; end

    # The grouped rows as records (with whatever select() chose).
    def to_a
      @rel.to_a
    end
    alias load to_a

    def each(&block)
      to_a.each(&block)
    end

    def size;   count; end
    def to_sql; @rel.to_sql; end

    # COUNT(*) AS "count_all", "posts"."author_id" AS "posts_author_id"
    # ... GROUP BY: the aggregate first, then each grouped expression.
    def calc(fn, expr, alias_name)
      sel = fn + "(" + expr + ") AS \"" + alias_name + "\""
      @exprs.each { |e| sel += ", " + e + " AS \"" + Relation.alias_part(e.delete("\"")) + "\"" }
      rows = DB.value_rows(@rel.build_sql(sel), @rel.query_binds)
      enums = @names.map { |n| Record.enum_for(@rel.klass, n) }
      out = {}
      rows.each do |row|
        v = row[0]
        v = Relation.average_value(v) if fn == "AVG"
        if @exprs.size == 1
          e = enums[0]
          k = row[1]
          out[e ? e.label_for(k) : k] = v
        else
          key = []
          @exprs.each_index do |i|
            e = enums[i]
            k = row[i + 1]
            key << (e ? e.label_for(k) : k)
          end
          out[key] = v
        end
      end
      out
    end
  end

  class Relation
    # "posts.id" -> "posts_id" (the column part of a calculation's alias)
    def self.alias_part(c)
      c.gsub(/[^a-zA-Z0-9_]/, "_").downcase
    end
  end
end
