# The rusp command runs on the machine's own Ruby (CRuby), not compiled.
# The few framework files it shares with apps call C through Spinel's FFI
# (ffi_func), which CRuby does not have: this file gives the CLI the same
# modules on Ruby's standard library instead, and marks the FFI files as
# loaded, so a framework file that requires them (rusp/crypto/credentials)
# gets these.
#
#   Rusp::Digest        SHA-1/256/384/512 and MD5 (digest)
#   Rusp::Base64        strict and URL-safe base64 (pack "m")
#   Rusp::SecureRandom  random bytes (securerandom)
#   Rusp::Crypto        AES-GCM seal/open (openssl, loaded on first use)
#
# Each standard library is loaded on first use: `rusp --version` and
# `rusp routes` load none of them.
module Rusp
  module Digest
    def self.lib(name)
      require "digest"
      ::Digest.const_get(name)
    end

    def self.hex(bin)
      bin.unpack1("H*").to_s
    end

    module SHA1
      def self.digest(data) = Digest.lib(:SHA1).digest(data).b
      def self.hexdigest(data) = Digest.lib(:SHA1).hexdigest(data)
      def self.base64digest(data) = Base64.strict_encode64(digest(data))
    end

    module SHA256
      def self.digest(data) = Digest.lib(:SHA256).digest(data).b
      def self.hexdigest(data) = Digest.lib(:SHA256).hexdigest(data)
      def self.base64digest(data) = Base64.strict_encode64(digest(data))
    end

    module SHA384
      def self.digest(data) = Digest.lib(:SHA384).digest(data).b
      def self.hexdigest(data) = Digest.lib(:SHA384).hexdigest(data)
    end

    module SHA512
      def self.digest(data) = Digest.lib(:SHA512).digest(data).b
      def self.hexdigest(data) = Digest.lib(:SHA512).hexdigest(data)
    end

    module MD5
      def self.digest(data) = Digest.lib(:MD5).digest(data).b
      def self.hexdigest(data) = Digest.lib(:MD5).hexdigest(data)
    end
  end

  module Base64
    def self.strict_encode64(bin) = [bin].pack("m0")
    def self.encode64(bin) = [bin].pack("m")

    def self.strict_decode64(s)
      s.to_s.unpack1("m0")
    end

    def self.decode64(s) = s.to_s.unpack1("m")

    def self.urlsafe_encode64(bin, padding: true)
      out = strict_encode64(bin).tr("+/", "-_")
      padding ? out : out.delete("=")
    end

    def self.urlsafe_decode64(s)
      t = s.to_s.tr("-_", "+/")
      t += "=" * ((4 - t.length % 4) % 4) unless t.end_with?("=")
      strict_decode64(t)
    end
  end

  module SecureRandom
    def self.lib
      require "securerandom"
      ::SecureRandom
    end

    def self.random_bytes(n = 16) = lib.random_bytes(n).b
    def self.hex(n = 16) = lib.hex(n)
    def self.uuid = lib.uuid
    def self.alphanumeric(n = 16) = lib.alphanumeric(n)
    def self.random_number(n = 0) = lib.random_number(n)
    def self.base64(n = 16) = Base64.strict_encode64(random_bytes(n))
    def self.urlsafe_base64(n = 16, padding = false) = Base64.urlsafe_encode64(random_bytes(n), padding: padding)
  end

  module Crypto
    def self.cipher(key)
      require "openssl"
      OpenSSL::Cipher.new(key.bytesize == 16 ? "aes-128-gcm" : "aes-256-gcm")
    end

    # -> ciphertext || 16-byte tag (binary).
    def self.seal(key, iv, aad, plain)
      raise ArgumentError, "AES-GCM needs a 16- or 32-byte key and a 12-byte IV" unless (key.bytesize == 32 || key.bytesize == 16) && iv.bytesize == 12
      c = cipher(key).encrypt
      c.key = key
      c.iv = iv
      c.auth_data = aad
      out = plain.empty? ? "".b : c.update(plain)
      (out + c.final + c.auth_tag(16)).b
    end

    # -> the plaintext (binary), or nil if the message was tampered with.
    def self.open(key, iv, aad, sealed)
      return nil unless (key.bytesize == 32 || key.bytesize == 16) && iv.bytesize == 12 && sealed.bytesize >= 16
      n = sealed.bytesize - 16
      c = cipher(key).decrypt
      c.key = key
      c.iv = iv
      c.auth_tag = sealed.byteslice(n, 16)
      c.auth_data = aad
      out = n.zero? ? "".b : c.update(sealed.byteslice(0, n))
      (out + c.final).b
    rescue OpenSSL::Cipher::CipherError
      nil
    end
  end
end

# The FFI versions of the modules above: never loaded by the CLI.
%w[base64 secure_random aes_gcm digest].each do |f|
  $LOADED_FEATURES << File.expand_path("../lib/rusp/crypto/#{f}.rb", __dir__)
end
