# Encrypted credentials, as in Rails:
#
#   facet credentials:edit        # decrypts config/credentials.yml.enc into
#                                 # $EDITOR, re-encrypts on save
#   Facet.credentials[:api_key]   # in the app
#   Facet.credentials.dig(:aws, :access_key_id)
#
# The file is AES-256-GCM (Facet::Crypto: CommonCrypto's AES on macOS, the
# portable AES elsewhere, GCM in Facet's own code; no OpenSSL):
# base64(ciphertext)--base64(iv)--base64(auth tag), the same layout Rails
# uses, and the one earlier (OpenSSL-based) Facet versions wrote, so
# existing files still open. The key is 32 random bytes in hex, from
# FACET_MASTER_KEY or config/master.key (never commit it). `facet build`
# embeds the encrypted file in the binary, so a deploy is still one file
# plus the key.
#
# The plaintext is a YAML subset: `key: value` lines, and one level of
# nesting (`aws:` then indented `access_key_id: ...`), read as
# "aws.access_key_id". Values are Strings.
#
# This file is loaded only by apps that have credentials (and by the CLI).
require_relative "base64"
require_relative "secure_random"
require_relative "aes_gcm"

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
      SecureRandom.hex(32)
    end

    #: (String) -> String
    def self.key_bytes(hex)
      raise CredentialsError, "the master key must be 64 hex characters" unless hex.match?(/\A[0-9a-fA-F]{64}\z/)
      [hex].pack("H*").b
    end

    #: (String, String) -> String
    def self.encrypt(plain, key_hex)
      iv = SecureRandom.random_bytes(12)
      sealed = Crypto.seal(key_bytes(key_hex), iv, "", plain.b)
      n = sealed.bytesize - 16
      ct = sealed.byteslice(0, n).to_s
      tag = sealed.byteslice(n, 16).to_s
      Base64.strict_encode64(ct) + "--" + Base64.strict_encode64(iv) + "--" + Base64.strict_encode64(tag)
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
      raise CredentialsError, "credentials: the IV must be 12 bytes and the tag 16" unless iv.bytesize == 12 && tag.bytesize == 16
      plain = Crypto.open(key_bytes(key_hex), iv, "", ct + tag)
      raise CredentialsError, "cannot decrypt the credentials: wrong master key, or the file was modified" if plain.nil?
      plain.force_encoding(Encoding::UTF_8)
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

module Facet
  # credentials[:secret_key_base] backs Facet.secret when SECRET_KEY_BASE
  # is not set ("" when there are no credentials or no master key).
  #: () -> String
  def self.credentials_secret_key_base
    v = Credentials.store["secret_key_base"]
    v.nil? ? "" : v.to_s
  rescue CredentialsError
    ""
  end
end
