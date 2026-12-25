# A cache shared by every process of every server, in Redis (Rails'
# RedisCacheStore).
#
#   # config/app.rb
#   Facet.cache_store = :redis            # REDIS_URL (FACET_CACHE_REDIS_URL for a separate server)
#
#   Facet.cache.fetch("stats", expires_in: 60) { expensive }
#   Facet.cache.write("k", { "a" => 1 }, expires_in: 300)
#   Facet.cache.read("k")                 # => {"a" => 1} (or nil)
#   Facet.cache.increment("hits")         # atomic across every server
#   Facet.cache.delete("k") / exist?("k") / clear
#
# Keys live under a namespace, FACET_CACHE_NAMESPACE (default
# "facet:cache:"), so the cache can share a Redis database with other data:
# `clear` deletes only the namespace's keys (SCAN + UNLINK, a thousand at a
# time), never FLUSHDB. Values go through JSON, as with the SQLite store
# (Hash keys come back as Strings); `expires_in:` becomes a PX expiry, so
# Redis drops expired entries itself (no sweeper). increment/decrement are
# one EVAL each: atomic, and the expiry is set when the counter is created.
#
# Failures: like Rails' Redis store, reads and writes fail soft -- a Redis
# that is down or slow makes `read` answer nil, `fetch` compute the value,
# `write` and `delete` do nothing; the error is logged (at most once every
# ten seconds). Counters (increment/decrement) raise Facet::Redis::Error
# instead: a counter that silently answers 0 breaks the code that relies on
# it. Every call is a round trip that blocks the calling worker (well
# under a millisecond on a local network; REDIS_TIMEOUT bounds it).
#
# Compiled in only when config/app.rb says `Facet.cache_store = :redis`.
require_relative "../net/redis"

module Facet
  class RedisCache
    INCR_SCRIPT = "local e = redis.call('EXISTS', KEYS[1]) " \
                  "local v = redis.call('INCRBY', KEYS[1], ARGV[1]) " \
                  "if e == 0 and tonumber(ARGV[2]) > 0 then redis.call('PEXPIRE', KEYS[1], ARGV[2]) end " \
                  "return v"

    # @rbs @client: Facet::Redis?
    # @rbs @prefix: String
    # @rbs @last_error_ms: Integer

    def initialize
      @client = nil
      ns = ENV["FACET_CACHE_NAMESPACE"].to_s
      @prefix = ns.empty? ? "facet:cache:" : ns
      @last_error_ms = 0
    end

    #: () -> Facet::Redis
    def client
      c = @client
      return c if !c.nil? && c.owner_pid == Native.facet_getpid
      url = ENV["FACET_CACHE_REDIS_URL"].to_s
      c = url.empty? ? Facet.redis : Redis.new(url)
      @client = c
      c
    end

    #: () -> String
    def prefix
      @prefix
    end

    #: (untyped) -> String
    def k(key)
      @prefix + key.to_s
    end

    #: (StandardError, String) -> void
    def soft_fail(e, what)
      now = (Time.now.to_f * 1000).to_i
      if now - @last_error_ms > 10_000
        @last_error_ms = now
        Facet.log("cache: Redis #{what} failed: #{e.class}: #{e.message}")
      end
      nil
    end

    #: (untyped) -> Integer
    def ttl_ms(expires_in)
      expires_in.nil? ? 0 : (expires_in.to_f * 1000).to_i
    end

    def read(key)
      v = client.call("GET", k(key))
      return nil if v.nil?
      RedisCacheValue.decode(v.to_s)
    rescue Redis::Error => e
      soft_fail(e, "read")
      nil
    end

    def exist?(key)
      client.call("EXISTS", k(key)).to_i > 0
    rescue Redis::Error => e
      soft_fail(e, "exist?")
      false
    end

    def write(key, value, expires_in: nil)
      ms = ttl_ms(expires_in)
      if ms > 0
        client.call("SET", k(key), RedisCacheValue.encode(value), "PX", ms)
      else
        client.call("SET", k(key), RedisCacheValue.encode(value))
      end
      value
    rescue Redis::Error => e
      soft_fail(e, "write")
      value
    end

    def fetch(key, expires_in: nil)
      v = read(key)
      Telemetry.cache_event(key.to_s, !v.nil?) if $facet_telemetry # telemetry hook: hit/miss
      return v unless v.nil?
      write(key, yield, expires_in: expires_in)
    end

    def delete(key)
      client.call("DEL", k(key))
      nil
    rescue Redis::Error => e
      soft_fail(e, "delete")
      nil
    end

    # Deletes every key of the namespace (SCAN + UNLINK), nothing else.
    def clear
      c = client
      cursor = "0"
      rounds = 0
      while rounds < 1_000_000
        rounds += 1
        r = c.call("SCAN", cursor, "MATCH", RedisCache.glob_escape(@prefix) + "*", "COUNT", "1000")
        break unless r.is_a?(Array) && r.size == 2
        cursor = r[0].to_s
        keys = r[1]
        if keys.is_a?(Array) && !keys.empty?
          argv = ["UNLINK"]
          keys.each { |x| argv << x.to_s }
          c.call_argv(argv, false)
        end
        break if cursor == "0"
      end
      nil
    rescue Redis::Error => e
      soft_fail(e, "clear")
      nil
    end

    # Atomic across every process and server. Raises Facet::Redis::Error
    # when Redis cannot be reached.
    def increment(key, by = 1, expires_in: nil)
      client.call("EVAL", INCR_SCRIPT, "1", k(key), by.to_i, ttl_ms(expires_in)).to_i
    end

    def decrement(key, by = 1, expires_in: nil)
      increment(key, -by.to_i, expires_in: expires_in)
    end

    # SCAN's MATCH is a glob: the namespace's own *?[]\ are escaped.
    #: (String) -> String
    def self.glob_escape(s)
      out = +""
      s.each_char do |ch|
        out << "\\" if ch == "*" || ch == "?" || ch == "[" || ch == "]" || ch == "\\"
        out << ch
      end
      out
    end
  end

  # JSON values without the array wrapper (the SQLite store's encoding, so
  # counters are plain numbers INCRBY can add to).
  module RedisCacheValue
    def self.encode(value)
      s = JSON.generate([value])
      s[1, s.length - 2].to_s
    end

    def self.decode(text)
      JSON.parse("[" + text + "]")[0]
    rescue JSON::ParserError
      nil
    end
  end

  REDIS_CACHE = RedisCache.new
  $facet_cache_redis = false

  # :redis (every server), or :memory (per process).
  def self.cache_store=(kind)
    k = kind.to_s
    unless k == "redis" || k == "memory"
      raise ArgumentError, "cache_store: this app compiled the Redis store (Facet.cache_store = :redis); :#{k} is not compiled in"
    end
    $facet_cache_redis = k == "redis"
  end

  def self.cache_store
    $facet_cache_redis ? :redis : :memory
  end

  def self.cache
    $facet_cache_redis ? REDIS_CACHE : CACHE
  end
end
