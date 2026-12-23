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
# text is the same as building the records and writing them, because a
# relation is streamed only when that is guaranteed (Relation#facet_stream_heads):
#
#   - the query is the one to_a runs (the same SQL and statement);
#   - every model involved is compiled and its table is exactly what its
#     migrations made (TableInfo#fast_fill: the columns are the slots, in
#     order), with no single-table inheritance and nothing that runs when
#     a row is loaded (after_find, after_initialize, serialized, encrypted
#     or typed attributes);
#   - every association read is a belongs_to the query joins
#     (Relation#join_includes), so its columns are in the same row;
#   - nothing else about the records is observable (no readonly or
#     strict_loading flag, not already loaded, no unsaved records waiting
#     on an owner).
#
# Anything else takes the ordinary path (to_a, then the records).
module Facet
  class Relation
    # The joined belongs_to associations of this relation's query, in the
    # order their columns follow the records' own, when the result may be
    # streamed and every name in `uses` is one of them; nil otherwise.
    #: (Array[String]) -> Array[Facet::Association]?
    def facet_stream_heads(uses)
      return nil unless @loaded.nil? && !none_flag && flags == 0
      info = @klass.table_info
      return nil unless info.fast_fill && info.type_slot < 0 && !info.load_hooks(@klass)
      o = @owner
      if o && @assoc
        return nil if o.strict_loading? || !o.pending_names_or_nil.nil?
      end
      heads = Record.association_list
      if @includes.empty?
        # SELECT * FROM the table: the columns are the table's
        return nil unless @select.empty? && !@distinct && @group.empty? && @joins.empty? && from_sql.empty?
        return uses.empty? ? heads : nil
      end
      heads = join_includes
      return nil if heads.empty?
      uses.each do |n|
        found = false
        heads.each { |a| found = true if a.name == n }
        return nil unless found
      end
      heads.each do |a|
        t = a.target
        ti = Record.info_of(t)
        return nil unless ti.fast_fill && !ti.load_hooks(t)
      end
      heads
    end

    # The SQL to_a runs for these heads (Record.load_joined's, or the plain
    # SELECT *).
    #: (Array[Facet::Association]) -> String
    def facet_stream_sql(heads)
      return build_sql(select_clause) if heads.empty?
      q = @klass.quoted_table
      sel = +""
      sel << q << ".*"
      joins = +""
      hi = 0
      while hi < heads.size
        a = heads[hi]
        al = DB.quote_name("facet_j" + hi.to_s)
        sel << ", " << al << ".*"
        joins << " LEFT OUTER JOIN " << a.target.quoted_table << " " << al << " ON " << al << "." << DB.quote_name(a.primary_key) <<
          " = " << q << "." << DB.quote_name(a.foreign_key)
        hi += 1
      end
      build_sql(sel, true, true, -1, true, joins)
    end

    # The first result column of each head's table.
    #: (Array[Facet::Association]) -> Array[Integer]
    def facet_stream_offsets(heads)
      out = [0]
      out.clear
      at = @klass.table_info.columns.size
      heads.each do |a|
        out << at
        at += Record.info_of(a.target).columns.size
      end
      out << at
      out
    end

    # Yields the statement positioned on each row of the streamed query.
    #: (Array[Facet::Association]) { (Facet::SQLite::Statement) -> void } -> void
    def facet_stream_each(heads)
      want = facet_stream_offsets(heads).last
      DB.query(facet_stream_sql(heads), query_binds) do |st|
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
      offs = facet_stream_offsets(heads)
      # per include: its key, plan, first column and id column
      keys = [""]
      keys.clear
      plans = [plan]
      plans.clear
      at = [0]
      at.clear
      ids = [0]
      ids.clear
      incs.each do |inc|
        h = 0
        h += 1 while heads[h].name != inc.name
        a = heads[h]
        ti = Record.info_of(a.target)
        k = +""
        Escape.json_str_into(k, a.name)
        k << ":"
        keys << k
        plans << JsonPlan.new(a.target, ti, inc.only, inc.except, nil)
        at << offs[h]
        ids << offs[h] + ti.columns.index("id").to_i
      end
      out = +"["
      n = 0
      facet_stream_each(heads) do |st|
        out << "," if n > 0
        n += 1
        out << "{"
        first = Record.json_cells_into(out, st, 0, plan)
        i = 0
        while i < keys.size
          out << "," unless first
          first = false
          out << keys[i]
          if st.type(ids[i]) == SQLite::NULL
            out << "null"
          else
            out << "{"
            Record.json_cells_into(out, st, at[i], plans[i])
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
  # see cli stream_views): the relation's rows, and where the columns of
  # each association the loop reads start in a row.
  class RowStream
    # @rbs @rel: Facet::Relation
    # @rbs @heads: Array[Facet::Association]
    # @rbs @offs: Array[Integer]
    # @rbs @ids: Array[Integer]
    # @rbs @infos: Array[Facet::TableInfo]

    # The stream of `v` when it is a relation of `model` that can be
    # streamed reading the associations `uses`; nil otherwise (the loop
    # then runs as written).
    #: (untyped, String, Array[String]) -> Facet::RowStream?
    def self.open(v, model, uses)
      return nil unless v.is_a?(Relation)
      return nil unless v.model_name == model
      heads = v.facet_stream_heads(uses)
      return nil if heads.nil?
      RowStream.new(v, heads, uses)
    end

    #: (Facet::Relation, Array[Facet::Association], Array[String]) -> void
    def initialize(rel, heads, uses)
      @rel = rel
      @heads = heads
      all = rel.facet_stream_offsets(heads)
      @offs = [0]
      @offs.clear
      @ids = [0]
      @ids.clear
      @infos = [rel.klass.table_info]
      @infos.clear
      uses.each do |n|
        h = 0
        h += 1 while heads[h].name != n
        ti = Record.info_of(heads[h].target)
        @offs << all[h]
        @ids << all[h] + ti.columns.index("id").to_i
        @infos << ti
      end
    end

    # Yields the statement on each row.
    def each_row
      @rel.facet_stream_each(@heads) { |st| yield st }
      nil
    end

    # Column s of association k's table in this row (raises as reading it
    # off a nil association does when the row has none).
    #: (Facet::SQLite::Statement, Integer, Integer) -> untyped
    def cell(st, k, s)
      need(st, k, s)
      st.value(@offs[k] + s)
    end

    #: (String, Facet::SQLite::Statement, Integer, Integer) -> void
    def html_into(out, st, k, s)
      need(st, k, s)
      st.html_into(out, @offs[k] + s)
    end

    #: (Facet::SQLite::Statement, Integer, Integer) -> void
    def need(st, k, s)
      return nil if st.type(@ids[k]) != SQLite::NULL
      raise NoMethodError, "undefined method '#{@infos[k].columns[s]}' for nil"
    end
  end

  class Record
    # The plan's columns of one table's part of the current row (from
    # result column o), as facet_json_into writes a record loaded from it.
    # Answers whether it wrote nothing.
    #: (String, Facet::SQLite::Statement, Integer, Facet::JsonPlan) -> bool
    def self.json_cells_into(out, st, o, plan)
      slots = plan.slots
      keys = plan.keys
      enum_at = plan.enum_at
      info = plan.info
      i = 0
      n = slots.size
      while i < n
        s = slots[i]
        out << "," if i > 0
        out << keys[i]
        if info.bool_at?(s) || enum_at[i]
          v = st.value(o + s)
          v = Record.truthy?(v) if !v.nil? && info.bool_at?(s)
          v = plan.enums[i].label_for(v) if enum_at[i]
          Facet.json_value_into(out, v)
        else
          st.json_into(out, o + s)
        end
        i += 1
      end
      n == 0
    end
  end
end
