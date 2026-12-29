# `require "securerandom"`: Rusp's SecureRandom (lib/rusp/crypto/
# secure_random.rb) with the rest of the securerandom gem's names that
# libraries call: bytes, rand, uuid_v4 and uuid_v7.
require_relative "../crypto/secure_random"

module Rusp
  module SecureRandom
    #: (?Integer) -> String
    def self.bytes(n = 16)
      SecureRandom.random_bytes(n)
    end

    #: (?Integer) -> untyped
    def self.rand(n = 0)
      SecureRandom.random_number(n)
    end

    #: () -> String
    def self.uuid_v4
      SecureRandom.uuid
    end

    # A version 7 UUID (RFC 9562): the Unix time in milliseconds in the
    # first 48 bits, so they sort by creation, then 74 random bits.
    #: () -> String
    def self.uuid_v7
      t = (Time.now.to_f * 1000).to_i.to_s(16).rjust(12, "0")
      b = SecureRandom.random_bytes(10)
      h = b.unpack1("H*").to_s
      v = (b.getbyte(2).to_i & 0x3f) | 0x80
      t[0, 8].to_s + "-" + t[8, 4].to_s + "-7" + h[0, 3].to_s + "-" + v.to_s(16) + h[6, 2].to_s + "-" + h[8, 12].to_s
    end
  end
end
