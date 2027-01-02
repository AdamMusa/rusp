# The Attributes API and the attribute-level macros of Rusp::Record.
#
#   attribute :price_in_cents, :integer, default: 0
#   attribute :total, MoneyType.new                    # class MoneyType < ActiveRecord::Type::Value (cast/serialize/deserialize)
#   attribute :tags_list, :string, default: -> { "" }  # a virtual attribute (not a column)
#   serialize :preferences, coder: JSON                 # a Hash/Array kept as JSON text
#   store :settings, accessors: [:color, :homepage], coder: JSON
#   store_accessor :settings, :theme
#   normalizes :email, with: ->(email) { email.strip.downcase }
#   alias_attribute :name, :title
#   has_secure_token :auth_token, length: 24
#   has_secure_password
#   generates_token_for :password_reset, expires_in: 15.minutes do password_salt.last(10) end
#   encrypts :ssn, deterministic: true                  # AES-256-GCM (Rusp::Crypto)
#   user.signed_id(purpose: :login, expires_in: 1.hour); User.find_signed(token, purpose: :login)
#
# `rusp build` generates the reader/writer methods these declare; at run
# time they register what each attribute does on assignment, on load and
# on save.
require_relative "../support/json"

module Rusp
  # ActiveRecord::Type::Value: a custom attribute type.
  #
  #   class MoneyType < ActiveRecord::Type::Value
  #     def cast(value) = value.is_a?(String) ? (value.delete("$").to_f * 100).round : value
  #     def serialize(value) = value
  #   end
  module Type
    class Value
      def initialize(**_o); end
      def type; :value; end
      # From user input (assignment).
      def cast(value); value; end
      # From the database (load).
      def deserialize(value); cast(value); end
      # To the database (save, queries).
      def serialize(value); value; end
      def changed_in_place?(_raw, _value); false; end
    end

    REGISTRY = {}

    # ActiveRecord::Type.register(:money, MoneyType)
    def self.register(name, klass, **_o)
      REGISTRY[name.to_s] = klass
      nil
    end

    def self.lookup(name, **_o)
      k = REGISTRY[name.to_s]
      raise ArgumentError, "Unknown type :#{name}" if k.nil?
      k.new
    end
  end

  # What one attribute does beyond its column: a declared type, a default,
  # serialization, encryption, normalization.
  class AttrSpec
    attr_accessor :owner, :name, :type_name, :type_obj, :default, :default_fn, :has_default, :virtual,
                  :coder, :serial_type, :encrypted, :deterministic, :normalizer, :apply_to_nil, :store, :declared

    def initialize(owner, name)
      @owner = owner
      @name = name
      @type_name = ""
      @type_obj = nil
      @default = nil
      @default_fn = ""
      @has_default = false
      @virtual = false
      @coder = ""
      @serial_type = ""
      @encrypted = false
      @deterministic = false
      @normalizer = ""
      @apply_to_nil = false
      @store = false
      @declared = false
    end

    # Needs work when a row is read (deserialize, decrypt, a virtual default).
    def load_hook?
      !@type_obj.nil? || !@coder.empty? || @encrypted || @virtual || !@type_name.empty?
    end

    # Needs work when the record is written.
    def save_hook?
      !@type_obj.nil? || !@coder.empty? || @encrypted
    end
  end

  ATTR_SPECS = [AttrSpec.new("", "")]
  ATTR_SPECS.clear
  ATTR_SPEC_CACHE = { "" => { "" => AttrSpec.new("", "") } }
  ATTR_SPEC_CACHE.clear
  ATTR_ALIASES = { "" => "" }
  ATTR_ALIASES.clear
  # class name -> whether loading its rows needs rusp_after_load
  LOAD_HOOKS = { "" => false }
  LOAD_HOOKS.clear
  TOKEN_DEFS = [[""]]
  TOKEN_DEFS.clear
  SECURE_TOKENS = [[""]]
  SECURE_TOKENS.clear
  SIGNED_PURPOSE = "rusp signed id"

  class Record
    # ---- declarations --------------------------------------------------------------

    def self.attr_spec!(n)
      key = n.to_s
      own = name.to_s
      s = ATTR_SPECS.find { |x| x.owner == own && x.name == key }
      if s.nil?
        s = AttrSpec.new(own, key)
        ATTR_SPECS << s
      end
      ATTR_SPEC_CACHE.clear
      LOAD_HOOKS.clear
      s
    end

    # attribute :name, :type, default: value_or_lambda
    def self.attribute(n, type = nil, default: :rusp_no_default, **_o)
      s = attr_spec!(n)
      if type.is_a?(Symbol) || type.is_a?(String)
        tn = type.to_s
        if Type::REGISTRY.key?(tn)
          s.type_obj = Type.lookup(tn)
        else
          s.type_name = tn
        end
      elsif !type.nil?
        s.type_obj = type
      end
      if default != :rusp_no_default
        s.has_default = true
        if default.is_a?(FnRef)
          s.default_fn = default.name
        else
          s.default = default
        end
      end
      # whether it is one of the table's columns is decided on first use
      # (the generated column list loads after the models)
      s.declared = true
      nil
    end

    # The columns rusp build saw in the migrations (empty for a model it
    # did not compile; then nothing is virtual).
    def self.rusp_columns_of(klass)
      c = klass.rusp_columns
      return c unless c.empty?
      return NO_COLUMNS unless DB.table_exists?(klass.table_name)
      klass.column_names
    end

    # serialize :prefs, coder: JSON / serialize :tags, type: Array
    def self.serialize(n, coder: nil, type: nil, **_o)
      s = attr_spec!(n)
      s.coder = "json"
      unless type.nil?
        t = type.to_s
        s.serial_type = t == "Array" ? "Array" : (t == "Hash" ? "Hash" : "")
      end
      unless coder.nil?
        cn = coder.to_s
        s.serial_type = "Array" if cn == "Array" && s.serial_type.empty?
        s.serial_type = "Hash" if cn == "Hash" && s.serial_type.empty?
      end
      nil
    end

    # store :settings, accessors: [:color], coder: JSON
    def self.store(n, accessors: nil, coder: nil, **_o)
      s = attr_spec!(n)
      s.coder = "json"
      s.serial_type = "Hash"
      s.store = true
      nil
    end

    # store_accessor :settings, :color, :homepage (readers/writers: rusp build)
    def self.store_accessor(n, *keys, prefix: nil, suffix: nil)
      s = attr_spec!(n)
      if s.coder.empty?
        s.coder = "json"
        s.serial_type = "Hash"
      end
      s.store = true
      nil
    end

    # normalizes :email, :login, with: ->(v) { v.strip.downcase }, apply_to_nil: false
    def self.normalizes(*names, with: nil, apply_to_nil: false)
      raise Error, "#{name}.normalizes needs `rusp build` (with: becomes a method)" unless with.is_a?(FnRef)
      names.each do |n|
        s = attr_spec!(n)
        s.normalizer = with.name
        s.apply_to_nil = apply_to_nil ? true : false
      end
      nil
    end

    # Post.normalize_value_for(:email, " A@B ") -> "a@b"
    def self.normalize_value_for(n, value)
      s = Record.attr_spec_for(self, n.to_s)
      return value if s.nil? || s.normalizer.empty?
      return value if value.nil? && !s.apply_to_nil
      rusp_normalize(s.normalizer, value)
    end

    # Generated per model by rusp build: the normalizes lambdas.
    def self.rusp_normalize(fn, value)
      value
    end

    # alias_attribute :name, :title (the methods: rusp build)
    def self.alias_attribute(new_name, old_name)
      ATTR_ALIASES[name.to_s + "." + new_name.to_s] = old_name.to_s
      nil
    end

    # The column behind an alias (or the name itself).
    #: (untyped, String) -> String
    def self.resolve_alias(klass, n)
      return n if ATTR_ALIASES.empty?
      chain(klass).each do |c|
        t = ATTR_ALIASES[c + "." + n]
        return t if t
      end
      n
    end

    def self.attribute_aliases
      out = { "" => "" }
      out.clear
      chain(self).each do |c|
        ATTR_ALIASES.each { |k, v| out[k[(c.length + 1)..].to_s] = v if k.start_with?(c + ".") }
      end
      out
    end

    # has_secure_token :auth_token, length: 24, on: :create
    def self.has_secure_token(n = :token, length: 24, on: :create)
      SECURE_TOKENS << [name.to_s, n.to_s, length.to_i.to_s, on.to_s]
      LOAD_HOOKS.clear
      nil
    end

    # A random Base58 token (no 0, O, I or l).
    def self.generate_unique_secure_token(length: 24)
      alphabet = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"
      bytes = SecureRandom.random_bytes(length)
      out = +""
      bytes.each_byte { |b| out << alphabet[b % 58].to_s }
      out
    end

    # has_secure_password / has_secure_password :recovery_password, validations: false
    # (the methods: rusp build; bcrypt digests from rusp/bcrypt).
    def self.has_secure_password(attribute = :password, validations: true, reset_token: true)
      a = attribute.to_s
      if validations
        add_validation(attribute, "secure_password", {}, {})
        add_validation(attribute, "length", { maximum: 72, too_long: :password_too_long, bytes: true }, { allow_blank: true })
        add_validation(attribute, "confirmation", {}, { allow_blank: true })
      end
      if reset_token && a == "password"
        TOKEN_DEFS << [name.to_s, "password_reset", "900", "rusp_password_salt_tail"]
      end
      nil
    end

    # generates_token_for :password_reset, expires_in: 15.minutes do ... end
    # (rusp build passes the block as rusp_fn:)
    def self.generates_token_for(purpose, expires_in: nil, rusp_fn: nil, &blk)
      raise Error, "#{name}.generates_token_for with a block needs `rusp build`" if blk
      TOKEN_DEFS << [name.to_s, purpose.to_s, expires_in.nil? ? "0" : expires_in.to_i.to_s, rusp_fn.nil? ? "" : Record.fn_name(rusp_fn)]
      nil
    end

    # encrypts :ssn / encrypts :email, deterministic: true, downcase: true
    def self.encrypts(*names, deterministic: false, downcase: false, ignore_case: false, **_o)
      names.each do |n|
        s = attr_spec!(n)
        s.encrypted = true
        s.deterministic = deterministic ? true : false
      end
      nil
    end

    def self.encrypted_attributes
      out = [""]
      out.clear
      Record.attr_specs_of(self).each { |s| out << s.name if s.encrypted }
      out
    end

    # ---- lookups --------------------------------------------------------------------

    # The specs that apply to a class (its own and its ancestors'), by name.
    #: (untyped) -> Hash[String, Rusp::AttrSpec]
    def self.attr_spec_table(klass)
      k = klass.name.to_s
      t = ATTR_SPEC_CACHE[k]
      return t if t
      t = { "" => AttrSpec.new("", "") }
      t.clear
      chain = Record.chain(klass)
      cols = Record.rusp_columns_of(klass)
      chain.reverse.each do |c|
        ATTR_SPECS.each do |s|
          next unless s.owner == c
          s.virtual = s.declared && !cols.include?(s.name)
          t[s.name] = s
        end
      end
      ATTR_SPEC_CACHE[k] = t
      t
    end

    #: (untyped) -> Array[Rusp::AttrSpec]
    def self.attr_specs_of(klass)
      return ATTR_SPECS if ATTR_SPECS.empty?
      attr_spec_table(klass).values
    end

    #: (untyped, String) -> Rusp::AttrSpec?
    def self.attr_spec_for(klass, n)
      return nil if ATTR_SPECS.empty?
      attr_spec_table(klass)[n]
    end

    # Does reading a row of this class need rusp_after_load (callbacks,
    # types, serialization, encryption)?
    #: (untyped) -> bool
    def self.load_hooks?(klass)
      k = klass.name.to_s
      v = LOAD_HOOKS[k]
      return v == true unless v.nil?
      h = callbacks?(klass, "after_find") || callbacks?(klass, "after_initialize")
      attr_specs_of(klass).each { |s| h = true if s.load_hook? }
      LOAD_HOOKS[k] = h
      h
    end

    # ---- values ---------------------------------------------------------------------

    # A row was read into this record: deserialize, decrypt, defaults of
    # virtual attributes, after_find and after_initialize.
    def rusp_after_load
      rusp_deserialize(false) unless ATTR_SPECS.empty?
      run_callbacks("after_find", "find")
      run_callbacks("after_initialize", "initialize")
      nil
    end

    # The typed/serialized/encrypted attributes from their stored form. Their
    # Ruby values live beside the record's slots (rusp_more.typed), which
    # keep what the database holds; only_missing: those not assigned yet.
    def rusp_deserialize(only_missing)
      specs = Record.attr_specs_of(self.class)
      specs.each do |s|
        n = s.name
        if s.virtual
          rusp_apply_default(s) unless has_attribute?(n)
          next
        end
        sl = @info.slot(n)
        next if sl < 0 || !slot_present?(sl)
        next if only_missing && rusp_typed_key?(n)
        rusp_more.typed_set(n, Record.load_spec(self.class, s, read_slot(sl)))
      end
      nil
    end

    # A stored value -> the attribute's Ruby value.
    def self.load_spec(klass, s, raw)
      v = raw
      v = Record.decrypt_value(klass, s.name, v) if s.encrypted
      if !s.coder.empty?
        return Record.deserialize_json(s, v)
      elsif !s.type_obj.nil?
        return s.type_obj.deserialize(v)
      elsif !s.type_name.empty?
        return Record.cast_named(s.type_name, v)
      end
      v
    end

    def rusp_typed_key?(n)
      m = @rusp_more
      !m.nil? && m.typed_key?(n)
    end

    # Is n a column with a declared type/serialization/encryption/default?
    def rusp_typed_attr?(n)
      return false if ATTR_SPECS.empty?
      sp = Record.attr_spec_for(self.class, n)
      !sp.nil? && !sp.virtual && @info.slot(n) >= 0
    end

    # Assigning a typed column: normalized and cast, kept as the Ruby
    # value; the slot gets what the database will hold.
    def rusp_write_typed(s, sp, n, value)
      v = rusp_write_spec(sp, value)
      m = rusp_more
      present = m.typed_key?(n)
      old = present ? m.typed_get(n) : (slot_present?(s) ? Record.load_spec(self.class, sp, read_slot(s)) : nil)
      ch = @changed
      if !ch.nil? && ch.include?(n)
        if m.orig_get(n) == v
          ch.delete(n)
          m.orig_delete(n)
        end
      elsif old != v || !slot_present?(s)
        m.orig_set(n, old)
        changed_list << n
      end
      m.typed_set(n, v)
      slot_set(s, Record.db_scalar(Record.serialize_spec(self.class, sp, v)))
      @mask |= @info.bit(s)
      v
    end

    def rusp_restore_typed(n)
      m = rusp_more
      v = m.orig_get(n)
      m.typed_set(n, v)
      sp = Record.attr_spec_for(self.class, n)
      s = @info.slot(n)
      slot_set(s, Record.db_scalar(Record.serialize_spec(self.class, sp, v))) if s >= 0 && !sp.nil?
      m.orig_delete(n)
    end

    # A value a slot can hold (what SQLite returns): String, Integer, Float,
    # true/false or nil -- typed values never reach the slots themselves.
    def self.db_scalar(v)
      return nil if v.nil?
      return v.to_s if v.is_a?(String)
      return v.to_i if v.is_a?(Integer)
      return v.to_f if v.is_a?(Float)
      return true if v == true
      return false if v == false
      v.to_s
    end

    def rusp_apply_default(s)
      v = s.default_fn.empty? ? s.default : rusp_call(s.default_fn)
      v = v.dup if v.is_a?(String) || v.is_a?(Array) || v.is_a?(Hash)
      sl = @info.slot(s.name)
      if sl >= 0
        rusp_write_typed(sl, s, s.name, v)
      else
        extra_table[s.name] = Record.cast_spec(s, v)
      end
    end

    # New record: the declared defaults (attribute :x, default:), the
    # store/serialize empties, and has_secure_token on: :initialize.
    def rusp_spec_defaults
      Record.attr_specs_of(self.class).each do |s|
        if s.has_default
          rusp_apply_default(s)
        elsif !s.coder.empty? && read_attribute(s.name).nil? && !s.serial_type.empty?
          rusp_more.typed_set(s.name, s.serial_type == "Array" ? [] : {})
        end
      end
    end

    # An assigned value through the attribute's normalizer and type.
    def rusp_write_spec(s, value)
      v = value
      if !s.normalizer.empty? && (!v.nil? || s.apply_to_nil)
        v = self.class.rusp_normalize(s.normalizer, v)
      end
      Record.cast_spec(s, v)
    end

    def self.cast_spec(s, v)
      return s.type_obj.cast(v) unless s.type_obj.nil?
      return Record.cast_named(s.type_name, v) unless s.type_name.empty?
      v
    end

    # attribute :x, :integer and friends.
    def self.cast_named(t, v)
      return nil if v.nil?
      case t
      when "integer", "big_integer"
        return v if v.is_a?(Integer)
        return v.to_i if v.is_a?(Float)
        s = v.to_s.strip
        return nil if s.empty?
        return s.to_i if s.match?(/\A[+-]?\d+(\.\d*)?\z/)
        v
      when "float", "decimal"
        return v if v.is_a?(Float)
        return v.to_f if v.is_a?(Integer)
        s = v.to_s.strip
        return nil if s.empty?
        return s.to_f if s.match?(/\A[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?\z/)
        v
      when "boolean"
        return nil if v.is_a?(String) && v.strip.empty?
        Record.truthy?(v)
      when "string", "text", "immutable_string"
        v.is_a?(String) ? v : v.to_s
      else
        v
      end
    end

    # The value to write to the database for column n.
    # (true and false stay as they are: the drivers bind them, and the log
    # shows TRUE and FALSE)
    def db_value(n)
      sl = @info.slot(n)
      v = sl >= 0 ? read_slot(sl) : read_attribute(n)
      return v if v.equal?(true) || v.equal?(false) # (identity: no comparison of untyped values)
      Record.to_db(v)
    end

    def self.serialize_spec(klass, s, v)
      out = v
      if !s.coder.empty?
        out = v.nil? ? nil : JSON.generate(v)
      elsif !s.type_obj.nil?
        out = s.type_obj.serialize(v)
      end
      out = Record.encrypt_value(klass, s.name, out, s.deterministic) if s.encrypted && !out.nil?
      out
    end

    def self.deserialize_json(s, v)
      if v.nil? || (v.is_a?(String) && v.empty?)
        return [] if s.serial_type == "Array"
        return {} if s.serial_type == "Hash"
        return nil
      end
      return v unless v.is_a?(String)
      JSON.parse(v)
    end

    # A serialized attribute changed in place (prefs["x"] = 1) is a change.
    def rusp_detect_inplace_changes
      return if ATTR_SPECS.empty? || @rusp_more.nil?
      Record.attr_specs_of(self.class).each do |s|
        next if s.coder.empty? || s.virtual || attribute_changed?(s.name)
        sl = @info.slot(s.name)
        next if sl < 0 || !rusp_typed_key?(s.name)
        before = read_slot(sl)
        now = rusp_more.typed_get(s.name)
        now_s = now.nil? ? nil : JSON.generate(now)
        if before.to_s != now_s.to_s
          rusp_more.orig_set(s.name, Record.deserialize_json(s, before))
          changed_list << s.name
          slot_set(sl, Record.db_scalar(now_s))
        end
      end
    end

    # A value for a query on attribute n (normalized, serialized, encrypted
    # deterministically) -- where(email: " A@B ") finds "a@b".
    def self.query_value(klass, n, v)
      return v if ATTR_SPECS.empty?
      s = attr_spec_for(klass, n)
      return v if s.nil?
      out = v
      if !s.normalizer.empty? && (!out.nil? || s.apply_to_nil)
        out = klass.rusp_normalize(s.normalizer, out)
      end
      if s.encrypted
        raise Error, "#{klass.name}.#{n} is encrypted without deterministic: true; it cannot be queried" unless s.deterministic
        return out.nil? ? nil : encrypt_value(klass, n, s.type_obj.nil? ? out : s.type_obj.serialize(out), true)
      end
      out = s.type_obj.serialize(s.type_obj.cast(out)) unless s.type_obj.nil?
      out
    end

    # ---- store accessors ---------------------------------------------------------------

    def rusp_store_read(store, key)
      h = read_attribute(store)
      h.is_a?(Hash) ? h[key] : nil
    end

    def rusp_store_write(store, key, v)
      h = read_attribute(store)
      nh = {}
      h.each { |k, x| nh[k] = x } if h.is_a?(Hash)
      nh[key] = v
      sp = Record.attr_spec_for(self.class, store)
      s = @info.slot(store)
      if sp.nil? || s < 0
        extra_table[store] = nh
      else
        rusp_write_typed(s, sp, store, nh)
      end
      v
    end

    def rusp_store_was(store, key)
      h = attribute_was(store)
      h.is_a?(Hash) ? h[key] : nil
    end

    def rusp_store_changed?(store, key)
      rusp_store_was(store, key) != rusp_store_read(store, key)
    end

    # ---- encryption (encrypts) ---------------------------------------------------------

    def self.encryption_key(klass, n)
      Rusp.derive_key(Rusp.secret, "active record encryption " + klass.base_class.name.to_s + "." + n)
    end

    # "rusp1:" + base64url(iv) + "." + base64url(ciphertext+tag). The IV is
    # random, or (deterministic) an HMAC of the plaintext, so equal values
    # encrypt equally and can be queried.
    def self.encrypt_value(klass, n, v, deterministic)
      plain = v.to_s
      key = encryption_key(klass, n)
      iv = deterministic ? Crypto.hmac_sha256(key, plain).byteslice(0, 12).to_s.b : SecureRandom.random_bytes(12).b
      sealed = Crypto.seal(key, iv, n, plain.b)
      "rusp1:" + Base64.urlsafe_encode64(iv, padding: false) + "." + Base64.urlsafe_encode64(sealed, padding: false)
    end

    def self.decrypt_value(klass, n, v)
      return v unless v.is_a?(String) && v.start_with?("rusp1:")
      parts = v[6..].to_s.split(".")
      return v unless parts.size == 2
      iv = Base64.urlsafe_decode64(parts[0].to_s).b
      sealed = Base64.urlsafe_decode64(parts[1].to_s).b
      plain = Crypto.open(encryption_key(klass, n), iv, n, sealed)
      raise Error, "#{klass.name}.#{n}: cannot decrypt (wrong key?)" if plain.nil?
      plain.force_encoding(Encoding::UTF_8)
    end

    # The stored (encrypted) text of an attribute.
    def ciphertext_for(n)
      s = @info.slot(n.to_s)
      s >= 0 ? read_slot(s) : nil
    end

    def encrypted_attribute?(n)
      s = Record.attr_spec_for(self.class, n.to_s)
      !s.nil? && s.encrypted
    end

    # ---- signed ids and tokens -------------------------------------------------------------

    # A tamper-proof, expiring reference to this record (signed_id).
    def signed_id(expires_in: nil, expires_at: nil, purpose: nil)
      if RailsCompat.enabled?
        ttl = expires_in.nil? ? (expires_at.nil? ? 0 : expires_at.to_i - Time.now.to_i) : expires_in.to_i
        return RailsCompat.signed_id(self.class.base_class.name.to_s, id.to_i, purpose.to_s, ttl)
      end
      exp = 0
      exp = Time.now.to_i + expires_in.to_i unless expires_in.nil?
      exp = expires_at.to_i unless expires_at.nil?
      Record.sign_payload(JSON.generate([id, self.class.base_class.name.to_s, purpose.to_s, exp]), SIGNED_PURPOSE)
    end

    def self.find_signed(signed, purpose: nil)
      if RailsCompat.enabled?
        rid = RailsCompat.verify_signed_id(base_class.name.to_s, signed.to_s, purpose.to_s)
        return rid.nil? ? nil : find_by(id: rid)
      end
      data = Record.verify_payload(signed.to_s, SIGNED_PURPOSE)
      return nil if data.nil?
      a = JSON.parse(data)
      return nil unless a.is_a?(Array) && a.size == 4
      return nil if a[1].to_s != base_class.name.to_s || a[2].to_s != purpose.to_s
      exp = a[3].to_i
      return nil if exp > 0 && exp < Time.now.to_i
      find_by(id: a[0])
    end

    def self.find_signed!(signed, purpose: nil)
      if RailsCompat.enabled?
        r = find_signed(signed, purpose: purpose)
        raise InvalidSignature, "invalid signed id" if r.nil?
        return r
      end
      raise InvalidSignature, "invalid signed id" if Record.verify_payload(signed.to_s, SIGNED_PURPOSE).nil?
      r = find_signed(signed, purpose: purpose)
      raise RecordNotFound, "Couldn't find #{name} with a valid signed id" if r.nil?
      r
    end

    # base64url(data) + "--" + hex HMAC (keyed by the app secret and a purpose).
    def self.sign_payload(data, purpose)
      enc = Base64.urlsafe_encode64(data, padding: false)
      enc + "--" + Rusp.hmac_sha256_hex(Rusp.secret, purpose + "|" + enc)
    end

    def self.verify_payload(token, purpose)
      i = token.rindex("--")
      return nil if i.nil?
      enc = token[0, i].to_s
      mac = token[(i + 2)..].to_s
      ok = false
      Rusp.secrets.each { |sec| ok = true if Rusp.secure_compare(mac, Rusp.hmac_sha256_hex(sec, purpose + "|" + enc)) }
      return nil unless ok
      begin
        Base64.urlsafe_decode64(enc).force_encoding(Encoding::UTF_8)
      rescue ArgumentError
        nil
      end
    end

    def self.token_def(klass, purpose)
      chain = Record.chain(klass)
      TOKEN_DEFS.find { |t| t[1] == purpose && chain.include?(t[0]) }
    end

    # record.generate_token_for(:password_reset)
    def generate_token_for(purpose)
      d = Record.token_def(self.class, purpose.to_s)
      raise Error, "#{self.class.name} has no generates_token_for :#{purpose}" if d.nil?
      exp = d[2].to_i
      payload = JSON.generate([id, d[1], exp > 0 ? Time.now.to_i + exp : 0, rusp_token_value(d[3])])
      Record.sign_payload(payload, "token_for:" + self.class.base_class.name.to_s)
    end

    def rusp_token_value(fn)
      return "" if fn.empty?
      v = rusp_call(fn)
      v.nil? ? "" : JSON.generate([v])
    end

    def self.find_by_token_for(purpose, token)
      d = Record.token_def(self, purpose.to_s)
      raise Error, "#{name} has no generates_token_for :#{purpose}" if d.nil?
      data = Record.verify_payload(token.to_s, "token_for:" + base_class.name.to_s)
      return nil if data.nil?
      a = JSON.parse(data)
      return nil unless a.is_a?(Array) && a.size == 4 && a[1].to_s == d[1]
      exp = a[2].to_i
      return nil if exp > 0 && exp < Time.now.to_i
      rec = find_by(id: a[0])
      return nil if rec.nil?
      rec.rusp_token_value(d[3]) == a[3].to_s ? rec : nil
    end

    # As find_by_token_for, raising: InvalidSignature
    # (ActiveSupport::MessageVerifier::InvalidSignature) for a token that is
    # forged, expired or no longer valid (the password changed), and
    # RecordNotFound when its record is gone.
    def self.find_by_token_for!(purpose, token)
      r = find_by_token_for(purpose, token)
      return r unless r.nil?
      d = Record.token_def(self, purpose.to_s)
      data = Record.verify_payload(token.to_s, "token_for:" + base_class.name.to_s)
      a = data.nil? ? nil : JSON.parse(data)
      ok = a.is_a?(Array) && a.size == 4 && !d.nil? && a[1].to_s == d[1] && (a[2].to_i == 0 || a[2].to_i >= Time.now.to_i)
      raise InvalidSignature, "invalid or expired token" unless ok
      raise RecordNotFound, "Couldn't find #{name} with that token" if find_by(id: a[0]).nil?
      raise InvalidSignature, "invalid or expired token"
    end

    # User.authenticate_by(email_address: "...", password: "...") (or a
    # permitted params): the record whose other attributes match and whose
    # password is right, else nil. A digest is computed when no record
    # matches too, so the time taken does not tell whether one exists.
    def self.rusp_authenticate_by(a, attrs, kw)
      cond = { "" => "" }
      cond.clear
      plain = ""
      given = false
      pairs = attrs.is_a?(Params) ? attrs.table : attrs
      unless pairs.nil?
        pairs.each do |k, v|
          if k.to_s == a
            plain = v.to_s
            given = true
          else
            cond[k.to_s] = v.to_s
          end
        end
      end
      kw.each do |k, v|
        if k.to_s == a
          plain = v.to_s
          given = true
        else
          cond[k.to_s] = v.to_s
        end
      end
      raise ArgumentError, "One or more password arguments are required" unless given
      raise ArgumentError, "One or more finder arguments are required" if cond.empty?
      rec = plain.empty? ? nil : find_by(cond)
      if rec.nil?
        Rusp::BCrypt.create(plain.empty? ? "-" : plain)
        return nil
      end
      rec.rusp_authenticate(a, plain) ? rec : nil
    end

    # has_secure_password :password
    def rusp_set_secure_password(a, plain)
      p = plain.nil? ? nil : plain.to_s
      extra_table[a] = p
      if p.nil?
        write_attribute(a + "_digest", nil)
      elsif !p.empty?
        write_attribute(a + "_digest", Rusp::BCrypt.create(p))
      end
      p
    end

    def rusp_authenticate(a, plain)
      Rusp::BCrypt.verify_digest(plain.to_s, read_attribute(a + "_digest").to_s) ? self : false
    end

    # The last 10 characters of the bcrypt salt (password_salt.last(10)),
    # so a reset token stops working once the password changes.
    def rusp_password_salt_tail
      d = read_attribute("password_digest").to_s
      salt = d.length >= 29 ? d[0, 29].to_s : d
      salt.length > 10 ? salt[(salt.length - 10)..].to_s : salt
    end

    def rusp_secure_tokens(on)
      return if SECURE_TOKENS.empty?
      chain = Record.chain(self.class)
      SECURE_TOKENS.each do |t|
        next unless chain.include?(t[0]) && t[3] == on
        write_attribute(t[1], Record.generate_unique_secure_token(length: t[2].to_i)) if Record.blank?(read_attribute(t[1]))
      end
    end

    # regenerate_auth_token (the generated method calls this)
    def rusp_regenerate_token(n)
      t = SECURE_TOKENS.find { |x| x[1] == n }
      len = t.nil? ? 24 : t[2].to_i
      update!(n => Record.generate_unique_secure_token(length: len))
    end
  end
end
