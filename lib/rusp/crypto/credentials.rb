# Encrypted credentials:
#
#   rusp credentials:edit                  # config/credentials.yml.enc in $VISUAL / $EDITOR
#   rusp credentials:edit -e production    # config/credentials/production.yml.enc
#   Rusp.credentials[:api_key]             # in the app
#   Rusp.credentials.dig(:aws, :access_key_id)
#   Rusp.credentials.aws.access_key_id     # (methods `rusp build` generates)
#
# The file format: AES-128-GCM under a 16-byte key kept as 32 hex
# characters (config/master.key, config/credentials/<env>.key,
# RUSP_MASTER_KEY or RAILS_MASTER_KEY), the contents a Marshal-serialized
# String, written base64(ciphertext)--base64(iv)--base64(auth tag) with
# strict base64 and a 12-byte IV. Files written by earlier Rusp versions
# (AES-256-GCM, a 64-hex-character key, the plain text unserialized) still
# open; `rusp credentials:edit` rewrites them in the current format under
# a new key. The AES and GCM are Rusp::Crypto's (no OpenSSL).
#
# Which file and key an environment uses: config/credentials/<env>.yml.enc
# when it exists (with config/credentials/<env>.key, else
# config/master.key), else config/credentials.yml.enc with
# config/master.key. RUSP_MASTER_KEY, then RAILS_MASTER_KEY, override any
# key file; RUSP_MASTER_KEY_FILE names another key file. `rusp build`
# embeds every encrypted file in the binary, so a deploy is still one
# file plus the key.
#
# The plain text is YAML: nested mappings, plain, quoted and block (| and
# >) scalars, lists (block or flow), typed as the YAML loader types them:
# credentials[:port] is an Integer, credentials[:aws] a nested store,
# credentials[:hosts] an Array. Timestamps and dates stay Strings.
#
# This file is loaded only by apps that have credentials (and by the CLI).
require_relative "base64"
require_relative "secure_random"
require_relative "aes_gcm"

module Rusp
  class CredentialsError < StandardError; end

  # The parsed YAML: each node by its dotted path ("aws.access_key_id",
  # "hosts.0"), with its kind -- str, int, float, true, false, nil, sym,
  # map or list -- and its text (an int in decimal, a float as Float#to_s,
  # a list its length). Strings only, so the table stays typed.
  class CredentialTree
    attr_reader :kinds, :texts

    def initialize
      @kinds = { "" => "" }
      @kinds.delete("")
      @texts = { "" => "" }
      @texts.delete("")
    end

    #: (String, String, String) -> void
    def put(path, kind, text)
      @kinds[path] = kind
      @texts[path] = text
    end

    #: (String) -> String
    def kind(path)
      @kinds[path].to_s
    end

    #: (String) -> String
    def text(path)
      @texts[path].to_s
    end

    # The names directly under a map ("" for the top level).
    #: (String) -> Array[String]
    def children(prefix)
      out = [""]
      out.pop
      @kinds.each_key do |p|
        next unless p.start_with?(prefix) && p.bytesize > prefix.bytesize
        rest = p.byteslice(prefix.bytesize, p.bytesize - prefix.bytesize).to_s
        out << rest unless rest.include?(".")
      end
      out
    end
  end

  # The decrypted credentials, or one nested mapping of them: what
  # Rusp.credentials and credentials[:aws] answer. Values come back as
  # their YAML types (String, Integer, Float, true, false, nil, Symbol, an
  # Array for a list, a CredentialStore for a mapping).
  class CredentialStore
    #: (Rusp::CredentialTree, String) -> void
    def initialize(tree, prefix)
      @tree = tree
      @prefix = prefix
    end

    # credentials[:api_key], credentials[:aws][:access_key_id]
    def [](key)
      value_at(@prefix + key.to_s)
    end

    # credentials.fetch(:api_key) raises KeyError when it is not set;
    # fetch(:api_key, "default") answers the default instead.
    def fetch(key, default = nil)
      path = @prefix + key.to_s
      return value_at(path) if @tree.kinds.key?(path)
      raise KeyError, "key not found: :#{key}" if default.nil?
      default
    end

    # dig(:aws, :access_key_id), dig(:hosts, 0) -> the value there, or nil.
    def dig(*keys)
      value_at(@prefix + keys.map(&:to_s).join("."))
    end

    #: (untyped) -> bool
    def key?(key)
      @tree.kinds.key?(@prefix + key.to_s)
    end

    # The names at this level, as Symbols (as Strings when `rusp build`
    # could not read the file to list them).
    def keys
      @tree.children(@prefix).map { |n| Credentials.symbol(n) }
    end

    # This level as a Hash: Symbol keys, nested Hashes and Arrays.
    def to_h
      Credentials.plain_map(@tree, @prefix)
    end

    def config
      to_h
    end

    # The nested mapping of that name (empty when there is none).
    #: (untyped) -> Rusp::CredentialStore
    def section(name)
      CredentialStore.new(@tree, @prefix + name.to_s + ".")
    end

    # credentials.aws!: the nested mapping, KeyError when it is blank.
    #: (String) -> Rusp::CredentialStore
    def section!(name)
      raise KeyError, ":#{name} is blank" if Credentials.blank_at(@tree, @prefix + name)
      section(name)
    end

    # credentials.api_key!: the value, KeyError when it is blank.
    def value!(name)
      raise KeyError, ":#{name} is blank" if Credentials.blank_at(@tree, @prefix + name)
      value_at(@prefix + name)
    end

    # credentials.api_key?: set and not blank.
    #: (String) -> bool
    def value?(name)
      !Credentials.blank_at(@tree, @prefix + name)
    end

    # The typed readers `rusp build` generates methods with, for a name
    # whose values are all of one kind (nil when it is absent).
    #: (String) -> String?
    def string_at(name)
      path = @prefix + name
      @tree.kind(path) == "str" ? @tree.text(path) : nil
    end

    #: (String) -> String
    def string_at!(name)
      v = string_at(name)
      raise KeyError, ":#{name} is blank" if v.nil? || v.strip.empty?
      v
    end

    #: (String) -> Integer?
    def integer_at(name)
      path = @prefix + name
      @tree.kind(path) == "int" ? @tree.text(path).to_i : nil
    end

    #: (String) -> Float?
    def float_at(name)
      path = @prefix + name
      @tree.kind(path) == "float" ? Credentials.float(@tree.text(path)) : nil
    end

    #: (String) -> bool
    def bool_at(name)
      @tree.kind(@prefix + name) == "true"
    end

    def value_at(path)
      case @tree.kind(path)
      when "str" then @tree.text(path)
      when "int" then @tree.text(path).to_i
      when "float" then Credentials.float(@tree.text(path))
      when "true" then true
      when "false" then false
      when "sym" then Credentials.symbol(@tree.text(path))
      when "map" then CredentialStore.new(@tree, path + ".")
      when "list" then Credentials.list(@tree, path, false)
      end
    end
  end

  module Credentials
    MAIN = "config/credentials.yml.enc"
    MASTER_KEY = "config/master.key"
    @@encrypted = ""
    @@env_encrypted = { "" => "" }
    @@store = nil
    @@block_end = 0
    @@eof_newline = true
    @@symbols = { "_" => :_ }
    @@symbols.delete("_")

    # The main encrypted file (`rusp build`).
    #: (String) -> void
    def self.embed(blob)
      @@encrypted = blob
      @@store = nil
    end

    # An environment's encrypted file (`rusp build`).
    #: (String, String) -> void
    def self.embed_env(env, blob)
      @@env_encrypted[env] = blob
      @@store = nil
    end

    def self.encrypted
      @@encrypted
    end

    #: () -> String
    def self.env_name
      e = ENV["RUSP_ENV"].to_s
      e.empty? ? "development" : e
    end

    # An environment's own files.
    #: (String) -> String
    def self.env_content_path(env)
      "config/credentials/#{env}.yml.enc"
    end

    #: (String) -> String
    def self.env_key_path(env)
      "config/credentials/#{env}.key"
    end

    # The key from the environment: RUSP_MASTER_KEY, else RAILS_MASTER_KEY.
    #: () -> String
    def self.env_key
      k = ENV["RUSP_MASTER_KEY"].to_s.strip
      return k unless k.empty?
      ENV["RAILS_MASTER_KEY"].to_s.strip
    end

    # The name of the variable env_key read ("" when neither is set).
    #: () -> String
    def self.env_key_name
      return "RUSP_MASTER_KEY" unless ENV["RUSP_MASTER_KEY"].to_s.strip.empty?
      return "RAILS_MASTER_KEY" unless ENV["RAILS_MASTER_KEY"].to_s.strip.empty?
      ""
    end

    # The key file for a content file: RUSP_MASTER_KEY_FILE, else an
    # environment's own key next to its own file, else config/master.key.
    #: (String) -> String
    def self.key_path_for(content)
      f = ENV["RUSP_MASTER_KEY_FILE"].to_s
      return f unless f.empty?
      if content.start_with?("config/credentials/") && content.end_with?(".yml.enc")
        k = content.delete_suffix(".yml.enc") + ".key"
        return k if File.exist?(k)
      end
      MASTER_KEY
    end

    # The key for a content file: the environment's, else its key file's
    # ("" when there is none).
    #: (String) -> String
    def self.key_for(content)
      k = env_key
      return k unless k.empty?
      f = key_path_for(content)
      File.exist?(f) ? File.read(f).strip : ""
    end

    # The key of config/credentials.yml.enc.
    #: () -> String
    def self.master_key
      key_for(MAIN)
    end

    # A new key: 16 random bytes as 32 hex characters.
    #: () -> String
    def self.generate_key
      SecureRandom.hex(16)
    end

    # A new secret_key_base: 64 random bytes in hex.
    #: () -> String
    def self.generate_secret
      SecureRandom.hex(64)
    end

    # A key of the earlier format (AES-256: 64 hex characters).
    #: (String) -> bool
    def self.legacy_key?(hex)
      hex.match?(/\A[0-9a-fA-F]{64}\z/)
    end

    #: (String) -> String
    def self.key_bytes(hex)
      return [hex].pack("H*").b if hex.match?(/\A[0-9a-fA-F]{32}\z/) || legacy_key?(hex)
      raise CredentialsError, "Encryption key must be exactly 32 characters."
    end

    # The file's text for `plain`: AES-128-GCM of Marshal(plain) under a
    # 32-character key (or the earlier format under a 64-character one).
    #: (String, String) -> String
    def self.encrypt(plain, key_hex)
      key = key_bytes(key_hex)
      data = legacy_key?(key_hex) ? plain.b : Credentials.marshal_string(plain)
      iv = SecureRandom.random_bytes(12)
      sealed = Crypto.seal(key, iv, "", data)
      n = sealed.bytesize - 16
      ct = sealed.byteslice(0, n).to_s
      tag = sealed.byteslice(n, 16).to_s
      Base64.strict_encode64(ct) + "--" + Base64.strict_encode64(iv) + "--" + Base64.strict_encode64(tag)
    end

    #: (String, String) -> String
    def self.decrypt(blob, key_hex)
      key = key_bytes(key_hex)
      parts = blob.strip.split("--")
      raise CredentialsError, "the credentials are not in ciphertext--iv--tag form" unless parts.size == 3
      begin
        ct = Base64.strict_decode64(parts[0].to_s)
        iv = Base64.strict_decode64(parts[1].to_s)
        tag = Base64.strict_decode64(parts[2].to_s)
      rescue ArgumentError
        raise CredentialsError, "the credentials are not valid base64"
      end
      raise CredentialsError, "the credentials' IV must be 12 bytes and the tag 16" unless iv.bytesize == 12 && tag.bytesize == 16
      plain = Crypto.open(key, iv, "", ct + tag)
      raise CredentialsError, "Couldn't decrypt the credentials. Perhaps you passed the wrong key?" if plain.nil?
      return plain.force_encoding(Encoding::UTF_8) if legacy_key?(key_hex)
      Credentials.unmarshal_string(plain)
    end

    # ---- Marshal of one String --------------------------------------------------------
    #
    # Format 4.8: "\x04\x08", then `"` length bytes for a binary String,
    # or `I"` length bytes followed by its encoding as an instance
    # variable (:E true for UTF-8, :E false for US-ASCII, :encoding "name"
    # for another).

    #: (String) -> String
    def self.marshal_string(s)
      b = s.b
      "\x04\x08I\"".b + Credentials.marshal_int(b.bytesize) + b + "\x06:\x06ET".b
    end

    # Marshal's integer: 0, n + 5 up to 122, else a byte count and the
    # bytes, least significant first.
    #: (Integer) -> String
    def self.marshal_int(n)
      return "\x00".b if n == 0
      return [n + 5].pack("C").b if n < 123
      bytes = [0]
      bytes.pop
      v = n
      while v > 0
        bytes << (v & 0xff)
        v >>= 8
      end
      ([bytes.size] + bytes).pack("C*").b
    end

    #: (String) -> String
    def self.unmarshal_string(bin)
      bad = "the decrypted credentials are not a serialized String"
      raise CredentialsError, bad unless bin.bytesize >= 4 && bin.getbyte(0) == 4 && bin.getbyte(1) == 8
      pos = 2
      ivars = bin.getbyte(pos) == 73 # I
      pos += 1 if ivars
      raise CredentialsError, bad unless bin.getbyte(pos) == 34 # "
      r = Credentials.unmarshal_int(bin, pos + 1)
      len = r[0]
      pos = r[1]
      raise CredentialsError, bad if len < 0 || pos + len > bin.bytesize
      s = bin.byteslice(pos, len).to_s
      pos += len
      if ivars
        r = Credentials.unmarshal_int(bin, pos)
        count = r[0]
        pos = r[1]
        i = 0
        while i < count
          pos = Credentials.unmarshal_skip(bin, pos) # the name (:E, :encoding)
          pos = Credentials.unmarshal_skip(bin, pos) # its value
          i += 1
        end
      end
      s.force_encoding(Encoding::UTF_8)
    end

    # [value, the position after it]
    #: (String, Integer) -> Array[Integer]
    def self.unmarshal_int(bin, pos)
      raise CredentialsError, "the decrypted credentials are cut short" if pos >= bin.bytesize
      c = bin.getbyte(pos).to_i
      c -= 256 if c > 127
      return [0, pos + 1] if c == 0
      return [c - 5, pos + 1] if c > 4
      return [c + 5, pos + 1] if c < -4
      if c > 0
        raise CredentialsError, "the decrypted credentials are cut short" if pos + c >= bin.bytesize
        v = 0
        j = c
        while j > 0
          v = (v << 8) | bin.getbyte(pos + j).to_i
          j -= 1
        end
        return [v, pos + 1 + c]
      end
      [-1, pos + 1 - c]
    end

    # The position after one symbol, symbol link, true/false/nil or raw
    # String (what an encoding instance variable holds).
    #: (String, Integer) -> Integer
    def self.unmarshal_skip(bin, pos)
      raise CredentialsError, "the decrypted credentials are cut short" if pos >= bin.bytesize
      t = bin.getbyte(pos).to_i
      return pos + 1 if t == 84 || t == 70 || t == 48 # T F 0
      if t == 58 || t == 34 # : "
        r = Credentials.unmarshal_int(bin, pos + 1)
        return r[1] + r[0]
      end
      return Credentials.unmarshal_int(bin, pos + 1)[1] if t == 59 # ; (a symbol link)
      raise CredentialsError, "the decrypted credentials are not a serialized String"
    end

    # ---- YAML -------------------------------------------------------------------------

    # The scalars of the credentials as text: "a: 1\nb:\n  c: x\n" ->
    # {"a" => "1", "b.c" => "x"} (what the commands print; null values
    # and mappings are left out, a list's items are "hosts.0", ...).
    #: (String) -> Hash[String, String]
    def self.parse(text)
      t = Credentials.tree(text)
      out = { "" => "" }
      out.delete("")
      t.kinds.each do |path, kind|
        next if kind == "map" || kind == "list" || kind == "nil"
        out[path] = t.text(path)
      end
      out
    end

    # The YAML of the credentials, as a CredentialTree: nested mappings,
    # plain, quoted and block (| and >) scalars, lists (block or [a, b]),
    # {a: 1} mappings; plain scalars typed as the YAML loader types them.
    #: (String) -> Rusp::CredentialTree
    def self.tree(text)
      t = CredentialTree.new
      lines = text.split("\n", -1)
      @@eof_newline = text.end_with?("\n")
      lines.pop if @@eof_newline
      indents = [-1]
      prefixes = [""]
      counters = { "" => 0 }
      i = 0
      while i < lines.size
        line = lines[i].to_s.delete_suffix("\r")
        s = line.strip
        if s.empty? || s.start_with?("#") || s == "---" || s == "..."
          i += 1
          next
        end
        ind = line.bytesize - line.lstrip.bytesize
        item_line = s == "-" || s.start_with?("- ")
        # (a list may sit at its key's own indentation)
        while indents.size > 1 && (ind < indents.last.to_i || (ind == indents.last.to_i && !item_line))
          indents.pop
          prefixes.pop
        end
        prefix = prefixes.last.to_s
        parent = prefix.delete_suffix(".")
        if item_line
          raise CredentialsError, "credentials line #{i + 1}: a list item outside a mapping" if prefix.empty?
          raise CredentialsError, "credentials line #{i + 1}: a list item inside a mapping" if t.kind(parent) == "map"
          n = counters[prefix] || 0
          counters[prefix] = n + 1
          t.put(parent, "list", (n + 1).to_s)
          item = s.delete_prefix("-").strip
          path = prefix + n.to_s
          m = item.match(/\A("(?:[^"\\]|\\.)*"|'(?:[^']|'')*'|[\w.-]+)\s*:(?:\s+(.*))?\z/)
          if m && !item.start_with?("[") && !item.start_with?("{")
            # "- name: a": a mapping, its other keys on the lines below at the column of "name"
            col = ind + (s.bytesize - s.delete_prefix("-").lstrip.bytesize)
            t.put(path, "map", "")
            indents << col - 1
            prefixes << path + "."
            i = Credentials.tree_entry(t, lines, i, col, path + ".", m[1].to_s, m[2].to_s, indents, prefixes)
          else
            Credentials.tree_value(t, path, item, i)
            i += 1
          end
          next
        end
        m = s.match(/\A("(?:[^"\\]|\\.)*"|'(?:[^']|'')*'|:?[\w.-]+)\s*:(?:\s+(.*))?\z/)
        raise CredentialsError, "credentials line #{i + 1}: cannot read #{s.split(":").first.to_s.strip}:" if m.nil?
        raise CredentialsError, "credentials line #{i + 1}: a key inside a list" if t.kind(parent) == "list"
        t.put(parent, "map", "") unless parent.empty?
        i = Credentials.tree_entry(t, lines, i, ind, prefix, m[1].to_s, m[2].to_s, indents, prefixes)
      end
      t
    end

    # One `key: value` at lines[i] (indented ind) under prefix; answers the
    # index of the line after it.
    #: (Rusp::CredentialTree, Array[String], Integer, Integer, String, String, String, Array[Integer], Array[String]) -> Integer
    def self.tree_entry(t, lines, i, ind, prefix, rawkey, rawrest, indents, prefixes)
      key = rawkey
      key = Credentials.quoted(key) if key.start_with?("\"") || key.start_with?("'")
      key = key.delete_prefix(":")
      rest = rawrest.strip
      full = prefix + key
      if rest.empty? || rest.start_with?("#")
        # a mapping or a list follows (or nothing: null)
        t.put(full, "nil", "")
        indents << ind
        prefixes << full + "."
        return i + 1
      end
      if rest.match?(/\A[|>][+-]?\d?\s*(#.*)?\z/)
        t.put(full, "str", Credentials.block_scalar(lines, i + 1, ind, rest))
        return @@block_end
      end
      Credentials.tree_value(t, full, rest, i)
      i + 1
    end

    # A value written on its key's line: a quoted or plain scalar, or a
    # flow list / mapping ([a, b], {a: 1}).
    #: (Rusp::CredentialTree, String, String, Integer) -> void
    def self.tree_value(t, path, raw, i)
      v = raw.strip
      if v.start_with?("[") || v.start_with?("{")
        v = v.sub(/\s+#[^\]}]*\z/, "")
        close = v.start_with?("[") ? "]" : "}"
        raise CredentialsError, "credentials line #{i + 1}: an unclosed #{v[0]}" unless v.end_with?(close)
        items = Credentials.flow_items(v.byteslice(1, v.bytesize - 2).to_s)
        if close == "]"
          t.put(path, "list", items.size.to_s)
          items.each_with_index { |it, k| Credentials.tree_value(t, path + "." + k.to_s, it, i) }
        else
          t.put(path, "map", "")
          items.each do |it|
            m = it.match(/\A("(?:[^"\\]|\\.)*"|'(?:[^']|'')*'|:?[\w.-]+)\s*:(?:\s+(.*))?\z/)
            raise CredentialsError, "credentials line #{i + 1}: cannot read #{it}" if m.nil?
            k = m[1].to_s
            k = Credentials.quoted(k) if k.start_with?("\"") || k.start_with?("'")
            Credentials.tree_value(t, path + "." + k.delete_prefix(":"), m[2].to_s, i)
          end
        end
        return
      end
      if v.start_with?("\"") || v.start_with?("'")
        t.put(path, "str", Credentials.quoted(v))
        return
      end
      v = v.sub(/\s+#.*\z/, "")
      kind = Credentials.plain_kind(v)
      t.put(path, kind, Credentials.plain_text(v, kind))
    end

    # "a, 'b, c', d" -> ["a", "'b, c'", "d"]
    #: (String) -> Array[String]
    def self.flow_items(inner)
      out = [""]
      out.pop
      cur = +""
      quote = ""
      inner.each_char do |c|
        if !quote.empty?
          quote = "" if c == quote
          cur << c
        elsif c == "\"" || c == "'"
          quote = c
          cur << c
        elsif c == ","
          out << cur.strip
          cur = +""
        else
          cur << c
        end
      end
      out << cur.strip unless cur.strip.empty?
      out
    end

    # The type the YAML loader gives a plain scalar (its scalar scanner's
    # rules): nil, true, false, int (decimal, 0b, 0x, leading-0 octal,
    # _ and , separators, base 60), float (1.5, .5, 1.0e+3, .inf, .nan),
    # sym (:name); else str. Timestamps and dates stay Strings.
    #: (String) -> String
    def self.plain_kind(s)
      return "nil" if s.empty?
      if Credentials.wordlike?(s)
        return "str" if s.length > 5
        d = s.downcase
        return "nil" if s == "~" || d == "null"
        return "true" if d == "yes" || d == "true" || d == "on"
        return "false" if d == "no" || d == "false" || d == "off"
        return "str"
      end
      return "float" if s.match?(/\A\+?\.(inf|Inf|INF)\z/) || s.match?(/\A-\.(inf|Inf|INF)\z/) || s.match?(/\A\.(nan|NaN|NAN)\z/)
      return "sym" if s.bytesize > 1 && s.start_with?(":")
      return "int" if s.match?(/\A[-+]?[0-9][0-9_]*(:[0-5]?[0-9]){1,2}\z/)
      return "float" if s.match?(/\A[-+]?[0-9][0-9_]*(:[0-5]?[0-9]){1,2}\.[0-9_]*\z/)
      if s.match?(/\A[-+]?([0-9][0-9_,]*)?\.[0-9]*([eE][-+][0-9]+)?\z/)
        return s.match?(/\A[-+]?\.\z/) ? "str" : "float"
      end
      return "int" if s.match?(/\A[-+]?0b[_,]*[0-1][0-1_,]*\z/) || s.match?(/\A[-+]?0[_,]*[0-7][0-7_,]*\z/) ||
                      s.match?(/\A[-+]?(0|[1-9]([0-9]|,[0-9]|_[0-9])*)\z/) || s.match?(/\A[-+]?0x[_,]*[0-9a-fA-F][0-9a-fA-F_,]*\z/)
      "str"
    end

    # The loader's first test: text that starts like a word (a letter,
    # "_", a space or one of !@#$%^&*(){}<>|/\~;=, possibly after one
    # character that is not a digit, ".", ":" or "-").
    #: (String) -> bool
    def self.wordlike?(s)
      return true if Credentials.wordlike_char?(s.getbyte(0).to_i)
      b = s.getbyte(0).to_i
      return false if (b >= 48 && b <= 57) || b == 46 || b == 58 || b == 45
      s.bytesize > 1 && Credentials.wordlike_char?(s.getbyte(1).to_i)
    end

    #: (Integer) -> bool
    def self.wordlike_char?(b)
      return true if (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b >= 128
      "_ \t!@#$%^&*(){}<>|/\\~;=".include?(b.chr)
    end

    # A plain scalar's text for its kind: an int in decimal, a float as
    # Float#to_s ("Infinity", "NaN"), a symbol's name.
    #: (String, String) -> String
    def self.plain_text(s, kind)
      case kind
      when "int"
        return Credentials.base60(s).to_i.to_s if s.include?(":")
        Credentials.integer(s.delete(",_")).to_s
      when "float"
        d = s.downcase
        return "Infinity" if d == ".inf" || d == "+.inf"
        return "-Infinity" if d == "-.inf"
        return "NaN" if d == ".nan"
        return Credentials.base60(s).to_f.to_s if s.include?(":")
        s.delete(",_").sub(/\.([Ee])/, "\\1").sub(/\.\z/, "").to_f.to_s
      when "sym"
        n = s.delete_prefix(":")
        if n.bytesize >= 2 && (n.start_with?("\"") || n.start_with?("'"))
          q = n[0].to_s
          j = n.index(q, 1)
          n = n[1, j - 1].to_s.delete_prefix(":") if j
        end
        n
      when "nil" then ""
      else s
      end
    end

    # "-0x1F" -> -31, "0755" -> 493, "0b11" -> 3
    #: (String) -> Integer
    def self.integer(s)
      neg = s.start_with?("-")
      d = s.delete_prefix("-").delete_prefix("+")
      v = if d.start_with?("0b")
            d.byteslice(2, d.bytesize - 2).to_s.to_i(2)
          elsif d.start_with?("0x")
            d.byteslice(2, d.bytesize - 2).to_s.to_i(16)
          elsif d.start_with?("0") && d.bytesize > 1
            d.byteslice(1, d.bytesize - 1).to_s.to_i(8)
          else
            d.to_i
          end
      neg ? -v : v
    end

    # Base 60, as the loader reads it: the fields are hours, minutes and
    # seconds from the left ("1:30" -> 5400, "1:02:03" -> 3723).
    #: (String) -> Float
    def self.base60(s)
      v = 0.0
      mult = [3600.0, 60.0, 1.0]
      s.delete("_").split(":").each_with_index { |p, e| v += p.to_f * mult[e].to_f }
      v
    end

    # ---- values ------------------------------------------------------------------------

    # The store over a YAML text.
    #: (String) -> Rusp::CredentialStore
    def self.load(text)
      CredentialStore.new(Credentials.tree(text), "")
    end

    # Names as Symbols: `rusp build` lists the ones the decrypted files
    # hold (keys and :symbol values); another stays a String.
    #: (Hash[String, Symbol]) -> void
    def self.symbols(table)
      table.each { |k, v| @@symbols[k] = v }
    end

    def self.symbol(name)
      sym = @@symbols[name]
      sym.nil? ? name : sym
    end

    #: (String) -> Float
    def self.float(text)
      return 1.0 / 0.0 if text == "Infinity"
      return -1.0 / 0.0 if text == "-Infinity"
      return 0.0 / 0.0 if text == "NaN"
      text.to_f
    end

    # A list's items; plain: mappings as Hashes (to_h) rather than stores.
    def self.list(t, path, plain)
      out = []
      n = t.text(path).to_i
      k = 0
      while k < n
        p = path + "." + k.to_s
        if plain
          out << Credentials.plain_at(t, p)
        else
          out << CredentialStore.new(t, "").value_at(p)
        end
        k += 1
      end
      out
    end

    # A mapping as a Hash: Symbol keys, nested Hashes and Arrays.
    def self.plain_map(t, prefix)
      out = {}
      t.children(prefix).each { |n| out[Credentials.symbol(n)] = Credentials.plain_at(t, prefix + n) }
      out
    end

    def self.plain_at(t, path)
      kind = t.kind(path)
      return Credentials.plain_map(t, path + ".") if kind == "map"
      return Credentials.list(t, path, true) if kind == "list"
      CredentialStore.new(t, "").value_at(path)
    end

    # Blank as the app's `name!` and `name?` read it: absent, nil, false,
    # whitespace, or an empty mapping or list.
    #: (Rusp::CredentialTree, String) -> bool
    def self.blank_at(t, path)
      case t.kind(path)
      when "", "nil", "false" then true
      when "str" then t.text(path).strip.empty?
      when "map" then t.children(path + ".").empty?
      when "list" then t.text(path).to_i == 0
      else false
      end
    end

    # A | or > scalar from lines[start] (the index of the line after it
    # goes in @@block_end).
    #: (Array[String], Integer, Integer, String) -> String
    def self.block_scalar(lines, start, parent, head)
      folded = head.start_with?(">")
      chomp = head.include?("-") ? "strip" : (head.include?("+") ? "keep" : "clip")
      body = [""]
      body.pop
      ind = -1
      last = -1
      j = start
      while j < lines.size
        l = lines[j].to_s.delete_suffix("\r")
        if l.strip.empty?
          body << ""
          j += 1
          next
        end
        li = l.bytesize - l.lstrip.bytesize
        break if li <= parent
        ind = li if ind < 0
        break if li < ind
        body << l.byteslice(ind, l.bytesize - ind).to_s
        last = j
        j += 1
      end
      # blank lines after the scalar belong to what follows
      trailing = 0
      trailing += 1 while trailing < body.size && body[body.size - 1 - trailing].to_s.empty?
      kept = body.first(body.size - trailing)
      text = +""
      if folded
        # a line break between two lines becomes a space; each blank line
        # a line break (more-indented lines keep theirs)
        k = 0
        while k < kept.size
          cur = kept[k].to_s
          if k > 0
            prev = kept[k - 1].to_s
            if cur.empty?
              text << "\n"
            elsif !prev.empty?
              text << (cur.start_with?(" ") || prev.start_with?(" ") ? "\n" : " ")
            end
          end
          text << cur
          k += 1
        end
      else
        text << kept.join("\n")
      end
      # (the document's last line, with no line break after it, has none)
      text << "\n" if chomp != "strip" && !kept.empty? && (@@eof_newline || last < lines.size - 1)
      text << ("\n" * trailing) if chomp == "keep"
      @@block_end = j
      text
    end

    # A quoted scalar's text: "double quoted" (with escapes) or 'single
    # quoted' (anything after the closing quote is dropped).
    #: (String) -> String
    def self.quoted(raw)
      v = raw.strip
      if v.start_with?("\"")
        out = +""
        i = 1
        while i < v.length
          c = v[i].to_s
          break if c == "\""
          if c == "\\" && i + 1 < v.length
            e = v[i + 1].to_s
            i += 1
            case e
            when "n" then out << "\n"
            when "t" then out << "\t"
            when "r" then out << "\r"
            when "0" then out << "\0"
            when "u", "x", "U"
              w = e == "x" ? 2 : (e == "u" ? 4 : 8)
              hex = v[i + 1, w].to_s
              if hex.match?(/\A[0-9a-fA-F]+\z/) && hex.length == w
                out << Credentials.utf8(hex.to_i(16))
                i += w
              else
                out << e
              end
            else out << e
            end
          else
            out << c
          end
          i += 1
        end
        return out
      end
      if v.start_with?("'")
        out = +""
        i = 1
        while i < v.length
          c = v[i].to_s
          if c == "'"
            break unless v[i + 1].to_s == "'"
            i += 1
          end
          out << c
          i += 1
        end
        return out
      end
      v
    end

    # A code point as UTF-8.
    #: (Integer) -> String
    def self.utf8(c)
      b = [c]
      if c >= 0x10000
        b = [0xf0 | (c >> 18), 0x80 | ((c >> 12) & 0x3f), 0x80 | ((c >> 6) & 0x3f), 0x80 | (c & 0x3f)]
      elsif c >= 0x800
        b = [0xe0 | (c >> 12), 0x80 | ((c >> 6) & 0x3f), 0x80 | (c & 0x3f)]
      elsif c >= 0x80
        b = [0xc0 | (c >> 6), 0x80 | (c & 0x3f)]
      end
      b.pack("C*").force_encoding(Encoding::UTF_8)
    end

    # ---- the app's credentials ----------------------------------------------------------

    # The encrypted file the app reads for the current environment
    # (its own file when the binary embeds one) and its text.
    #: () -> Array[String]
    def self.current_file
      env = env_name
      blob = @@env_encrypted[env]
      return [env_content_path(env), blob.to_s] if !env.empty? && blob && !blob.empty?
      [MAIN, @@encrypted]
    end

    # The message when there is no key for `content`.
    #: (String) -> String
    def self.missing_key_message(content)
      "Missing encryption key to decrypt file with. Ask your team for your master key and write it to " \
        "#{key_path_for(content)} or put it in the ENV['RAILS_MASTER_KEY'] (or RUSP_MASTER_KEY)."
    end

    #: () -> bool
    def self.key_required?
      ENV["RUSP_REQUIRE_MASTER_KEY"] == "1"
    end

    # The decrypted credentials of the current environment. No key: empty,
    # or CredentialsError under config.require_master_key; a wrong key:
    # CredentialsError.
    def self.store
      s = @@store
      return s if s
      f = Credentials.current_file
      path = f[0].to_s
      blob = f[1].to_s
      key = key_for(path)
      if key.empty?
        raise CredentialsError, missing_key_message(path) if key_required?
        s = Credentials.load("")
      elsif blob.strip.empty?
        s = Credentials.load("")
      else
        begin
          plain = decrypt(blob, key)
        rescue CredentialsError => e
          raise CredentialsError, "Couldn't decrypt #{path}. Perhaps you passed the wrong key?" if e.message.start_with?("Couldn't decrypt")
          raise CredentialsError, "#{path}: #{e.message}"
        end
        s = Credentials.load(plain)
      end
      @@store = s
      s
    end

    # At boot: under config.require_master_key, stop when there is no key.
    #: () -> void
    def self.boot_check
      return unless key_required?
      path = Credentials.current_file[0].to_s
      return unless key_for(path).empty?
      $stderr.puts missing_key_message(path)
      exit(1)
    end
  end

  def self.credentials
    Credentials.store
  end
end

module Rusp
  # credentials[:secret_key_base] backs Rusp.secret when SECRET_KEY_BASE
  # is not set ("" when there are no credentials or no master key).
  #: () -> String
  def self.credentials_secret_key_base
    v = Credentials.store["secret_key_base"]
    v.nil? ? "" : v.to_s
  rescue CredentialsError
    ""
  end

  # config.require_master_key: checked once at boot.
  #: () -> void
  def self.credentials_boot_check
    Credentials.boot_check
  end
end
