# Validations: the error objects (Rusp::Errors, ActiveModel::Errors),
# the validators and their options, and the messages (I18n, with
# built-in English defaults).
#
#   validates :title, presence: true, length: { maximum: 120 }, uniqueness: { scope: :author_id, case_sensitive: false }
#   validates :price, numericality: { greater_than: 0, allow_nil: true }, on: :create, if: :priced?
#   validates :email, format: { with: /@/ }, unless: -> { guest? }
#   validates :ends_on, comparison: { greater_than: :starts_on }
#   validates_each :first, :last do |record, attr, value| ... end
#   validates_with ExpiryValidator, field: :ends_on
#   validates :email, email: true                     # EmailValidator < ActiveModel::EachValidator
#   validate :custom_check, on: :update
#
#   post.errors.add(:title, :too_short, count: 3)
#   post.errors.details        # {title: [{error: :too_short, count: 3}]}
#   post.errors.full_messages  # ["Title is too short (minimum is 3 characters)"]
#
# Blocks and lambdas (validate do ... end, if: -> { ... }) are turned into
# methods by `rusp build`; at run time they arrive as Rusp::FnRef names.
module Rusp
  # One error: ActiveModel::Error.
  class ErrorEntry
    attr_reader :base, :attribute, :type, :options, :message

    # attribute: the key as given (a Symbol from model code); type: a
    # Symbol (:blank) or the message String it was added with.
    def initialize(base, attribute, type, message, options)
      @base = base
      @attribute = attribute
      @attr_s = attribute.to_s
      @type = type
      @message = message
      @options = options
    end

    #: () -> String
    def attr_name
      @attr_s
    end

    #: () -> String
    def full_message
      Errors.full_message_for(@base, @attr_s, @message)
    end

    # { error: :blank } plus the options that are not message settings.
    def details
      h = { error: @type }
      @options.each do |k, v|
        ks = k.to_s
        next if ks == "message" || ks == "if" || ks == "unless" || ks == "on" || ks == "allow_nil" || ks == "allow_blank" || ks == "strict"
        h[k] = v
      end
      h
    end

    def match?(attr, type = nil)
      return false if attr.to_s != @attr_s
      type.nil? || type.to_s == @type.to_s
    end

    def strict_match?(attr, type, opts)
      return false unless match?(attr, type)
      opts.all? { |k, v| @options[k] == v }
    end

    def inspect
      "#<ActiveModel::Error attribute=#{@attr_s}, type=#{@type}, options=#{@options.inspect}>"
    end
  end

  # A record's errors: ActiveModel::Errors. Also what Rusp::Validator
  # returns (with String messages and String keys).
  class Errors
    include Enumerable

    # (@list holds Rusp::ErrorEntry objects, a boxed array: the entries
    # are handed out by each, to_a and the Enumerable methods.)

    def initialize(base = nil)
      @base = base
      @list = [ErrorEntry.new(nil, "", "", "", {})]
      @list.clear
    end

    def base; @base; end

    # errors.add(:title, :blank) / errors.add(:title, :too_short, count: 3) /
    # errors.add(:title, "is not a title") / errors.add(:base, :invalid, message: "...")
    def add(attribute, type = :invalid, **options)
      msg = options[:message]
      t = type
      text = ""
      if t.is_a?(String)
        text = t
      elsif msg.is_a?(String)
        text = msg
      elsif msg.is_a?(Symbol)
        text = Errors.generate_message(@base, attribute.to_s, msg.to_s, options)
      else
        text = Errors.generate_message(@base, attribute.to_s, t.to_s, options)
      end
      text = Errors.interpolate(text, @base, attribute.to_s, options) if text.include?("%{")
      e = ErrorEntry.new(@base, attribute, t, text, options)
      if options[:strict]
        raise StrictValidationFailed, e.full_message
      end
      @list << e
      e
    end

    # The messages for one attribute (by Symbol or String).
    #: (untyped) -> Array[String]
    def [](attr)
      a = attr.to_s
      out = [""]
      out.clear
      @list.each { |e| out << e.message if e.attr_name == a }
      out
    end
    alias messages_for []

    def include?(attr)
      a = attr.to_s
      @list.any? { |e| e.attr_name == a }
    end
    alias key? include?
    alias has_key? include?

    def added?(attr, type = :invalid, **opts)
      return @list.any? { |e| e.attr_name == attr.to_s && e.message == type } if type.is_a?(String)
      @list.any? { |e| opts.empty? ? e.match?(attr, type) : e.strict_match?(attr, type, opts) }
    end

    def of_kind?(attr, type = :invalid)
      return @list.any? { |e| e.attr_name == attr.to_s && e.message == type } if type.is_a?(String)
      @list.any? { |e| e.match?(attr, type) }
    end

    # The ActiveModel::Error objects for an attribute (and type).
    def where(attr, type = nil, **opts)
      @list.select { |e| opts.empty? ? e.match?(attr, type) : e.strict_match?(attr, type, opts) }
    end

    def each(&block)
      @list.each(&block)
      self
    end

    def objects; @list; end
    alias errors objects

    def full_messages
      @list.map { |e| e.full_message }
    end
    alias to_a full_messages

    def full_messages_for(attr)
      a = attr.to_s
      @list.select { |e| e.attr_name == a }.map { |e| e.full_message }
    end

    def full_message(attr, message)
      Errors.full_message_for(@base, attr.to_s, message.to_s)
    end

    def generate_message(attr, type = :invalid, **opts)
      Errors.generate_message(@base, attr.to_s, type.to_s, opts)
    end

    # The attributes with errors, as they were given (Symbols from model code).
    def attribute_names
      out = []
      seen = [""]
      seen.clear
      @list.each do |e|
        next if seen.include?(e.attr_name)
        seen << e.attr_name
        out << e.attribute
      end
      out
    end
    alias keys attribute_names

    def any?(&block)
      return @list.any?(&block) if block
      !@list.empty?
    end
    def empty?; @list.empty?; end
    alias blank? empty?
    def present?; !@list.empty?; end
    def size;   @list.size; end
    alias count size
    alias length size
    def clear;  @list.clear; self; end

    # Removes the errors of an attribute (of one type); answers their messages.
    def delete(attr, type = nil)
      gone = [""]
      gone.clear
      a = attr.to_s
      keep = @list.reject do |e|
        hit = e.attr_name == a && (type.nil? || e.type.to_s == type.to_s)
        gone << e.message if hit
        hit
      end
      @list.clear
      keep.each { |e| @list << e }
      gone
    end

    # Copies another record's error into this one (nested attributes).
    def import(error, attribute: nil, **_o)
      a = attribute.nil? ? error.attribute : attribute
      @list << ErrorEntry.new(@base, a, error.type, error.message, error.options)
    end

    def merge!(other)
      other.objects.each { |e| @list << ErrorEntry.new(@base, e.attribute, e.type, e.message, e.options) }
      self
    end

    def copy!(other)
      @list.clear
      merge!(other)
    end

    # { "title" => ["can't be blank"] } -- String keys (Rusp's form; also JSON's).
    def to_h
      h = { "" => [""] }
      h.clear
      @list.each { |e| (h[e.attr_name] ||= [""].first(0)) << e.message }
      h
    end
    alias as_json to_h

    # { title: ["can't be blank"] } -- keyed as the attributes were given.
    def messages
      h = {}
      @list.each do |e|
        k = e.attribute
        list = h[k]
        if list.nil?
          list = [""]
          list.clear
          h[k] = list
        end
        list << e.message
      end
      h
    end

    def to_hash(full_messages = false)
      return messages unless full_messages
      h = {}
      @list.each do |e|
        list = h[e.attribute]
        if list.nil?
          list = [""]
          list.clear
          h[e.attribute] = list
        end
        list << e.full_message
      end
      h
    end

    # { title: [{ error: :blank }], name: [{ error: :too_short, count: 3 }] }
    def details
      h = {}
      @list.each do |e|
        list = h[e.attribute]
        if list.nil?
          list = []
          h[e.attribute] = list
        end
        list << e.details
      end
      h
    end

    def group_by_attribute
      h = {}
      @list.each do |e|
        list = h[e.attribute]
        if list.nil?
          list = []
          h[e.attribute] = list
        end
        list << e
      end
      h
    end

    def to_json(*_a)
      JSON.generate(to_h)
    end

    def inspect
      "#<ActiveModel::Errors [" + @list.map(&:inspect).join(", ") + "]>"
    end

    # ---- messages ----------------------------------------------------------------

    # The built-in English messages.
    DEFAULT_MESSAGES = {
      "model_invalid" => "Validation failed: %{errors}",
      "inclusion" => "is not included in the list",
      "exclusion" => "is reserved",
      "invalid" => "is invalid",
      "confirmation" => "doesn't match %{attribute}",
      "accepted" => "must be accepted",
      "empty" => "can't be empty",
      "blank" => "can't be blank",
      "present" => "must be blank",
      "too_long.one" => "is too long (maximum is 1 character)",
      "too_long.other" => "is too long (maximum is %{count} characters)",
      "password_too_long" => "is too long",
      "too_short.one" => "is too short (minimum is 1 character)",
      "too_short.other" => "is too short (minimum is %{count} characters)",
      "wrong_length.one" => "is the wrong length (should be 1 character)",
      "wrong_length.other" => "is the wrong length (should be %{count} characters)",
      "not_a_number" => "is not a number",
      "not_an_integer" => "must be an integer",
      "greater_than" => "must be greater than %{count}",
      "greater_than_or_equal_to" => "must be greater than or equal to %{count}",
      "equal_to" => "must be equal to %{count}",
      "less_than" => "must be less than %{count}",
      "less_than_or_equal_to" => "must be less than or equal to %{count}",
      "other_than" => "must be other than %{count}",
      "in" => "must be in %{count}",
      "odd" => "must be odd",
      "even" => "must be even",
      "taken" => "has already been taken",
      "required" => "must exist",
      "restrict_dependent_destroy.has_one" => "Cannot delete record because a dependent %{record} exists",
      "restrict_dependent_destroy.has_many" => "Cannot delete record because dependent %{record} exist"
    }

    # The message for an error type, from the app's locale files
    # (activerecord.errors.models.<model>.attributes.<attr>.<type>,
    # activerecord.errors.models.<model>.<type>, activerecord.errors.messages.<type>,
    # errors.attributes.<attr>.<type>, errors.messages.<type>), else the built-in English.
    #: (untyped, String, String, untyped) -> String
    def self.generate_message(base, attr, type, options)
      model = base.nil? ? "" : Record.i18n_key_of(base.class)
      cnt = options[:count]
      keys = [""]
      keys.clear
      unless model.empty?
        keys << "activerecord.errors.models." + model + ".attributes." + attr + "." + type
        keys << "activerecord.errors.models." + model + "." + type
        keys << "activerecord.errors.messages." + type
      end
      keys << "errors.attributes." + attr + "." + type
      keys << "errors.messages." + type
      unless I18n::TABLE.empty?
        keys.each do |k|
          s = cnt.nil? ? I18n.translate_or_nil(k, {}) : I18n.translate_or_nil(k, { count: cnt })
          return s if s
        end
      end
      d = nil
      if !cnt.nil?
        d = DEFAULT_MESSAGES[type + (cnt.to_s == "1" ? ".one" : ".other")]
      end
      d ||= DEFAULT_MESSAGES[type]
      d || type.tr("_", " ")
    end

    # %{count}, %{value}, %{attribute}, %{model} in a message.
    def self.interpolate(text, base, attr, options)
      text.gsub(/%\{(\w+)\}/) do |m|
        name = $1.to_s
        v = nil
        options.each { |k, x| v = x if k.to_s == name }
        case name
        when "attribute" then v = Errors.human_attr(base, attr) if v.nil?
        when "model" then v = base.nil? ? "" : Record.human_name_of(base.class) if v.nil?
        end
        v.nil? ? m : v.to_s
      end
    end

    def self.human_attr(base, attr)
      base.nil? ? Record.humanize(attr) : Record.human_attribute_name_of(base.class, attr)
    end

    # "Title can't be blank" (errors.format, "%{attribute} %{message}").
    #: (untyped, String, String) -> String
    def self.full_message_for(base, attr, message)
      return message if attr == "base"
      name = attr
      if attr.include?(".")
        # nested attributes: "comments.body" -> "Comments body"
        parts = attr.split(".")
        name = parts.map { |p| p }.join(" ")
        return Record.humanize(name.tr(" ", "_")) + " " + message if base.nil?
        return Record.humanize(parts[0].to_s) + " " + Record.human_attribute_name_of(base.class, parts[1].to_s).downcase + " " + message
      end
      hn = human_attr(base, name)
      unless I18n::TABLE.empty?
        f = I18n.translate_or_nil("errors.format", { attribute: hn, message: message })
        return f if f
      end
      hn + " " + message
    end
  end

  # A validation a model declared.
  class Validation
    attr_reader :owner, :attr, :key, :kind, :opts, :on, :ifs, :unlesses, :allow_nil, :allow_blank, :strict

    def initialize(owner, attr, kind, opts, key = nil)
      @owner = owner.to_s
      @attr = attr.to_s
      @key = key.nil? ? attr : key
      @kind = kind
      @opts = opts
      @on = [""]
      @on.clear
      @ifs = [""]
      @ifs.clear
      @unlesses = [""]
      @unlesses.clear
      @allow_nil = false
      @allow_blank = false
      @strict = false
    end

    # The options shared by every validator: on:, if:, unless:,
    # allow_nil:, allow_blank:, strict: (from the validator's own options
    # or the validates call's).
    def configure(common, own)
      [common, own].each do |h|
        next unless h.is_a?(Hash)
        h.each do |k, v|
          case k.to_s
          when "on" then Record.names_of(v).each { |x| @on << x }
          when "if" then Record.names_of(v).each { |x| @ifs << x }
          when "unless" then Record.names_of(v).each { |x| @unlesses << x }
          when "allow_nil" then @allow_nil = v ? true : false
          when "allow_blank" then @allow_blank = v ? true : false
          when "strict" then @strict = v ? true : false
          end
        end
      end
      self
    end

    def message
      @opts.is_a?(Hash) ? @opts[:message] : nil
    end

    # Applies in this validation context, with its conditions met?
    def applies?(rec, context)
      return false if !@on.empty? && !@on.include?(context)
      @ifs.each { |c| return false unless rec.rusp_condition(c) }
      @unlesses.each { |c| return false if rec.rusp_condition(c) }
      true
    end
  end

  VALIDATIONS = [Validation.new("", "", "", {})]
  VALIDATIONS.clear
  VALIDATION_CACHE = { "" => VALIDATIONS }
  VALIDATION_CACHE.clear
  # validates :email, email: true -> EmailValidator (rusp build registers
  # the app's EachValidator classes by key).
  EACH_VALIDATORS = {}

  # ActiveModel::Validator: validates_with MyValidator, options.
  class RecordValidator
    attr_reader :options
    def initialize(options = {})
      @options = options
    end

    def validate(record)
      nil
    end

    def kind
      "custom"
    end
  end

  # ActiveModel::EachValidator: validates :email, email: true.
  class EachValidator < RecordValidator
    attr_reader :attributes
    def initialize(options = {})
      super(options)
      @attributes = []
    end

    def validate_each(record, attribute, value)
      nil
    end
  end

  class Record
    # ---- declarations ----------------------------------------------------------

    VALIDATION_KINDS = %w[presence absence length format numericality inclusion exclusion uniqueness
                          confirmation acceptance comparison associated required secure_password]

    # validates :title, presence: true, length: { maximum: 120 }, if: :x, on: :create
    def self.validates(*attrs, **opts)
      common = {}
      opts.each do |k, v|
        ks = k.to_s
        common[k] = v if %w[if unless on allow_nil allow_blank strict].include?(ks)
      end
      attrs.each do |a|
        opts.each do |k, v|
          ks = k.to_s
          next if common.key?(k) || v.nil? || v == false
          own = Record.validator_options(ks, v)
          if ks == "length" && (own.key?(:in) || own.key?(:within))
            own = Record.range_options(own)
          end
          if VALIDATION_KINDS.include?(ks)
            add_validation(a, ks, own, common)
          else
            # validates :email, email: true -> EmailValidator (found when it runs)
            add_validation(a, "each:" + ks, own, common)
          end
        end
      end
      nil
    end

    # validates! raises ActiveModel::StrictValidationFailed instead of adding errors.
    def self.validates!(*attrs, **opts)
      o = {}
      opts.each { |k, v| o[k] = v }
      o[:strict] = true
      validates(*attrs, **o)
    end

    def self.add_validation(attr, kind, own, common)
      v = Validation.new(name.to_s, attr.to_s, kind, own, attr).configure(common, own)
      VALIDATIONS << v
      VALIDATION_CACHE.clear
      v
    end

    # presence: true -> {}; format: /re/ -> { with: re }; inclusion: [..] -> { in: [..] }
    def self.validator_options(kind, v)
      return {} if v == true
      return v if v.is_a?(Hash)
      return { with: v } if v.is_a?(Regexp)
      return { in: v } if v.is_a?(Array) || v.is_a?(Range)
      return { message: v } if v.is_a?(String)
      {}
    end

    # length: { in: 3..20 } -> minimum/maximum
    def self.range_options(own)
      r = own[:in] || own[:within]
      out = {}
      own.each { |k, v| out[k] = v unless k.to_s == "in" || k.to_s == "within" }
      if r.is_a?(Range)
        out[:minimum] = r.begin unless r.begin.nil?
        unless r.end.nil?
          out[:maximum] = r.exclude_end? ? r.end.to_i - 1 : r.end
        end
      end
      out
    end

    # validate :method_name, on: :create, if: :x  /  validate do ... end (rusp build)
    def self.validate(*names, **opts, &blk)
      raise Error, "#{name}.validate with a block needs `rusp build`" if blk
      names.each do |m|
        add_validation(Record.fn_name(m), "method", {}, opts)
      end
      nil
    end

    def self.validates_presence_of(*a, **o);     validates(*a, presence: (o.empty? ? true : o)); end
    def self.validates_absence_of(*a, **o);      validates(*a, absence: (o.empty? ? true : o)); end
    def self.validates_length_of(*a, **o);       validates(*a, length: o); end
    def self.validates_size_of(*a, **o);         validates(*a, length: o); end
    def self.validates_format_of(*a, **o);       validates(*a, format: o); end
    def self.validates_numericality_of(*a, **o); validates(*a, numericality: (o.empty? ? true : o)); end
    def self.validates_inclusion_of(*a, **o);    validates(*a, inclusion: o); end
    def self.validates_exclusion_of(*a, **o);    validates(*a, exclusion: o); end
    def self.validates_uniqueness_of(*a, **o);   validates(*a, uniqueness: (o.empty? ? true : o)); end
    def self.validates_confirmation_of(*a, **o); validates(*a, confirmation: (o.empty? ? true : o)); end
    def self.validates_acceptance_of(*a, **o);   validates(*a, acceptance: (o.empty? ? true : o)); end
    def self.validates_comparison_of(*a, **o);   validates(*a, comparison: o); end

    # validates_associated :comments, :author
    def self.validates_associated(*names, **opts)
      names.each { |n| add_validation(n, "associated", opts, opts) }
      nil
    end

    # validates_each :first, :last do |record, attr, value| ... end
    # (rusp build passes the block as rusp_fn:)
    def self.validates_each(*attrs, rusp_fn: nil, **opts, &blk)
      raise Error, "#{name}.validates_each needs `rusp build` (its block becomes a method)" if rusp_fn.nil?
      attrs.each { |a| add_validation(a, "each_fn", { fn: Record.fn_name(rusp_fn) }, opts) }
      nil
    end

    # validates_with MyValidator, fields: [:x]
    def self.validates_with(*classes, **opts)
      classes.each do |k|
        inst = k.new(opts)
        v = Validation.new(name.to_s, "", "with", { validator: inst }).configure(opts, nil)
        VALIDATIONS << v
        VALIDATION_CACHE.clear
      end
      nil
    end

    def self.validators_on(attr)
      a = attr.to_s
      Record.validations_of(self).select { |v| v.attr == a }
    end

    def self.validators
      Record.validations_of(self)
    end

    # The validations of a class and its ancestors, in declaration order.
    def self.validations_of(klass)
      k = klass.name.to_s
      c = VALIDATION_CACHE[k]
      return c if c
      chain = Record.chain(klass)
      l = VALIDATIONS.select { |v| chain.include?(v.owner) }
      VALIDATION_CACHE[k] = l
      l
    end

    # :sym / FnRef / [..] / "name" -> ["name", ...]
    #: (untyped) -> Array[String]
    def self.names_of(v)
      out = [""]
      out.clear
      if v.is_a?(Array)
        v.each { |x| out << Record.fn_name(x) unless x.nil? }
      elsif v.is_a?(Proc)
        raise Error, "a lambda or proc condition needs `rusp build` (it turns it into a method)"
      elsif !v.nil?
        out << Record.fn_name(v)
      end
      out
    end

    # ---- names (I18n) -------------------------------------------------------------

    # "Post" -> "post"; "Admin::User" -> "admin/user"
    def self.i18n_key_of(klass)
      Record.underscore(klass.name.to_s)
    end

    def self.human_attribute_name_of(klass, attr)
      unless I18n::TABLE.empty?
        chain(klass).each do |cn|
          break if cn == "Rusp::Record" || cn == "ApplicationRecord"
          s = I18n.translate_or_nil("activerecord.attributes." + Record.underscore(cn) + "." + attr, {})
          return s if s
        end
        s = I18n.translate_or_nil("attributes." + attr, {})
        return s if s
      end
      Record.humanize(attr)
    end

    def self.human_attribute_name(attr, **_o)
      Record.human_attribute_name_of(self, attr.to_s)
    end

    def self.human_name_of(klass)
      unless I18n::TABLE.empty?
        s = I18n.translate_or_nil("activerecord.models." + Record.i18n_key_of(klass), { count: 1 })
        return s if s
      end
      Record.humanize(Record.underscore(klass.name.to_s.split("::").last.to_s))
    end

    # ---- running ---------------------------------------------------------------------

    # Runs the validations (before/after_validation callbacks around them);
    # context: :create / :update (what save uses) or one of your own.
    def valid?(context = nil)
      ctx = context.nil? ? (new_record? ? "create" : "update") : context.to_s
      rusp_more.validation_context = ctx
      e = @errors
      e.clear unless e.nil? # (a record that passes never makes its Errors)
      halted = true
      catch(:abort) do
        run_callbacks("before_validation", ctx)
        halted = false
      end
      if halted
        rusp_more.validation_context = nil
        return false
      end
      Record.validations_of(self.class).each do |v|
        next unless v.applies?(self, ctx)
        validate_one(v, ctx)
      end
      rusp_validate_nested(ctx)
      run_callbacks("after_validation", ctx)
      rusp_more.validation_context = nil
      e = @errors
      e.nil? || e.empty?
    end
    alias validate valid?

    def invalid?(context = nil)
      !valid?(context)
    end

    def validate!(context = nil)
      raise RecordInvalid.new(self) unless valid?(context)
      true
    end

    def validation_context
      m = @rusp_more
      m.nil? ? nil : m.validation_context
    end

    # The value a validator sees: a column, an association (presence of
    # :author or :comments), or a virtual attribute's reader.
    def rusp_validation_value(attr)
      s = @info.slot(attr)
      return read_slot(s) if s >= 0
      a = Record.association_for(self.class, attr)
      return association(a) unless a.nil?
      rusp_value_of(attr)
    end

    def validate_one(v, ctx = "")
      kind = v.kind
      case kind
      when "method"
        rusp_call(v.attr)
        return
      when "each_fn"
        rusp_call2(v.opts[:fn].to_s, v.key, read_attribute(v.attr))
        return
      when "with"
        v.opts[:validator].validate(self)
        return
      when "associated"
        validate_associated_records(v)
        return
      when "required"
        # a belongs_to is checked only when its key is nil or changed: an
        # update that keeps it loads nothing
        a = Record.association_for(self.class, v.attr)
        if !a.nil? && a.kind == "belongs_to" && !read_attribute(a.foreign_key).nil? && !attribute_changed?(a.foreign_key)
          return unless a.polymorphic && (read_attribute(a.type_column).nil? || attribute_changed?(a.type_column))
        end
      end
      value = rusp_validation_value(v.attr)
      return if v.allow_nil && value.nil?
      return if v.allow_blank && Record.blank?(value)
      o = v.opts
      if kind.start_with?("each:")
        key = kind[5..].to_s
        k2 = EACH_VALIDATORS[key]
        raise Error, "#{self.class.name}: unknown validator '#{key}' (define #{Inflect.camelize(key)}Validator < ActiveModel::EachValidator)" if k2.nil?
        inst = k2.new(o)
        inst.validate_each(self, v.key, value)
        return
      end
      case kind
      when "required"
        add_error(v, :required, {}) if value.nil?
      when "enum"
        e = Record.enum_for(self.class, v.attr)
        add_error(v, :inclusion, { value: value }) unless e.nil? || e.valid_value?(read_attribute(v.attr))
      when "secure_password"
        add_error(v, :blank, {}) if Record.blank?(read_attribute(v.attr + "_digest"))
        ch = read_attribute(v.attr + "_challenge")
        unless ch.nil?
          was = attribute_was(v.attr + "_digest").to_s
          ok = !was.empty? && Rusp::BCrypt.verify(ch.to_s, was)
          add_error_on(v, v.attr + "_challenge", :invalid, {}) unless ok
        end
      when "presence"
        add_error(v, :blank, {}) if Record.blank?(value) || (value.is_a?(Relation) && value.empty?)
      when "absence"
        add_error(v, :present, {}) unless Record.blank?(value)
      when "length"
        validate_length(v, value, o)
      when "format"
        s = value.to_s
        if o[:with]
          re = o[:with]
          add_error(v, :invalid, { value: value }) unless re.match?(s)
        elsif o[:without]
          re = o[:without]
          add_error(v, :invalid, { value: value }) if re.match?(s)
        end
      when "numericality"
        validate_numericality(v, o)
      when "inclusion"
        add_error(v, :inclusion, { value: value }) unless Record.member_of?(self, o[:in] || o[:within], value)
      when "exclusion"
        add_error(v, :exclusion, { value: value }) if Record.member_of?(self, o[:in] || o[:within], value)
      when "uniqueness"
        validate_uniqueness(v, value, o)
      when "confirmation"
        conf = read_attribute(v.attr + "_confirmation")
        unless conf.nil?
          same = o[:case_sensitive] == false ? conf.to_s.downcase == value.to_s.downcase : conf.to_s == value.to_s
          unless same
            add_error_on(v, v.attr + "_confirmation", :confirmation, { attribute: Record.human_attribute_name_of(self.class, v.attr) })
          end
        end
      when "acceptance"
        return if value.nil?
        acc = o[:accept]
        ok = if acc.nil?
               value == true || value == "1" || value == 1 || value == "true"
             elsif acc.is_a?(Array)
               acc.any? { |x| x == value || x.to_s == value.to_s }
             else
               acc == value || acc.to_s == value.to_s
             end
        add_error(v, :accepted, {}) unless ok
      when "comparison"
        validate_comparison(v, value, o)
      end
    end

    # Adds the error for validation v (its message: and strict: apply).
    def add_error(v, type, extra)
      add_error_on(v, v.key, type, extra)
    end

    def add_error_on(v, attr, type, extra)
      opts = {}
      extra.each { |k, x| opts[k] = x }
      m = v.message
      opts[:message] = m unless m.nil?
      opts[:strict] = true if v.strict
      errors.add(attr, type, **opts)
    end

    def validate_length(v, value, o)
      len = value.nil? ? 0 : (value.is_a?(Array) || value.is_a?(Relation) ? value.size : (o[:bytes] ? value.to_s.bytesize : value.to_s.length))
      if !o[:is].nil?
        n = Record.option_value(self, o[:is]).to_i
        return if value.nil? && v.allow_nil
        add_length_error(v, :wrong_length, n, o[:wrong_length]) if len != n
        return
      end
      mn = o[:minimum]
      mx = o[:maximum]
      if !mn.nil?
        n = Record.option_value(self, mn).to_i
        add_length_error(v, :too_short, n, o[:too_short]) if len < n
      end
      if !mx.nil?
        n = Record.option_value(self, mx).to_i
        add_length_error(v, :too_long, n, o[:too_long]) if len > n && !value.nil?
      end
    end

    def add_length_error(v, type, n, custom)
      opts = { count: n }
      m = custom.nil? ? v.message : custom
      opts[:message] = m unless m.nil?
      opts[:strict] = true if v.strict
      errors.add(v.key, type, **opts)
    end

    INTEGER_RE = /\A[+-]?\d+\z/
    NUMBER_RE = /\A[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?\z/

    def validate_numericality(v, o)
      raw = attribute_before_type_cast(v.attr)
      return if raw.nil? && (v.allow_nil || o[:allow_nil])
      s = raw.is_a?(String) ? raw.strip : raw.to_s
      if raw.nil? || !NUMBER_RE.match?(s)
        add_error(v, :not_a_number, { value: raw })
        return
      end
      if o[:only_integer] && !INTEGER_RE.match?(s) && !(raw.is_a?(Float) && raw == raw.floor)
        add_error(v, :not_an_integer, { value: raw })
        return
      end
      f = s.to_f
      o.each do |k, x|
        ks = k.to_s
        case ks
        when "greater_than", "greater_than_or_equal_to", "equal_to", "less_than", "less_than_or_equal_to", "other_than"
          lim = Record.option_value(self, x)
          next if lim.nil?
          lf = lim.to_f
          ok = case ks
               when "greater_than" then f > lf
               when "greater_than_or_equal_to" then f >= lf
               when "equal_to" then f == lf
               when "less_than" then f < lf
               when "less_than_or_equal_to" then f <= lf
               else f != lf
               end
          add_error(v, Record.numeric_type(ks), { count: lim, value: raw }) unless ok
        when "odd"
          add_error(v, :odd, { value: raw }) if x && f.to_i.even?
        when "even"
          add_error(v, :even, { value: raw }) if x && f.to_i.odd?
        when "in"
          r = Record.option_value(self, x)
          add_error(v, :in, { count: r.to_s, value: raw }) if r.is_a?(Range) && !r.cover?(f)
        end
      end
    end

    # The error type Symbol for a numericality/comparison option name.
    def self.numeric_type(ks)
      case ks
      when "greater_than" then :greater_than
      when "greater_than_or_equal_to" then :greater_than_or_equal_to
      when "equal_to" then :equal_to
      when "less_than" then :less_than
      when "less_than_or_equal_to" then :less_than_or_equal_to
      else :other_than
      end
    end

    def validate_comparison(v, value, o)
      return if value.nil?
      o.each do |k, x|
        ks = k.to_s
        next unless %w[greater_than greater_than_or_equal_to equal_to less_than less_than_or_equal_to other_than].include?(ks)
        other = Record.option_value(self, x)
        next if other.nil?
        c = Record.compare(value, other)
        ok = case ks
             when "greater_than" then c > 0
             when "greater_than_or_equal_to" then c >= 0
             when "equal_to" then c == 0
             when "less_than" then c < 0
             when "less_than_or_equal_to" then c <= 0
             else c != 0
             end
        add_error(v, Record.numeric_type(ks), { count: other, value: value }) unless ok
      end
    end

    # <=> for the values a comparison validation meets (numbers, numeric
    # strings, timestamps as strings).
    def self.compare(a, b)
      if (a.is_a?(Integer) || a.is_a?(Float)) && (b.is_a?(Integer) || b.is_a?(Float))
        x = a.to_f
        y = b.to_f
        return x < y ? -1 : (x > y ? 1 : 0)
      end
      sa = a.to_s
      sb = b.to_s
      sa < sb ? -1 : (sa > sb ? 1 : 0)
    end

    # An option given as a Symbol names an attribute or method of the
    # record (comparison: { greater_than: :starts_on }); a FnRef is a lambda
    # rusp build turned into a method.
    def self.option_value(rec, x)
      return rec.rusp_value_of(Record.fn_name(x)) if x.is_a?(Symbol) || x.is_a?(FnRef)
      x
    end

    # An attribute's value or a method's result, by name (the generated
    # rusp_call dispatches the model's own methods).
    def rusp_value_of(n)
      return read_attribute(n) if @info.slot(n) >= 0
      e = @extra
      return e[n] if !e.nil? && e.key?(n)
      rusp_call(n)
    end

    # An if:/unless: condition, by method (or generated lambda) name.
    def rusp_condition(n)
      v = rusp_call(n)
      !(v.nil? || v == false)
    end

    def self.member_of?(rec, list, value)
      l = option_value(rec, list)
      if l.is_a?(Range)
        return false if value.nil?
        b = l.begin
        if b.is_a?(Integer) || b.is_a?(Float)
          s = value.to_s
          return false unless NUMBER_RE.match?(s)
          return l.cover?(s.include?(".") ? s.to_f : s.to_i)
        end
        return l.cover?(value)
      end
      return false unless l.is_a?(Array)
      l.any? { |x| x == value || x.to_s == value.to_s }
    end

    def validate_uniqueness(v, value, o)
      return if value.nil? && (v.allow_nil || o[:allow_nil])
      col = v.attr
      q = Relation.new(self.class.base_class).qcol(col)
      rel = Relation.new(self.class.base_class)
      if o[:case_sensitive] == false && value.is_a?(String)
        rel = rel.where("LOWER(" + q + ") = LOWER(?)", value)
      else
        rel = rel.where(col => value)
      end
      sc = o[:scope]
      unless sc.nil?
        (sc.is_a?(Array) ? sc : [sc]).each { |s| rel = rel.where(s.to_s => read_attribute(s.to_s)) }
      end
      cond = o[:conditions]
      rel = rel.rusp_rcall(Record.fn_name(cond), self) unless cond.nil?
      rel = rel.where.not(id: id) if persisted?
      add_error(v, :taken, { value: value }) if rel.exists?
    end

    def validate_associated_records(v)
      a = Record.association_for(self.class, v.attr)
      return if a.nil?
      bad = false
      if a.collection?
        rusp_association_targets(a).each { |r| bad = true unless r.marked_for_destruction? || r.valid? }
      else
        r = association_cached?(a.name) ? Record.as_record(assoc_cached_value(a.name)) : singular_reader(a)
        bad = true if !r.nil? && !r.valid?
      end
      add_error(v, :invalid, {}) if bad
    end
  end
end
