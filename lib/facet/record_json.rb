# JSON for records, written straight into one String.
#
#   render json: post.to_json
#   render json: Post.recent.limit(20).to_json(only: [:id, :title], include: { author: { only: [:id, :name] } })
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

    def initialize(name, only, except, nested)
      @name = name
      @only = only
      @except = except
      @nested = nested
      @plans = {}
    end

    # The plan for the included records of `rec`'s class (made once per call).
    def plan_for(rec)
      k = rec.class.name.to_s
      p = @plans[k]
      return p if p
      p = JsonPlan.new(rec.class, rec.table_info, @only, @except, @nested)
      @plans[k] = p
      p
    end
  end

  # What to write for the records of one model under one set of options.
  class JsonPlan
    attr_reader :info, :slots, :keys, :enums, :includes

    def initialize(klass, info, only, except, include)
      @info = info
      @only = JsonPlan.names(only)
      @except = JsonPlan.names(except)
      @slots = [0]
      @slots.clear
      @keys = [""]
      @keys.clear
      @enums = [EnumDef.new("", "")]
      @enums.clear
      info.names.each_with_index do |n, s|
        next unless wants?(n)
        @slots << s
        @keys << JSON.generate(n) + ":"
        @enums << (ENUMS.empty? ? nil : Record.enum_for(klass, n))
      end
      @includes = JsonPlan.includes_of(include)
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
    # post.to_json / post.to_json(only: [...], except: [...], include: ...)
    def to_json(*_a, only: nil, except: nil, include: nil)
      out = +""
      facet_json_into(out, JsonPlan.new(self.class, @info, only, except, include))
      out
    end

    # Records (an Array or a loaded Relation) as a JSON array.
    def self.json_array(records, only: nil, except: nil, include: nil)
      out = +"["
      plan = nil
      first = true
      records.each do |r|
        out << "," unless first
        first = false
        p = plan
        if p.nil? || !p.info.equal?(r.table_info)
          p = JsonPlan.new(r.class, r.table_info, only, except, include)
          plan = p
        end
        r.facet_json_into(out, p)
      end
      out << "]"
    end

    def facet_json_into(out, plan)
      out << "{"
      first = true
      slots = plan.slots
      keys = plan.keys
      enums = plan.enums
      vals = @vals
      i = 0
      n = slots.size
      while i < n
        s = slots[i]
        if slot_present?(s)
          out << "," unless first
          first = false
          out << keys[i]
          v = vals[s]
          e = enums[i]
          v = e.label_for(v) if e
          Facet.json_value_into(out, v)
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
      plan.includes.each do |inc|
        a = Record.association_for!(self.class, inc.name)
        out << "," unless first
        first = false
        Escape.json_str_into(out, a.name)
        out << ":"
        if a.collection?
          out << "["
          j = 0
          facet_collection(a.name).to_a.each do |r|
            out << "," if j > 0
            j += 1
            r.facet_json_into(out, inc.plan_for(r))
          end
          out << "]"
        else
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

  class Relation
    def to_json(*_a, only: nil, except: nil, include: nil)
      Record.json_array(to_a, only: only, except: except, include: include)
    end
  end
end
