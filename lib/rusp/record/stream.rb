# Streamed rows: a relation's result written straight from the statement
# into a response, with no record built.
#
#   render json: Article.includes(:author).order(id: :desc).limit(20)
#                       .to_json_with(include: { author: { only: [:id, :name] } })
#
# A relation whose records would only be turned into text (to_json_with,
# or a display-only loop of a template, which `rusp build` compiles to
# use this) does not need the records: each cell is appended to the output
# as it comes off the statement, the way hand-written C would do it. The
# query selects only the columns the output reads. The text is the same as
# building the records and writing them, because a relation is streamed
# only when that is guaranteed (Relation#rusp_stream_heads):
#
#   - the rows are the ones to_a reads (the same FROM, conditions, order
#     and limit; a joined belongs_to adds at most one row of its table to
#     each, by primary key, so leaving one out changes no row);
#   - every model involved is compiled and its table is exactly what its
#     migrations made (TableInfo#fast_fill: the columns are the slots, in
#     order), with no single-table inheritance and nothing that runs when
#     a row is loaded (after_find, after_initialize, serialized, encrypted
#     or typed attributes);
#   - every association read is a belongs_to the query joins
#     (Relation#join_includes), so its columns can come in the same row;
#   - nothing else about the records is observable (no readonly or
#     strict_loading flag, not already loaded, no unsaved records waiting
#     on an owner).
#
# Anything else takes the ordinary path (to_a, then the records).
module Rusp
  class Relation
    # The joined belongs_to associations named by `uses`, in that order,
    # when the result may be streamed reading them; nil otherwise.
    #: (Array[String]) -> Array[Rusp::Association]?
    def rusp_stream_heads(uses)
      return nil unless @loaded.nil? && !none_flag && flags == 0
      info = @klass.table_info
      return nil unless info.fast_fill && info.type_slot < 0 && !info.load_hooks(@klass)
      o = @owner
      if o && @assoc
        return nil if o.strict_loading? || !o.pending_names_or_nil.nil?
      end
      m = @memo
      if m
        mu = m.uses
        mh = m.heads
        return mh if mu && mh && (mu.equal?(uses) || mu == uses)
        out = rusp_stream_heads_of(uses, info)
        if out
          m.uses = uses
          m.heads = out
        end
        return out
      end
      rusp_stream_heads_of(uses, info)
    end

    # (the part of rusp_stream_heads that depends only on the relation's
    # shape, which a StreamMemo keeps)
    #: (Array[String], Rusp::TableInfo) -> Array[Rusp::Association]?
    def rusp_stream_heads_of(uses, info)
      out = Record.association_list
      if @includes.empty?
        # SELECT ... FROM the table alone
        return nil unless @select.empty? && !@distinct && @group.empty? && @joins.empty? && from_sql.empty?
        return uses.empty? ? out : nil
      end
      return out if uses.empty? && @select.empty? && !@distinct && @group.empty? && @joins.empty? && from_sql.empty?
      heads = join_includes
      return nil if heads.empty?
      uses.each do |n|
        found = nil
        heads.each { |a| found = a if a.name == n }
        return nil if found.nil?
        t = found.target
        ti = Record.info_of(t)
        return nil unless ti.fast_fill && !ti.load_hooks(t)
        out << found
      end
      out
    end

    # The SQL of a streamed read: the slots `cols` of the records' own
    # table, then for each of `heads` (each LEFT OUTER JOINed under its own
    # alias, as Record.load_joined joins it) the slots `head_cols[i]`.
    #: (Array[Rusp::Association], Array[Integer], Array[Array[Integer]]) -> String
    def rusp_stream_sql(heads, cols, head_cols)
      m = @memo
      return rusp_stream_sql_of(heads, cols, head_cols, true) if m.nil? || @page > 0 || !@more.nil?
      mh = m.heads
      mc = m.cols
      mhc = m.head_cols
      base = ""
      if mh && mc && mhc && mh.equal?(heads) && (mc.equal?(cols) || mc == cols) &&
         (mhc.equal?(head_cols) || mhc == head_cols) && !m.sql.empty?
        base = m.sql
      else
        base = rusp_stream_sql_of(heads, cols, head_cols, false)
        if mh && mh.equal?(heads)
          m.cols = cols
          m.head_cols = head_cols
          m.sql = base
          m.limit_sqls.clear # (they extend the SQL replaced)
        end
      end
      return base if @limit < 0 && @offset < 0
      return Relation.with_limits(base, @limit, @offset) unless base.equal?(m.sql)
      # LIMIT and OFFSET stay literals: SQLite runs `LIMIT ? OFFSET ?`
      # measurably slower (the CRUD index: +60k instructions a request);
      # the texts are kept per limit and offset (a few pages' worth)
      key = (@limit + 1) * 1_000_003 + @offset + 1
      have = m.limit_sqls[key]
      return have if have
      sql = Relation.with_limits(base, @limit, @offset)
      ls = m.limit_sqls
      ls.clear if ls.size >= 64
      ls[key] = sql
      sql
    end

    #: (String, Integer, Integer) -> String
    def self.with_limits(base, limit, offset)
      sql = base.dup
      sql << " LIMIT " << limit.to_s if limit >= 0
      sql << DB.no_limit_sql if limit < 0 && offset >= 0
      sql << " OFFSET " << offset.to_s if offset >= 0
      sql
    end

    # (with_limit false: the SQL up to its LIMIT, which rusp_stream_sql adds)
    #: (Array[Rusp::Association], Array[Integer], Array[Array[Integer]], bool) -> String
    def rusp_stream_sql_of(heads, cols, head_cols, with_limit)
      info = @klass.table_info
      q = @klass.quoted_table
      sel = +""
      names = info.quoted_columns
      cols.each do |s|
        sel << ", " unless sel.empty?
        sel << q << "." << names[s]
      end
      return build_sql(sel, true, with_limit) if heads.empty?
      joins = +""
      hi = 0
      while hi < heads.size
        a = heads[hi]
        al = hi == 0 ? "\"rusp_j0\"" : DB.quote_name("rusp_j" + hi.to_s)
        tn = Record.info_of(a.target).quoted_columns
        head_cols[hi].each do |s|
          sel << ", " unless sel.empty?
          sel << al << "." << tn[s]
        end
        jc = hi == 0 ? a.stream_join : ""
        if jc.empty?
          jc = " LEFT OUTER JOIN " + a.target.quoted_table + " " + al + " ON " + al + "." + DB.quote_name(a.primary_key) +
               " = " + q + "." + DB.quote_name(a.foreign_key)
          a.stream_join = jc if hi == 0
        end
        joins << jc
        hi += 1
      end
      build_sql(sel, true, with_limit, -1, true, joins)
    end

    # Yields the statement positioned on each row of the streamed query.
    #: (Array[Rusp::Association], Array[Integer], Array[Array[Integer]]) { (Rusp::SQLite::Statement) -> void } -> void
    def rusp_stream_each(heads, cols, head_cols)
      want = cols.size
      head_cols.each { |l| want += l.size }
      DB.query(rusp_stream_sql(heads, cols, head_cols), query_binds) do |st|
        raise Error, "streamed query: #{st.column_count} columns, expected #{want}" if st.column_count != want
        while st.step
          yield st
        end
      end
      nil
    end

    # to_json_with, streamed: nil when the relation or the options need the
    # records (an include that is not a joined belongs_to, a nested
    # include, ...).
    #: (untyped, untyped, untyped) -> String?
    def rusp_stream_json(only, except, include)
      sj = StreamJson.find(@klass.table_info, only, except, include)
      if sj.nil?
        incs = JsonPlan.includes_of(include)
        uses = [""]
        uses.clear
        incs.each do |inc|
          return nil unless inc.nested.nil?
          uses << inc.name
        end
        heads = rusp_stream_heads(uses)
        return nil if heads.nil?
        sj = StreamJson.new(@klass, heads, only, except, include, incs)
        return nil if sj.plan.slots.empty? && incs.empty?
        StreamJson.keep(sj)
      else
        heads = rusp_stream_heads(sj.uses)
        return nil if heads.nil?
        unless sj.same_heads?(heads)
          # the same options, another relation shape: plan it again
          sj = StreamJson.new(@klass, heads, only, except, include, JsonPlan.includes_of(include))
        end
      end
      plan = sj.plan
      keys = sj.keys
      at = sj.at
      head_cols = sj.head_cols
      out = +"["
      hint = sj.size_hint
      Escape.rusp_reserve(out, hint + 64) if hint > 0 && !Native::INTERPRETED
      n = 0
      rd = sj.row_desc
      rusp_stream_each(heads, plan.slots, head_cols) do |st|
        out << "," if n > 0
        n += 1
        # the row in one call when it can be (else nothing was written)
        r = rd.empty? ? -1 : st.json_cells_into(out, 0, rd)
        raise Error, "streamed JSON: the output buffer could not grow" if r == -2
        if r != 0
          out << "{"
          first = Record.json_cells_into(out, st, 0, plan)
          i = 0
          while i < keys.size
            out << "," unless first
            first = false
            out << keys[i]
            if st.type(at[i]) == SQLite::NULL
              out << "null"
            else
              out << "{"
              Record.json_cells_into(out, st, at[i] + 1, sj.plan_at(i))
              out << "}"
            end
            i += 1
          end
          out << "}"
        end
      end
      out << "]"
      sj.size_hint = out.bytesize < 4_194_304 ? out.bytesize : 0
      out
    end
  end

  # The plan of a streamed to_json_with for one model and one set of
  # options (keys rendered, the columns of each include), made on the
  # first call and kept (a few per process, found by comparing the options
  # with copies of those they were made for).
  #
  # @plans is its own array, filled and read only by its instance methods
  # (plan_at, whole_row_desc), so it is the unboxed array its declaration
  # asks for. @heads is the relation's own list of associations (a boxed
  # array), compared by same_heads?.
  class StreamJson
    attr_reader :info, :uses, :plan, :keys, :at, :head_cols, :row_desc
    # The size of the last document written with this plan: the next one
    # reserves it (Escape.rusp_reserve), one payload of about its size
    # instead of a chain of doublings from a few bytes. The chain's
    # blocks are retired, freed by a full collection only and counted
    # nowhere until then: a 12 KB document per request left a 1-20 KB
    # chain (39 KB) each, 25 of them at a time in a worker's malloc zone,
    # which macOS keeps resident (docs/performance-memory.md, section 19).
    attr_accessor :size_hint #: Integer

    # @rbs @uses: Array[String]
    # @rbs @keys: Array[String]
    # @rbs @plans: Array[Rusp::JsonPlan]

    KEPT = [StreamJson.allocate]
    KEPT.clear
    LIMIT = 16

    #: (untyped, Array[Rusp::Association], untyped, untyped, untyped, Array[Rusp::JsonInclude]) -> void
    def initialize(klass, heads, only, except, include, incs)
      @info = klass.table_info
      @heads = heads
      @only = JsonPlan.opt_copy(only)
      @except = JsonPlan.opt_copy(except)
      @include = JsonPlan.opt_copy(include)
      @uses = [""]
      @uses.clear
      incs.each { |inc| @uses << inc.name }
      @plan = JsonPlan.new(klass, @info, only, except, nil)
      @keys = [""]
      @keys.clear
      @plans = [@plan]
      @plans.clear
      @at = [0]
      @at.clear
      @head_cols = [[0]]
      @head_cols.clear
      pos = @plan.slots.size
      h = 0
      while h < heads.size
        a = heads[h]
        ti = Record.info_of(a.target)
        k = +""
        Escape.json_str_into(k, a.name)
        k << ":"
        @keys << k
        p = JsonPlan.new(a.target, ti, incs[h].only, incs[h].except, nil)
        @plans.push(p)
        l = [ti.slot("id")]
        p.slots.each { |x| l << x }
        @head_cols << l
        @at << pos
        pos += l.size
        h += 1
      end
      @row_desc = whole_row_desc
      @size_hint = 0
    end

    # Were `heads` the associations this plan was made for (the same
    # objects, in the same order)?
    #: (Array[Rusp::Association]) -> bool
    def same_heads?(heads)
      return true if heads.equal?(@heads)
      return false unless heads.size == @heads.size
      i = 0
      while i < heads.size
        return false unless heads[i].equal?(@heads[i])
        i += 1
      end
      true
    end

    # The plan of include i.
    #: (Integer) -> Rusp::JsonPlan
    def plan_at(i)
      @plans[i]
    end

    # The whole row as one C call writes it (rusp_sq_json_cells), or ""
    # when a cell cannot be (an enum, a key or column past 999).
    #: () -> String
    def whole_row_desc
      d = +""
      plan = @plan
      keys = @keys
      at = @at
      StreamJson.entry(d, "{", 0, "r")
      return +"" unless StreamJson.cells(d, plan, 0)
      h = 0
      while h < keys.size
        k = keys[h]
        k = "," + k unless plan.slots.empty? && h == 0
        StreamJson.entry(d, k, at[h], "o")
        return +"" unless StreamJson.cells(d, @plans[h], at[h] + 1)
        StreamJson.entry(d, "", 0, "e")
        h += 1
      end
      StreamJson.entry(d, "}", 0, "r")
      d
    end

    #: (String, Rusp::JsonPlan, Integer) -> bool
    def self.cells(d, plan, base)
      i = 0
      while i < plan.slots.size
        return false if plan.enum_at[i]
        return false unless StreamJson.entry(d, plan.cell_keys[i], base + i, JsonPlan.cell_kind(plan.plain_at[i], plan.time_at[i]))
        i += 1
      end
      true
    end

    def self.entry(d, key, col, t)
      return false if key.bytesize > 999 || col > 999
      d << JsonPlan.d3(key.bytesize) << key << JsonPlan.d3(col) << t
      true
    end

    def same?(info, only, except, include)
      @info.equal?(info) && JsonPlan.opt_eq(@only, only) && JsonPlan.opt_eq(@except, except) && JsonPlan.opt_eq(@include, include)
    end

    #: (Rusp::TableInfo, untyped, untyped, untyped) -> Rusp::StreamJson?
    def self.find(info, only, except, include)
      i = 0
      while i < KEPT.size
        sj = KEPT[i]
        return sj if sj.same?(info, only, except, include)
        i += 1
      end
      nil
    end

    #: (Rusp::StreamJson) -> void
    def self.keep(sj)
      KEPT << sj if KEPT.size < LIMIT
      nil
    end
  end

  # A streamed template loop (`rusp build` writes it for a display-only
  # `@records.each do |r|` that reads only columns and belongs_to columns,
  # see stream_views in cli/rusp.rb): the relation's rows, reading the
  # columns the loop reads, in an order the build worked out.
  #
  # @heads and @head_cols are the relation's and the template's own
  # arrays, passed on to rusp_stream_each as they are (a stream is opened
  # on every render: no copy), so they stay ordinary arrays, typed by
  # initialize's signature.
  class RowStream
    # @rbs @rel: ActiveRecord::Relation
    # @rbs @cols: Array[Integer]
    # @rbs @ids: Array[Integer]

    # The stream of `v` when it is a relation of `model` that can be
    # streamed reading the associations `uses`; nil otherwise (the loop
    # then runs as written). `cols` are the slots read of the model's own
    # table, `head_cols[i]` those of association uses[i] (its id first).
    #: (untyped, String, Array[String], Array[Integer], Array[Array[Integer]]) -> Rusp::RowStream?
    def self.open(v, model, uses, cols, head_cols)
      return nil unless v.is_a?(Relation)
      return nil unless v.model_name == model
      heads = v.rusp_stream_heads(uses)
      return nil if heads.nil?
      RowStream.new(v, heads, cols, head_cols)
    end

    #: (ActiveRecord::Relation, Array[Rusp::Association], Array[Integer], Array[Array[Integer]]) -> void
    def initialize(rel, heads, cols, head_cols)
      @rel = rel
      @heads = heads
      @cols = cols
      @head_cols = head_cols
      @ids = [0]
      @ids.clear
      pos = cols.size
      head_cols.each do |l|
        @ids << pos
        pos += l.size
      end
    end

    # Yields the statement on each row.
    def each_row
      @rel.rusp_stream_each(@heads, @cols, @head_cols) { |st| yield st }
      nil
    end

    # Result column i, of association k's table (raises as reading it off
    # a nil association does when the row has none).
    #: (Rusp::SQLite::Statement, Integer, Integer) -> untyped
    def cell(st, k, i)
      need(st, k, i)
      st.value(i)
    end

    #: (Rusp::SQLite::Statement, Integer, Integer) -> String
    def str_at(st, k, i)
      need(st, k, i)
      st.str_at(i)
    end

    #: (String, Rusp::SQLite::Statement, Integer, Integer) -> void
    def html_into(out, st, k, i)
      need(st, k, i)
      st.html_into(out, i)
    end

    #: (Rusp::SQLite::Statement, Integer, Integer) -> void
    def need(st, k, i)
      at = @ids[k]
      return nil if st.type(at) != SQLite::NULL
      name = Record.info_of(@heads[k].target).columns[@head_cols[k][i - at]]
      raise NoMethodError, "undefined method '#{name}' for nil"
    end
  end

  class Record
    # The plan's columns of one table, from result column o on (one per
    # plan slot, in order), as rusp_json_into writes a record loaded from
    # them. Answers whether it wrote nothing.
    #: (String, Rusp::SQLite::Statement, Integer, Rusp::JsonPlan) -> bool
    def self.json_cells_into(out, st, o, plan)
      desc = plan.cells_desc
      unless desc.empty?
        r = st.json_cells_into(out, o, desc)
        return plan.slots.empty? if r == 0
        raise Error, "streamed JSON: the output buffer could not grow" if r == -2
      end
      slots = plan.slots
      ckeys = plan.cell_keys
      plain = plan.plain_at
      i = 0
      n = slots.size
      while i < n
        if plain[i]
          # the key ("," before all but the first) and the cell, in one call
          st.json_kv_into(out, ckeys[i], o + i)
        else
          s = slots[i]
          out << ckeys[i]
          v = st.value(o + i)
          if plan.time_at[i]
            Record.json_time_into(out, v)
          else
            v = Record.truthy?(v) if !v.nil? && plan.info.bool_at?(s)
            v = plan.enums[i].label_for(v) if plan.enum_at[i]
            Rusp.json_value_into(out, v)
          end
        end
        i += 1
      end
      n == 0
    end
  end
end

module Rusp
  # What a streamed read of one relation shape works out before its first
  # row (the joined associations, the SELECT), kept by the relations of a
  # RelationSite so that each request binds and runs it instead of working
  # it out again.
  class StreamMemo
    attr_accessor :uses, :heads, :cols, :head_cols, :sql
    attr_reader :limit_sqls

    # @rbs @uses: Array[String]?
    # @rbs @heads: Array[Rusp::Association]?

    def initialize
      @uses = nil
      @heads = nil
      @cols = nil
      @head_cols = nil
      @sql = ""
      @limit_sqls = { 0 => "" }
      @limit_sqls.clear
    end
  end

  # A model method whose body is a fixed chain of relation builders on one
  # of the model's has_many associations, as `rusp build` finds it
  # (gen_relation_sites in cli/rusp.rb):
  #
  #   def latest_messages(n = 40)
  #     messages.includes(:user).order(created_at: :desc, id: :desc).limit(n)
  #   end
  #
  # builds the same relation for every owner but for one bind, the owner's
  # key. The build gives each such method a site number; the first call
  # (per worker, per Integer argument) builds the relation as written and
  # keeps it as the site's template; later calls copy the template with
  # the new owner's key: one Relation and its bind list instead of the
  # builders, the quoted names and the SQL. The copies share the template's
  # StreamMemo, so a streamed read of them reuses the joins and the SQL.
  #
  # A template is kept only when nothing could make the chain build
  # differently for another owner: no scoping block, no default scope, no
  # association scope or `as:`, a foreign key with no enum or attribute
  # type, an owner that is saved and has no preloaded copy of the
  # association, and exactly the association's one condition.
  module RelationSite
    TEMPLATES = { 0 => Relation.new(Record) }
    TEMPLATES.clear
    KEYS = { 0 => 0 }
    KEYS.clear

    # The site's relation for `owner`, or nil (the method then runs its body).
    #: (Integer, Rusp::Record, String, Integer) -> ActiveRecord::Relation?
    def self.get(site, owner, name, key)
      t = TEMPLATES[site]
      return nil if t.nil? || KEYS[site] != key || !SCOPE_STACK.empty?
      return nil if owner.new_record? || owner.association_cached?(name)
      o = t.association_owner
      return nil if o.nil? || o.class.name.to_s != owner.class.name.to_s
      t.rusp_site_copy(owner)
    end

    # The body's relation, kept as the site's template when it can be
    # (key -1: an argument that is not an Integer, never kept).
    #: (Integer, Rusp::Record, String, Integer, ActiveRecord::Relation) -> ActiveRecord::Relation
    def self.put(site, owner, name, key, rel)
      if key != -1 && SCOPE_STACK.empty? && !owner.new_record? && !owner.association_cached?(name) &&
         rel.rusp_site_template?(owner, name)
        t = rel.spawn
        t.rusp_memo_init
        TEMPLATES[site] = t
        KEYS[site] = key
      end
      rel
    end
  end

  module RelationSite
    CLASS_TEMPLATES = { 0 => Relation.new(Record) }
    CLASS_TEMPLATES.clear

    # A chain on a model class (`Article.includes(:author).order(id: :desc)`,
    # in a controller: gen_class_sites in cli/rusp.rb), built once per
    # worker; each call gets a copy, sharing the template's StreamMemo (its
    # limit/offset, applied to the copy, are binds of the memoized SQL).
    #: (Integer) -> ActiveRecord::Relation?
    def self.get_class(site)
      t = CLASS_TEMPLATES[site]
      return nil if t.nil? || !SCOPE_STACK.empty?
      r = t.spawn
      r.rusp_memo = t.rusp_memo
      r
    end

    #: (Integer, ActiveRecord::Relation) -> ActiveRecord::Relation
    def self.put_class(site, rel)
      if SCOPE_STACK.empty? && rel.rusp_class_template?
        t = rel.spawn
        t.rusp_memo_init
        CLASS_TEMPLATES[site] = t
      end
      rel
    end
  end

  class Relation
    # Built from the model class alone, the same for every call.
    def rusp_class_template?
      return false unless @assoc.nil? && @owner.nil? && @loaded.nil? && @more.nil? && @binds.empty? && @wheres.empty?
      return false unless @having_binds.empty? && @limit < 0 && @offset < 0 && @page == 0
      info = @klass.table_info
      info.default_scope_fn.empty? && info.type_slot < 0
    end

    #: () -> Rusp::StreamMemo?
    def rusp_memo
      @memo
    end

    def rusp_memo_init
      @memo = StreamMemo.new if @memo.nil?
      nil
    end

    #: (Rusp::StreamMemo?) -> void
    def rusp_memo=(m)
      @memo = m
    end

    # Can this relation, built for `owner` by association `name`, be copied
    # for another owner by replacing its one bind?
    def rusp_site_template?(owner, name)
      a = @assoc
      return false if a.nil? || !@owner.equal?(owner) || a.name != name
      return false unless a.kind == "has_many" && a.as.empty? && a.scope_fn.empty? && !a.through?
      return false unless @loaded.nil? && @more.nil? && @having_binds.empty? && @binds.size == 1 && @wheres.size == 1
      info = @klass.table_info
      return false unless info.default_scope_fn.empty? && info.type_slot < 0
      fk = a.foreign_key
      return false unless ENUMS.empty? || Record.enum_for(@klass, fk).nil?
      return false unless ATTR_SPECS.empty? || Record.attr_spec_for(@klass, fk).nil?
      d = @eq_defaults
      return false if d.nil? || d.size != 1 || d[0][0] != fk
      k = owner.owner_key(a)
      return false if k.nil? || !(k.is_a?(Integer) || k.is_a?(String))
      @binds[0] == Record.to_db(k)
    end

    # This template for another owner: its conditions shared, the owner's
    # key as the bind; nil when that key cannot stand in (nil: IS NULL).
    #: (Rusp::Record) -> ActiveRecord::Relation?
    def rusp_site_copy(owner)
      a = @assoc
      return nil if a.nil?
      k = owner.owner_key(a)
      return nil if k.nil? || !(k.is_a?(Integer) || k.is_a?(String))
      r = spawn
      r.rusp_site_bind(a.foreign_key, k, @memo)
      r.set_owner(a, owner)
      r
    end

    # (the template's lists stay shared: own_wheres copies them before any
    # change, binds and defaults included)
    def rusp_site_bind(fk, k, memo)
      b = [Record.to_db(k)]
      @binds = b
      @eq_defaults = [[fk, k]]
      @memo = memo
      nil
    end
  end
end
