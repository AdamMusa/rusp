# JSON for records, written straight into one String.
#
#   render json: post.to_json
#   render json: Post.recent.limit(20).to_json_with(only: [:id, :title], include: { author: { only: [:id, :name] } })
#
# (`to_json_with(...)` is Rails' `to_json(options)`: Spinel's json package routes
# every `x.to_json(...)` call through its own generator, so the options
# form has a name of its own.)
#
# The shape is as_json's (Rails'): the loaded columns in table order (only:
# / except: filter them, *_digest columns are left out, enums give their
# label), then each included association, nested with its own options.
# Nothing is built on the way: no Hash per record, no intermediate Strings
# for keys (they are rendered once per call) or values (Strings, Integers,
# nil and booleans are appended in place, Facet::Escape).
module Facet
  # One `include:` entry: the association and its own options.
  class JsonInclude
    attr_reader :name, :only, :except, :nested

    # @rbs @plan: Facet::JsonPlan?
    # @rbs @owner_info: Facet::TableInfo?
    # @rbs @assoc: Facet::Association?

    def initialize(name, only, except, nested)
      @name = name
      @only = only
      @except = except
      @nested = nested
      @plan = nil
      @owner_info = nil
      @assoc = nil
      @row_info = nil
      @row_plan = nil
      @row_sql = ""
    end

    # A belongs_to included in one record's JSON, written straight from
    # its row (Record#facet_json_into): the plan and `SELECT <its columns>
    # FROM <table> WHERE id = ? LIMIT 1`, worked out once per target
    # model; nil when the target's records must be built (not a compiled
    # model matching its migrations, single-table inheritance, a default
    # scope, something that runs on load, typed attributes).
    #: (Facet::Association) -> Facet::JsonPlan?
    def row_plan(a)
      t = a.target
      ti = Record.info_of(t)
      p = @row_plan
      return p if p && @row_info.equal?(ti)
      return nil unless ti.fast_fill && ti.type_slot < 0 && ti.default_scope_fn.empty? && !ti.load_hooks(t)
      p = JsonPlan.new(t, ti, @only, @except, nil)
      p.slots.each { |s| return nil unless ATTR_SPECS.empty? || Record.attr_spec_for(t, ti.names[s]).nil? }
      q = t.quoted_table
      names = ti.quoted_columns
      sel = +""
      p.slots.each do |s|
        sel << ", " unless sel.empty?
        sel << q << "." << names[s]
      end
      sel = q + "." + DB.quote_name(a.primary_key) if sel.empty?
      @row_sql = "SELECT " + sel + " FROM " + q + " WHERE " + q + "." + DB.quote_name(a.primary_key) + " = ? LIMIT 1"
      @row_plan = p
      @row_info = ti
      p
    end

    def row_sql
      @row_sql
    end

    # The plan for the included records of `rec`'s model (made once per
    # call and model).
    #: (Facet::Record) -> Facet::JsonPlan
    def plan_for(rec)
      p = @plan
      return p if p && p.info.equal?(rec.table_info)
      p = JsonPlan.new(rec.class, rec.table_info, @only, @except, @nested)
      @plan = p
      p
    end

    # The association on `owner`'s model (looked up once per model).
    #: (Facet::Record) -> Facet::Association
    def association_of(owner)
      a = @assoc
      return a if a && @owner_info.equal?(owner.table_info)
      a = Record.association_for!(owner.class, @name)
      @assoc = a
      @owner_info = owner.table_info
      a
    end
  end

  # The placeholder enum of a JsonPlan column that is not an enum.
  NO_ENUM = EnumDef.new("", "")

  # The columns a JsonPlan writes (slot, "key": text, enum), per model and
  # only:/except:.
  class JsonColumns
    attr_reader :slots, :keys, :enums, :enum_at, :cell_keys, :plain_at
    attr_accessor :cells_desc

    # @rbs @slots: Array[Integer]
    # @rbs @keys: Array[String]
    # @rbs @enum_at: Array[bool]
    # @rbs @cell_keys: Array[String]
    # @rbs @plain_at: Array[bool]

    def initialize
      @slots = [0]
      @slots.clear
      @keys = [""]
      @keys.clear
      @enums = [NO_ENUM]
      @enums.clear
      @enum_at = [false]
      @enum_at.clear
      # for a streamed row (Record.json_cells_into): each key with the ","
      # before it (none before the first), and whether the cell goes out
      # as SQLite has it (not a boolean or an enum)
      @cell_keys = [""]
      @cell_keys.clear
      @plain_at = [false]
      @plain_at.clear
      # the cells as one C call writes them (SQLite::Statement#json_cells_into),
      # "" when one of them cannot be (an enum)
      @cells_desc = +""
    end
  end

  JSON_COLUMNS = { "" => JsonColumns.new }
  JSON_COLUMNS.clear

  # A Hash option as opt_copy keeps it.
  class JsonOptHash
    attr_reader :keys, :vals

    def initialize
      @keys = []
      @vals = []
    end
  end

  # A kept JsonPlan and copies of the options it was made for (JsonPlan.for).
  class JsonPlanKey
    attr_reader :plan

    def initialize(plan, only, except, include)
      @plan = plan
      @only = JsonPlan.opt_copy(only)
      @except = JsonPlan.opt_copy(except)
      @include = JsonPlan.opt_copy(include)
    end

    def same?(info, only, except, include)
      @plan.info.equal?(info) && JsonPlan.opt_eq(@only, only) && JsonPlan.opt_eq(@except, except) && JsonPlan.opt_eq(@include, include)
    end
  end

  # What to write for the records of one model under one set of options.
  class JsonPlan
    attr_reader :info, :slots, :keys, :enums, :enum_at, :includes, :cell_keys, :plain_at, :cells_desc

    # @rbs @cell_keys: Array[String]
    # @rbs @plain_at: Array[bool]

    # @rbs @info: Facet::TableInfo
    # @rbs @slots: Array[Integer]
    # @rbs @keys: Array[String]
    # @rbs @enum_at: Array[bool]
    # @rbs @includes: Array[Facet::JsonInclude]

    def initialize(klass, info, only, except, include)
      @info = info
      @only = JsonPlan.names(only)
      @except = JsonPlan.names(except)
      # the columns part depends only on the model and only/except: made
      # once per process (JSON_COLUMNS), shared by every plan (read-only)
      key = +""
      key << info.serial.to_s << "|" << klass.name.to_s
      o = @only
      if o
        key << "|o"
        o.each { |x| key << "," << x }
      end
      e = @except
      if e
        key << "|e"
        e.each { |x| key << "," << x }
      end
      c = columns_for(key, klass, info)
      @slots = c.slots
      @keys = c.keys
      @enums = c.enums
      @enum_at = c.enum_at
      @cell_keys = c.cell_keys
      @plain_at = c.plain_at
      @cells_desc = c.cells_desc
      @includes = JsonPlan.includes_of(include)
    end

    KEPT = [JsonPlanKey.allocate]
    KEPT.clear

    # The columns part of the plan for `key` (cached).
    #: (String, untyped, Facet::TableInfo) -> Facet::JsonColumns
    def columns_for(key, klass, info)
      have = JSON_COLUMNS[key]
      return have unless have.nil?
      c = JsonColumns.new
      names = info.names
      s = 0
      while s < names.size
        n = names[s]
        if wants?(n)
          c.slots << s
          c.keys << JSON.generate(n) + ":"
          en = ENUMS.empty? ? nil : Record.enum_for(klass, n)
          c.enum_at << !en.nil?
          c.enums << (en.nil? ? NO_ENUM : en)
          c.cell_keys << (c.cell_keys.empty? ? "" : ",") + c.keys.last.to_s
          c.plain_at << (en.nil? && !info.bool_at?(s))
        end
        s += 1
      end
      c.cells_desc = JsonPlan.cells_desc(c, info)
      # (bounded: options built from request data must not grow it)
      JSON_COLUMNS[key] = c if JSON_COLUMNS.size < 512
      c
    end

    # The plan for a model and options: made on the first call, then found
    # again by comparing the options with copies of those it was made for
    # (a few per process; options built from request data still work, they
    # are planned per call once the list is full).
    #: (untyped, Facet::TableInfo, untyped, untyped, untyped) -> Facet::JsonPlan
    def self.for(klass, info, only, except, include)
      i = 0
      while i < KEPT.size
        k = KEPT[i]
        return k.plan if k.same?(info, only, except, include)
        i += 1
      end
      plan = JsonPlan.new(klass, info, only, except, include)
      KEPT << JsonPlanKey.new(plan, only, except, include) if KEPT.size < 32
      plan
    end

    # A copy of to_json_with's options (Arrays copied, Hashes as their
    # keys and values), to compare later calls' options with (opt_eq).
    def self.opt_copy(v)
      if v.is_a?(Array)
        return v.map { |x| JsonPlan.opt_copy(x) }
      elsif v.is_a?(Hash)
        h = JsonOptHash.new
        v.each do |k, x|
          h.keys << k
          h.vals << JsonPlan.opt_copy(x)
        end
        return h
      end
      v
    end

    # Are the options `v` those `c` (opt_copy) was made from? (Walks them
    # by index and key: nothing is allocated.)
    def self.opt_eq(c, v)
      if c.is_a?(JsonOptHash)
        return false unless v.is_a?(Hash) && v.size == c.keys.size
        ks = c.keys
        vs = c.vals
        i = 0
        while i < ks.size
          k = ks[i]
          return false unless v.key?(k) && JsonPlan.opt_eq(vs[i], v[k])
          i += 1
        end
        return true
      elsif c.is_a?(Array)
        return false unless v.is_a?(Array) && v.size == c.size
        i = 0
        while i < c.size
          return false unless JsonPlan.opt_eq(c[i], v[i])
          i += 1
        end
        return true
      end
      return false if v.is_a?(Array) || v.is_a?(Hash)
      c == v
    end

    # "KKK<key>CCCt" per cell (see facet_sq_json_cells), or "".
    #: (Facet::JsonColumns, Facet::TableInfo) -> String
    def self.cells_desc(c, info)
      d = +""
      i = 0
      while i < c.slots.size
        return +"" if c.enum_at[i] || i > 999
        k = c.cell_keys[i]
        return +"" if k.bytesize > 999
        d << JsonPlan.d3(k.bytesize) << k << JsonPlan.d3(i) << (c.plain_at[i] ? "p" : "b")
        i += 1
      end
      d
    end

    def self.d3(n)
      (n < 10 ? "00" : (n < 100 ? "0" : "")) + n.to_s
    end

    # The column/attribute names an only:/except: option lists.
    #: (untyped) -> Array[String]?
    def self.names(v)
      return nil if v.nil?
      out = [""]
      out.clear
      if v.is_a?(Array)
        v.each { |x| out << x.to_s }
      else
        out << v.to_s
      end
      out
    end

    def wants?(n)
      return false if n.end_with?("_digest")
      o = @only
      return false if o && !o.include?(n)
      e = @except
      return false if e && e.include?(n)
      true
    end

    # include: :author / [:author, :tags] / { author: { only: [:name] }, tags: nil }
    def self.includes_of(v)
      out = [JsonInclude.new("", nil, nil, nil)]
      out.clear
      return out if v.nil?
      list = v.is_a?(Array) ? v : [v]
      list.each do |x|
        if x.is_a?(Hash)
          x.each do |k, opts|
            if opts.is_a?(Hash)
              out << JsonInclude.new(k.to_s, opts[:only], opts[:except], opts[:include])
            else
              out << JsonInclude.new(k.to_s, nil, nil, nil)
            end
          end
        else
          out << JsonInclude.new(x.to_s, nil, nil, nil)
        end
      end
      out
    end
  end

  class Record
    # post.to_json: as_json, generated.
    def to_json(*_a)
      JSON.generate(as_json)
    end

    # post.to_json_with(only: [...], except: [...], include: ...): the JSON text.
    def to_json_with(only: nil, except: nil, include: nil)
      out = +""
      facet_json_into(out, JsonPlan.for(self.class, @info, only, except, include))
      out
    end

    # Records (an Array or a loaded Relation) as a JSON array.
    def self.json_array(records, only: nil, except: nil, include: nil)
      out = +"["
      list = records.to_a
      return out << "]" if list.empty?
      plan = JsonPlan.for(list[0].class, list[0].table_info, only, except, include)
      i = 0
      while i < list.size
        r = list[i]
        out << "," if i > 0
        plan = JsonPlan.for(r.class, r.table_info, only, except, include) unless plan.info.equal?(r.table_info)
        r.facet_json_into(out, plan)
        i += 1
      end
      out << "]"
    end

    #: (String, Facet::JsonPlan) -> void
    def facet_json_into(out, plan)
      out << "{"
      first = true
      slots = plan.slots
      keys = plan.keys
      enum_at = plan.enum_at
      typed = @facet_more
      i = 0
      n = slots.size
      while i < n
        s = slots[i]
        if slot_present?(s)
          out << "," unless first
          first = false
          out << keys[i]
          if !typed.nil? && typed.typed_key?(@info.names[s])
            out << JSON.generate([typed.typed_get(@info.names[s])])[1..-2].to_s
          elsif enum_at[i]
            Facet.json_value_into(out, plan.enums[i].label_for(read_slot(s)))
          else
            Facet.json_value_into(out, read_slot(s))
          end
        end
        i += 1
      end
      ex = @extra
      if ex
        ex.each do |k, v|
          next unless plan.wants?(k)
          out << "," unless first
          first = false
          Escape.json_str_into(out, k)
          out << ":"
          Facet.json_value_into(out, v)
        end
      end
      incs = plan.includes
      k = 0
      while k < incs.size
        inc = incs[k]
        k += 1
        a = inc.association_of(self)
        out << "," unless first
        first = false
        Escape.json_str_into(out, a.name)
        out << ":"
        if a.collection?
          out << "["
          list = facet_collection(a.name).to_a
          j = 0
          while j < list.size
            out << "," if j > 0
            r = list[j]
            r.facet_json_into(out, inc.plan_for(r))
            j += 1
          end
          out << "]"
        elsif !facet_json_row_into(out, a, inc)
          v = singular_reader(a)
          if v.nil?
            out << "null"
          else
            v.facet_json_into(out, inc.plan_for(v))
          end
        end
      end
      out << "}"
    end
  end

  class Record
    # An included belongs_to that is not loaded, written from its row
    # (no record, no Strings for its cells), as facet_json_into would
    # write the record: false when it has to be loaded (JsonInclude#row_plan,
    # a polymorphic or scoped association, a nested include, strict loading).
    #: (String, Facet::Association, Facet::JsonInclude) -> bool
    def facet_json_row_into(out, a, inc)
      return false unless a.kind == "belongs_to" && !a.polymorphic && a.scope_fn.empty? && inc.nested.nil? && DB.kind == 0
      return false if association_cached?(a.name) || strict_loading? || !SCOPE_STACK.empty?
      plan = inc.row_plan(a)
      return false if plan.nil?
      fk = read_attribute(a.foreign_key)
      if fk.nil?
        out << "null"
        return true
      end
      found = false
      DB.query(inc.row_sql, [fk]) do |st|
        if st.step
          found = true
          out << "{"
          Record.json_cells_into(out, st, 0, plan)
          out << "}"
        end
      end
      out << "null" unless found
      true
    end
  end

  class Relation
    def to_json(*_a)
      JSON.generate(as_json)
    end

    # Post.recent.to_json_with(only: [:id, :title], include: :author)
    # (streamed straight off the statement when nothing needs the records:
    # Relation#facet_stream_json)
    def to_json_with(only: nil, except: nil, include: nil)
      s = facet_stream_json(only, except, include)
      return s if s
      Record.json_array(to_a, only: only, except: except, include: include)
    end
  end
end
