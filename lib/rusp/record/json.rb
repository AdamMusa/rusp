# JSON for records, written straight into one String.
#
#   render json: post.to_json
#   render json: Post.recent.limit(20).to_json_with(only: [:id, :title], include: { author: { only: [:id, :name] } })
#
# (`to_json_with(...)` is `to_json(options)`: Spinel's json package routes
# every `x.to_json(...)` call through its own generator, so the options
# form has a name of its own.)
#
# The shape is as_json's: the loaded columns in table order (only:
# / except: filter them, *_digest columns are left out, enums give their
# label), then each included association, nested with its own options.
# Nothing is built on the way: no Hash per record, no intermediate Strings
# for keys (they are rendered once per call) or values (Strings, Integers,
# nil and booleans are appended in place, Rusp::Escape).
module Rusp
  # One `include:` entry: the association and its own options.
  class JsonInclude
    attr_reader :name, :only, :except, :nested

    # @rbs @plan: Rusp::JsonPlan?
    # @rbs @owner_info: Rusp::TableInfo?
    # @rbs @assoc: Rusp::Association?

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
    # its row (Record#rusp_json_into): the plan and `SELECT <its columns>
    # FROM <table> WHERE id = ? LIMIT 1`, worked out once per target
    # model; nil when the target's records must be built (not a compiled
    # model matching its migrations, single-table inheritance, a default
    # scope, something that runs on load, typed attributes).
    #: (Rusp::Association) -> Rusp::JsonPlan?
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
    #: (Rusp::Record) -> Rusp::JsonPlan
    def plan_for(rec)
      p = @plan
      return p if p && p.info.equal?(rec.table_info)
      p = JsonPlan.new(rec.class, rec.table_info, @only, @except, @nested)
      @plan = p
      p
    end

    # The association on `owner`'s model (looked up once per model).
    #: (Rusp::Record) -> Rusp::Association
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
    attr_reader :slots, :keys, :enums, :enum_at, :cell_keys, :plain_at, :time_at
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
      # datetime columns: ISO 8601 in JSON (Rusp.json_time_format)
      @time_at = [false]
      @time_at.clear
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
    attr_reader :info, :slots, :keys, :enums, :enum_at, :includes, :cell_keys, :plain_at, :cells_desc, :time_at
    # The size of the last array (json_array) and of the last single record
    # (to_json_with) written with this plan: the next one reserves it, one
    # payload instead of a chain of doublings whose retired blocks only a
    # full collection frees (StreamJson#size_hint).
    attr_accessor :array_hint #: Integer
    attr_accessor :record_hint #: Integer

    # @rbs @cell_keys: Array[String]
    # @rbs @plain_at: Array[bool]

    # @rbs @info: Rusp::TableInfo
    # @rbs @slots: Array[Integer]
    # @rbs @keys: Array[String]
    # @rbs @enum_at: Array[bool]
    # (@includes holds Rusp::JsonInclude objects, a boxed array: read
    # outside the class.)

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
      @time_at = c.time_at
      @cells_desc = c.cells_desc
      @includes = JsonPlan.includes_of(include)
      @array_hint = 0
      @record_hint = 0
    end

    KEPT = [JsonPlanKey.allocate]
    KEPT.clear

    # The columns part of the plan for `key` (cached).
    #: (String, untyped, Rusp::TableInfo) -> Rusp::JsonColumns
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
          iso = en.nil? && info.time_at?(s) && !$rusp_json_time_db
          c.time_at << iso
          c.plain_at << (en.nil? && !info.bool_at?(s) && !iso)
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
    #: (untyped, Rusp::TableInfo, untyped, untyped, untyped) -> Rusp::JsonPlan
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

    # "KKK<key>CCCt" per cell (see rusp_sq_json_cells), or "".
    #: (Rusp::JsonColumns, Rusp::TableInfo) -> String
    def self.cells_desc(c, info)
      d = +""
      i = 0
      while i < c.slots.size
        return +"" if c.enum_at[i] || i > 999
        k = c.cell_keys[i]
        return +"" if k.bytesize > 999
        d << JsonPlan.d3(k.bytesize) << k << JsonPlan.d3(i) << JsonPlan.cell_kind(c.plain_at[i], c.time_at[i])
        i += 1
      end
      d
    end

    # The C writer's kind of a cell: p as it is, t a datetime (ISO 8601), b a boolean.
    def self.cell_kind(plain, time)
      plain ? "p" : (time ? "t" : "b")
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

  # Datetimes in JSON: ISO 8601 in UTC with milliseconds
  # ("2026-12-26T03:56:25.887Z"), or the stored text with
  # Rusp.json_time_format = :db ("2026-12-26 03:56:25").
  $rusp_json_time_db = false

  #: (untyped) -> void
  def self.json_time_format=(f)
    k = f.to_s
    raise ArgumentError, "json_time_format: :iso8601 or :db, not #{k.inspect}" unless k == "db" || k == "iso8601"
    $rusp_json_time_db = k == "db"
  end

  def self.json_time_format
    $rusp_json_time_db ? :db : :iso8601
  end

  class Record
    # A stored datetime ("YYYY-MM-DD HH:MM:SS[.ffffff]") as JSON: ISO 8601
    # with milliseconds, or as stored (json_time_format :db, or a value in
    # another form).
    #: (String, untyped) -> void
    def self.json_time_into(out, v)
      if !$rusp_json_time_db && v.is_a?(String) && Record.db_time?(v)
        out << "\"" << v.byteslice(0, 10).to_s << "T" << v.byteslice(11, 8).to_s << "."
        k = 20
        while k < 23
          out << (k < v.bytesize ? v.byteslice(k, 1).to_s : "0")
          k += 1
        end
        out << "Z\""
      else
        Rusp.json_value_into(out, v)
      end
    end

    # The same as a String (as_json's Hash).
    def self.json_time(v)
      return v if $rusp_json_time_db || !v.is_a?(String) || !Record.db_time?(v)
      out = +""
      Record.json_time_into(out, v)
      out.byteslice(1, out.bytesize - 2).to_s
    end

    # "YYYY-MM-DD HH:MM:SS" with an optional ".digits" and nothing else.
    #: (String) -> bool
    def self.db_time?(v)
      n = v.bytesize
      return false if n < 19 || v.getbyte(4) != 45 || v.getbyte(7) != 45 || v.getbyte(13) != 58 || v.getbyte(16) != 58
      sep = v.getbyte(10)
      return false unless sep == 32 || sep == 84
      return true if n == 19
      return false unless v.getbyte(19) == 46 && n > 20
      i = 20
      while i < n
        c = v.getbyte(i).to_i
        return false if c < 48 || c > 57
        i += 1
      end
      true
    end

    # post.to_json: as_json, generated.
    def to_json(*_a)
      JSON.generate(as_json)
    end

    # post.to_json_with(only: [...], except: [...], include: ...): the JSON text.
    def to_json_with(only: nil, except: nil, include: nil)
      out = +""
      plan = JsonPlan.for(self.class, @info, only, except, include)
      hint = plan.record_hint
      Escape.rusp_reserve(out, hint + 64) if hint > 0 && !Native::INTERPRETED
      rusp_json_into(out, plan)
      plan.record_hint = out.bytesize < 4_194_304 ? out.bytesize : 0
      out
    end

    # post.to_xml: <post> with a tag per attribute of as_json, dashed
    # (created-at), typed (type="integer", "float", "boolean", "dateTime";
    # nil="true" for nil), its text escaped.
    def to_xml(root: nil, skip_instruct: false, skip_types: false, indent: 2)
      out = +""
      out << "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" unless skip_instruct
      name = root.nil? ? Record.underscore(self.class.name.to_s).tr("/", "_") : root.to_s
      rusp_xml_into(out, name.tr("_", "-"), 0, indent.to_i, skip_types)
      out
    end

    #: (String, String, Integer, Integer, bool) -> void
    def rusp_xml_into(out, tag, at, step, skip_types)
      pad = " " * at
      inner = " " * (at + step)
      out << pad << "<" << tag << ">\n"
      info = @info
      as_json.each do |k, v|
        name = k.tr("_", "-")
        out << inner << "<" << name
        if v.nil?
          out << " nil=\"true\"/>\n"
          next
        end
        text = v.to_s
        type = ""
        raw = info.time_at?(info.slot(k)) ? read_slot(info.slot(k)) : nil
        if raw.is_a?(String) && Record.db_time?(raw)
          type = "dateTime"
          text = raw.byteslice(0, 10).to_s + "T" + raw.byteslice(11, 8).to_s + "Z"
        elsif v.is_a?(Integer)
          type = "integer"
        elsif v.is_a?(Float)
          type = "float"
        elsif v == true || v == false
          type = "boolean"
        end
        out << " type=\"" << type << "\"" unless skip_types || type.empty?
        out << ">" << Rusp.escape_html(text) << "</" << name << ">\n"
      end
      out << pad << "</" << tag << ">\n"
    end

    # Records (an Array or a loaded Relation) as a JSON array.
    def self.json_array(records, only: nil, except: nil, include: nil)
      out = +"["
      list = records.to_a
      return out << "]" if list.empty?
      plan = JsonPlan.for(list[0].class, list[0].table_info, only, except, include)
      first = plan
      hint = plan.array_hint
      Escape.rusp_reserve(out, hint + 64) if hint > 0 && !Native::INTERPRETED
      i = 0
      while i < list.size
        r = list[i]
        out << "," if i > 0
        plan = JsonPlan.for(r.class, r.table_info, only, except, include) unless plan.info.equal?(r.table_info)
        r.rusp_json_into(out, plan)
        i += 1
      end
      out << "]"
      first.array_hint = out.bytesize < 4_194_304 ? out.bytesize : 0
      out
    end

    # The extra (select-ed) values of rusp_json_into, after its columns;
    # answers whether nothing has been written yet.
    def rusp_json_extra_into(out, plan, ex, first)
      ex.each do |k, v|
        next unless plan.wants?(k)
        out << "," unless first
        first = false
        Escape.json_str_into(out, k)
        out << ":"
        Rusp.json_value_into(out, v)
      end
      first
    end

    #: (String, Rusp::JsonPlan) -> void
    def rusp_json_into(out, plan)
      out << "{"
      first = true
      slots = plan.slots
      keys = plan.keys
      enum_at = plan.enum_at
      typed = @rusp_more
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
            Rusp.json_value_into(out, plan.enums[i].label_for(read_slot(s)))
          elsif plan.time_at[i]
            Record.json_time_into(out, read_slot(s))
          else
            Rusp.json_value_into(out, read_slot(s))
          end
        end
        i += 1
      end
      ex = @extra
      first = rusp_json_extra_into(out, plan, ex, first) if ex # (a block here would capture out/plan/first in cells every record pays for)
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
          list = rusp_collection(a.name).to_a
          j = 0
          while j < list.size
            out << "," if j > 0
            r = list[j]
            r.rusp_json_into(out, inc.plan_for(r))
            j += 1
          end
          out << "]"
        elsif !rusp_json_row_into(out, a, inc)
          v = singular_reader(a)
          if v.nil?
            out << "null"
          else
            v.rusp_json_into(out, inc.plan_for(v))
          end
        end
      end
      out << "}"
    end
  end

  class Record
    # An included belongs_to that is not loaded, written from its row
    # (no record, no Strings for its cells), as rusp_json_into would
    # write the record: false when it has to be loaded (JsonInclude#row_plan,
    # a polymorphic or scoped association, a nested include, strict loading).
    #: (String, Rusp::Association, Rusp::JsonInclude) -> bool
    def rusp_json_row_into(out, a, inc)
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
    # Relation#rusp_stream_json)
    def to_json_with(only: nil, except: nil, include: nil)
      s = rusp_stream_json(only, except, include)
      return s if s
      Record.json_array(to_a, only: only, except: except, include: include)
    end
  end
end
