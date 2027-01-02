# The Array methods ActiveRecord::Delegation hands to a relation's records
# (posts[0], posts.join(", "), posts + others, posts.to_sentence, ...).
#
# Its own file, compiled only into an app that calls one of them on a
# relation (cli/rusp.rb, relation_records_used?; `rusp console` always has
# them): their names (`[]`, `join`, `+`, `index`...) are on every Array
# and String, and a method of that name on the relation too widens every
# call of it whose receiver Spinel does not know (an element of an
# Array[untyped]) to one more class, in the whole binary.
module Rusp
  class Relation
    # Array methods answered from the records: the first one loads them
    # (one query), the rest reuse that list (to_a), as each and map do.
    # Only these: a name neither defined here nor a model's scope (a column,
    # posts.title) stays a NoMethodError.

    # posts[0], posts[-1], posts[1..2], posts[1, 2]; nil past the end.
    def [](i, n = nil)
      l = to_a
      return l[i, n.to_i] unless n.nil?
      l[i]
    end

    def slice(i, n = nil)
      self[i, n]
    end

    # The records' to_s, joined (posts.join(", ")).
    def join(sep = nil)
      sep.nil? ? to_a.join : to_a.join(sep.to_s)
    end

    # Arrays of records, with another relation or Array: a record matches
    # another of the same class and id.
    def +(other); to_a + other.to_a; end
    def -(other); to_a - other.to_a; end
    def &(other); to_a & other.to_a; end
    def |(other); to_a | other.to_a; end

    def intersect?(other)
      !(to_a & other.to_a).empty?
    end

    def sample;  to_a.sample; end
    def shuffle; to_a.shuffle; end
    # (the relation's own names: a query result's reverse and compact are these)
    def reverse; to_a.reverse; end # rusp:disable names/query-method
    def compact; to_a.compact; end # rusp:disable names/query-method

    def rotate(n = 1)
      to_a.rotate(n.to_i)
    end

    # The position of rec (or of the first record the block answers true
    # for), from the start or from the end; nil when none.
    def index(rec = nil, &blk)
      return to_a.index(&blk) if blk
      to_a.index(rec)
    end

    def rindex(rec = nil, &blk)
      return to_a.rindex(&blk) if blk
      to_a.rindex(rec)
    end

    # The records in runs, split at each record equal to value (or that the
    # block answers true for), which is dropped: [[a], [c, d]].
    def split(value = nil)
      out = [Record.record_list]
      out.clear
      cur = Record.record_list
      to_a.each do |r|
        if block_given? ? yield(r) : r == value
          out << cur
          cur = Record.record_list
        else
          cur << r
        end
      end
      out << cur
      out
    end

    # Groups of number records, the last one filled up with fill_with
    # (false: left short): in_groups_of(3) -> [[a, b, c], [d, nil, nil]].
    def in_groups_of(number, fill_with = nil)
      n = number.to_i
      raise ArgumentError, "Group size must be a positive integer, was #{number.inspect}" if n <= 0
      l = to_a
      groups = [l.first(0)]
      groups.clear
      i = 0
      while i < l.size
        g = l[i, n].to_a
        if fill_with != false
          g << fill_with while g.size < n
        end
        groups << g
        i += n
      end
      return groups unless block_given?
      groups.each { |g| yield g }
      groups
    end

    # The records in number groups of sizes differing by at most one, the
    # shorter ones filled up with fill_with (false: left short).
    def in_groups(number, fill_with = nil)
      n = number.to_i
      l = to_a
      division = l.size / n
      modulo = l.size % n
      groups = [l.first(0)]
      groups.clear
      start = 0
      k = 0
      while k < n
        len = division + (modulo > k ? 1 : 0)
        g = l[start, len].to_a
        g << fill_with if fill_with != false && modulo > 0 && len == division
        groups << g
        start += len
        k += 1
      end
      return groups unless block_given?
      groups.each { |g| yield g }
      groups
    end

    # "a, b, and c" of the records' to_s.
    def to_sentence(words_connector: ", ", two_words_connector: " and ", last_word_connector: ", and ")
      l = to_a.map { |r| r.to_s }
      return "" if l.empty?
      return l[0].to_s if l.size == 1
      return l[0].to_s + two_words_connector.to_s + l[1].to_s if l.size == 2
      l[0, l.size - 1].to_a.join(words_connector.to_s) + last_word_connector.to_s + l[l.size - 1].to_s
    end

    # to_fs(:db) -> "1,2,3" (the ids; "null" when none); otherwise the
    # records' inspect, as an Array's.
    def to_fs(format = :default)
      l = to_a
      if format.to_s == "db"
        return "null" if l.empty?
        return l.map { |r| r.id.to_s }.join(",")
      end
      "[" + l.map { |r| r.inspect }.join(", ") + "]"
    end

    def to_formatted_s(format = :default)
      to_fs(format)
    end

    # The records as an XML document: <posts type="array"> with one
    # <post> per record, each column a tag (Record#to_xml).
    def to_xml(root: nil, skip_instruct: false, skip_types: false, indent: 2)
      name = root.nil? ? Inflect.pluralize(Record.underscore(model_name).tr("/", "_")) : root.to_s
      tag = name.tr("_", "-")
      out = +""
      out << "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" unless skip_instruct
      type = skip_types ? "" : " type=\"array\""
      l = to_a
      return out << "<" << tag << type << "/>\n" if l.empty?
      out << "<" << tag << type << ">\n"
      pad = indent.to_i
      l.each { |r| r.rusp_xml_into(out, Inflect.singularize(name).tr("_", "-"), pad, pad, skip_types) }
      out << "</" << tag << ">\n"
    end

    # (include? is with the association methods: an association's unsaved
    # records count too)
    def member?(rec)
      include?(rec)
    end

    # { key => record } by the block's key (the last record of a key wins).
    def index_by
      h = {}
      to_a.each { |r| h[yield(r)] = r }
      h
    end
  end
end
