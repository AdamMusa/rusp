# Associations: belongs_to (polymorphic, counter_cache, touch), has_one,
# has_many (as:, through:, dependent:), has_and_belongs_to_many; eager
# loading (includes/preload), joins/left_joins, collection operations.
#
#   class Comment < ApplicationRecord
#     belongs_to :commentable, polymorphic: true, counter_cache: true, touch: true
#   end
#   class Post < ApplicationRecord
#     has_many :comments, as: :commentable, dependent: :destroy
#     has_many :taggings, dependent: :delete_all
#     has_many :tags, through: :taggings
#     has_and_belongs_to_many :categories          # join table categories_posts
#   end
#
# `facet build` generates the readers and writers (post.comments,
# comment.commentable, comment.commentable = post, post.comment_ids). Target
# classes are found in Facet::MODEL_CLASSES, which `facet build` writes as
# literal assignments.
module Facet
  class Association
    attr_reader :owner, :name, :kind, :foreign_key
    attr_accessor :dependent, :through, :source, :as, :polymorphic, :join_table,
                  :association_foreign_key, :counter_cache, :touch, :type_column
    attr_writer :class_name

    def initialize(owner, name, kind, class_name, foreign_key)
      @owner = owner
      @name = name
      @kind = kind
      @class_name = class_name
      @foreign_key = foreign_key
      @dependent = ""
      @through = ""
      @source = ""
      @as = ""
      @polymorphic = false
      @join_table = ""
      @association_foreign_key = ""
      @counter_cache = ""
      @touch = false
      @type_column = ""
    end

    # The target class's name (for has_many :through, found through the
    # source association the first time it is asked for).
    def class_name
      if @class_name.empty? && @kind == "has_many_through"
        @class_name = Record.through_hops(self, Record.model_class(@owner)).last.to.name.to_s
      end
      @class_name
    end

    def target
      Record.model_class(class_name)
    end

    def collection?
      @kind == "has_many" || @kind == "has_many_through" || @kind == "habtm"
    end

    def belongs_to?
      @kind == "belongs_to"
    end
  end

  # One step of an association path: `assoc`, declared on `from`, reaching `to`.
  class AssocHop
    attr_reader :assoc, :from, :to
    def initialize(assoc, from, to)
      @assoc = assoc
      @from = from
      @to = to
    end
  end

  ASSOCIATIONS = []
  ASSOC_INDEX = {}
  ASSOC_LISTS = {}
  # The Association behind each generated singular reader, found on its
  # first call (`facet build` numbers the readers).
  ASSOC_SLOTS = [Association.new("", "", "", "", "")]
  ASSOC_SLOTS.clear

  class Relation
    # The association this relation is (post.comments), and its owner.
    def set_owner(assoc, rec)
      @assoc = assoc
      @owner = rec
    end

    #: (Array[Facet::Record]) -> void
    def set_loaded(list)
      @loaded = list
    end

    def association_info;  @assoc; end
    def association_owner; @owner; end

    # Keeps an eager-loaded collection in step after create.
    def added(rec)
      l = @loaded
      l << rec if l && rec.persisted?
      nil
    end

    # post.comments << comment / book.categories << cat / post.tags << tag
    def <<(rec)
      a = @assoc
      o = @owner
      raise Error, "<< needs an association (post.comments << comment)" if a.nil? || o.nil?
      Record.link(a, o, rec)
      added(rec)
      self
    end

    # Unlinks without destroying: removes join rows (habtm, through) or
    # nullifies the foreign key (has_many).
    def delete(rec)
      a = @assoc
      o = @owner
      raise Error, "delete needs an association" if a.nil? || o.nil?
      Record.unlink(a, o, rec)
      l = @loaded
      l.delete(rec) if l
      self
    end

    # joins(:author) / joins(:comments, :tags) / joins(comments: :author) / joins("LEFT JOIN ...")
    def joins(*names, **nested)
      join_with("INNER JOIN", names, nested)
    end

    def left_joins(*names, **nested)
      join_with("LEFT OUTER JOIN", names, nested)
    end
    alias left_outer_joins left_joins

    def join_with(kind, names, nested)
      r = spawn
      names.each do |n|
        if n.is_a?(String)
          r.add_join(n)
        else
          Record.join_clauses(@klass, n.to_s, kind).each { |j| r.add_join(j) }
        end
      end
      nested.each do |k, v|
        a = Record.association_for!(@klass, k.to_s)
        Record.join_clauses(@klass, k.to_s, kind).each { |j| r.add_join(j) }
        child = a.target
        list = v.is_a?(Array) ? v : [v]
        list.each { |x| Record.join_clauses(child, x.to_s, kind).each { |j| r.add_join(j) } }
      end
      r
    end

    # includes(:author, :tags) / includes(comments: :author) / includes(comments: [:author, :likes])
    # One query per association, whatever the number of records.
    def includes(*names, **nested)
      r = spawn
      names.each { |n| r.add_include(n.to_s) }
      nested.each { |k, v| Relation.flatten_includes(k.to_s, v).each { |p| r.add_include(p) } }
      r
    end
    alias preload includes
    alias eager_load includes

    def self.flatten_includes(prefix, v)
      out = [prefix]
      if v.is_a?(Array)
        v.each { |x| Relation.flatten_includes(prefix + "." + x.to_s, nil).each { |p| out << p } }
      elsif v.is_a?(Hash)
        v.each { |k, x| Relation.flatten_includes(prefix + "." + k.to_s, x).each { |p| out << p } }
      elsif !v.nil?
        out << prefix + "." + v.to_s
      end
      out
    end
  end

  class Record
    # ---- declarations -----------------------------------------------------------

    def self.has_many(assoc, class_name: nil, foreign_key: nil, dependent: nil, through: nil, source: nil, as: nil)
      n = assoc.to_s
      me = Record.underscore(name.to_s.split("::").last.to_s)
      if through
        a = Association.new(name.to_s, n, "has_many_through", class_name.nil? ? "" : class_name.to_s, "")
        a.through = through.to_s
        a.source = source.nil? ? "" : source.to_s
      else
        cn = class_name || Inflect.camelize(Inflect.singularize(n))
        fk = foreign_key || (as ? as.to_s + "_id" : me + "_id")
        a = Association.new(name.to_s, n, "has_many", cn.to_s, fk.to_s)
        unless as.nil?
          a.as = as.to_s
          a.type_column = as.to_s + "_type"
        end
      end
      a.dependent = dependent.to_s unless dependent.nil?
      Record.add_association(a)
    end

    def self.has_one(assoc, class_name: nil, foreign_key: nil, dependent: nil, as: nil)
      n = assoc.to_s
      me = Record.underscore(name.to_s.split("::").last.to_s)
      cn = class_name || Inflect.camelize(n)
      fk = foreign_key || (as ? as.to_s + "_id" : me + "_id")
      a = Association.new(name.to_s, n, "has_one", cn.to_s, fk.to_s)
      unless as.nil?
        a.as = as.to_s
        a.type_column = as.to_s + "_type"
      end
      a.dependent = dependent.to_s unless dependent.nil?
      Record.add_association(a)
    end

    # belongs_to :author / belongs_to :commentable, polymorphic: true /
    # belongs_to :post, counter_cache: true, touch: true / optional: true
    def self.belongs_to(assoc, class_name: nil, foreign_key: nil, optional: false, polymorphic: false,
                        counter_cache: nil, touch: false)
      n = assoc.to_s
      cn = polymorphic ? "" : (class_name || Inflect.camelize(n)).to_s
      fk = foreign_key || n + "_id"
      a = Association.new(name.to_s, n, "belongs_to", cn, fk.to_s)
      if polymorphic
        a.polymorphic = true
        a.type_column = n + "_type"
      end
      if counter_cache == true
        a.counter_cache = Inflect.pluralize(Record.underscore(name.to_s.split("::").last.to_s)) + "_count"
      elsif !counter_cache.nil? && counter_cache != false
        a.counter_cache = counter_cache.to_s
      end
      a.touch = touch ? true : false
      Record.add_association(a)
      VALIDATIONS << Validation.new(name, fk.to_s, "presence", { message: "must exist" }) unless optional
    end

    # has_and_belongs_to_many :categories  (join table: the two table
    # names in alphabetical order, "books_categories")
    def self.has_and_belongs_to_many(assoc, class_name: nil, join_table: nil, foreign_key: nil, association_foreign_key: nil)
      n = assoc.to_s
      me = Record.underscore(name.to_s.split("::").last.to_s)
      cn = (class_name || Inflect.camelize(Inflect.singularize(n))).to_s
      other = Inflect.pluralize(Record.underscore(cn.split("::").last.to_s))
      jt = join_table.nil? ? [table_name, other].sort.join("_") : join_table.to_s
      a = Association.new(name.to_s, n, "habtm", cn, (foreign_key || me + "_id").to_s)
      a.join_table = jt
      a.association_foreign_key = (association_foreign_key || Record.underscore(cn.split("::").last.to_s) + "_id").to_s
      Record.add_association(a)
    end

    def self.add_association(a)
      ASSOCIATIONS << a
      ASSOC_INDEX.clear
      ASSOC_LISTS.clear
      nil
    end

    # The association `n` of `klass` (or one it inherits), or nil;
    # remembered per class and name.
    def self.association_for(klass, n)
      kn = klass.name.to_s
      t = ASSOC_INDEX[kn]
      if t.nil?
        t = Record.assoc_table_for(kn)
        ASSOC_INDEX[kn] = t
      end
      return t[n] if t.key?(n)
      chain = chain(klass)
      a = ASSOCIATIONS.find { |x| x.name == n && chain.include?(x.owner) }
      t[n] = a
      a
    end

    #: (String) -> Hash[String, Facet::Association?]
    def self.assoc_table_for(_k)
      {}
    end

    def self.association_for!(klass, n)
      a = association_for(klass, n)
      raise Error, "#{klass.name} has no association named #{n}" if a.nil?
      a
    end

    def self.associations_of(klass)
      key = klass.name.to_s
      l = ASSOC_LISTS[key]
      return l if l
      chain = chain(klass)
      l = ASSOCIATIONS.select { |x| chain.include?(x.owner) }
      ASSOC_LISTS[key] = l
      l
    end

    # The association on the :through model that leads to the target
    # (one level of through; used by << and delete).
    def self.through_source(a)
      ta = association_for!(Record.model_class(a.owner), a.through)
      tc = ta.target
      s = nil
      if a.source.empty?
        s = association_for(tc, Inflect.singularize(a.name))
        s = association_for(tc, a.name) if s.nil?
      else
        s = association_for(tc, a.source)
      end
      raise Error, "#{ta.class_name} has no association for #{a.owner}##{a.name}" if s.nil?
      s
    end

    # `where(authors: { name: "x" })` -> the table behind `authors`.
    def self.table_for_reference(klass, key)
      a = association_for(klass, key)
      return key if a.nil? || a.polymorphic
      a.target.table_name
    end

    # ---- readers and writers (called by the methods facet build generates) --------

    # post.comments -> a Relation (eager-loaded when includes() loaded it)
    def facet_collection(n)
      a = Record.association_for!(self.class, n)
      if association_cached?(n)
        c = assoc_cached_value(n)
        return c if c.is_a?(Relation)
      end
      collection_relation(a)
    end

    # comment.post / comment.commentable / user.profile -> a record or nil
    #: (String) -> Facet::Record?
    def facet_singular(n)
      a = Record.association_for!(self.class, n)
      singular_reader(a)
    end

    # The generated reader's form: the association is looked up by name
    # once, then kept in its slot.
    #: (Integer, String) -> Facet::Record?
    def facet_singular_at(i, n)
      a = ASSOC_SLOTS[i]
      if a.name.empty?
        a = Record.association_for!(self.class, n)
        ASSOC_SLOTS[i] = a
      end
      singular_reader(a)
    end

    def self.reserve_association_slots(n)
      blank = Association.new("", "", "", "", "")
      ASSOC_SLOTS << blank while ASSOC_SLOTS.size < n
      nil
    end

    # comment.post = post / comment.commentable = photo
    def facet_set_singular(n, rec)
      a = Record.association_for!(self.class, n)
      raise Error, "#{n}= works on belongs_to associations" unless a.kind == "belongs_to"
      if rec.nil?
        write_attribute(a.foreign_key, nil)
        write_attribute(a.type_column, nil) if a.polymorphic
      else
        write_attribute(a.foreign_key, rec.id)
        write_attribute(a.type_column, rec.class.name.to_s) if a.polymorphic
      end
      set_assoc_cache(n, rec)
      rec
    end

    # The association cache. The first association a record caches sits in
    # two ivars (no allocation; most records cache one, includes(:author)
    # sets exactly one), any others in [name, value, name, value, ...].

    # Index of `n` in the overflow list, or -1.
    #: (String) -> Integer
    def assoc_index(n)
      c = @assoc_cache
      return -1 if c.nil?
      i = 0
      len = c.size
      while i < len
        return i if c[i] == n
        i += 2
      end
      -1
    end

    def set_assoc_cache(n, v)
      a1 = @assoc1_name
      if a1.nil? || a1 == n
        @assoc1_name = n
        @assoc1_val = v
        return v
      end
      i = assoc_index(n)
      c = @assoc_cache
      if c.nil?
        c = []
        @assoc_cache = c
      end
      if i >= 0
        c[i + 1] = v
      else
        c << n
        c << v
      end
      v
    end

    #: (String) -> bool
    def association_cached?(n)
      a1 = @assoc1_name
      return false if a1.nil?
      a1 == n || assoc_index(n) >= 0
    end

    # The cached value (association_cached? first).
    def assoc_cached_value(n)
      return @assoc1_val if @assoc1_name == n
      i = assoc_index(n)
      i >= 0 ? @assoc_cache[i + 1] : nil
    end

    def clear_assoc_cache
      @assoc1_name = nil
      @assoc1_val = nil
      @assoc_cache = nil
    end

    # An association by its declaration: a relation or a record.
    def association(a)
      a.collection? ? facet_collection(a.name) : singular_reader(a)
    end

    def collection_relation(a)
      rel = Record.collection_scope(a, self)
      rel.set_owner(a, self)
      rel
    end

    #: (Facet::Association) -> Facet::Record?
    def singular_reader(a)
      n = a.name
      if association_cached?(n)
        v = Record.as_record(assoc_cached_value(n))
        return v unless a.belongs_to?
        fk = read_attribute(a.foreign_key)
        return v if (v.nil? && fk.nil?) || (!v.nil? && v.id == fk)
      end
      if a.kind == "belongs_to"
        fk = read_attribute(a.foreign_key)
        return nil if fk.nil?
        klass = a.polymorphic ? Record.model_class(read_attribute(a.type_column).to_s) : a.target
        rec = klass.unscoped.where(id: fk).first
        set_assoc_cache(a.name, rec)
        rec
      else
        Record.collection_scope(a, self).first
      end
    end

    # The relation behind an association, for one owner.
    def self.collection_scope(a, owner)
      t = a.target
      case a.kind
      when "has_many", "has_one"
        rel = t.unscoped.where(a.foreign_key => owner.id)
        rel = rel.where(a.type_column => owner.class.name.to_s) unless a.as.empty?
        rel
      when "habtm", "has_many_through"
        hops = through_hops(a, owner.class)
        rel = t.unscoped
        reverse_joins(hops).each { |j| rel = rel.joins(j) }
        rel.where(hops[0].from.quoted_table + ".\"id\" = ?", owner.id)
      else
        raise Error, "#{a.name} is not a collection"
      end
    end

    # The chain of plain associations behind one (a has_many :through
    # expands into its through and source associations, recursively).
    def self.through_hops(a, from)
      out = [AssocHop.new(a, from, from)]
      out.clear
      if a.kind == "has_many_through"
        ta = association_for!(from, a.through)
        through_hops(ta, from).each { |h| out << h }
        mid = out.last.to
        s = nil
        if a.source.empty?
          s = association_for(mid, Inflect.singularize(a.name))
          s = association_for(mid, a.name) if s.nil?
        else
          s = association_for(mid, a.source)
        end
        raise Error, "#{mid.name} has no association #{a.source.empty? ? Inflect.singularize(a.name) : a.source} (for #{a.owner} has_many :#{a.name}, through: :#{a.through})" if s.nil?
        through_hops(s, mid).each { |h| out << h }
      else
        raise Error, "cannot go through the polymorphic association #{a.name}" if a.polymorphic
        out << AssocHop.new(a, from, a.target)
      end
      out
    end

    # JOIN clauses from the owner's table forward to the target (joins(:tags)).
    def self.forward_joins(hops, kind)
      out = [""]
      out.clear
      hops.each do |h|
        a = h.assoc
        p = h.from.quoted_table
        q = h.to.quoted_table
        case a.kind
        when "belongs_to"
          out << kind + " " + q + " ON " + q + ".\"id\" = " + p + "." + DB.quote_name(a.foreign_key)
        when "has_many", "has_one"
          sql = kind + " " + q + " ON " + q + "." + DB.quote_name(a.foreign_key) + " = " + p + ".\"id\""
          sql += " AND " + q + "." + DB.quote_name(a.type_column) + " = " + DB.quote(h.from.name.to_s) unless a.as.empty?
          out << sql
        when "habtm"
          jt = DB.quote_name(a.join_table)
          out << kind + " " + jt + " ON " + jt + "." + DB.quote_name(a.foreign_key) + " = " + p + ".\"id\""
          out << kind + " " + q + " ON " + q + ".\"id\" = " + jt + "." + DB.quote_name(a.association_foreign_key)
        end
      end
      out
    end

    # INNER JOIN clauses from the target's table back to the owner's
    # (readers and preloads of has_many :through and habtm).
    def self.reverse_joins(hops)
      out = [""]
      out.clear
      i = hops.size - 1
      while i >= 0
        h = hops[i]
        a = h.assoc
        p = h.from.quoted_table
        q = h.to.quoted_table
        case a.kind
        when "belongs_to"
          out << "INNER JOIN " + p + " ON " + p + "." + DB.quote_name(a.foreign_key) + " = " + q + ".\"id\""
        when "has_many", "has_one"
          sql = "INNER JOIN " + p + " ON " + q + "." + DB.quote_name(a.foreign_key) + " = " + p + ".\"id\""
          sql += " AND " + q + "." + DB.quote_name(a.type_column) + " = " + DB.quote(h.from.name.to_s) unless a.as.empty?
          out << sql
        when "habtm"
          jt = DB.quote_name(a.join_table)
          out << "INNER JOIN " + jt + " ON " + jt + "." + DB.quote_name(a.association_foreign_key) + " = " + q + ".\"id\""
          out << "INNER JOIN " + p + " ON " + p + ".\"id\" = " + jt + "." + DB.quote_name(a.foreign_key)
        end
        i -= 1
      end
      out
    end

    # SQL JOIN clauses that reach association `n` of `klass`.
    def self.join_clauses(klass, n, kind)
      a = association_for!(klass, n)
      raise Error, "cannot join the polymorphic association #{n}" if a.polymorphic
      forward_joins(through_hops(a, klass), kind)
    end

    # ---- linking (collection <<, delete) --------------------------------------------

    def self.link(a, owner, rec)
      case a.kind
      when "has_many", "has_one"
        rec.write_attribute(a.foreign_key, owner.id)
        rec.write_attribute(a.type_column, owner.class.name.to_s) unless a.as.empty?
        rec.save
      when "habtm"
        rec.save if rec.new_record?
        DB.execute("INSERT INTO " + DB.quote_name(a.join_table) + " (" + DB.quote_name(a.foreign_key) + ", " +
                   DB.quote_name(a.association_foreign_key) + ") VALUES (?, ?)", [owner.id, rec.id])
      else
        rec.save if rec.new_record?
        ta = association_for!(owner.class, a.through)
        s = through_source(a)
        raise Error, "<< on has_many :through needs a belongs_to source" unless s.kind == "belongs_to"
        attrs = { ta.foreign_key => owner.id, s.foreign_key => rec.id }
        attrs[ta.type_column] = owner.class.name.to_s unless ta.as.empty?
        ta.target.create!(attrs)
      end
      nil
    end

    def self.unlink(a, owner, rec)
      case a.kind
      when "has_many", "has_one"
        rec.update_columns(a.foreign_key => nil)
      when "habtm"
        DB.execute("DELETE FROM " + DB.quote_name(a.join_table) + " WHERE " + DB.quote_name(a.foreign_key) + " = ? AND " +
                   DB.quote_name(a.association_foreign_key) + " = ?", [owner.id, rec.id])
      else
        ta = association_for!(owner.class, a.through)
        s = through_source(a)
        rel = ta.target.unscoped.where(ta.foreign_key => owner.id).where(s.foreign_key => rec.id)
        rel = rel.where(ta.type_column => owner.class.name.to_s) unless ta.as.empty?
        rel.delete_all
      end
      nil
    end

    # ---- eager loading ----------------------------------------------------------------

    # Loads the named associations ("comments", "comments.author") for all
    # the records: one query per association and level.
    #: (Array[Facet::Record], Array[String]) -> void
    def self.preload(records, paths)
      return nil if records.empty? || paths.empty?
      heads = [""]
      heads.clear
      rest = {}
      paths.each do |p|
        i = p.index(".")
        h = i ? p[0, i].to_s : p
        heads << h unless heads.include?(h)
        if i
          sub = rest[h]
          if sub.nil?
            sub = [""]
            sub.clear
            rest[h] = sub
          end
          sub << p[(i + 1)..].to_s
        end
      end
      # One group per model (a polymorphic parent's children can be several).
      groups = [records]
      first_info = records[0].table_info
      if records.any? { |r| !r.table_info.equal?(first_info) }
        groups = [records.first(0)]
        groups.clear
        by_class = {}
        records.each do |r|
          k = r.class.name.to_s
          g = by_class[k]
          if g.nil?
            g = records.first(0)
            by_class[k] = g
            groups << g
          end
          g << r
        end
      end
      heads.each do |h|
        groups.each do |recs|
          a = association_for!(recs[0].class, h)
          children = preload_association(recs, a)
          sub = rest[h]
          preload(children, sub) if sub && !children.empty?
        end
      end
      nil
    end

    #: (Array[Facet::Record], Facet::Association) -> Array[Facet::Record]
    def self.preload_association(recs, a)
      case a.kind
      when "belongs_to"
        a.polymorphic ? preload_polymorphic(recs, a) : preload_belongs_to(recs, a)
      when "has_many", "has_one"
        owner_ids = recs.map { |r| r.id }
        rel = a.target.unscoped.where(a.foreign_key => owner_ids)
        rel = rel.where(a.type_column => recs[0].class.name.to_s) unless a.as.empty?
        children = rel.order(id: :asc).to_a
        assign_preloaded(recs, a, children, children.map { |c| c.read_attribute(a.foreign_key) })
      else
        preload_joined(recs, a)
      end
    end

    # (all of `recs` are of one model: their foreign key is one slot)
    #: (Array[Facet::Record], Facet::Association) -> Array[Facet::Record]
    def self.preload_belongs_to(recs, a)
      s = recs[0].table_info.slot(a.foreign_key)
      fks = []
      recs.each do |r|
        v = s >= 0 ? r.read_slot(s) : r.read_attribute(a.foreign_key)
        fks << v unless v.nil?
      end
      found = Record.find_all_by_ids(a.target, fks.uniq)
      by_id = {}
      found.each { |f| by_id[f.id] = f }
      name = a.name
      recs.each do |r|
        v = s >= 0 ? r.read_slot(s) : r.read_attribute(a.foreign_key)
        r.set_assoc_cache(name, by_id[v])
      end
      found
    end

    # The records of `klass` with these ids, in no particular order. Integer
    # ids go to SQLite as one JSON array that json_each walks, joined to the
    # table by primary key: one cached statement whatever the count, and no
    # temporary index for an IN list.
    #: (untyped, Array[untyped]) -> Array[Facet::Record]
    def self.find_all_by_ids(klass, ids)
      return Record.record_list if ids.empty?
      return klass.unscoped.where(id: ids).to_a unless ids.all? { |x| x.is_a?(Integer) }
      json = +"["
      first = true
      ids.each do |x|
        json << "," unless first
        first = false
        json << x.to_s
      end
      json << "]"
      klass.load_records(klass.table_info.by_ids_sql, [json])
    end

    def self.preload_polymorphic(recs, a)
      all = recs.map { |r| r.read_attribute(a.type_column).to_s }.uniq
      found_all = nil
      by_key = {}
      all.each do |type|
        next if type.empty?
        ids = recs.select { |r| r.read_attribute(a.type_column).to_s == type }.map { |r| r.read_attribute(a.foreign_key) }.compact.uniq
        found = Record.model_class(type).unscoped.where(id: ids).to_a
        found.each { |f| by_key[type + "#" + f.id.to_s] = f }
        if found_all.nil?
          found_all = found
        else
          found.each { |f| found_all << f }
        end
      end
      recs.each do |r|
        r.set_assoc_cache(a.name, by_key[r.read_attribute(a.type_column).to_s + "#" + r.read_attribute(a.foreign_key).to_s])
      end
      found_all.nil? ? recs.first(0) : found_all
    end

    # has_many :through and habtm: one JOIN query that also returns the
    # owner's id with each target row.
    def self.preload_joined(recs, a)
      t = a.target
      owner_ids = recs.map { |r| r.id }
      hops = through_hops(a, recs[0].class)
      owner_col = hops[0].from.quoted_table + ".\"id\""
      rel = t.unscoped
      reverse_joins(hops).each { |j| rel = rel.joins(j) }
      rel = rel.where(owner_col + " IN (" + owner_ids.map { "?" }.join(", ") + ")", *owner_ids)
               .select(t.quoted_table + ".*", owner_col + " AS __facet_owner").order(t.quoted_table + ".\"id\" ASC")
      children = rel.to_a
      owners = children.map { |c| c.take_extra("__facet_owner") }
      assign_preloaded(recs, a, children, owners)
    end

    def self.assign_preloaded(recs, a, children, owner_keys)
      groups = {}
      recs.each { |r| groups[r.id] = children.first(0) }
      i = 0
      while i < children.size
        g = groups[owner_keys[i]]
        g << children[i] if g
        i += 1
      end
      recs.each do |r|
        list = groups[r.id]
        if a.kind == "has_one"
          r.set_assoc_cache(a.name, list.first)
        else
          rel = r.collection_relation(a)
          rel.set_loaded(list)
          r.set_assoc_cache(a.name, rel)
        end
      end
      children
    end

    # ---- dependents, counter caches, touch -----------------------------------------

    def destroy_dependents
      Record.associations_of(self.class).each do |a|
        if a.kind == "habtm"
          DB.execute("DELETE FROM " + DB.quote_name(a.join_table) + " WHERE " + DB.quote_name(a.foreign_key) + " = ?", [id])
          next
        end
        next if a.dependent.empty? || a.kind == "belongs_to"
        case a.dependent
        when "destroy", "destroy_async"
          if a.kind == "has_one"
            child = singular_reader(a)
            child.destroy if child
          else
            collection_relation(a).to_a.each(&:destroy)
          end
        when "delete_all", "delete"
          Record.collection_scope(a, self).delete_all
        when "nullify"
          if a.kind == "has_many_through"
            raise Error, "dependent: :nullify is not supported on has_many :through"
          end
          rel = Record.collection_scope(a, self)
          if a.as.empty?
            rel.update_all(a.foreign_key => nil)
          else
            rel.update_all(a.foreign_key => nil, a.type_column => nil)
          end
        when "restrict_with_error"
          if Record.collection_scope(a, self).exists?
            errors.add("base", "Cannot delete record because dependent #{a.name.tr("_", " ")} exist")
            return false
          end
        when "restrict_with_exception"
          raise Error, "Cannot delete record because of dependent #{a.name}" if Record.collection_scope(a, self).exists?
        end
      end
      true
    end

    def after_write_associations(creating)
      Record.associations_of(self.class).each do |a|
        next unless a.kind == "belongs_to"
        unless a.counter_cache.empty?
          if creating
            bump_counter(a, read_attribute(a.type_column), read_attribute(a.foreign_key), 1)
          elsif saved_change_to_attribute?(a.foreign_key) || (a.polymorphic && saved_change_to_attribute?(a.type_column))
            old_fk = attribute_before_last_save(a.foreign_key)
            old_type = a.polymorphic ? attribute_before_last_save(a.type_column) : nil
            bump_counter(a, old_type, old_fk, -1)
            bump_counter(a, read_attribute(a.type_column), read_attribute(a.foreign_key), 1)
          end
        end
        touch_parent(a, read_attribute(a.type_column), read_attribute(a.foreign_key)) if a.touch
      end
    end

    def after_destroy_associations
      Record.associations_of(self.class).each do |a|
        next unless a.kind == "belongs_to"
        bump_counter(a, read_attribute(a.type_column), read_attribute(a.foreign_key), -1) unless a.counter_cache.empty?
        touch_parent(a, read_attribute(a.type_column), read_attribute(a.foreign_key)) if a.touch
      end
    end

    def touch_parents
      Record.associations_of(self.class).each do |a|
        touch_parent(a, read_attribute(a.type_column), read_attribute(a.foreign_key)) if a.kind == "belongs_to" && a.touch
      end
    end

    def bump_counter(a, type, fk, by)
      return if fk.nil?
      t = a.polymorphic ? (type.nil? ? nil : Record.model_class(type.to_s)) : a.target
      return if t.nil?
      t.increment_counter(a.counter_cache, fk, by: by)
    end

    def touch_parent(a, type, fk)
      return if fk.nil?
      t = a.polymorphic ? (type.nil? ? nil : Record.model_class(type.to_s)) : a.target
      return if t.nil? || !t.table_info.updated_at
      DB.execute("UPDATE " + t.quoted_table + " SET \"updated_at\" = ? WHERE id = ?", [Record.now, fk])
    end

    # Post.reset_counters(post.id, :comments): recounts from the table.
    def self.reset_counters(id, *names)
      names.each do |n|
        a = association_for!(self, n.to_s)
        t = a.target
        back = associations_of(t).find { |x| x.kind == "belongs_to" && !x.counter_cache.empty? && x.foreign_key == a.foreign_key }
        col = back.nil? ? n.to_s + "_count" : back.counter_cache
        rel = t.unscoped.where(a.foreign_key => id)
        rel = rel.where(a.type_column => name.to_s) unless a.as.empty?
        DB.execute("UPDATE " + quoted_table + " SET " + DB.quote_name(col) + " = ? WHERE id = ?", [rel.count, id])
      end
      nil
    end

    # as_json(include: [:author, :tags])
    # include: :author / [:author, :tags] / { author: { only: [:name] } }
    def include_json(h, include)
      JsonPlan.includes_of(include).each do |inc|
        a = Record.association_for!(self.class, inc.name)
        if a.collection?
          h[a.name] = facet_collection(a.name).to_a.map { |r| r.as_json(only: inc.only, except: inc.except, include: inc.nested) }
        else
          v = singular_reader(a)
          h[a.name] = v.nil? ? nil : v.as_json(only: inc.only, except: inc.except, include: inc.nested)
        end
      end
      h
    end
  end
end
