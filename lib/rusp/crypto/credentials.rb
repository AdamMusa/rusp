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
# The plain text is YAML: nested mappings (read as dotted paths,
# "aws.access_key_id"), plain, quoted and block (| and >) scalars, and
# lists of scalars ("hosts.0"). Values are Strings; a key with a null or
# empty value is absent.
#
# This file is loaded only by apps that have credentials (and by the CLI).
require_relative "base64"
require_relative "secure_random"
require_relative "aes_gcm"

module Rusp
  class CredentialsError < StandardError; end

  # The decrypted credentials, or one nested mapping of them (section):
  # a flat table of dotted paths shared by every section.
  class CredentialStore
    #: (Hash[String, String], String) -> void
    def initialize(data, prefix)
      @data = data
      @prefix = prefix
    end

    # credentials[:api_key] -> "..." or nil (nil for a nested mapping: use
    # dig, or credentials.aws[:access_key_id])
    #: (untyped) -> String?
    def [](key)
      @data[@prefix + key.to_s]
    end

    # credentials.fetch(:api_key) raises KeyError when it is not set;
    # fetch(:api_key, "default") answers the default instead.
    def fetch(key, default = nil)
      v = @data[@prefix + key.to_s]
      return v unless v.nil?
      raise KeyError, "key not found: :#{key}" if default.nil?
      default
    end

    # dig(:aws, :access_key_id) -> the value at that path, or nil.
    def dig(*keys)
      @data[@prefix + keys.map(&:to_s).join(".")]
    end

    # A value or a nested mapping of that name.
    #: (untyped) -> bool
    def key?(key)
      k = @prefix + key.to_s
      return true if @data.key?(k)
      lead = k + "."
      found = false
      @data.each_key { |p| found = true if p.start_with?(lead) }
      found
    end

    # The names at this level (a nested mapping's name once).
    #: () -> Array[String]
    def keys
      out = [""]
      out.pop
      @data.each_key do |p|
        next unless p.start_with?(@prefix)
        name = p.byteslice(@prefix.bytesize, p.bytesize - @prefix.bytesize).to_s.split(".").first.to_s
        out << name unless out.include?(name)
      end
      out
    end

    # The values under this level, by dotted path from it.
    #: () -> Hash[String, String]
    def to_h
      return @data if @prefix.empty?
      out = { "" => "" }
      out.delete("")
      @data.each do |p, v|
        out[p.byteslice(@prefix.bytesize, p.bytesize - @prefix.bytesize).to_s] = v if p.start_with?(@prefix)
      end
      out
    end

    def config
      to_h
    end

    # The nested mapping of that name (empty when there is none):
    # credentials.section(:aws)[:access_key_id].
    #: (untyped) -> Rusp::CredentialStore
    def section(name)
      CredentialStore.new(@data, @prefix + name.to_s + ".")
    end

    # credentials.api_key!: the value, KeyError when it is blank.
    #: (String) -> String
    def value!(name)
      v = @data[@prefix + name]
      raise KeyError, ":#{name} is blank" if v.nil? || v.strip.empty?
      v
    end

    # credentials.aws!: the nested mapping, KeyError when there is none.
    #: (String) -> Rusp::CredentialStore
    def section!(name)
      raise KeyError, ":#{name} is blank" unless key?(name)
      section(name)
    end

    # credentials.api_key?: set and not blank.
    #: (String) -> bool
    def value?(name)
      v = @data[@prefix + name]
      !v.nil? && !v.strip.empty?
    end
  end

  module Credentials
    MAIN = "config/credentials.yml.enc"
    MASTER_KEY = "config/master.key"
    @@encrypted = ""
    @@env_encrypted = { "" => "" }
    @@store = nil
    @@block_end = 0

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

    # "a: 1\nb:\n  c: x\n" -> {"a" => "1", "b.c" => "x"}
    #: (String) -> Hash[String, String]
    def self.parse(text)
      out = { "" => "" }
      out.delete("")
      lines = text.split("\n", -1)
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
        if item_line
          raise CredentialsError, "credentials line #{i + 1}: a list item outside a mapping" if prefix.empty?
          n = counters[prefix] || 0
          counters[prefix] = n + 1
          item = s.delete_prefix("-").strip
          m = item.match(/\A([\w.-]+):(?:\s+(.*))?\z/)
          if m && !item.start_with?("\"") && !item.start_with?("'")
            v = Credentials.scalar(m[2].to_s)
            out[prefix + n.to_s + "." + m[1].to_s] = v unless v.nil?
          else
            v = Credentials.scalar(item)
            out[prefix + n.to_s] = v unless v.nil?
          end
          i += 1
          next
        end
        m = s.match(/\A("(?:[^"\\]|\\.)*"|'(?:[^']|'')*'|:?[\w.-]+)\s*:(?:\s+(.*))?\z/)
        raise CredentialsError, "credentials line #{i + 1}: cannot read #{s.split(":").first.to_s.strip}:" if m.nil?
        key = m[1].to_s
        key = Credentials.scalar(key).to_s if key.start_with?("\"") || key.start_with?("'")
        key = key.delete_prefix(":")
        rest = m[2].to_s.strip
        full = prefix + key
        if rest.empty? || rest.start_with?("#")
          indents << ind
          prefixes << full + "."
          i += 1
        elsif rest.match?(/\A[|>][+-]?\d?\s*(#.*)?\z/)
          out[full] = Credentials.block_scalar(lines, i + 1, ind, rest)
          i = @@block_end
        else
          v = Credentials.scalar(rest)
          out[full] = v unless v.nil?
          i += 1
        end
      end
      out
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
      text << "\n" if chomp != "strip" && !kept.empty?
      text << ("\n" * trailing) if chomp == "keep"
      @@block_end = j
      text
    end

    # One scalar: "double quoted" (with escapes), 'single quoted', or plain
    # (a trailing " # comment" dropped); nil for null, ~ and nothing.
    #: (String) -> String?
    def self.scalar(raw)
      v = raw.strip
      return nil if v.empty?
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
      v = v.sub(/\s+#.*\z/, "")
      return nil if v == "~" || v == "null" || v == "Null" || v == "NULL"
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
        s = CredentialStore.new(parse(""), "")
      elsif blob.strip.empty?
        s = CredentialStore.new(parse(""), "")
      else
        begin
          plain = decrypt(blob, key)
        rescue CredentialsError => e
          raise CredentialsError, "Couldn't decrypt #{path}. Perhaps you passed the wrong key?" if e.message.start_with?("Couldn't decrypt")
          raise CredentialsError, "#{path}: #{e.message}"
        end
        s = CredentialStore.new(parse(plain), "")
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
