# Model callbacks around validation, save, create, update and destroy.
#
#   before_validation :normalize, on: :create
#   before_save :slugify, if: :title_changed?
#   before_save { self.slug = title.downcase }             # a block (rusp build makes it a method)
#   around_save :timed                                     # def timed; ...; yield; ...; end
#   after_commit :notify, on: [:create, :update]
#   after_save_commit :reindex                             # after_commit on: [:create, :update]
#   after_initialize :defaults                             # new records and records read from the database
#   after_find :remember
#   before_destroy :check, prepend: true                   # runs before the callbacks declared earlier
#
# `throw :abort` in a before_* callback halts the save or destroy. Each
# callback is a method name (Strings: no Symbol is made from a String);
# the dispatch `rusp_call(name)` is generated per model by `rusp build`.
module Rusp
  # A method `rusp build` generated from a block or lambda in a model
  # (before_save { ... }, if: -> { ... }, has_many :x, -> { ... }): its name.
  class FnRef
    attr_reader :name
    def initialize(name)
      @name = name
    end

  end

  class RecordCallback
    attr_reader :owner, :kind, :name, :ifs, :unlesses, :on, :prepend

    def initialize(owner, kind, name, prepend)
      @owner = owner
      @kind = kind
      @name = name
      @prepend = prepend
      @ifs = [""]
      @ifs.clear
      @unlesses = [""]
      @unlesses.clear
      @on = [""]
      @on.clear
    end

    # Its on:/if:/unless: hold (context: "create", "update", "destroy", or a
    # validation context).
    def applies?(rec, context)
      return false if !@on.empty? && !@on.include?(context)
      @ifs.each { |c| return false unless rec.rusp_condition(c) }
      @unlesses.each { |c| return false if rec.rusp_condition(c) }
      true
    end
  end

  CALLBACKS = [RecordCallback.new("", "", "", false)]
  CALLBACKS.clear
  NO_CALLBACKS = [RecordCallback.new("", "", "", false)]
  NO_CALLBACKS.clear
  CALLBACK_CACHE = { "" => NO_CALLBACKS }
  CALLBACK_CACHE.clear
  # model name -> it has no callbacks (Record.no_callbacks?)
  NO_CALLBACK_MODELS = { "" => true }
  NO_CALLBACK_MODELS.delete("")

  class Record
    # A callback/condition given as a Symbol, a String or a FnRef -> its method name.
    def self.fn_name(x)
      x.is_a?(FnRef) ? x.name : x.to_s
    end

    CALLBACK_KINDS = %w[before_validation after_validation before_save around_save after_save before_create
                        around_create after_create before_update around_update after_update before_destroy
                        around_destroy after_destroy after_commit after_rollback after_initialize after_find after_touch]

    # Registers callbacks of `kind` for this model (the names, or the
    # FnRef rusp build made from a block).
    def self.rusp_add_callback(kind, names, opts, blk, on_default = nil)
      raise Error, "#{name}.#{kind} with a block needs `rusp build` (it turns the block into a method)" if blk
      pre = opts[:prepend] ? true : false
      names.each do |m|
        cb = RecordCallback.new(name.to_s, kind, Record.fn_name(m), pre)
        opts.each do |k, v|
          case k.to_s
          when "if" then Record.names_of(v).each { |x| cb.ifs << x }
          when "unless" then Record.names_of(v).each { |x| cb.unlesses << x }
          when "on" then Record.names_of(v).each { |x| cb.on << x }
          end
        end
        on_default.each { |x| cb.on << x } if on_default && cb.on.empty?
        CALLBACKS << cb
      end
      CALLBACK_CACHE.clear
      LOAD_HOOKS.clear
      nil
    end

    def self.before_validation(*m, **o, &b); rusp_add_callback("before_validation", m, o, b); end
    def self.after_validation(*m, **o, &b);  rusp_add_callback("after_validation", m, o, b); end
    def self.before_save(*m, **o, &b);       rusp_add_callback("before_save", m, o, b); end
    def self.around_save(*m, **o, &b);       rusp_add_callback("around_save", m, o, b); end
    def self.after_save(*m, **o, &b);        rusp_add_callback("after_save", m, o, b); end
    def self.before_create(*m, **o, &b);     rusp_add_callback("before_create", m, o, b); end
    def self.around_create(*m, **o, &b);     rusp_add_callback("around_create", m, o, b); end
    def self.after_create(*m, **o, &b);      rusp_add_callback("after_create", m, o, b); end
    def self.before_update(*m, **o, &b);     rusp_add_callback("before_update", m, o, b); end
    def self.around_update(*m, **o, &b);     rusp_add_callback("around_update", m, o, b); end
    def self.after_update(*m, **o, &b);      rusp_add_callback("after_update", m, o, b); end
    def self.before_destroy(*m, **o, &b);    rusp_add_callback("before_destroy", m, o, b); end
    def self.around_destroy(*m, **o, &b);    rusp_add_callback("around_destroy", m, o, b); end
    def self.after_destroy(*m, **o, &b);     rusp_add_callback("after_destroy", m, o, b); end
    def self.after_touch(*m, **o, &b);       rusp_add_callback("after_touch", m, o, b); end
    def self.after_initialize(*m, **o, &b);  rusp_add_callback("after_initialize", m, o, b); end
    def self.after_find(*m, **o, &b);        rusp_add_callback("after_find", m, o, b); end
    # Run after the outermost transaction commits (never on rollback).
    def self.after_commit(*m, **o, &b);         rusp_add_callback("after_commit", m, o, b); end
    def self.after_create_commit(*m, **o, &b);  rusp_add_callback("after_commit", m, o, b, ["create"]); end
    def self.after_update_commit(*m, **o, &b);  rusp_add_callback("after_commit", m, o, b, ["update"]); end
    def self.after_destroy_commit(*m, **o, &b); rusp_add_callback("after_commit", m, o, b, ["destroy"]); end
    def self.after_save_commit(*m, **o, &b);    rusp_add_callback("after_commit", m, o, b, ["create", "update"]); end
    def self.after_rollback(*m, **o, &b);       rusp_add_callback("after_rollback", m, o, b); end

    # skip_callback :save, :before, :name
    def self.skip_callback(kind, timing, *names, **_o)
      k = timing.to_s + "_" + kind.to_s
      ns = names.map(&:to_s)
      chain = Record.chain(self)
      keep = CALLBACKS.reject { |c| c.kind == k && ns.include?(c.name) && chain.include?(c.owner) }
      CALLBACKS.clear
      keep.each { |c| CALLBACKS << c }
      CALLBACK_CACHE.clear
      nil
    end

    # The callbacks of `kind` for a class, parents' first, prepend: true
    # ones ahead of the rest (computed once per class and kind).
    #: (untyped, String) -> Array[Rusp::RecordCallback]
    def self.callbacks_for(klass, kind)
      return NO_CALLBACKS if CALLBACKS.empty?
      key = klass.name.to_s + "|" + kind
      c = CALLBACK_CACHE[key]
      return c if c
      chain = Record.chain(klass)
      pre = NO_CALLBACKS.dup
      rest = NO_CALLBACKS.dup
      CALLBACKS.each do |cb|
        next unless cb.kind == kind && chain.include?(cb.owner)
        if cb.prepend
          pre.unshift(cb)
        else
          rest << cb
        end
      end
      list = pre + rest
      CALLBACK_CACHE[key] = list
      list
    end

    # No callback of any kind on this model or its ancestors (worked out
    # once per model: callbacks are all declared when the classes load).
    def self.no_callbacks?(klass)
      return true if CALLBACKS.empty?
      k = klass.name.to_s
      v = NO_CALLBACK_MODELS[k]
      return v unless v.nil?
      chain = Record.chain(klass)
      none = true
      CALLBACKS.each { |cb| none = false if chain.include?(cb.owner) }
      NO_CALLBACK_MODELS[k] = none
      none
    end

    def self.callbacks?(klass, kind)
      !callbacks_for(klass, kind).empty?
    end

    # Runs the callbacks of one kind (context: create/update/destroy or a
    # validation context, for on:).
    def run_callbacks(kind, context = "")
      list = Record.callbacks_for(self.class, kind)
      return true if list.empty?
      ctx = context.empty? ? (kind.end_with?("destroy") ? "destroy" : (new_record? ? "create" : "update")) : context
      list.each do |cb|
        rusp_call(cb.name) if cb.applies?(self, ctx)
      end
      true
    end

    # before_<kind> (halting on throw :abort), around_<kind> wrapping the
    # block, after_<kind>. Answers false when halted.
    def rusp_callback_chain(kind, context, &blk)
      # (a model with no callbacks at all: only the block)
      return blk.call ? true : false if Record.no_callbacks?(self.class)
      halted = true
      catch(:abort) do
        run_callbacks("before_" + kind, context)
        halted = false
      end
      return false if halted
      arounds = Record.callbacks_for(self.class, "around_" + kind)
      ok = false
      if arounds.empty?
        ok = blk.call
      else
        live = arounds.select { |cb| cb.applies?(self, context) }
        ok = rusp_around_chain(live, 0, &blk)
      end
      return false unless ok
      run_callbacks("after_" + kind, context)
      true
    end

    def rusp_around_chain(list, i, &inner)
      return inner.call if i >= list.size
      ran = false
      rusp_around(list[i].name) { ran = rusp_around_chain(list, i + 1, &inner) }
      ran
    end

    # Generated per model by `rusp build`: `case name when "x" then x end`
    # over the model's callback, validation and condition methods (and the
    # methods it made from blocks). Answers the method's value.
    def rusp_call(name)
      raise Error, "#{self.class.name}: no method #{name} for a callback or condition (callbacks need `rusp build`)"
    end

    # The same with arguments (validates_each blocks, reject_if: procs).
    def rusp_call1(name, a)
      raise Error, "#{self.class.name}: no method #{name}(a) (needs `rusp build`)"
    end

    def rusp_call2(name, a, b)
      raise Error, "#{self.class.name}: no method #{name}(a, b) (needs `rusp build`)"
    end

    # around_* callbacks: `case name when "x" then x { blk.call } end` (generated).
    def rusp_around(name, &blk)
      raise Error, "#{self.class.name}: no around callback #{name} (needs `rusp build`)"
    end

    # Older name of rusp_call (framework models that declare callbacks write it).
    def rusp_run_callback(name)
      rusp_call(name)
    end

    # Does this record's class declare after_commit callbacks? (Group commit
    # commits a batch at once when one joins it: DB.after_commit.)
    def rusp_commit_callbacks?
      !Record.callbacks_for(self.class, "after_commit").empty?
    end

    def run_commit_callbacks(kind)
      run_callbacks("after_commit", kind)
    end

    def run_rollback_callbacks(kind)
      run_callbacks("after_rollback", kind)
    end
  end
end
