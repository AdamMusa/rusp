# Associations: belongs_to (polymorphic, counter_cache, touch, required by
# default), has_one (through:), has_many (as:, through:, source_type:,
# dependent:, scopes), has_and_belongs_to_many; eager loading
# (includes/preload), joins/left_joins, the collection operations, autosave
# of built records and accepts_nested_attributes_for, delegated_type.
#
#   class Comment < ApplicationRecord
#     belongs_to :commentable, polymorphic: true, counter_cache: true, touch: true
#   end
#   class Post < ApplicationRecord
#     has_many :comments, -> { order(:created_at) }, as: :commentable, dependent: :destroy, inverse_of: :commentable
#     has_many :taggings, dependent: :delete_all
#     has_many :tags, through: :taggings
#     has_one :latest_comment, -> { order(created_at: :desc) }, class_name: "Comment", as: :commentable
#     has_and_belongs_to_many :categories          # join table categories_posts
#     accepts_nested_attributes_for :comments, allow_destroy: true, reject_if: :all_blank
#   end
#
# `rusp build` generates the readers and writers (post.comments,
# comment.commentable, comment.commentable = post, post.comment_ids,
# post.comment_ids =, build_author, create_author, reload_author,
# comments_attributes=) and turns scope lambdas into methods. Target
# classes are found in Rusp::MODEL_CLASSES, which `rusp build` writes as
# literal assignments.
module Rusp
  # One table's columns in a row of Record.load_joined: the records' own
  # (assoc nil) or a joined belongs_to target's, from result column
  # `offset` on. The column map is worked out once per statement (the
  # segments stay on it, reset for each query); the joined records are
  # kept one per id in a small open-addressed table of Integers.
  class JoinSeg
    attr_reader :found, :assoc_name
    attr_accessor :busy

    # @rbs @assoc: Rusp::Association?
    # @rbs @info: Rusp::TableInfo
    # @rbs @offset: Integer
    # @rbs @width: Integer
    # @rbs @id_col: Integer
    # @rbs @used: Integer
    # @rbs @by_id: Hash[untyped, Rusp::Record]
    # @rbs @keys: Array[Integer]
    # @rbs @at: Array[Integer]
    # (@found holds the records, a boxed array: they are handed to the
    # loaded associations.)

    #: (Rusp::Association?, Rusp::TableInfo, Integer, untyped) -> void
    def initialize(assoc, info, offset, target)
      @assoc = assoc
      @assoc_name = assoc.nil? ? "" : assoc.name
      @target = target
      @info = info
      @offset = offset
      @width = info.columns.size
      @id_col = offset + info.columns.index("id").to_i
      @map = [0]
      @map.clear
      @mask = 0
      @full = false
      @busy = false
      @found = Record.record_list
      @by_id = {}
      @keys = [0]
      @at = [0]
      @used = 0
      clear_table(16)
    end

    # The column map of this segment of st's columns (slot per column).
    #: (Rusp::SQLite::Statement) -> void
    def prepare(st)
      names = st.columns
      info = @info
      @full = info.fast_fill && names[@offset, @width] == info.columns
      seen = 0
      mask = 0
      @map.clear
      i = 0
      while i < @width
        s = info.slot(names[@offset + i])
        if s >= 0 && s < 62
          b = 1 << s
          s = -1 if (seen & b) != 0
          seen |= b
        end
        mask |= info.bit(s) if s >= 0
        @map << s
        i += 1
      end
      @mask = mask
    end

    # The column map when the segment's columns are the table's, in its
    # order, under other names (eager_load's t0_r0, t0_r1, ...).
    def prepare_in_order
      info = @info
      @full = info.fast_fill
      mask = 0
      @map.clear
      i = 0
      while i < @width
        sl = info.slot(info.columns[i])
        mask |= info.bit(sl) if sl >= 0
        @map << sl
        i += 1
      end
      @mask = mask
    end

    # Ready for the next query on the same statement (a new found list:
    # the last query's caller may still hold the old one).
    def reset
      @found = Record.record_list
      @by_id.clear unless @by_id.empty?
      clear_table(@keys.size) if @used > 0
      nil
    end

    #: (Integer) -> void
    def clear_table(n)
      @keys = Array.new(n, 0)
      @at = Array.new(n, -1)
      @used = 0
    end

    #: (Rusp::Record, Rusp::SQLite::Statement) -> void
    def fill(rec, st)
      if @full
        rec.rusp_fill_cols(st, @offset)
        rec.rusp_loaded(@mask)
      else
        rec.rusp_fill(st, @map, @offset, @mask, @info)
      end
    end

    # Where Integer id k is (or would go) in the table.
    #: (Integer) -> Integer
    def probe(k)
      m = @keys.size - 1
      h = (k ^ (k >> 17)) & m
      while @at[h] >= 0 && @keys[h] != k
        h = (h + 1) & m
      end
      h
    end

    #: (Integer, Integer) -> void
    def put(k, i)
      if (@used + 1) * 2 > @keys.size
        keys = @keys
        at = @at
        clear_table(keys.size * 2)
        j = 0
        while j < keys.size
          put(keys[j], at[j]) if at[j] >= 0
          j += 1
        end
      end
      h = probe(k)
      @keys[h] = k
      @at[h] = i
      @used += 1
    end

    # The joined record of the current row (nil for no match), one object
    # per id.
    #: (Rusp::SQLite::Statement) -> Rusp::Record?
    def read(st)
      t = st.type(@id_col)
      return nil if t == SQLite::NULL
      if t == SQLite::INTEGER
        k = st.int(@id_col)
        i = @at[probe(k)]
        return @found[i] if i >= 0
        r = @target.rusp_blank(@info)
        fill(r, st)
        put(k, @found.size)
      else
        v = st.value(@id_col)
        r = @by_id[v]
        return r unless r.nil?
        r = @target.rusp_blank(@info)
        fill(r, st)
        @by_id[v] = r
      end
      @found << r
      r
    end

    # after_find / after_initialize of these joined records.
    #: (Array[Rusp::Record]) -> void
    def after_load(found)
      return nil if @assoc.nil? || found.empty?
      found.each { |r| r.rusp_after_load } if @info.load_hooks(@target)
      nil
    end
  end

  class Association
    attr_reader :owner, :name, :kind, :foreign_key, :primary_key, :pk_id
    attr_accessor :dependent, :through, :source, :as, :polymorphic, :join_table,
                  :association_foreign_key, :counter_cache, :touch, :type_column,
                  :inverse_of, :source_type, :scope_fn, :optional, :autosave,
                  :nested, :allow_destroy, :reject_if, :nested_limit, :update_only, :touch_column,
                  :validate_children, :joinable, :auto_inverse
    attr_writer :class_name
    # The LEFT OUTER JOIN of a streamed read, as its first association
    # (Relation#rusp_stream_sql), made once.
    attr_accessor :stream_join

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
      @touch_column = ""
      @type_column = ""
      @inverse_of = ""
      @primary_key = "id"
      @pk_id = true
      @source_type = ""
      @scope_fn = ""
      @optional = false
      @autosave = false
      @nested = false
      @allow_destroy = false
      @reject_if = ""
      @nested_limit = -1
      @update_only = false
      @validate_children = true
      @joinable = -1 # Record.joinable?: -1 not worked out yet, 0 no, 1 yes
      @stream_join = ""
      @auto_inverse = "?" # Record.inverse_name: "?" not worked out yet
    end

    def primary_key=(k)
      @primary_key = k
      @pk_id = k == "id"
      @stream_join = ""
    end

    # The target class's name (for a :through association, found through
    # the source association the first time it is asked for).
    def class_name
      if @class_name.empty? && through?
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

    def through?
      @kind == "has_many_through" || @kind == "has_one_through"
    end

    def belongs_to?
      @kind == "belongs_to"
    end

    def macro
      case @kind
      when "has_many", "has_many_through" then :has_many
      when "has_one", "has_one_through" then :has_one
      when "habtm" then :has_and_belongs_to_many
      else :belongs_to
      end
    end

    def klass
      target
    end

    def options
      { dependent: @dependent, through: @through, source: @source, as: @as, polymorphic: @polymorphic,
        foreign_key: @foreign_key, class_name: @class_name, inverse_of: @inverse_of }
    end
  end

  # One step of an association path: `assoc`, declared on `from`, reaching
  # `to` (poly_type: a polymorphic belongs_to fixed to one type, source_type:).
  class AssocHop
    attr_reader :assoc, :from, :to, :poly_type
    def initialize(assoc, from, to, poly_type = "")
      @assoc = assoc
      @from = from
      @to = to
      @poly_type = poly_type
    end
  end

  ASSOCIATIONS = [Association.new("", "", "", "", "")]
  ASSOCIATIONS.clear
  ASSOC_INDEX = {}
  ASSOC_LISTS = { "" => [Association.allocate] }
  ASSOC_LISTS.clear
  # The Association behind each generated singular reader, found on its
  # first call (`rusp build` numbers the readers).
  ASSOC_SLOTS = [Association.new("", "", "", "", "")]
  ASSOC_SLOTS.clear
  # delegated_type :entryable, types: %w[Message Comment]
  DELEGATED_TYPES = [[""]]
  DELEGATED_TYPES.clear

  class Relation
    # The association this relation is (post.comments), and its owner.
    def set_owner(assoc, rec)
      @assoc = assoc
      @owner = rec
    end

    #: (Array[Rusp::Record]) -> void
    def set_loaded(list)
      @loaded = list
    end

    def association_info;  @assoc; end
    def association_owner; @owner; end

    # "Room.memberships" for room.memberships ("" for a plain relation): what
    # an association extension's methods are picked by (rusp build writes them).
    def rusp_assoc_key
      a = @assoc
      a.nil? ? "" : a.owner.to_s + "." + a.name.to_s
    end

    # transaction do ... end inside an extension or a relation chain: the model's.
    def transaction(**_o, &blk)
      Rusp::DB.transaction(&blk)
    end

    # Keeps a loaded collection in step after create.
    def added(rec)
      l = @loaded
      l << rec if l && rec.persisted? && !l.include?(rec)
      nil
    end

    # An association's records were just loaded: inverse_of, strict
    # loading, the owner's built (unsaved) records.
    def rusp_loaded_association(out)
      a = @assoc
      o = @owner
      return if a.nil? || o.nil?
      raise StrictLoadingViolationError, "`#{o.class.name}` is marked for strict_loading. The #{a.class_name} association named `:#{a.name}` cannot be lazily loaded." if o.strict_loading?
      inv = Record.inverse_name(a)
      out.each { |r| r.set_assoc_cache(inv, o) } unless inv.empty?
      return if o.pending_names_or_nil.nil?
      o.rusp_pending_for(a.name).each { |r| out << r if r.new_record? }
    end

    # post.comments << comment / book.categories << cat / post.tags << tag
    def <<(*recs)
      a = @assoc
      o = @owner
      raise Error, "<< needs an association (post.comments << comment)" if a.nil? || o.nil?
      recs.flatten.each do |rec|
        Record.check_type(a, rec)
        if o.new_record?
          o.rusp_add_pending(a.name, rec)
        else
          Record.link(a, o, rec)
          added(rec)
        end
      end
      self
    end
    alias push <<
    alias append <<
    alias concat <<

    # Removes records from the association (the dependent: option says how:
    # nullify the foreign key by default, destroy, delete; the join row of
    # a has_many :through or habtm).
    def delete(*recs)
      a = @assoc
      o = @owner
      raise Error, "delete needs an association" if a.nil? || o.nil?
      recs.flatten.each do |rec|
        Record.unlink(a, o, rec)
        l = @loaded
        l.delete(rec) if l
      end
      self
    end

    # Destroys the records (their join rows, for :through and habtm).
    def destroy(*recs)
      a = @assoc
      o = @owner
      raise Error, "destroy(record) needs an association" if a.nil? || o.nil?
      recs.flatten.each do |x|
        rec = x.is_a?(Record) ? x : find(x)
        if a.collection? && (a.kind == "habtm" || a.kind == "has_many_through")
          Record.unlink(a, o, rec)
        else
          rec.destroy
        end
        l = @loaded
        l.delete(rec) if l
      end
      self
    end

    # Empties the association (dependent: decides: nullify, delete,
    # destroy; join rows for :through and habtm).
    def clear
      a = @assoc
      o = @owner
      raise Error, "clear needs an association" if a.nil? || o.nil?
      if a.dependent == "destroy"
        to_a.each(&:destroy)
      else
        Record.association_delete_all(a, o, self)
      end
      @loaded = Record.record_list
      self
    end

    # post.tags = [t1, t2] / replace(list): links the new, unlinks the rest.
    def replace(list)
      a = @assoc
      o = @owner
      raise Error, "replace needs an association" if a.nil? || o.nil?
      Record.replace_collection(a, o, list)
      reset
      self
    end

    # posts.include?(post): from the loaded records, else one EXISTS query
    # (the records themselves when a limit, offset or HAVING decides which
    # are in); a record of another table is never in (one of another class
    # on the same table, STI, is up to the query's type condition).
    def include?(rec)
      return false unless rec.is_a?(Record) && rec.class.table_name == @klass.table_name
      l = @loaded
      return l.include?(rec) if l
      return o_pending_include?(rec) if rec.new_record?
      return to_a.include?(rec) if @limit >= 0 || @offset >= 0 || @page > 0 || !@havings.empty?
      exists?(rec.id)
    end

    def o_pending_include?(rec)
      o = @owner
      a = @assoc
      return false if o.nil? || a.nil?
      o.rusp_pending_for(a.name).include?(rec)
    end

    def load_target
      to_a
    end

    def target
      to_a
    end

    def proxy_association
      self
    end

    def owner
      @owner
    end

    def reflection
      @assoc
    end

    # A record build/new made for an association is saved (create): the
    # owner must be saved first.
    def rusp_save_built(rec, bang)
      a = @assoc
      o = @owner
      if a && o
        raise RecordNotSaved.new("You cannot call create unless the parent is saved", o) if o.new_record?
        o.rusp_remove_pending(a.name, rec)
        if a.kind == "has_many" || a.kind == "has_one"
          bang ? rec.save! : rec.save
        else
          ok = bang ? rec.save! : rec.save
          Record.link(a, o, rec) if ok && rec.persisted?
        end
        added(rec)
      else
        bang ? rec.save! : rec.save
      end
      rec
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
        elsif n.is_a?(Hash)
          n.each { |k, v| r.join_nested(kind, k, v) }
        elsif n.is_a?(Array)
          n.each { |x| Record.join_clauses(@klass, x.to_s, kind).each { |j| r.add_join(j) } }
        else
          Record.join_clauses(@klass, n.to_s, kind).each { |j| r.add_join(j) }
        end
      end
      nested.each { |k, v| r.join_nested(kind, k, v) }
      r
    end

    def join_nested(kind, k, v)
      a = Record.association_for!(@klass, k.to_s)
      Record.join_clauses(@klass, k.to_s, kind).each { |j| add_join(j) }
      child = a.target
      list = v.is_a?(Array) ? v : [v]
      list.each { |x| Record.join_clauses(child, x.to_s, kind).each { |j| add_join(j) } }
    end

    # includes(:author, :tags) / includes(comments: :author) / includes(comments: [:author, :likes])
    # One query per association, whatever the number of records.
    # includes(:author, comments: :author): loaded with the records, in
    # separate queries (preload) unless a where or references() names an
    # included table, then in the records' own query (eager_load).
    def includes(*names, **nested)
      r = spawn
      Relation.include_paths(names, nested).each { |p| r.add_include(p) }
      r
    end

    # Always separate queries, one per association and level.
    def preload(*names, **nested)
      r = spawn
      Relation.include_paths(names, nested).each do |p|
        r.add_include(p)
        r.add_preload(p)
      end
      r
    end

    # Always the records' own query: a LEFT OUTER JOIN per association.
    def eager_load(*names, **nested)
      r = spawn
      Relation.include_paths(names, nested).each do |p|
        r.add_include(p)
        r.add_eager(p)
      end
      r
    end

    def self.include_paths(names, nested)
      out = [""]
      out.clear
      names.each do |n|
        if n.is_a?(Hash)
          n.each { |k, v| Relation.flatten_includes(k.to_s, v).each { |p| out << p } }
        elsif n.is_a?(Array)
          n.each { |x| out << x.to_s }
        else
          out << n.to_s
        end
      end
      nested.each { |k, v| Relation.flatten_includes(k.to_s, v).each { |p| out << p } }
      out
    end

    def self.flatten_includes(prefix, v)
      out = [prefix]
      if v.is_a?(Array)
        v.each do |x|
          if x.is_a?(Hash)
            x.each { |k, y| Relation.flatten_includes(prefix + "." + k.to_s, y).each { |p| out << p } }
          else
            out << prefix + "." + x.to_s
          end
        end
      elsif v.is_a?(Hash)
        v.each { |k, x| Relation.flatten_includes(prefix + "." + k.to_s, x).each { |p| out << p } }
      elsif !v.nil?
        out << prefix + "." + v.to_s
      end
      out
    end

    # The association scope lambdas, default_scope and uniqueness
    # conditions: `case name when "rusp_fn_3" then rusp_fn_3(owner) end`,
    # generated by `rusp build` (the lambdas become Relation methods).
    def rusp_rcall(name, owner)
      raise Error, "no relation method #{name} (scopes need `rusp build`)"
    end
  end

  class Record
    # ---- declarations -----------------------------------------------------------

    # has_many :comments / has_many :comments, -> { order(:id) }, dependent: :destroy
    def self.has_many(assoc, scope = nil, class_name: nil, foreign_key: nil, dependent: nil, through: nil, source: nil,
                      as: nil, inverse_of: nil, primary_key: nil, source_type: nil, rusp_fn: nil, autosave: nil,
                      validate: nil, counter_cache: nil, strict_loading: nil, extend: nil, **_o)
      raise NotSupported, "#{name}.has_many :#{assoc}, extend: adds methods at run time; write a scope instead" unless extend.nil?
      n = assoc.to_s
      me = Record.underscore(name.to_s.split("::").last.to_s)
      if through
        a = Association.new(name.to_s, n, "has_many_through", class_name.nil? ? "" : class_name.to_s, "")
        a.through = through.to_s
        a.source = source.nil? ? "" : source.to_s
        a.source_type = source_type.nil? ? "" : source_type.to_s
      else
        cn = class_name || Inflect.camelize(Inflect.singularize(n))
        fk = foreign_key || (as ? as.to_s + "_id" : me + "_id")
        a = Association.new(name.to_s, n, "has_many", cn.to_s, fk.to_s)
        unless as.nil?
          a.as = as.to_s
          a.type_column = as.to_s + "_type"
        end
      end
      Record.association_options(a, dependent, inverse_of, primary_key, rusp_fn || scope, autosave)
      a.validate_children = validate != false
      Record.add_association(a)
    end

    def self.has_one(assoc, scope = nil, class_name: nil, foreign_key: nil, dependent: nil, as: nil, through: nil,
                     source: nil, source_type: nil, inverse_of: nil, primary_key: nil, rusp_fn: nil, autosave: nil,
                     validate: nil, required: nil, strict_loading: nil, **_o)
      n = assoc.to_s
      me = Record.underscore(name.to_s.split("::").last.to_s)
      cn = class_name || Inflect.camelize(n)
      if through
        a = Association.new(name.to_s, n, "has_one_through", class_name.nil? ? "" : class_name.to_s, "")
        a.through = through.to_s
        a.source = source.nil? ? "" : source.to_s
        a.source_type = source_type.nil? ? "" : source_type.to_s
      else
        fk = foreign_key || (as ? as.to_s + "_id" : me + "_id")
        a = Association.new(name.to_s, n, "has_one", cn.to_s, fk.to_s)
        unless as.nil?
          a.as = as.to_s
          a.type_column = as.to_s + "_type"
        end
      end
      Record.association_options(a, dependent, inverse_of, primary_key, rusp_fn || scope, autosave)
      Record.add_association(a)
      add_validation(assoc, "required", {}, {}) if required
    end

    # belongs_to :author / belongs_to :commentable, polymorphic: true /
    # belongs_to :post, counter_cache: true, touch: true / optional: true
    def self.belongs_to(assoc, scope = nil, class_name: nil, foreign_key: nil, optional: false, required: nil,
                        polymorphic: false, counter_cache: nil, touch: false, inverse_of: nil, primary_key: nil,
                        dependent: nil, rusp_fn: nil, autosave: nil, foreign_type: nil, validate: nil, strict_loading: nil, **_o)
      n = assoc.to_s
      cn = polymorphic ? "" : (class_name || Inflect.camelize(n)).to_s
      fk = foreign_key || n + "_id"
      a = Association.new(name.to_s, n, "belongs_to", cn, fk.to_s)
      if polymorphic
        a.polymorphic = true
        a.type_column = foreign_type.nil? ? n + "_type" : foreign_type.to_s
      end
      if counter_cache == true
        a.counter_cache = Inflect.pluralize(Record.underscore(name.to_s.split("::").last.to_s)) + "_count"
      elsif !counter_cache.nil? && counter_cache != false
        a.counter_cache = counter_cache.is_a?(Hash) ? counter_cache[:column].to_s : counter_cache.to_s
      end
      a.touch = touch ? true : false
      a.touch_column = touch.is_a?(Symbol) || touch.is_a?(String) ? touch.to_s : ""
      Record.association_options(a, dependent, inverse_of, primary_key, rusp_fn || scope, autosave)
      a.optional = (optional || required == false) ? true : false
      Record.add_association(a)
      add_validation(assoc, "required", {}, {}) unless a.optional
    end

    # has_and_belongs_to_many :categories  (join table: the two table
    # names in alphabetical order, "books_categories")
    def self.has_and_belongs_to_many(assoc, scope = nil, class_name: nil, join_table: nil, foreign_key: nil,
                                     association_foreign_key: nil, rusp_fn: nil, inverse_of: nil, **_o)
      n = assoc.to_s
      me = Record.underscore(name.to_s.split("::").last.to_s)
      cn = (class_name || Inflect.camelize(Inflect.singularize(n))).to_s
      other = Inflect.pluralize(Record.underscore(cn.split("::").last.to_s))
      jt = join_table.nil? ? [table_name, other].sort.join("_") : join_table.to_s
      a = Association.new(name.to_s, n, "habtm", cn, (foreign_key || me + "_id").to_s)
      a.join_table = jt
      a.association_foreign_key = (association_foreign_key || Record.underscore(cn.split("::").last.to_s) + "_id").to_s
      Record.association_options(a, nil, inverse_of, nil, rusp_fn || scope, nil)
      Record.add_association(a)
    end

    def self.association_options(a, dependent, inverse_of, primary_key, scope, autosave)
      a.dependent = dependent.to_s unless dependent.nil?
      a.inverse_of = inverse_of.to_s unless inverse_of.nil? || inverse_of == false
      a.primary_key = primary_key.to_s unless primary_key.nil?
      unless scope.nil?
        raise Error, "#{a.owner}.#{a.name}: an association scope needs `rusp build` (it becomes a method)" unless scope.is_a?(FnRef)
        a.scope_fn = scope.name
      end
      a.autosave = autosave ? true : false
    end

    # delegated_type :entryable, types: %w[Message Comment], dependent: :destroy
    # (a polymorphic belongs_to; entry.message?, entry.message,
    # Entry.messages, entry.entryable_name: rusp build)
    def self.delegated_type(role, types: [], dependent: nil, **opts)
      belongs_to(role, polymorphic: true, dependent: dependent, **opts)
      DELEGATED_TYPES << [name.to_s, role.to_s] + types.map(&:to_s)
      nil
    end

    # accepts_nested_attributes_for :comments, allow_destroy: true,
    # reject_if: :all_blank, limit: 5, update_only: true
    def self.accepts_nested_attributes_for(*names, allow_destroy: false, reject_if: nil, limit: nil, update_only: false)
      names.each do |n|
        a = Record.association_for!(self, n.to_s)
        a.nested = true
        a.autosave = true
        a.allow_destroy = allow_destroy ? true : false
        a.reject_if = reject_if.nil? ? "" : reject_if.to_s
        a.nested_limit = limit.nil? ? -1 : limit.to_i
        a.update_only = update_only ? true : false
      end
      nil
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
      a = nil
      ASSOCIATIONS.each { |x| a = x if x.name == n && chain.include?(x.owner) && (a.nil? || chain.index(x.owner).to_i < chain.index(a.owner).to_i) }
      t[n] = a
      a
    end

    #: (String) -> Hash[String, Rusp::Association?]
    def self.assoc_table_for(_k)
      {}
    end

    # The association on the other side of a has_many / has_one: its
    # inverse_of:, else (inferred) the target's belongs_to named
    # after the owner (Post has_many :comments -> Comment belongs_to :post)
    # with the same foreign key, when neither has a scope, a :through, a
    # polymorphic side or a custom class. So the records of
    # post.comments / post.comments.create! / build know their post with
    # no query. "" when there is none.
    #: (Rusp::Association) -> String
    def self.inverse_name(a)
      inv = a.inverse_of
      return inv unless inv.empty?
      ai = a.auto_inverse
      return ai unless ai == "?"
      ai = ""
      if (a.kind == "has_many" || a.kind == "has_one") && a.as.empty? && a.scope_fn.empty?
        me = Record.underscore(a.owner.split("::").last.to_s)
        begin
          b = Record.association_for(a.target, me)
          if !b.nil? && b.kind == "belongs_to" && !b.polymorphic && b.scope_fn.empty? &&
             b.foreign_key == a.foreign_key && b.primary_key == a.primary_key &&
             Record.model_class(b.class_name).name.to_s == a.owner
            ai = me
          end
        rescue Error
          ai = "" # (a class that is not compiled in: no inverse)
        end
      end
      a.auto_inverse = ai
      ai
    end

    def self.association_for!(klass, n)
      a = association_for(klass, n)
      raise Error, "#{klass.name} has no association named #{n}" if a.nil?
      a
    end

    # Post.reflect_on_association(:comments)
    def self.reflect_on_association(n)
      association_for(self, n.to_s)
    end

    def self.reflect_on_all_associations(macro = nil)
      l = associations_of(self)
      macro.nil? ? l : l.select { |a| a.macro == macro }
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

    # Assigning a record of the wrong class raises AssociationTypeMismatch.
    def self.check_type(a, rec)
      return if rec.nil? || a.polymorphic
      unless rec.is_a?(Record) && chain(rec.class).include?(a.class_name)
        raise AssociationTypeMismatch, "#{a.class_name} expected, got #{rec.inspect} which is an instance of #{rec.class.name}"
      end
    end

    # ---- readers and writers (called by the methods rusp build generates) --------

    # post.comments -> a Relation (eager-loaded when includes() loaded it;
    # just the built records while the owner is new). A saved record keeps
    # the one relation it answers, so records it loads once serve the next
    # post.comments.size, each, [] (reload or post.comments.reset reads
    # again; post.reload forgets it).
    def rusp_collection(n)
      a = Record.association_for!(self.class, n)
      if association_cached?(n)
        c = assoc_cached_value(n)
        return c if c.is_a?(Relation)
      end
      rel = collection_relation(a)
      if new_record?
        list = Record.record_list
        rusp_pending_for(n).each { |r| list << r }
        rel.set_loaded(list)
      else
        set_assoc_cache(n, rel)
      end
      rel
    end

    # comment.post / comment.commentable / user.profile -> a record or nil
    #: (String) -> Rusp::Record?
    def rusp_singular(n)
      a = Record.association_for!(self.class, n)
      singular_reader(a)
    end

    # The generated reader's form: the association is looked up by name
    # once, then kept in its slot.
    #: (Integer, String) -> Rusp::Record?
    def rusp_singular_at(i, n)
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

    # comment.post = post / comment.commentable = photo / user.profile = profile
    def rusp_set_singular(n, rec)
      a = Record.association_for!(self.class, n)
      return rusp_set_has_one(a, rec) if a.kind == "has_one"
      raise Error, "#{n}= works on belongs_to and has_one associations" unless a.kind == "belongs_to"
      Record.check_type(a, rec)
      if rec.nil?
        write_attribute(a.foreign_key, nil)
        write_attribute(a.type_column, nil) if a.polymorphic
      else
        write_attribute(a.foreign_key, a.pk_id ? rec.id : rec.read_attribute(a.primary_key))
        write_attribute(a.type_column, rec.class.base_class.name.to_s) if a.polymorphic
      end
      set_assoc_cache(n, rec)
      rec.set_assoc_cache(a.inverse_of, self) if !rec.nil? && !a.inverse_of.empty?
      rec
    end

    # user.profile = profile: the new one gets the foreign key (saved when
    # the owner is), the old one is nullified (or destroyed: dependent:).
    def rusp_set_has_one(a, rec)
      Record.check_type(a, rec)
      old = singular_reader(a)
      if persisted? && !old.nil? && !old.equal?(rec) && old.persisted?
        if a.dependent == "destroy"
          old.destroy
        elsif a.dependent == "delete"
          old.delete
        else
          old.update_columns(a.foreign_key => nil)
        end
      end
      unless rec.nil?
        if persisted?
          rec.write_attribute(a.foreign_key, owner_key(a))
          rec.write_attribute(a.type_column, self.class.base_class.name.to_s) unless a.as.empty?
          rec.save
        else
          rusp_add_pending(a.name, rec)
        end
      end
      set_assoc_cache(a.name, rec)
      rec
    end

    # The owner's value the association's foreign key holds (its id, or primary_key:).
    def owner_key(a)
      a.pk_id ? id : read_attribute(a.primary_key)
    end

    # build_author(attrs) / build_profile(attrs): a new associated record
    def rusp_build_singular(n, attrs)
      a = Record.association_for!(self.class, n)
      rec = a.target.new(attrs)
      if a.kind == "belongs_to"
        rusp_set_singular(n, rec)
      else
        if persisted?
          rec.write_attribute(a.foreign_key, owner_key(a))
          rec.write_attribute(a.type_column, self.class.base_class.name.to_s) unless a.as.empty?
        end
        rusp_add_pending(a.name, rec)
        set_assoc_cache(a.name, rec)
      end
      rec
    end

    # create_author(attrs) / create_profile!(attrs)
    def rusp_create_singular(n, attrs, bang)
      a = Record.association_for!(self.class, n)
      if a.kind == "belongs_to"
        rec = a.target.new(attrs)
        bang ? rec.save! : rec.save
        rusp_set_singular(n, rec)
        return rec
      end
      raise RecordNotSaved.new("You cannot call create unless the parent is saved", self) if new_record?
      rec = rusp_build_singular(n, attrs)
      rusp_remove_pending(a.name, rec)
      old = Record.collection_scope(a, self).where.not(id: nil).take_record
      bang ? rec.save! : rec.save
      if !old.nil? && rec.persisted? && old.id != rec.id
        a.dependent == "destroy" ? old.destroy : old.update_columns(a.foreign_key => nil)
      end
      rec
    end

    # reload_author: reads it again
    def rusp_reload_singular(n)
      a = Record.association_for!(self.class, n)
      forget_assoc(n)
      singular_reader(a)
    end

    def rusp_reset_singular(n)
      forget_assoc(n)
      nil
    end

    # author_changed?: the foreign key (or polymorphic type) changed
    def rusp_assoc_changed?(n)
      a = Record.association_for!(self.class, n)
      attribute_changed?(a.foreign_key) || (a.polymorphic && attribute_changed?(a.type_column))
    end

    def rusp_assoc_previously_changed?(n)
      a = Record.association_for!(self.class, n)
      saved_change_to_attribute?(a.foreign_key) || (a.polymorphic && saved_change_to_attribute?(a.type_column))
    end

    # post.comments = [c1, c2]
    def rusp_set_collection(n, list)
      a = Record.association_for!(self.class, n)
      if new_record?
        list.each { |r| rusp_add_pending(n, r) }
      else
        Record.replace_collection(a, self, list)
      end
      forget_assoc(n)
      list
    end

    # post.comment_ids = [1, 2]
    def rusp_set_ids(n, ids)
      a = Record.association_for!(self.class, n)
      clean = ids.reject { |x| x.nil? || x.to_s.empty? }.map { |x| Record.id_value(x) }
      list = clean.empty? ? Record.record_list : a.target.unscoped.where(id: clean).to_a
      rusp_set_collection(n, list)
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

    # Forgets one cached association (the others are cached again).
    def forget_assoc(n)
      return unless association_cached?(n)
      names = [""]
      names.clear
      vals = []
      a1 = @assoc1_name
      if !a1.nil? && a1 != n
        names << a1
        vals << @assoc1_val
      end
      c = @assoc_cache
      unless c.nil?
        i = 0
        while i + 1 < c.size
          k = c[i].to_s
          if k != n
            names << k
            vals << c[i + 1]
          end
          i += 2
        end
      end
      clear_assoc_cache
      names.each_with_index { |k, j| set_assoc_cache(k, vals[j]) }
    end

    def clear_assoc_cache
      @assoc1_name = nil
      @assoc1_val = nil
      @assoc_cache = nil
    end

    # An association by its declaration: a relation or a record.
    def association(a)
      a = Record.association_for!(self.class, a.to_s) unless a.is_a?(Association)
      a.collection? ? rusp_collection(a.name) : singular_reader(a)
    end

    def collection_relation(a)
      rel = Record.collection_scope(a, self)
      rel.set_owner(a, self)
      rel
    end

    #: (Rusp::Association) -> Rusp::Record?
    def singular_reader(a)
      n = a.name
      if association_cached?(n)
        v = Record.as_record(assoc_cached_value(n))
        return v unless a.belongs_to?
        fk = read_attribute(a.foreign_key)
        return v if v.nil? && fk.nil?
        return v if !v.nil? && (a.pk_id ? v.id == fk || (fk.nil? && v.new_record?) : v.read_attribute(a.primary_key) == fk)
      end
      if a.kind == "belongs_to"
        fk = read_attribute(a.foreign_key)
        return nil if fk.nil?
        raise StrictLoadingViolationError, "`#{self.class.name}` is marked for strict_loading. The #{a.polymorphic ? "polymorphic" : a.class_name} association named `:#{n}` cannot be lazily loaded." if strict_loading?
        klass = a.polymorphic ? Record.model_class(read_attribute(a.type_column).to_s) : a.target
        ti = Record.info_of(klass)
        rec = nil
        if !a.polymorphic && a.pk_id && a.scope_fn.empty? && ti.type_slot < 0 && ti.default_scope_fn.empty?
          # the target by primary key, nothing to scope it: find's own
          # cached statement, no Relation
          found = Record.rusp_load_records_of(klass, ti.find_sql, [fk])
          rec = found.empty? ? nil : found[0]
        else
          rel = Record.scoped_relation(klass)
          rel = rel.rusp_rcall(a.scope_fn, self) unless a.scope_fn.empty?
          rec = rel.where(a.primary_key => fk).take_record
        end
        rec.set_assoc_cache(a.inverse_of, self) if !rec.nil? && !a.inverse_of.empty?
        set_assoc_cache(n, rec)
        rec
      else
        return nil if new_record? && a.kind != "has_one_through"
        raise StrictLoadingViolationError, "`#{self.class.name}` is marked for strict_loading. The #{a.class_name} association named `:#{n}` cannot be lazily loaded." if strict_loading?
        rec = Record.collection_scope(a, self).first_record
        inv = Record.inverse_name(a)
        rec.set_assoc_cache(inv, self) if !rec.nil? && !inv.empty?
        set_assoc_cache(n, rec)
        rec
      end
    end

    # The relation behind an association, for one owner.
    def self.collection_scope(a, owner)
      t = a.target
      rel = nil
      case a.kind
      when "has_many", "has_one"
        # (where(fk => key) without the Hash)
        rel = Record.scoped_relation(t).spawn
        rel.add_hash_cond(a.foreign_key, owner.owner_key(a), false)
        rel = rel.where(a.type_column => owner.class.base_class.name.to_s) unless a.as.empty?
      when "habtm", "has_many_through", "has_one_through"
        hops = through_hops(a, owner.class)
        rel = Record.scoped_relation(t)
        reverse_joins(hops).each { |j| rel = rel.joins(j) }
        rel = rel.where(hops[0].from.quoted_table + ".\"id\" = ?", owner.id)
        rel = rel.distinct if a.kind == "has_one_through"
      else
        raise Error, "#{a.name} is not a collection"
      end
      rel = rel.rusp_rcall(a.scope_fn, owner) unless a.scope_fn.empty?
      rel
    end

    # The chain of plain associations behind one (a :through association
    # expands into its through and source associations, recursively).
    def self.through_hops(a, from)
      out = [AssocHop.new(a, from, from)]
      out.clear
      if a.through?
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
        if s.polymorphic
          raise Error, "#{a.owner}##{a.name} goes through the polymorphic #{mid.name}##{s.name}: add source_type:" if a.source_type.empty?
          out << AssocHop.new(s, mid, Record.model_class(a.source_type), a.source_type)
        else
          through_hops(s, mid).each { |h| out << h }
        end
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
          sql = kind + " " + q + " ON " + q + "." + DB.quote_name(a.primary_key) + " = " + p + "." + DB.quote_name(a.foreign_key)
          sql += " AND " + p + "." + DB.quote_name(a.type_column) + " = " + DB.quote(h.poly_type) unless h.poly_type.empty?
          out << sql
        when "has_many", "has_one"
          sql = kind + " " + q + " ON " + q + "." + DB.quote_name(a.foreign_key) + " = " + p + "." + DB.quote_name(a.primary_key)
          sql += " AND " + q + "." + DB.quote_name(a.type_column) + " = " + DB.quote(h.from.base_class.name.to_s) unless a.as.empty?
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
    # (readers and preloads of :through and habtm).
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
          sql = "INNER JOIN " + p + " ON " + p + "." + DB.quote_name(a.foreign_key) + " = " + q + "." + DB.quote_name(a.primary_key)
          sql += " AND " + p + "." + DB.quote_name(a.type_column) + " = " + DB.quote(h.poly_type) unless h.poly_type.empty?
          out << sql
        when "has_many", "has_one"
          sql = "INNER JOIN " + p + " ON " + q + "." + DB.quote_name(a.foreign_key) + " = " + p + "." + DB.quote_name(a.primary_key)
          sql += " AND " + q + "." + DB.quote_name(a.type_column) + " = " + DB.quote(h.from.base_class.name.to_s) unless a.as.empty?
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
        rec.write_attribute(a.foreign_key, owner.owner_key(a))
        rec.write_attribute(a.type_column, owner.class.base_class.name.to_s) unless a.as.empty?
        inv = Record.inverse_name(a)
        rec.set_assoc_cache(inv, owner) unless inv.empty?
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
        attrs[ta.type_column] = owner.class.base_class.name.to_s unless ta.as.empty?
        attrs[s.type_column] = rec.class.base_class.name.to_s if s.polymorphic
        ta.target.create!(attrs)
      end
      nil
    end

    def self.unlink(a, owner, rec)
      case a.kind
      when "has_many", "has_one"
        case a.dependent
        when "destroy", "destroy_async" then rec.destroy
        when "delete_all", "delete" then rec.delete
        else
          if a.as.empty?
            rec.update_columns(a.foreign_key => nil)
          else
            rec.update_columns(a.foreign_key => nil, a.type_column => nil)
          end
        end
      when "habtm"
        DB.execute("DELETE FROM " + DB.quote_name(a.join_table) + " WHERE " + DB.quote_name(a.foreign_key) + " = ? AND " +
                   DB.quote_name(a.association_foreign_key) + " = ?", [owner.id, rec.id])
      else
        ta = association_for!(owner.class, a.through)
        s = through_source(a)
        rel = ta.target.unscoped.where(ta.foreign_key => owner.id).where(s.foreign_key => rec.id)
        rel = rel.where(ta.type_column => owner.class.base_class.name.to_s) unless ta.as.empty?
        rel = rel.where(s.type_column => rec.class.base_class.name.to_s) if s.polymorphic
        rel.delete_all
      end
      nil
    end

    # post.comments.delete_all: by the dependent: strategy (nullify the
    # foreign keys by default; join rows for :through and habtm).
    def self.association_delete_all(a, owner, rel)
      case a.kind
      when "has_many", "has_one"
        plain = Relation.new(rel.klass)
        plain.replace_wheres(rel.wheres.dup, rel.binds.dup)
        if a.dependent == "destroy" || a.dependent == "delete_all" || a.dependent == "delete" || a.dependent == "destroy_async"
          return plain.delete_all
        end
        return a.as.empty? ? plain.update_all(a.foreign_key => nil) : plain.update_all(a.foreign_key => nil, a.type_column => nil)
      when "habtm"
        DB.execute("DELETE FROM " + DB.quote_name(a.join_table) + " WHERE " + DB.quote_name(a.foreign_key) + " = ?", [owner.id])
      else
        ta = association_for!(owner.class, a.through)
        s = through_source(a)
        jr = ta.target.unscoped.where(ta.foreign_key => owner.id)
        jr = jr.where(ta.type_column => owner.class.base_class.name.to_s) unless ta.as.empty?
        jr = jr.where(s.foreign_key => rel.unscope(:order, :limit, :offset).select(rel.qcol("id"))) unless rel.wheres.size <= 1
        return jr.delete_all
      end
      DB.changes
    end

    # The collection becomes exactly `list`.
    def self.replace_collection(a, owner, list)
      current = collection_scope(a, owner).to_a
      current.each { |r| unlink(a, owner, r) unless list.include?(r) }
      list.each { |r| link(a, owner, r) unless current.include?(r) }
      nil
    end

    # ---- built records and autosave ---------------------------------------------------

    # A record built through an association of `owner` (post.comments.build).
    def self.attach_built(a, owner, rec)
      if owner.persisted? && (a.kind == "has_many" || a.kind == "has_one")
        rec.write_attribute(a.foreign_key, owner.owner_key(a))
        rec.write_attribute(a.type_column, owner.class.base_class.name.to_s) unless a.as.empty?
      end
      inv = Record.inverse_name(a)
      rec.set_assoc_cache(inv, owner) unless inv.empty?
      owner.rusp_add_pending(a.name, rec)
      nil
    end

    #: () -> Array[String]
    def pending_names
      rusp_more.pend_names
    end

    # The names of the records built through associations, or nil for none.
    #: () -> Array[String]?
    def pending_names_or_nil
      m = @rusp_more
      return nil if m.nil?
      l = m.pend_names
      l.empty? ? nil : l
    end

    #: () -> Array[Rusp::Record]
    def pending_recs
      rusp_more.pend_recs
    end

    def rusp_add_pending(n, rec)
      names = pending_names
      recs = pending_recs
      i = 0
      while i < recs.size
        return if names[i] == n && recs[i].equal?(rec)
        i += 1
      end
      names << n
      recs << rec
    end

    def rusp_remove_pending(n, rec)
      names = pending_names_or_nil
      return if names.nil?
      recs = pending_recs
      i = 0
      while i < recs.size
        if names[i] == n && recs[i].equal?(rec)
          names.delete_at(i)
          recs.delete_at(i)
          return
        end
        i += 1
      end
    end

    #: (String) -> Array[Rusp::Record]
    def rusp_pending_for(n)
      out = Record.record_list
      names = pending_names_or_nil
      return out if names.nil?
      recs = pending_recs
      i = 0
      while i < recs.size
        out << recs[i] if names[i] == n
        i += 1
      end
      out
    end

    # The records an association has in memory: loaded, built, assigned.
    def rusp_association_targets(a)
      out = Record.record_list
      if association_cached?(a.name)
        v = assoc_cached_value(a.name)
        if v.is_a?(Relation)
          v.to_a.each { |r| out << r } if v.loaded?
        elsif !v.nil?
          out << Record.as_record(v)
        end
      end
      rusp_pending_for(a.name).each { |r| out << r unless out.include?(r) }
      out
    end

    # belongs_to a record that is not saved yet: it is saved first
    # (autosave).
    def rusp_autosave_parents
      return if @assoc1_name.nil?
      Record.associations_of(self.class).each do |a|
        next unless a.kind == "belongs_to" && association_cached?(a.name)
        p = Record.as_record(assoc_cached_value(a.name))
        next if p.nil?
        if p.new_record? || (a.autosave && p.changed?)
          raise Rollback unless p.save
          write_attribute(a.foreign_key, a.pk_id ? p.id : p.read_attribute(a.primary_key))
          write_attribute(a.type_column, p.class.base_class.name.to_s) if a.polymorphic
        end
      end
    end

    # The built records (and, with autosave/nested attributes, the changed
    # or marked ones) are saved with the owner.
    def rusp_save_children
      names = pending_names_or_nil
      unless names.nil?
        list_n = names.dup
        list_r = pending_recs.dup
        names.clear
        pending_recs.clear
        i = 0
        while i < list_r.size
          a = Record.association_for!(self.class, list_n[i])
          rec = list_r[i]
          i += 1
          next if rec.marked_for_destruction?
          case a.kind
          when "has_many", "has_one"
            rec.write_attribute(a.foreign_key, owner_key(a))
            rec.write_attribute(a.type_column, self.class.base_class.name.to_s) unless a.as.empty?
            raise Rollback unless rec.save(validate: false)
          else
            Record.link(a, self, rec)
          end
        end
      end
      Record.associations_of(self.class).each do |a|
        next unless a.autosave && a.kind != "belongs_to" && association_cached?(a.name)
        rusp_association_targets(a).each do |r|
          if r.marked_for_destruction?
            if a.kind == "habtm" || a.kind == "has_many_through"
              Record.unlink(a, self, r)
            else
              r.destroy if r.persisted?
            end
          elsif r.new_record? || r.changed?
            if a.kind == "has_many" || a.kind == "has_one"
              r.write_attribute(a.foreign_key, owner_key(a))
              r.write_attribute(a.type_column, self.class.base_class.name.to_s) unless a.as.empty?
              raise Rollback unless r.save(validate: false)
            elsif r.new_record?
              Record.link(a, self, r)
            else
              raise Rollback unless r.save(validate: false)
            end
          end
        end
        v = assoc_cached_value(a.name)
        if v.is_a?(Relation) && v.loaded?
          keep = v.to_a.reject { |r| r.marked_for_destruction? }
          v.set_loaded(keep)
        end
      end
    end

    # Validation of the records that would be saved with this one:
    # "Comments is invalid", or with nested attributes "Comments body can't be blank".
    def rusp_validate_nested(ctx)
      return if pending_names_or_nil.nil? && @assoc1_name.nil?
      Record.associations_of(self.class).each do |a|
        next if a.kind == "belongs_to" && !a.autosave
        next unless a.validate_children || a.nested
        list = a.autosave ? rusp_association_targets(a) : rusp_pending_for(a.name)
        bad = false
        list.each do |r|
          next if r.marked_for_destruction?
          next unless r.new_record? || r.changed?
          next if r.valid?
          bad = true
          if a.nested
            r.errors.objects.each { |e| errors.import(e, attribute: a.name + "." + e.attr_name) }
          end
        end
        errors.add(a.name, :invalid) if bad && !a.nested
      end
    end

    # ---- nested attributes ------------------------------------------------------------

    # post.comments_attributes = [{ body: "x" }, { id: 3, _destroy: "1" }]
    # (or { "0" => {...}, "1" => {...} } as forms send it)
    def rusp_nested_attributes(n, attrs)
      a = Record.association_for!(self.class, n)
      raise Error, "#{self.class.name} does not accept nested attributes for #{n}" unless a.nested
      if a.collection?
        list = []
        if attrs.is_a?(Array)
          attrs.each { |h| list << h }
        else
          h = attrs.is_a?(Params) ? attrs.table : attrs
          h.each { |_k, v| list << v }
        end
        if a.nested_limit >= 0 && list.size > a.nested_limit
          raise TooManyRecords, "Maximum #{a.nested_limit} records are allowed. Got #{list.size} records instead."
        end
        rel = rusp_collection(n)
        existing = new_record? ? Record.record_list : rel.to_a
        set_assoc_cache(n, rel) if persisted?
        list.each do |raw|
          h = Record.nested_hash(raw)
          idv = h["id"]
          if idv.nil? || idv.to_s.empty?
            next if Record.nested_reject?(self, a, h)
            rec = a.target.new
            rec.assign_attributes(Record.nested_strip(h))
            Record.attach_built(a, self, rec)
          else
            rec = existing.find { |r| r.id.to_s == idv.to_s }
            raise RecordNotFound, "Couldn't find #{a.class_name} with ID=#{idv} for #{self.class.name} with ID=#{id}" if rec.nil?
            if a.allow_destroy && Record.truthy?(h["_destroy"])
              rec.mark_for_destruction
            else
              rec.assign_attributes(Record.nested_strip(h))
            end
          end
        end
      else
        h = Record.nested_hash(attrs)
        cur = singular_reader(a)
        idv = h["id"]
        if !cur.nil? && (a.update_only || (!idv.nil? && idv.to_s == cur.id.to_s))
          if a.allow_destroy && Record.truthy?(h["_destroy"])
            cur.mark_for_destruction
          else
            cur.assign_attributes(Record.nested_strip(h))
          end
          a.autosave = true
        elsif idv.nil? || idv.to_s.empty?
          return nil if Record.nested_reject?(self, a, h)
          rusp_build_singular(n, Record.nested_strip(h))
        else
          raise RecordNotFound, "Couldn't find #{a.class_name} with ID=#{idv} for #{self.class.name} with ID=#{id}"
        end
      end
      nil
    end

    #: (untyped) -> Hash[String, untyped]
    def self.nested_hash(raw)
      out = new_table
      h = raw.is_a?(Params) ? raw.table : raw
      h.each { |k, v| out[k.to_s] = v }
      out
    end

    def self.nested_strip(h)
      out = new_table
      h.each { |k, v| out[k] = v unless k == "id" || k == "_destroy" }
      out
    end

    def self.nested_reject?(owner, a, h)
      return false if a.reject_if.empty?
      if a.reject_if == "all_blank"
        return h.all? { |k, v| k == "_destroy" || Record.blank?(v) }
      end
      v = owner.rusp_call1(a.reject_if, h)
      !(v.nil? || v == false)
    end

    # ---- eager loading ----------------------------------------------------------------

    # Loads the named associations ("comments", "comments.author") for all
    # the records: one query per association and level.
    #: (Array[Rusp::Record], Array[String]) -> void
    def self.rusp_preload(records, paths)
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
      mixed = false
      fs = first_info.serial
      ri = 1
      while ri < records.size
        mixed = true if records[ri].table_info.serial != fs
        ri += 1
      end
      if mixed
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
          rusp_preload(children, sub) if sub && !children.empty?
        end
      end
      nil
    end

    #: (Array[Rusp::Record], Rusp::Association) -> Array[Rusp::Record]
    def self.preload_association(recs, a)
      case a.kind
      when "belongs_to"
        a.polymorphic ? preload_polymorphic(recs, a) : preload_belongs_to(recs, a)
      when "has_many", "has_one"
        owner_ids = recs.map { |r| r.owner_key(a) }.uniq
        rel = Record.scoped_relation(a.target).where(a.foreign_key => owner_ids)
        rel = rel.where(a.type_column => recs[0].class.base_class.name.to_s) unless a.as.empty?
        rel = rel.rusp_rcall(a.scope_fn, nil) unless a.scope_fn.empty?
        children = rel.to_a
        assign_preloaded(recs, a, children, children.map { |c| c.read_attribute(a.foreign_key) })
      else
        preload_joined(recs, a)
      end
    end

    # (all of `recs` are of one model: their foreign key is one slot)
    #: (Array[Rusp::Record], Rusp::Association) -> Array[Rusp::Record]
    def self.preload_belongs_to(recs, a)
      s = recs[0].table_info.slot(a.foreign_key)
      fks = []
      recs.each do |r|
        v = s >= 0 ? r.read_slot(s) : r.read_attribute(a.foreign_key)
        fks << v unless v.nil?
      end
      ids = fks.uniq
      found = if a.pk_id && a.scope_fn.empty? && a.target.table_info.default_scope_fn.empty? && ids.size > 1000
                Record.find_all_by_ids(a.target, ids)
              else
                rel = Record.scoped_relation(a.target).where(a.primary_key => ids)
                rel = rel.rusp_rcall(a.scope_fn, nil) unless a.scope_fn.empty?
                rel.to_a
              end
      by_id = {}
      pk = a.primary_key
      found.each { |f| by_id[pk == "id" ? f.id : f.read_attribute(pk)] = f }
      name = a.name
      recs.each do |r|
        v = s >= 0 ? r.read_slot(s) : r.read_attribute(a.foreign_key)
        r.set_assoc_cache(name, by_id[v])
      end
      found
    end

    #: () -> Array[Rusp::Association]
    def self.association_list
      []
    end

    #: () -> Array[Rusp::JoinSeg]
    def self.join_seg_list
      []
    end

    # klass.table_info for a model class held as a value.
    #: (untyped) -> Rusp::TableInfo
    def self.info_of(klass)
      klass.table_info
    end

    # Can includes(a) be read off a LEFT OUTER JOIN of the records' own
    # query (a plain belongs_to: one row of the target per record)?
    # (worked out once per association: it depends only on the models)
    #: (Rusp::Association, Array[String]) -> bool
    def self.joinable?(a, cols)
      j = a.joinable
      return j == 1 if j >= 0
      ok = a.kind == "belongs_to" && !a.polymorphic && a.pk_id && a.scope_fn.empty? && cols.include?(a.foreign_key)
      if ok
        ti = Record.info_of(a.target)
        ok = ti.default_scope_fn.empty? && ti.type_slot < 0 && ti.columns.include?("id")
      end
      a.joinable = ok ? 1 : 0
      ok
    end

    # eager_load: the records and the named associations (belongs_to,
    # has_one, has_many) in one LEFT OUTER JOIN query, each column named by
    # its table and position ("posts"."id" AS t0_r0, "comments"."id" AS t1_r0); a
    # has_many's rows come back once per child and fold into one record per
    # id. The paths below a joined association are preloaded after.
    #: (Rusp::Relation, Array[Rusp::Association]) -> Array[Rusp::Record]
    def self.load_eager(rel, heads)
      klass = rel.klass
      info = klass.table_info
      q = klass.quoted_table
      sel = +""
      cols = info.quoted_columns
      j = 0
      while j < cols.size
        sel << ", " unless sel.empty?
        sel << q << "." << cols[j] << " AS t0_r" << j.to_s
        j += 1
      end
      joins = +""
      hi = 0
      while hi < heads.size
        a = heads[hi]
        t = a.target
        tq = t.quoted_table
        tc = Record.info_of(t).quoted_columns
        j = 0
        while j < tc.size
          sel << ", " << tq << "." << tc[j] << " AS t" << (hi + 1).to_s << "_r" << j.to_s
          j += 1
        end
        joins << " LEFT OUTER JOIN " << tq << " ON "
        if a.kind == "belongs_to"
          joins << tq << "." << DB.quote_name(a.primary_key) << " = " << q << "." << DB.quote_name(a.foreign_key)
        else
          joins << tq << "." << DB.quote_name(a.foreign_key) << " = " << q << "." << DB.quote_name(a.primary_key)
          joins << " AND " << tq << "." << DB.quote_name(a.type_column) << " = '" << klass.base_class.name.to_s << "'" unless a.as.empty?
        end
        hi += 1
      end
      base = JoinSeg.new(nil, info, 0, klass)
      segs = [base]
      segs.clear
      o = info.columns.size
      heads.each do |a|
        ti = Record.info_of(a.target)
        segs << JoinSeg.new(a, ti, o, a.target)
        o += ti.columns.size
      end
      # per association, the children of each parent (by the parent's position)
      kids = [[Record.record_list]]
      kids.clear
      heads.each { kids << [Record.record_list].first(0) }
      at = {} #: Hash[untyped, Integer]
      sql = rel.build_sql(sel, true, true, -1, true, joins)
      binds = rel.query_binds
      win = rel.rusp_window
      if (win[0] > 0 || win[1] >= 0) && heads.any? { |a| a.kind == "has_many" }
        # a LIMIT counts records, not joined rows: the ids of the records in
        # the window first (in order, once each), then the rows of those
        ids = [nil]
        ids.clear
        seen = {} #: Hash[untyped, bool]
        DB.value_rows(rel.build_sql(q + ".\"id\"", true, false, -1, true, joins), binds).each do |row|
          next if seen[row[0]]
          seen[row[0]] = true
          ids << row[0]
        end
        ids = win[1] >= 0 ? ids[win[0], win[1]].to_a : ids[win[0]..].to_a
        return Record.record_list if ids.empty?
        inw = rel.rusp_where_in(q + ".\"id\"", ids)
        sql = inw.build_sql(sel, true, false, -1, true, joins)
        binds = inw.query_binds
      end
      DB.query(sql, binds) do |st|
        base.prepare_in_order
        segs.each { |g| g.prepare_in_order }
        while st.step
          parent = base.read(st)
          next if parent.nil?
          pi = at[parent.id]
          if pi.nil?
            pi = base.found.size - 1
            at[parent.id] = pi
            kids.each { |l| l << Record.record_list }
          end
          i = 0
          while i < segs.size
            c = segs[i].read(st)
            l = kids[i][pi]
            l << c if !c.nil? && !l.any? { |x| x.equal?(c) }
            i += 1
          end
        end
      end
      out = base.found
      out.each { |r| r.rusp_after_load } if info.load_hooks(klass)
      hi = 0
      while hi < heads.size
        a = heads[hi]
        g = segs[hi]
        g.after_load(g.found)
        inv = Record.inverse_name(a)
        pi = 0
        while pi < out.size
          r = out[pi]
          list = kids[hi][pi]
          if a.kind == "belongs_to" || a.kind == "has_one"
            r.set_assoc_cache(a.name, list.first)
          else
            list.each { |c| c.set_assoc_cache(inv, r) } unless inv.empty?
            cr = r.collection_relation(a)
            cr.set_loaded(list)
            r.set_assoc_cache(a.name, cr)
          end
          pi += 1
        end
        sub = [""]
        sub.clear
        rel.includes_list.each do |p|
          d = p.index(".")
          sub << p[(d + 1)..].to_s if d && p[0, d].to_s == a.name
        end
        rusp_preload(g.found, sub) unless sub.empty? || g.found.empty?
        hi += 1
      end
      rest = [""]
      rest.clear
      rel.includes_list.each do |p|
        d = p.index(".")
        h = d ? p[0, d].to_s : p
        rest << p unless heads.any? { |a| a.name == h }
      end
      rusp_preload(out, rest) unless rest.empty? || out.empty?
      out
    end

    # rel.to_a when some of its includes are joined (Relation#join_includes):
    #   SELECT "messages".*, "rusp_j0".* FROM "messages"
    #     LEFT OUTER JOIN "users" "rusp_j0" ON "rusp_j0"."id" = "messages"."user_id" WHERE ... ORDER BY ... LIMIT 40
    # Each row fills the record and, from the columns after it, the
    # associated record (one object per id, shared like preload's), cached
    # on the association; a NULL id caches nil. The other includes, and the
    # paths below a joined one, are preloaded as usual.
    #: (ActiveRecord::Relation, Array[Rusp::Association]) -> Array[Rusp::Record]
    def self.load_joined(rel, heads)
      klass = rel.klass
      info = klass.table_info
      q = klass.quoted_table
      sel = +""
      sel << q << ".*"
      joins = +""
      at = info.columns.size
      hi = 0
      while hi < heads.size
        a = heads[hi]
        t = a.target
        al = DB.quote_name("rusp_j" + hi.to_s)
        sel << ", " << al << ".*"
        joins << " LEFT OUTER JOIN " << t.quoted_table << " " << al << " ON " << al << "." << DB.quote_name(a.primary_key) <<
          " = " << q << "." << DB.quote_name(a.foreign_key)
        at += Record.info_of(t).columns.size
        hi += 1
      end
      out = Record.record_list
      segs = Record.join_seg_list
      found = [out]
      found.clear
      DB.query(rel.build_sql(sel, true, true, -1, true, joins), rel.query_binds) do |st|
        raise Error, "includes: the joined query has #{st.column_count} columns, expected #{at}" if st.column_count != at
        segs = st.join_segs
        if segs.empty? || segs[0].busy
          # first run of this statement (or a run inside one: its own segments)
          fresh = Record.join_seg_list
          fresh << JoinSeg.new(nil, info, 0, klass)
          o = info.columns.size
          hi = 0
          while hi < heads.size
            a = heads[hi]
            t = a.target
            ti = Record.info_of(t)
            fresh << JoinSeg.new(a, ti, o, t)
            o += ti.columns.size
            hi += 1
          end
          fresh.each { |g| g.prepare(st) }
          st.join_segs = fresh if segs.empty?
          segs = fresh
        else
          segs.each { |g| g.reset }
        end
        base = segs[0]
        base.busy = true
        begin
          n = segs.size
          while st.step
            rec = klass.rusp_blank(info)
            base.fill(rec, st)
            i = 1
            while i < n
              g = segs[i]
              rec.set_assoc_cache(g.assoc_name, g.read(st))
              i += 1
            end
            out << rec
          end
        ensure
          base.busy = false
        end
        segs.each { |g| found << g.found }
      end
      out.each { |r| r.rusp_after_load } if info.load_hooks(klass)
      rest = [""]
      rest.clear
      i = 1
      while i < segs.size
        g = segs[i]
        f = found[i]
        g.after_load(f)
        sub = [""]
        sub.clear
        rel.includes_list.each do |p|
          d = p.index(".")
          sub << p[(d + 1)..].to_s if d && p[0, d].to_s == g.assoc_name
        end
        rusp_preload(f, sub) unless sub.empty? || f.empty?
        i += 1
      end
      rel.includes_list.each do |p|
        d = p.index(".")
        h = d ? p[0, d].to_s : p
        joined = false
        segs.each { |x| joined = true if x.assoc_name == h }
        rest << p unless joined
      end
      rusp_preload(out, rest) unless rest.empty? || out.empty?
      out
    end

    # The records of `klass` with these ids, in no particular order. Integer
    # ids go to SQLite as one JSON array that json_each walks, joined to the
    # table by primary key: one cached statement whatever the count, and no
    # temporary index for an IN list.
    #: (untyped, Array[untyped]) -> Array[Rusp::Record]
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
      Record.rusp_load_records_of(klass, klass.table_info.by_ids_sql, [json])
    end

    def self.preload_polymorphic(recs, a)
      all = recs.map { |r| r.read_attribute(a.type_column).to_s }.uniq
      found_all = nil
      by_key = {}
      all.each do |type|
        next if type.empty?
        ids = recs.select { |r| r.read_attribute(a.type_column).to_s == type }.map { |r| r.read_attribute(a.foreign_key) }.compact.uniq
        found = Record.scoped_relation(Record.model_class(type)).where(id: ids).to_a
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

    # :through and habtm: one JOIN query that also returns the owner's id
    # with each target row.
    def self.preload_joined(recs, a)
      t = a.target
      owner_ids = recs.map { |r| r.id }
      hops = through_hops(a, recs[0].class)
      owner_col = hops[0].from.quoted_table + ".\"id\""
      rel = Record.scoped_relation(t)
      reverse_joins(hops).each { |j| rel = rel.joins(j) }
      rel = rel.rusp_rcall(a.scope_fn, nil) unless a.scope_fn.empty?
      rel = rel.where(owner_col + " IN (" + owner_ids.map { "?" }.join(", ") + ")", *owner_ids)
               .select(t.quoted_table + ".*", owner_col + " AS __rusp_owner")
      rel = rel.order(Rusp.sql(t.quoted_table + ".\"id\" ASC")) if rel.order_sql.empty?
      children = rel.to_a
      owners = children.map { |c| c.take_extra("__rusp_owner") }
      assign_preloaded(recs, a, children, owners)
    end

    def self.assign_preloaded(recs, a, children, owner_keys)
      groups = {}
      recs.each { |r| groups[r.owner_key(a)] = children.first(0) }
      i = 0
      while i < children.size
        g = groups[owner_keys[i]]
        g << children[i] if g
        i += 1
      end
      inv = Record.inverse_name(a)
      recs.each do |r|
        list = groups[r.owner_key(a)]
        list.each { |c| c.set_assoc_cache(inv, r) } unless inv.empty?
        if a.kind == "has_one" || a.kind == "has_one_through"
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
          if a.kind == "has_one" || a.kind == "has_one_through"
            child = singular_reader(a)
            child.destroy if child
          elsif a.kind == "has_many_through"
            Record.association_delete_all(a, self, collection_relation(a))
          else
            Record.collection_scope(a, self).to_a.each(&:destroy)
          end
        when "delete_all", "delete"
          sc = Record.collection_scope(a, self)
          plain = Relation.new(a.target)
          plain.replace_wheres(sc.wheres.dup, sc.binds.dup)
          plain.delete_all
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
            one = a.kind == "has_one" || a.kind == "has_one_through"
            rec_name = one ? Record.humanize(a.name).downcase : Record.humanize(a.name).downcase
            errors.add(:base, one ? :"restrict_dependent_destroy.has_one" : :"restrict_dependent_destroy.has_many", record: rec_name)
            return false
          end
        when "restrict_with_exception"
          raise DeleteRestrictionError, "Cannot delete record because of dependent #{a.name}" if Record.collection_scope(a, self).exists?
        end
      end
      true
    end

    def after_write_associations(creating)
      rusp_save_children unless pending_names_or_nil.nil? && @assoc1_name.nil?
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
        if a.dependent == "destroy" || a.dependent == "delete"
          p = singular_reader(a)
          unless p.nil?
            a.dependent == "destroy" ? p.destroy : p.delete
          end
        end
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

    # The parent's updated_at (and touch: :column) moves; its after_touch
    # callbacks run when it has any.
    def touch_parent(a, type, fk)
      return if fk.nil?
      t = a.polymorphic ? (type.nil? ? nil : Record.model_class(type.to_s)) : a.target
      return if t.nil?
      cols = [""]
      cols.clear
      cols << "updated_at" if t.table_info.updated_at
      cols << a.touch_column unless a.touch_column.empty?
      return if cols.empty?
      now = Record.now(t.table_info.usec_stamps?)
      DB.execute("UPDATE " + t.quoted_table + " SET " + cols.map { |c| DB.quote_name(c) + " = ?" }.join(", ") + " WHERE " + t.quoted_table + ".\"id\" = ?",
                 cols.map { now } + [fk])
      if Record.callbacks?(t, "after_touch") || Record.associations_of(t).any? { |x| x.kind == "belongs_to" && x.touch }
        p = Relation.new(t).where(id: fk).take_record
        unless p.nil?
          p.touch_parents
          p.run_callbacks("after_touch", "touch")
        end
      end
      if association_cached?(a.name)
        p = Record.as_record(assoc_cached_value(a.name))
        cols.each { |c| p.set_loaded_value(c, now) } unless p.nil?
      end
    end

    # Post.reset_counters(post.id, :comments): recounts from the table.
    def self.reset_counters(id, *names, touch: nil)
      names.each do |n|
        a = association_for!(self, n.to_s)
        t = a.target
        back = associations_of(t).find { |x| x.kind == "belongs_to" && !x.counter_cache.empty? && x.foreign_key == a.foreign_key }
        col = back.nil? ? n.to_s + "_count" : back.counter_cache
        rel = t.unscoped.where(a.foreign_key => id)
        rel = rel.where(a.type_column => name.to_s) unless a.as.empty?
        DB.execute("UPDATE " + quoted_table + " SET " + DB.quote_name(col) + " = ? WHERE " + quoted_table + ".\"id\" = ?", [rel.count, id])
      end
      nil
    end

    # as_json(include: [:author, :tags])
    # include: :author / [:author, :tags] / { author: { only: [:name] } }
    def include_json(h, include)
      JsonPlan.includes_of(include).each do |inc|
        a = Record.association_for!(self.class, inc.name)
        if a.collection?
          h[a.name] = rusp_collection(a.name).to_a.map { |r| r.as_json(only: inc.only, except: inc.except, include: inc.nested) }
        else
          v = singular_reader(a)
          h[a.name] = v.nil? ? nil : v.as_json(only: inc.only, except: inc.except, include: inc.nested)
        end
      end
      h
    end
  end
end
