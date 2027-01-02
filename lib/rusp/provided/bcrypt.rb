# bcrypt-ruby's API, provided by Rusp (`gem "bcrypt"`, or a gem depending
# on it, resolves here: cli/gems.rb), compatible with bcrypt-ruby 3.1: the
# hashes it makes and reads are the gem's, both ways. The work is
# Rusp::BCrypt's EksBlowfish (lib/rusp/crypto/bcrypt.rb, C through Spinel's
# FFI), so the release toolchain needs no C-extension build.
#
#   BCrypt::Password.create(secret, cost: 12)   -> a Password (a String: the hash)
#   BCrypt::Password.new(hash)                  -> #==, #is_password?, #cost, #salt, #version, #checksum
#   BCrypt::Engine.hash_secret(secret, salt), .generate_salt(cost), .valid_salt?(salt),
#                 .cost / .cost=, DEFAULT_COST, MIN_COST, MAX_COST
#   BCrypt::Errors::InvalidHash / InvalidSalt / InvalidCost / InvalidSecret
require_relative "../crypto/bcrypt"

module BCrypt
  VERSION = "3.1.22"

  class Error < StandardError
  end

  module Errors
    class InvalidSalt < BCrypt::Error; end
    class InvalidHash < BCrypt::Error; end
    class InvalidCost < BCrypt::Error; end
    class InvalidSecret < BCrypt::Error; end
  end

  class Engine
    DEFAULT_COST = 12
    MIN_COST = 4
    MAX_COST = 31
    MAX_SECRET_BYTESIZE = 72
    MAX_SALT_LENGTH = 16

    $rusp_bcrypt_engine_cost = 0

    # The cost of new hashes (DEFAULT_COST until set).
    def self.cost
      c = $rusp_bcrypt_engine_cost
      c == 0 ? DEFAULT_COST : c
    end

    def self.cost=(cost)
      $rusp_bcrypt_engine_cost = cost.nil? ? 0 : cost.to_i
    end

    # The hash of secret under salt (a salt, or a whole hash: its first 29
    # characters); only the first 72 bytes of a secret count.
    def self.hash_secret(secret, salt, _ = nil)
      warn "[DEPRECATION] Passing the third argument to `BCrypt::Engine.hash_secret` is deprecated. Please do not pass the third argument which is currently not used." unless _.nil?
      raise Errors::InvalidSalt, "invalid salt" unless Engine.valid_salt?(salt)
      s = secret.to_s
      s = s.byteslice(0, MAX_SECRET_BYTESIZE).to_s if s.bytesize > MAX_SECRET_BYTESIZE
      Rusp::BCrypt.hash_secret(s, salt.to_s)
    end

    # "$2a$" + the two-digit cost + "$" + 22 characters of random salt.
    def self.generate_salt(cost = Engine.cost)
      c = cost.to_i
      raise Errors::InvalidCost, "cost must be numeric and > 0" unless c > 0
      c = MIN_COST if c < MIN_COST
      "$2a$" + (c < 10 ? "0" : "") + c.to_s + "$" + Rusp::BCrypt.gen_salt
    end

    def self.valid_salt?(salt)
      salt.to_s.match?(/\A\$[0-9a-z]{2,}\$[0-9]{2,}\$[A-Za-z0-9.\/]{22,}\z/)
    end

    def self.valid_secret?(secret)
      true
    end

    # The cost a salt (or hash) names.
    def self.autodetect_cost(salt)
      salt.to_s[4, 2].to_s.to_i
    end

    # The first cost whose hash takes longer than the limit.
    def self.calibrate(upper_time_limit_in_ms)
      i = MIN_COST
      while i < MAX_COST
        t0 = Time.now
        Password.create("testing testing", cost: i + 1)
        return i if (Time.now - t0) * 1000 > upper_time_limit_in_ms
        i += 1
      end
      MAX_COST - 1
    end
  end

  # A bcrypt hash with its parts. (bcrypt-ruby's is a String subclass; a
  # subclass of String widens every String Spinel types in the program, so
  # this one holds the hash and answers what a String would: to_s, to_str,
  # ==, eql?, hash, size, bytesize, inspect, [].)
  class Password
    attr_reader :checksum, :salt, :version, :cost

    def self.create(secret, options = {})
      cost = options[:cost] || Engine.cost
      raise ArgumentError if cost > Engine::MAX_COST
      Password.new(Engine.hash_secret(secret, Engine.generate_salt(cost)).to_s)
    end

    def self.valid_hash?(h)
      h.is_a?(String) && h.match?(/\A\$[0-9a-z]{2}\$[0-9]{2}\$[A-Za-z0-9.\/]{53}\z/)
    end

    def initialize(raw_hash)
      raise Errors::InvalidHash, "invalid hash" unless Password.valid_hash?(raw_hash)
      @hash = raw_hash.to_s
      parts = raw_hash.to_s.split("$")
      @version = parts[1].to_s
      @cost = parts[2].to_s.to_i
      @salt = raw_hash.to_s[0, 29].to_s
      @checksum = parts[3].to_s[-31, 31].to_s
    end

    # Does secret hash to this? (Compared in constant time.)
    def ==(secret)
      h = Engine.hash_secret(secret, @salt).to_s
      mine = @hash
      return false if h.strip.empty? || mine.strip.empty? || h.bytesize != mine.bytesize
      res = 0
      i = 0
      n = mine.bytesize
      while i < n
        res |= mine.getbyte(i).to_i ^ h.getbyte(i).to_i
        i += 1
      end
      res == 0
    end

    def is_password?(secret)
      self == secret
    end

    def to_s
      @hash
    end

    def to_str
      @hash
    end

    def inspect
      @hash.inspect
    end

    def eql?(other)
      other.to_s == @hash
    end

    def hash
      @hash.hash
    end

    def size
      @hash.size
    end

    def length
      @hash.size
    end

    def bytesize
      @hash.bytesize
    end

    def [](*args)
      @hash[*args]
    end

    def start_with?(prefix)
      @hash.start_with?(prefix)
    end
  end
end
