# The ActiveSupport API that third-party gems call, provided by Rusp.
#
# A gem whose gemspec depends on activesupport (or railties, actionpack,
# ...) resolves against Rusp instead (cli/gems.rb, GEMS_RUSP_PROVIDED), and
# its `require "active_support"` / `require "active_support/..."` load this
# file (lib/rusp/provided is a feature root of such a build; any other
# active_support/* feature a gem requires is a generated one-line file that
# requires this one). An app whose gems need none of it never loads it.
#
# What is here, by what gems use:
#
#   ActiveSupport::Concern            included do / class_methods do / ClassMethods
#   ActiveSupport.on_load(:name)      hooks run at boot, after the app's initializers
#   ActiveSupport::Deprecation        warn to the log
#   ActiveSupport::OrderedOptions     a Hash read and written by method
#   ActiveSupport::Notifications      instrument / subscribe
#   ActiveSupport::SecurityUtils      secure_compare
#   ActiveSupport::Inflector          underscore, camelize, demodulize, constantize, ...
#   ActiveSupport::JSON               encode / decode
#   Module#delegate, mattr_accessor, cattr_accessor, class_attribute
#   Object#try, #in?, #presence, blank?/present? (Rusp's core extensions)
#   String#underscore, #camelize, #demodulize, #constantize, #safe_constantize, ...
#   Array#extract_options!, Hash#symbolize_keys, #stringify_keys, #deep_merge, ...
#
# Hooks: `ActiveSupport.on_load(:action_controller) { ... }` keeps the block
# and Rusp runs it once the app is loaded (Rails.rusp_boot, called by the
# generated program after config/initializers), on the class the name stands
# for, as a block run in the class's body. A mixin a hook's block makes
# (`include M`, `ActionController::Base.include M`) is placed by `rusp build`
# where the class is defined, ahead of the run (cli/gems.rb,
# gems_hook_mixins): the class graph is fixed when the program is compiled.
require_relative "../support/core_ext"

module ActiveSupport
  VERSION = "8.1.0"

  def self.version
    VERSION
  end

  # ---- Concern -------------------------------------------------------------------

  # The concern shape: dependencies of a concern included into another are
  # mixed in where the outer one is included, ClassMethods extends the
  # including class, and the block given to `included` runs in its body.
  module Concern
    class MultipleIncludedBlocks < StandardError
      def initialize
        super("Cannot define multiple 'included' blocks for a Concern")
      end
    end

    def self.extended(base)
      base.instance_variable_set(:@_dependencies, [])
    end

    def append_features(base)
      if base.instance_variable_defined?(:@_dependencies)
        base.instance_variable_get(:@_dependencies) << self
        false
      else
        return false if base < self
        @_dependencies.each { |dep| base.include(dep) }
        super
        base.extend const_get(:ClassMethods) if const_defined?(:ClassMethods)
        base.class_eval(&@_included_block) if instance_variable_defined?(:@_included_block)
      end
    end

    def included(base = nil, &block)
      if base.nil?
        @_included_block = block
      else
        super
      end
    end

    def class_methods(&class_methods_module_definition)
      mod = const_defined?(:ClassMethods, false) ? const_get(:ClassMethods) : const_set(:ClassMethods, Module.new)
      mod.module_eval(&class_methods_module_definition)
    end
  end

  # ---- load hooks ----------------------------------------------------------------

  LOAD_HOOKS = {} #: Hash[Symbol, Array[Proc]]

  # Keeps the block for `name`; Rails.rusp_boot runs it (run_load_hooks).
  def self.on_load(name, options = {}, &block)
    list = LOAD_HOOKS[name]
    if list.nil?
      list = []
      LOAD_HOOKS[name] = list
    end
    list << block
    nil
  end

  # Runs the blocks kept for `name` in the body of `base`.
  def self.run_load_hooks(name, base = Object)
    list = LOAD_HOOKS[name]
    return nil if list.nil?
    list.each { |hook| base.class_eval(&hook) }
    nil
  end

  # ---- Deprecation ---------------------------------------------------------------

  class Deprecation
    attr_accessor :silenced, :behavior, :deprecation_horizon, :gem_name

    def initialize(deprecation_horizon = "", gem_name = "")
      @deprecation_horizon = deprecation_horizon.to_s
      @gem_name = gem_name.to_s
      @silenced = false
      @behavior = :log
    end

    def warn(message = nil, callstack = nil)
      return nil if @silenced
      Rusp.logger.warn("DEPRECATION WARNING: #{message}#{@gem_name.empty? ? "" : " (#{@gem_name})"}")
      nil
    end

    def silence
      was = @silenced
      @silenced = true
      begin
        yield
      ensure
        @silenced = was
      end
    end

    def self.warn(message = nil, callstack = nil)
      Rusp.logger.warn("DEPRECATION WARNING: #{message}")
      nil
    end
  end

  # ---- OrderedOptions ------------------------------------------------------------

  # A Hash whose keys read and write as methods (config.x.foo = 1).
  class OrderedOptions < Hash
    def [](key)
      super(key.to_sym)
    end

    def []=(key, value)
      super(key.to_sym, value)
    end

    def method_missing(name, *args)
      n = name.to_s
      if n.end_with?("=")
        self[n.chomp("=")] = args[0]
      elsif n.end_with?("!")
        v = self[n.chomp("!")]
        raise KeyError, ":#{n.chomp("!")} is blank" if v.nil?
        v
      else
        self[n]
      end
    end

    def respond_to_missing?(name, include_private = false)
      true
    end
  end

  class InheritableOptions < OrderedOptions
    def initialize(parent = nil)
      super()
      parent.each { |k, v| self[k] = v } if parent.is_a?(Hash)
    end
  end

  # ---- Notifications ---------------------------------------------------------------

  module Notifications
    SUBSCRIBERS = [] #: Array[Array[untyped]]

    def self.instrument(name, payload = {})
      started = Time.now
      result = block_given? ? yield(payload) : nil
      finished = Time.now
      SUBSCRIBERS.each do |s|
        pat = s[0]
        hit = pat.is_a?(Regexp) ? pat.match?(name.to_s) : pat.to_s == name.to_s
        s[1].call(name.to_s, started, finished, "", payload) if hit
      end
      result
    end

    def self.subscribe(pattern = nil, callback = nil, &block)
      s = [pattern, block || callback]
      SUBSCRIBERS << s
      s
    end

    def self.monotonic_subscribe(pattern = nil, callback = nil, &block)
      subscribe(pattern, callback, &block)
    end

    def self.unsubscribe(subscriber)
      SUBSCRIBERS.delete(subscriber)
      nil
    end
  end

  # ---- SecurityUtils ---------------------------------------------------------------

  module SecurityUtils
    def self.secure_compare(a, b)
      Rusp.secure_compare(a.to_s, b.to_s)
    end

    def self.fixed_length_secure_compare(a, b)
      Rusp.secure_compare(a.to_s, b.to_s)
    end
  end

  # ---- Inflector -------------------------------------------------------------------

  module Inflector
    def self.underscore(word)
      s = word.to_s.gsub("::", "/")
      s = s.gsub(/([A-Z\d]+)([A-Z][a-z])/, '\1_\2')
      s = s.gsub(/([a-z\d])([A-Z])/, '\1_\2')
      s.tr("-", "_").downcase
    end

    def self.camelize(term, uppercase_first_letter = true)
      s = term.to_s.split("/").map { |seg| seg.split("_").map { |w| w.empty? ? w : w[0].upcase + w[1..].to_s }.join }.join("::")
      uppercase_first_letter || s.empty? ? s : s[0].downcase + s[1..].to_s
    end

    def self.demodulize(path)
      s = path.to_s
      i = s.rindex("::")
      i ? s[(i + 2)..].to_s : s
    end

    def self.deconstantize(path)
      s = path.to_s
      i = s.rindex("::")
      i ? s[0, i].to_s : ""
    end

    def self.humanize(word)
      s = word.to_s.delete_suffix("_id").tr("_", " ")
      s.empty? ? s : s[0].upcase + s[1..].to_s
    end

    def self.titleize(word)
      underscore(word).tr("_", " ").split(" ").map { |w| w[0].upcase + w[1..].to_s }.join(" ")
    end

    def self.dasherize(word)
      word.to_s.tr("_", "-")
    end

    def self.parameterize(string, separator: "-")
      string.to_s.downcase.gsub(/[^a-z0-9\-_]+/, separator).gsub(/#{Regexp.escape(separator)}{2,}/, separator).delete_prefix(separator).delete_suffix(separator)
    end

    def self.pluralize(word)
      Rusp::Router.pluralize(word.to_s)
    end

    def self.singularize(word)
      Rusp::Router.singularize(word.to_s)
    end

    def self.tableize(class_name)
      pluralize(underscore(class_name))
    end

    def self.classify(table_name)
      camelize(singularize(table_name.to_s.sub(/.*\./, "")))
    end

    def self.foreign_key(class_name, separate_class_name_and_id_with_underscore = true)
      underscore(demodulize(class_name)) + (separate_class_name_and_id_with_underscore ? "_id" : "id")
    end

    def self.constantize(camel_cased_word)
      Object.const_get(camel_cased_word.to_s.delete_prefix("::"))
    end

    def self.safe_constantize(camel_cased_word)
      constantize(camel_cased_word)
    rescue NameError
      nil
    end
  end

  # ---- JSON ----------------------------------------------------------------------

  module JSON
    def self.encode(value, options = nil)
      Rusp::JSON.generate(value)
    end

    def self.decode(json)
      Rusp::JSON.parse(json.to_s)
    end
  end

  # HashWithIndifferentAccess: string keys, read and written with either.
  class HashWithIndifferentAccess < Hash
    def initialize(constructor = nil)
      super()
      constructor.each { |k, v| self[k] = v } if constructor.is_a?(Hash)
    end

    def [](key)
      super(key.is_a?(Symbol) ? key.to_s : key)
    end

    def []=(key, value)
      super(key.is_a?(Symbol) ? key.to_s : key, value)
    end

    def key?(key)
      super(key.is_a?(Symbol) ? key.to_s : key)
    end

    def fetch(key, *rest)
      super(key.is_a?(Symbol) ? key.to_s : key, *rest)
    end

    def delete(key)
      super(key.is_a?(Symbol) ? key.to_s : key)
    end

    def with_indifferent_access
      self
    end
  end
end

HashWithIndifferentAccess = ActiveSupport::HashWithIndifferentAccess

# ---- core extensions gems call ----------------------------------------------------

class Module
  # delegate :name, :email, to: :user (allow_nil: true answers nil for a
  # nil target). The method keeps its own name: `prefix:` is not supported
  # (a computed method name is not compiled).
  def delegate(*methods, to: nil, prefix: nil, allow_nil: nil, private: nil)
    raise NotImplementedError, "delegate prefix: is not supported" if prefix
    target = to.to_s
    methods.each do |m|
      define_method(m) do |*args, **kw, &blk|
        recv = target.start_with?("@") ? instance_variable_get(target) : __send__(target)
        recv.nil? && allow_nil ? nil : recv.public_send(m, *args, **kw, &blk)
      end
    end
    methods
  end

  def delegate_missing_to(target, allow_nil: nil)
    nil
  end

  def mattr_reader(*syms, default: nil)
    syms.each do |s|
      class_variable_set("@@#{s}", default) unless class_variable_defined?("@@#{s}")
      define_singleton_method(s) { class_variable_get("@@#{s}") }
      define_method(s) { self.class.class_variable_get("@@#{s}") }
    end
  end

  def mattr_writer(*syms, default: nil)
    syms.each do |s|
      class_variable_set("@@#{s}", default) unless class_variable_defined?("@@#{s}")
      define_singleton_method("#{s}=") { |v| class_variable_set("@@#{s}", v) }
    end
  end

  def mattr_accessor(*syms, default: nil)
    mattr_reader(*syms, default: default)
    mattr_writer(*syms, default: default)
  end

  def cattr_reader(*syms, default: nil)
    mattr_reader(*syms, default: default)
  end

  def cattr_writer(*syms, default: nil)
    mattr_writer(*syms, default: default)
  end

  def cattr_accessor(*syms, default: nil)
    mattr_accessor(*syms, default: default)
  end

  def module_parent_name
    ActiveSupport::Inflector.deconstantize(name.to_s)
  end
end

class Class
  # class_attribute :settings, default: {} -- a class-level value a
  # subclass inherits until it assigns its own.
  def class_attribute(*attrs, instance_accessor: true, instance_reader: instance_accessor, instance_writer: instance_accessor, instance_predicate: true, default: nil)
    attrs.each do |a|
      ivar = "@#{a}"
      instance_variable_set(ivar, default)
      define_singleton_method(a) do
        k = self
        while k && !k.instance_variable_defined?(ivar)
          k = k.superclass
        end
        k ? k.instance_variable_get(ivar) : nil
      end
      define_singleton_method("#{a}=") { |v| instance_variable_set(ivar, v) }
      define_singleton_method("#{a}?") { !!public_send(a) } if instance_predicate
      define_method(a) { self.class.public_send(a) } if instance_reader
      define_method("#{a}?") { !!self.class.public_send(a) } if instance_reader && instance_predicate
    end
  end
end

class Object
  def try(*args, **kw, &block)
    if args.empty? && block
      block.arity == 0 ? instance_eval(&block) : yield(self)
    elsif !args.empty? && respond_to?(args[0])
      public_send(*args, **kw, &block)
    end
  end

  def try!(*args, **kw, &block)
    if args.empty? && block
      block.arity == 0 ? instance_eval(&block) : yield(self)
    else
      public_send(*args, **kw, &block)
    end
  end

  def in?(another_object)
    another_object.include?(self)
  end

  def presence_in(another_object)
    in?(another_object) ? self : nil
  end

  def to_param
    to_s
  end

  def to_query(key)
    "#{Rusp.url_encode(key.to_s)}=#{Rusp.url_encode(to_param.to_s)}"
  end

  def deep_dup
    duplicable? ? dup : self
  end

  def duplicable?
    true
  end

  def instance_values
    h = {}
    instance_variables.each { |v| h[v.to_s.delete_prefix("@")] = instance_variable_get(v) }
    h
  end
end

class NilClass
  def try(*args, **kw)
    nil
  end

  def try!(*args, **kw)
    nil
  end

  def to_param
    self
  end
end

class String
  def underscore = ActiveSupport::Inflector.underscore(self)
  def camelize(first_letter = :upper) = ActiveSupport::Inflector.camelize(self, first_letter == :upper)
  def camelcase(first_letter = :upper) = camelize(first_letter)
  def demodulize = ActiveSupport::Inflector.demodulize(self)
  def deconstantize = ActiveSupport::Inflector.deconstantize(self)
  def humanize = ActiveSupport::Inflector.humanize(self)
  def titleize = ActiveSupport::Inflector.titleize(self)
  def dasherize = ActiveSupport::Inflector.dasherize(self)
  def parameterize(separator: "-") = ActiveSupport::Inflector.parameterize(self, separator: separator)
  def pluralize(count = nil) = count == 1 ? self : ActiveSupport::Inflector.pluralize(self)
  def singularize = ActiveSupport::Inflector.singularize(self)
  def tableize = ActiveSupport::Inflector.tableize(self)
  def classify = ActiveSupport::Inflector.classify(self)
  def foreign_key = ActiveSupport::Inflector.foreign_key(self)
  def constantize = ActiveSupport::Inflector.constantize(self)
  def safe_constantize = ActiveSupport::Inflector.safe_constantize(self)
  def inquiry = self
  def truncate(truncate_to, omission: "...")
    return dup if length <= truncate_to
    stop = truncate_to - omission.length
    "#{self[0, stop < 0 ? 0 : stop]}#{omission}"
  end
  def html_safe = self
  def html_safe? = false
  def first(limit = 1) = self[0, limit].to_s
  def last(limit = 1) = limit >= length ? self : self[(length - limit)..].to_s
  def to_param = self
end

class Symbol
  def to_param = to_s
end

class Array
  def extract_options!
    last.is_a?(Hash) ? pop : {}
  end

  def to_sentence(words_connector: ", ", two_words_connector: " and ", last_word_connector: ", and ")
    case length
    when 0 then ""
    when 1 then self[0].to_s
    when 2 then "#{self[0]}#{two_words_connector}#{self[1]}"
    else "#{self[0...-1].join(words_connector)}#{last_word_connector}#{self[-1]}"
    end
  end

  def second = self[1]
  def third = self[2]
  def excluding(*elements) = self - elements.flatten
  def including(*elements) = self + elements.flatten
  def in_groups_of(number, fill_with = nil)
    out = []
    each_slice(number) { |s| out << (s.length < number && fill_with != false ? s + [fill_with] * (number - s.length) : s) }
    out
  end
  def to_param = map(&:to_param).join("/")
end

class Hash
  def symbolize_keys = transform_keys { |k| k.respond_to?(:to_sym) ? k.to_sym : k }
  def stringify_keys = transform_keys(&:to_s)
  def symbolize_keys! = replace(symbolize_keys)
  def stringify_keys! = replace(stringify_keys)
  def deep_symbolize_keys = deep_transform_keys { |k| k.respond_to?(:to_sym) ? k.to_sym : k }
  def deep_stringify_keys = deep_transform_keys(&:to_s)

  def deep_transform_keys(&block)
    out = {}
    each { |k, v| out[yield(k)] = v.is_a?(Hash) ? v.deep_transform_keys(&block) : v }
    out
  end

  def deep_merge(other, &block)
    dup.deep_merge!(other, &block)
  end

  def deep_merge!(other, &block)
    other.each do |k, v|
      cur = self[k]
      self[k] = if cur.is_a?(Hash) && v.is_a?(Hash)
                  cur.deep_merge(v, &block)
                elsif block && key?(k)
                  yield(k, cur, v)
                else
                  v
                end
    end
    self
  end

  def reverse_merge(other) = other.merge(self)
  def reverse_merge!(other) = replace(other.merge(self))
  def with_defaults(other) = reverse_merge(other)
  def with_indifferent_access = ActiveSupport::HashWithIndifferentAccess.new(self)
  def assert_valid_keys(*valid_keys)
    valid = valid_keys.flatten
    each_key { |k| raise ArgumentError, "Unknown key: #{k.inspect}. Valid keys are: #{valid.map(&:inspect).join(", ")}" unless valid.include?(k) }
    self
  end
  def extractable_options? = instance_of?(Hash)
  def to_param(namespace = nil) = to_query(namespace)
  def to_query(namespace = nil)
    map { |k, v| v.to_query(namespace ? "#{namespace}[#{k}]" : k.to_s) }.sort.join("&")
  end
  def compact_blank = reject { |_k, v| v.respond_to?(:empty?) ? v.empty? : !v }
end
