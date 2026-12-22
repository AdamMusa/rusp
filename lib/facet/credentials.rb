# Encrypted credentials, as in Rails:
#
#   facet credentials:edit        # decrypts config/credentials.yml.enc into
#                                 # $EDITOR, re-encrypts on save
#   Facet.credentials[:api_key]   # in the app
#   Facet.credentials.dig(:aws, :access_key_id)
#
# The file is AES-256-GCM (OpenSSL, through Spinel's openssl package):
# base64(ciphertext)--base64(iv)--base64(auth tag), the same layout Rails
# uses. The key is 32 random bytes in hex, from FACET_MASTER_KEY or
# config/master.key (never commit it). `facet build` embeds the encrypted
# file in the binary, so a deploy is still one file plus the key.
#
# The plaintext is a YAML subset: `key: value` lines, and one level of
# nesting (`aws:` then indented `access_key_id: ...`), read as
# "aws.access_key_id". Values are Strings.
#
# This file is loaded only by apps that have credentials (and by the CLI),
# so the default runtime does not link OpenSSL.
require "openssl"
require "base64"

module Facet
  class CredentialsError < StandardError; end

  class CredentialStore
    #: (Hash[String, String]) -> void
    def initialize(data)
      @data = data
    end

    # credentials[:api_key] -> "..." or nil
    #: (untyped) -> String?
    def [](key)
      @data[key.to_s]
    end

    def fetch(key, default = nil)
      v = @data[key.to_s]
      return v unless v.nil?
      raise CredentialsError, "credential #{key} is not set" if default.nil?
      default
    end

    def dig(*keys)
      @data[keys.map(&:to_s).join(".")]
    end

    def key?(key)
      @data.key?(key.to_s)
    end

    def keys
      @data.keys
    end

    def to_h
      @data
    end
  end

  module Credentials
    CIPHER = "aes-256-gcm"
    @@encrypted = ""
    @@store = nil

    def self.embed(blob)
      @@encrypted = blob
      @@store = nil
    end

    def self.encrypted
      @@encrypted
    end

    # The master key: FACET_MASTER_KEY, else config/master.key.
    #: () -> String
    def self.master_key
      k = ENV["FACET_MASTER_KEY"].to_s.strip
      return k unless k.empty?
      f = ENV["FACET_MASTER_KEY_FILE"] || "config/master.key"
      File.exist?(f) ? File.read(f).strip : ""
    end

    #: () -> String
    def self.generate_key
      OpenSSL::Random.random_bytes(32).unpack1("H*")
    end

    #: (String) -> String
    def self.key_bytes(hex)
      raise CredentialsError, "the master key must be 64 hex characters" unless hex.match?(/\A[0-9a-fA-F]{64}\z/)
      [hex].pack("H*")
    end

    #: (String, String) -> String
    def self.encrypt(plain, key_hex)
      c = OpenSSL::Cipher.new(CIPHER)
      c.encrypt
      c.key = key_bytes(key_hex)
      iv = OpenSSL::Random.random_bytes(12)
      c.iv = iv
      c.auth_data = ""
      ct = c.update(plain) + c.final
      Base64.strict_encode64(ct) + "--" + Base64.strict_encode64(iv) + "--" + Base64.strict_encode64(c.auth_tag)
    end

    #: (String, String) -> String
    def self.decrypt(blob, key_hex)
      parts = blob.strip.split("--")
      raise CredentialsError, "credentials are not in ciphertext--iv--tag form" unless parts.size == 3
      begin
        ct = Base64.strict_decode64(parts[0].to_s)
        iv = Base64.strict_decode64(parts[1].to_s)
        tag = Base64.strict_decode64(parts[2].to_s)
      rescue ArgumentError
        raise CredentialsError, "credentials are not valid base64"
      end
      c = OpenSSL::Cipher.new(CIPHER)
      c.decrypt
      c.key = key_bytes(key_hex)
      c.iv = iv
      c.auth_tag = tag
      c.auth_data = ""
      begin
        (c.update(ct) + c.final).force_encoding(Encoding::UTF_8)
      rescue OpenSSL::Cipher::CipherError
        raise CredentialsError, "cannot decrypt the credentials: wrong master key, or the file was modified"
      end
    end

    # "a: 1\nb:\n  c: x\n" -> {"a" => "1", "b.c" => "x"}
    #: (String) -> Hash[String, String]
    def self.parse(text)
      out = { "" => "" }
      out.delete("")
      group = ""
      text.each_line do |raw|
        line = raw.chomp
        s = line.strip
        next if s.empty? || s.start_with?("#") || s == "---"
        m = s.match(/\A([A-Za-z_][\w-]*):\s*(.*)\z/)
        raise CredentialsError, "credentials: cannot read line #{line.inspect}" if m.nil?
        k = m[1].to_s
        v = unquote(m[2].to_s.strip)
        nested = line.start_with?(" ") || line.start_with?("\t")
        if !nested && v.empty?
          group = k
        elsif nested && !group.empty?
          out[group + "." + k] = v
        else
          group = ""
          out[k] = v
        end
      end
      out
    end

    #: (String) -> String
    def self.unquote(v)
      if v.length >= 2 && ((v.start_with?("\"") && v.end_with?("\"")) || (v.start_with?("'") && v.end_with?("'")))
        inner = v[1, v.length - 2].to_s
        return v.start_with?("\"") ? inner.gsub("\\n", "\n").gsub("\\\"", "\"") : inner
      end
      v.sub(/\s+#.*\z/, "")
    end

    def self.store
      s = @@store
      return s if s
      blob = @@encrypted
      if blob.empty?
        s = CredentialStore.new(parse(""))
      else
        key = master_key
        raise CredentialsError, "credentials are encrypted but no key: set FACET_MASTER_KEY or add config/master.key" if key.empty?
        s = CredentialStore.new(parse(decrypt(blob, key)))
      end
      @@store = s
      s
    end
  end

  def self.credentials
    Credentials.store
  end
end
