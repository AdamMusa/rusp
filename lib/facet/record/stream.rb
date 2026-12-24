# Streamed rows: a relation's result written straight from the statement
# into a response, with no record built.
#
#   render json: Article.includes(:author).order(id: :desc).limit(20)
#                       .to_json_with(include: { author: { only: [:id, :name] } })
#
# A relation whose records would only be turned into text (to_json_with,
# or a display-only loop of a template, which `facet build` compiles to
# use this) does not need the records: each cell is appended to the output
# as it comes off the statement, the way hand-written C would do it. The
# query selects only the columns the output reads. The text is the same as
# building the records and writing them, because a relation is streamed
# only when that is guaranteed (Relation#facet_stream_heads):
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
module Facet
  class Relation
    # The joined belongs_to associations named by `uses`, in that order,
    # when the result may be streamed reading them; nil otherwise.
    #: (Array[String]) -> Array[Facet::Association]?
    def facet_stream_heads(uses)
      return nil unless @loaded.nil? && !none_flag && flags == 0
      info = @klass.table_info
      return nil unless info.fast_fill && info.type_slot < 0 && !info.load_hooks(@klass)
      o = @owner
      if o && @assoc
        return nil if o.strict_loading? || !o.pending_names_or_nil.nil?
      end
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
    #: (Array[Facet::Association], Array[Integer], Array[Array[Integer]]) -> String
    def facet_stream_sql(heads, cols, head_cols)
      info = @klass.table_info
      q = @klass.quoted_table
      sel = +""
      names = info.quoted_columns
      cols.each do |s|
        sel << ", " unless sel.empty?
        sel << q << "." << names[s]
      end
      return build_sql(sel) if heads.empty?
      joins = +""
      hi = 0
      while hi < heads.size
        a = heads[hi]
        al = hi == 0 ? "\"facet_j0\"" : DB.quote_name("facet_j" + hi.to_s)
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
      build_sql(sel, true, true, -1, true, joins)
    end

    # Yields the statement positioned on each row of the streamed query.
    #: (Array[Facet::Association], Array[Integer], Array[Array[Integer]]) { (Facet::SQLite::Statement) -> void } -> void
    def facet_stream_each(heads, cols, head_cols)
      want = cols.size
      head_cols.each { |l| want += l.size }
      DB.query(facet_stream_sql(heads, cols, head_cols), query_binds) do |st|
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
    def facet_stream_json(only, except, include)
      incs = JsonPlan.includes_of(include)
      uses = [""]
      uses.clear
      incs.each do |inc|
        return nil unless inc.nested.nil?
        uses << inc.name
      end
      heads = facet_stream_heads(uses)
      return nil if heads.nil?
      plan = JsonPlan.new(@klass, @klass.table_info, only, except, nil)
      return nil if plan.slots.empty? && incs.empty?
      # per include: its key, plan and where its id and columns are; the
      # id column comes first (NULL: no associated record)
      keys = [""]
      keys.clear
      plans = [plan]
      plans.clear
      at = [0]
      at.clear
      head_cols = [[0]]
      head_cols.clear
      pos = plan.slots.size
      h = 0
      while h < heads.size
        a = heads[h]
        ti = Record.info_of(a.target)
        k = +""
        Escape.json_str_into(k, a.name)
        k << ":"
        keys << k
        p = JsonPlan.new(a.target, ti, incs[h].only, incs[h].except, nil)
        plans << p
        l = [ti.slot("id")]
        p.slots.each { |s| l << s }
        head_cols << l
        at << pos
        pos += l.size
        h += 1
      end
      out = +"["
      n = 0
      facet_stream_each(heads, plan.slots, head_cols) do |st|
        out << "," if n > 0
        n += 1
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
            Record.json_cells_into(out, st, at[i] + 1, plans[i])
            out << "}"
          end
          i += 1
        end
        out << "}"
      end
      out << "]"
    end
  end

  # A streamed template loop (`facet build` writes it for a display-only
  # `@records.each do |r|` that reads only columns and belongs_to columns,
  # see stream_views in cli/facet.rb): the relation's rows, reading the
  # columns the loop reads, in an order the build worked out.
  class RowStream
    # @rbs @rel: Facet::Relation
    # @rbs @heads: Array[Facet::Association]
    # @rbs @cols: Array[Integer]
    # @rbs @head_cols: Array[Array[Integer]]
    # @rbs @ids: Array[Integer]

    # The stream of `v` when it is a relation of `model` that can be
    # streamed reading the associations `uses`; nil otherwise (the loop
    # then runs as written). `cols` are the slots read of the model's own
    # table, `head_cols[i]` those of association uses[i] (its id first).
    #: (untyped, String, Array[String], Array[Integer], Array[Array[Integer]]) -> Facet::RowStream?
    def self.open(v, model, uses, cols, head_cols)
      return nil unless v.is_a?(Relation)
      return nil unless v.model_name == model
      heads = v.facet_stream_heads(uses)
      return nil if heads.nil?
      RowStream.new(v, heads, cols, head_cols)
    end

    #: (Facet::Relation, Array[Facet::Association], Array[Integer], Array[Array[Integer]]) -> void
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
      @rel.facet_stream_each(@heads, @cols, @head_cols) { |st| yield st }
      nil
    end

    # Result column i, of association k's table (raises as reading it off
    # a nil association does when the row has none).
    #: (Facet::SQLite::Statement, Integer, Integer) -> untyped
    def cell(st, k, i)
      need(st, k, i)
      st.value(i)
    end

    #: (Facet::SQLite::Statement, Integer, Integer) -> String
    def str_at(st, k, i)
      need(st, k, i)
      st.str_at(i)
    end

    #: (String, Facet::SQLite::Statement, Integer, Integer) -> void
    def html_into(out, st, k, i)
      need(st, k, i)
      st.html_into(out, i)
    end

    #: (Facet::SQLite::Statement, Integer, Integer) -> void
    def need(st, k, i)
      at = @ids[k]
      return nil if st.type(at) != SQLite::NULL
      name = Record.info_of(@heads[k].target).columns[@head_cols[k][i - at]]
      raise NoMethodError, "undefined method '#{name}' for nil"
    end
  end

  class Record
    # The plan's columns of one table, from result column o on (one per
    # plan slot, in order), as facet_json_into writes a record loaded from
    # them. Answers whether it wrote nothing.
    #: (String, Facet::SQLite::Statement, Integer, Facet::JsonPlan) -> bool
    def self.json_cells_into(out, st, o, plan)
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
          v = Record.truthy?(v) if !v.nil? && plan.info.bool_at?(s)
          v = plan.enums[i].label_for(v) if plan.enum_at[i]
          Facet.json_value_into(out, v)
        end
        i += 1
      end
      n == 0
    end
  end
end
