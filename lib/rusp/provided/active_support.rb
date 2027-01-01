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
#   blank?/present?/presence, Array and Hash#compact_blank (Rusp's core extensions)
#   String#underscore, #camelize, #demodulize, #constantize, #safe_constantize, ...
#
# Not here yet, because Spinel does not compile them in a whole program:
# Module#delegate, mattr_accessor, cattr_accessor and class_attribute (a
# define_method of a name a class body passes, from a method of Module),
# Object#try (a send of a computed name in a method of Object, whose mere
# presence keeps a concern's `included` block from being expanded), and the
# Array, Hash and Object extensions (methods added to every Array and Hash
# change the types Spinel infers for the framework's own Arrays).
# A gem that calls one is refused at its line, by Spinel.
#
# Hooks: `ActiveSupport.on_load(:action_controller) { ... }` keeps the block
# and Rusp runs it once the app is loaded (Rails.rusp_boot, called by the
# generated program after config/initializers), with the class the name
# stands for as self (instance_exec: a class_eval of a kept Proc is refused
# by Spinel in a program whose blocks define methods, as concerns' do). A
# hook's block that mixes a module into the class (`include M`) is refused
# by Spinel: the class graph is fixed when the program is compiled.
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

  # Runs the blocks kept for `name` with `base` as self.
  def self.run_load_hooks(name, base = Object)
    list = LOAD_HOOKS[name]
    return nil if list.nil?
    list.each { |hook| base.instance_exec(&hook) }
    nil
  end

  # ---- CurrentAttributes -----------------------------------------------------------

  # Per-request attributes of a gem's `class Current < ActiveSupport::CurrentAttributes`:
  # rusp build turns each `attribute :a, :b` line into the readers and
  # writers, on the instance and on the class (cli/lowering.rb), and the
  # request path resets every such class as a request begins.
  class CurrentAttributes
    def self.instance
      i = @rusp_instance
      return i unless i.nil?
      i = new
      @rusp_instance = i
      i
    end

    def self.reset
      @rusp_instance = nil
      nil
    end

    def self.resets(&block)
      nil
    end

    def self.before_reset(&block)
      nil
    end

    def self.set(**attrs)
      yield
    end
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

  # Settings read and written by method (config.x.foo = 1), over a Hash
  # it holds (not a Hash subclass: a subclass's [] would make every Hash
  # read in the program a dynamic call). The methods are the names the app
  # and its gems use, which the build generates (cli/lowering.rb,
  # lower_options_code): no method_missing, which would be a candidate of
  # every send Spinel cannot type.
  class OrderedOptions
    def initialize
      @h = {}
    end

    def [](key)
      @h[key.to_s]
    end

    def []=(key, value)
      @h[key.to_s] = value
    end

    def key?(key)
      @h.key?(key.to_s)
    end

    def each(&block)
      @h.each(&block)
    end

    def to_h
      @h.dup
    end

    def respond_to?(name, include_private = false)
      true
    end
  end

  class InheritableOptions < OrderedOptions
    def initialize(parent = nil)
      super()
      parent.each { |k, v| self[k] = v } unless parent.nil?
    end
  end

  # ---- Notifications ---------------------------------------------------------------

  # instrument / subscribe between gems, and the framework's own events:
  # a subscriber also hears what Rusp publishes under Rails' names
  # (process_action.action_controller, sql.active_record,
  # render_template.action_view, ... -- lib/rusp/support/request_log.rb),
  # with the payload keyed by Symbols as Rails passes it. A block of one
  # parameter gets an Event (name, payload, duration, time, end); else
  # (name, started, finished, id, payload).
  module Notifications
    SUBSCRIBERS = [] #: Array[Array[untyped]]

    class Event
      attr_reader :name, :payload, :time, :end, :transaction_id

      def initialize(name, start, ending, transaction_id, payload)
        @name = name
        @time = start
        @end = ending
        @transaction_id = transaction_id
        @payload = payload
      end

      # Milliseconds.
      def duration
        (@end.to_f - @time.to_f) * 1000.0
      end

      def gc_time
        p = @payload[:gc_runtime]
        p.nil? ? 0.0 : p.to_f
      end

      def allocations
        0
      end
    end

    def self.instrument(name, payload = {})
      started = Time.now
      result = block_given? ? yield(payload) : nil
      finished = Time.now
      SUBSCRIBERS.each do |s|
        pat = s[0]
        hit = pat.nil? || (pat.is_a?(Regexp) ? pat.match?(name.to_s) : pat.to_s == name.to_s)
        Notifications.deliver(s[1], name.to_s, started, finished, payload) if hit
      end
      result
    end

    def self.deliver(cb, name, started, finished, payload)
      if cb.respond_to?(:arity) && cb.arity == 1
        cb.call(Event.new(name, started, finished, "", payload))
      else
        cb.call(name, started, finished, "", payload)
      end
    end

    def self.subscribe(pattern = nil, callback = nil, &block)
      s = [pattern, block || callback]
      SUBSCRIBERS << s
      $rusp_rl_as_events = true # (the framework publishes its events from now on)
      Rusp::RequestLog.refresh_flags
      s
    end

    def self.monotonic_subscribe(pattern = nil, callback = nil, &block)
      subscribe(pattern, callback, &block)
    end

    def self.unsubscribe(subscriber)
      SUBSCRIBERS.delete(subscriber)
      $rusp_rl_as_events = !SUBSCRIBERS.empty?
      Rusp::RequestLog.refresh_flags
      nil
    end

    #: (String) -> bool
    def self.rusp_listening?(name)
      SUBSCRIBERS.any? { |s| Notifications.rusp_matches?(s[0], name) }
    end

    def self.rusp_matches?(pat, name)
      pat.nil? || (pat.is_a?(Regexp) ? pat.match?(name) : pat.to_s == name)
    end

    # A framework event (d: microseconds) to the subscribers whose pattern
    # matches it.
    def self.rusp_publish(name, payload, d)
      finished = Time.now
      started = Time.at(finished.to_f - d / 1_000_000.0)
      sym = Notifications.symbol_payload(payload)
      SUBSCRIBERS.each do |s|
        Notifications.deliver(s[1], name, started, finished, sym) if Notifications.rusp_matches?(s[0], name)
      end
      nil
    end

    # The keys of the framework's event payloads, as the Symbols Rails
    # uses (a fixed table: no String#to_sym at run time).
    PAYLOAD_KEYS = { "controller" => :controller, "action" => :action, "params" => :params, "format" => :format,
                     "method" => :method, "path" => :path, "status" => :status, "view_runtime" => :view_runtime,
                     "db_runtime" => :db_runtime, "gc_runtime" => :gc_runtime, "queries_count" => :queries_count,
                     "cached_queries_count" => :cached_queries_count, "location" => :location, "sql" => :sql,
                     "name" => :name, "cached" => :cached, "binds" => :binds, "identifier" => :identifier,
                     "layout" => :layout, "count" => :count, "cache_hits" => :cache_hits, "job" => :job,
                     "job_id" => :job_id, "queue" => :queue, "exception" => :exception, "subject" => :subject,
                     "duration_ms" => :duration_ms }

    def self.symbol_payload(h)
      out = {}
      h.each do |k, v|
        sym = PAYLOAD_KEYS[k.to_s]
        out[sym] = v unless sym.nil?
      end
      out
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
      Rusp::Inflect.pluralize(word.to_s)
    end

    def self.singularize(word)
      Rusp::Inflect.singularize(word.to_s)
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
end


# ---- core extensions gems call ----------------------------------------------------

class Module
  def module_parent_name
    ActiveSupport::Inflector.deconstantize(name.to_s)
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

# The framework's instrumentation events (lib/rusp/support/request_log.rb)
# reach the subscribers above.
module Rusp
  module RequestLog
    def self.notifications_listening?(name)
      ActiveSupport::Notifications.rusp_listening?(name)
    end

    def self.notifications_publish(name, payload, d)
      ActiveSupport::Notifications.rusp_publish(name, payload, d)
    end
  end
end
