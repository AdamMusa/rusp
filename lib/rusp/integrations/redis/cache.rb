# A cache shared by every process of every server, in Redis.
#
#   # config/app.rb
#   Rusp.cache_store = :redis            # REDIS_URL (RUSP_CACHE_REDIS_URL for a separate server)
#
#   Rusp.cache.fetch("stats", expires_in: 60) { expensive }
#   Rusp.cache.write("k", { "a" => 1 }, expires_in: 300)
#   Rusp.cache.read("k")                 # => {"a" => 1} (or nil)
#   Rusp.cache.increment("hits")         # atomic across every server
#   Rusp.cache.delete("k") / exist?("k") / clear
#   Rusp.cache.fetch(post.cache_key, version: post.cache_version) { ... }
#   Rusp.cache.fetch("report", expires_in: 300, race_condition_ttl: 10) { slow }
#   Rusp.cache.read_multi("a", "b") / fetch_multi("a", "b") { |k| ... }   # one MGET
#
# Keys live under a namespace, RUSP_CACHE_NAMESPACE (default
# "rusp:cache:"), so the cache can share a Redis database with other data:
# `clear` deletes only the namespace's keys (SCAN + UNLINK, a thousand at a
# time), never FLUSHDB. Values go through JSON, as with the SQLite store
# (Hash keys come back as Strings); `expires_in:` becomes a PX expiry, so
# Redis drops expired entries itself (no sweeper). increment/decrement are
# one EVAL each: atomic, and the expiry is set when the counter is created.
#
# Failures: reads and writes fail soft -- a Redis
# that is down or slow makes `read` answer nil, `fetch` compute the value,
# `write` and `delete` do nothing; the error is logged (at most once every
# ten seconds). Counters (increment/decrement) raise Rusp::Redis::Error
# instead: a counter that silently answers 0 breaks the code that relies on
# it. Every call is a round trip that blocks the calling worker (well
# under a millisecond on a local network; REDIS_TIMEOUT bounds it).
#
# Compiled in only when config/app.rb says `Rusp.cache_store = :redis`;
# registered in the core's cache store registry (rusp/support/cache_stores).

module Rusp
  class RedisCache < CacheStore
    INCR_SCRIPT = "local e = redis.call('EXISTS', KEYS[1]) " \
                  "local v = redis.call('INCRBY', KEYS[1], ARGV[1]) " \
                  "if e == 0 and tonumber(ARGV[2]) > 0 then redis.call('PEXPIRE', KEYS[1], ARGV[2]) end " \
                  "return v"

    # @rbs @client: Rusp::Redis?
    # @rbs @prefix: String
    # @rbs @last_error_ms: Integer

    def initialize
      @client = nil
      ns = ENV["RUSP_CACHE_NAMESPACE"].to_s
      @prefix = ns.empty? ? "rusp:cache:" : ns
      @last_error_ms = 0
    end

    #: () -> Rusp::Redis
    def client
      c = @client
      return c if !c.nil? && c.owner_pid == Native.rusp_getpid
      url = ENV["RUSP_CACHE_REDIS_URL"].to_s
      c = url.empty? ? Rusp.redis : Redis.new(url)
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
        Rusp.log("cache: Redis #{what} failed: #{e.class}: #{e.message}")
      end
      nil
    end

    #: (untyped) -> Integer
    def ttl_ms(expires_in)
      expires_in.nil? ? 0 : (expires_in.to_f * 1000).to_i
    end

    # [value, version, expires_at_ms] of the entry, or nil.
    #: (String) -> Array[untyped]?
    def read_entry(key)
      v = client.call("GET", k(key))
      return nil if v.nil?
      en = RedisCacheValue.entry(v.to_s)
      exp = en[2].to_i
      return nil if exp > 0 && exp <= now_ms
      en
    rescue Redis::Error => e
      soft_fail(e, "read")
      nil
    end

    def now_ms
      (Time.now.to_f * 1000).to_i
    end

    def exist?(key, version: nil)
      unless version.nil?
        en = read_entry(key.to_s)
        return !en.nil? && en[1].to_s == version.to_s
      end
      client.call("EXISTS", k(key)).to_i > 0
    rescue Redis::Error => e
      soft_fail(e, "exist?")
      false
    end

    def write(key, value, expires_in: nil, version: nil)
      store(key.to_s, value, ttl_ms(expires_in), version.nil? ? "" : version.to_s, 0)
      value
    end

    # A value with a version, or one kept past its expiry for
    # race_condition_ttl (grace ms), goes in an envelope that records both;
    # any other is plain JSON (so increment can add to a number written).
    #: (String, untyped, Integer, String, Integer) -> void
    def store(key, value, ms, version, grace)
      text = version.empty? && grace == 0 ? RedisCacheValue.encode(value) : RedisCacheValue.envelope(value, version, ms > 0 ? now_ms + ms : 0)
      if ms > 0
        client.call("SET", k(key), text, "PX", ms + grace)
      else
        client.call("SET", k(key), text)
      end
      nil
    rescue Redis::Error => e
      soft_fail(e, "write")
      nil
    end

    # As CacheStore#fetch, with race_condition_ttl: the entry stays in
    # Redis that much past its expiry; the first process to find it expired
    # takes a short lock (SET NX) and computes the new value, the others
    # keep answering the old one until it is written.
    def fetch(key, expires_in: nil, version: nil, race_condition_ttl: nil, force: false, skip_nil: false)
      key = key.to_s
      grace = ttl_ms(race_condition_ttl)
      unless force
        raw = nil
        begin
          raw = client.call("GET", k(key))
        rescue Redis::Error => x
          soft_fail(x, "read")
        end
        unless raw.nil?
          en = RedisCacheValue.entry(raw.to_s)
          if version.nil? || en[1].to_s == version.to_s
            exp = en[2].to_i
            if exp == 0 || exp > now_ms
              Telemetry.cache_event(key, true) if $rusp_telemetry # telemetry hook: hit
              return en[0]
            end
            if grace > 0
              won = true
              begin
                won = !client.call("SET", k(key) + ":lock", "1", "NX", "PX", grace).nil?
              rescue Redis::Error => x
                soft_fail(x, "lock")
              end
              return en[0] unless won # another process is computing it
            end
          end
        end
      end
      Telemetry.cache_event(key, false) if $rusp_telemetry # telemetry hook: miss
      v = yield
      store(key, v, ttl_ms(expires_in), version.nil? ? "" : version.to_s, grace) unless v.nil? && skip_nil
      if grace > 0
        begin
          client.call("DEL", k(key) + ":lock") # (the next expiry may be claimed again)
        rescue Redis::Error => x
          soft_fail(x, "unlock")
        end
      end
      v
    end

    # One MGET for all the keys.
    #: (Array[String], Array[String], ?bool) -> Hash[String, untyped]
    def read_multi_versioned(keys, versions, check = true)
      out = MemoryCache.value_table
      return out if keys.empty?
      argv = ["MGET"]
      keys.each { |x| argv << k(x) }
      r = client.call_argv(argv, true)
      return out unless r.is_a?(Array)
      now = now_ms
      i = 0
      while i < keys.size
        raw = r[i]
        unless raw.nil?
          en = RedisCacheValue.entry(raw.to_s)
          exp = en[2].to_i
          out[keys[i]] = en[0] if (exp == 0 || exp > now) && (!check || en[1].to_s == versions[i])
        end
        i += 1
      end
      out
    rescue Redis::Error => e
      soft_fail(e, "read_multi")
      MemoryCache.value_table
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

    # Atomic across every process and server. Raises Rusp::Redis::Error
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

    # "\x1e<expires_at_ms>\x1f<version>\x1f<json>" (JSON text never holds
    # a raw control character, so the separators cannot occur in it).
    #: (untyped, String, Integer) -> String
    def self.envelope(value, version, expires_at)
      "\x1e" + expires_at.to_s + "\x1f" + version + "\x1f" + encode(value)
    end

    # [value, version, expires_at_ms] of a stored text (plain or enveloped).
    #: (String) -> Array[untyped]
    def self.entry(text)
      return [decode(text), "", 0] unless text.start_with?("\x1e")
      a = text.index("\x1f")
      b = a.nil? ? nil : text.index("\x1f", a + 1)
      return [nil, "", 0] if a.nil? || b.nil?
      [decode(text[b + 1, text.length - b - 1].to_s), text[a + 1, b - a - 1].to_s, text[1, a - 1].to_s.to_i]
    end
  end

  REDIS_CACHE = RedisCache.new
  Rusp.register_cache_store("redis", REDIS_CACHE) # Rusp.cache_store = :redis
end
