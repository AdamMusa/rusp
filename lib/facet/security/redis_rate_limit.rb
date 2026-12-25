# Rate limits counted in Redis, so they hold across every server behind a
# load balancer (the shared-memory table holds them across one server's
# workers).
#
#   # config/app.rb
#   Facet.rate_limit_store :redis       # REDIS_URL (FACET_RATE_LIMIT_REDIS_URL for another server)
#
# `rate_limit to:, within:` in controllers and `Facet.throttled?` then count
# each hit with one EVAL (INCR, and PEXPIRE when the window's key is new) on
# "<FACET_RATE_LIMIT_NAMESPACE, default facet:rl:><key>:<window number>":
# fixed windows, keyed like the shared-memory table (client IP, route and
# limit; or the throttle key), but with the whole key, so there are no
# collisions. A hit is one round trip on the request path of the routes
# that have a limit (well under a millisecond on a local network);
# FACET_RATE_LIMIT_REDIS_TIMEOUT (default 0.25 s) bounds it.
#
# When Redis cannot be reached (or answers slower than that), the hit is
# counted in the server's own shared-memory table instead, and Redis is not
# tried again for a second: the limit degrades to per server -- it neither
# fails open (every request let through, as Rails' rate_limit does when its
# cache store is down) nor closed (every request refused, which would turn
# a Redis outage into a site outage). The fallback is logged, at most once
# every ten seconds.
require_relative "../net/redis"

module Facet
  module RedisRateLimit
    SCRIPT = "local v = redis.call('INCR', KEYS[1]) if v == 1 then redis.call('PEXPIRE', KEYS[1], ARGV[1]) end return v"

    @@client = nil
    @@down_until = 0
    @@last_log = 0

    #: () -> Facet::Redis
    def self.client
      c = @@client
      return c if !c.nil? && c.owner_pid == Native.facet_getpid
      url = ENV["FACET_RATE_LIMIT_REDIS_URL"].to_s
      url = ENV["REDIS_URL"].to_s if url.empty?
      t = (ENV["FACET_RATE_LIMIT_REDIS_TIMEOUT"] || "0.25").to_f
      c = Redis.new(url, timeout: t > 0 ? t : 0.25)
      @@client = c
      c
    end

    #: () -> String
    def self.ns
      n = ENV["FACET_RATE_LIMIT_NAMESPACE"].to_s
      n.empty? ? "facet:rl:" : n
    end

    # The hits so far in window `win` (of `window` seconds), or -1 when
    # Redis is unavailable (the caller counts locally).
    #: (String, Integer, Integer) -> Integer
    def self.hit(key, window, win)
      now = (Time.now.to_f * 1000).to_i
      return -1 if now < @@down_until
      begin
        RedisRateLimit.client.call("EVAL", SCRIPT, "1", RedisRateLimit.ns + key + ":" + win.to_s, (window + 1) * 1000).to_i
      rescue Redis::Error => e
        @@down_until = now + 1000
        if now - @@last_log > 10_000
          @@last_log = now
          Facet.log("rate limit: Redis unavailable (#{e.class}: #{e.message}); counting per server meanwhile")
        end
        -1
      end
    end
  end

  #: (String, Integer, Integer) -> Integer
  def self.redis_rate_hit(key, window, win)
    RedisRateLimit.hit(key, window, win)
  end

  # Facet.rate_limit_store :redis (or :memory, the shared-memory table).
  def self.rate_limit_store(name)
    n = name.to_s
    raise ArgumentError, "rate_limit_store: :redis or :memory" unless n == "redis" || n == "memory"
    $facet_rl_redis = n == "redis"
    nil
  end
end
