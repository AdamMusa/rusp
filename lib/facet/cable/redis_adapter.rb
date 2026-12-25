# Broadcasts across machines through Redis pub/sub (Rails' redis cable
# adapter).
#
#   # config/app.rb
#   Facet.cable_adapter :redis, channel_prefix: "shop"   # REDIS_URL (FACET_CABLE_REDIS_URL for another server)
#
# Within one machine a broadcast reaches every worker through the shared
# memory hub, at once. With several servers behind a load balancer, this
# adapter also PUBLISHes each broadcast (`Facet.broadcast`, Turbo Stream
# and live component broadcasts, channels) on one Redis channel,
# "<channel_prefix>:facet_cable" (default prefix "facet"), tagged with the
# server's origin. The first event loop of every worker holds a SUBSCRIBE
# connection and reads it on the loop's tick (ten times a second) without
# blocking: a message from another server reaches its WebSockets, live
# components and server-sent event streams within ~100 ms. Messages
# carrying this server's own origin are skipped: the hub delivered them.
#
# Delivery is at most once, as with Rails' adapter: a broadcast made while
# a worker's subscriber is disconnected is not replayed. A subscriber that
# loses its connection reconnects on a later tick, backing off from 1 s to
# 10 s; a connect attempt waits at most 250 ms (FACET_CABLE_REDIS_CONNECT_TIMEOUT),
# so a Redis that is down costs the loop at most that once per backoff
# period. PUBLISH itself is a blocking round trip in whichever process
# broadcasts (after the response, for broadcasts made during a request).
#
# Only apps that call `Facet.cable_adapter :redis` compile this file; it
# replaces the hooks Facet.cable_db_publish / Facet.cable_db_poll that the
# hub (facet/cable/cable.rb) and the event loop call when $facet_cable_db
# is set, the same hooks the database adapter uses.
require_relative "../net/redis"

module Facet
  module CableRedis
    @@channel = "facet:facet_cable"
    @@sub = nil
    @@pub = nil
    @@next_try = 0
    @@backoff = 1000
    @@last_log = 0
    @@origin = ""

    #: (String) -> void
    def self.configure(prefix)
      p = prefix.empty? ? "facet" : prefix
      @@channel = p + ":facet_cable"
    end

    #: () -> String
    def self.channel
      @@channel
    end

    # This server's tag: made once by the first process, inherited by
    # every process it forks.
    #: () -> String
    def self.origin
      o = @@origin
      return o unless o.empty?
      o = ENV["FACET_CABLE_ORIGIN"].to_s
      if o.empty?
        o = Native.facet_getpid.to_s + "-" + SecureRandom.hex(8)
        ENV["FACET_CABLE_ORIGIN"] = o
      end
      @@origin = o
      o
    end

    #: () -> String
    def self.url
      u = ENV["FACET_CABLE_REDIS_URL"].to_s
      u.empty? ? ENV["REDIS_URL"].to_s : u
    end

    #: () -> Facet::Redis
    def self.publisher
      c = @@pub
      return c if !c.nil? && c.owner_pid == Native.facet_getpid
      c = ENV["FACET_CABLE_REDIS_URL"].to_s.empty? ? Facet.redis : Redis.new(CableRedis.url)
      @@pub = c
      c
    end

    #: (String, String) -> void
    def self.publish(stream, payload)
      msg = JSON.generate([CableRedis.origin, stream, payload])
      begin
        CableRedis.publisher.call("PUBLISH", @@channel, msg)
      rescue Redis::Error => e
        CableRedis.complain("publish", e)
      end
      nil
    end

    #: (String, StandardError) -> void
    def self.complain(what, e)
      now = (Time.now.to_f * 1000).to_i
      if now - @@last_log > 10_000
        @@last_log = now
        Facet.log("cable: Redis #{what} failed: #{e.class}: #{e.message}")
      end
      nil
    end

    #: () -> Facet::Redis
    def self.subscriber
      s = @@sub
      if s.nil? || s.owner_pid != Native.facet_getpid
        t = (ENV["FACET_CABLE_REDIS_CONNECT_TIMEOUT"] || "0.25").to_f
        s = Redis.new(CableRedis.url, timeout: t > 0 ? t : 0.25, protocol: 2)
        @@sub = s
      end
      s
    end

    # From the first event loop's tick: messages other servers published
    # since the last look, delivered here. Never waits on Redis, except a
    # bounded connect attempt (once per backoff period while it is down).
    def self.poll(loop_, now)
      s = CableRedis.subscriber
      unless s.connected?
        return if now < @@next_try
        begin
          s.subscribe_async([@@channel])
          @@backoff = 1000
        rescue Redis::Error => e
          CableRedis.complain("subscribe", e)
          @@next_try = now + @@backoff
          @@backoff = @@backoff * 2 > 10_000 ? 10_000 : @@backoff * 2
          return
        end
      end
      return unless s.readable?
      begin
        msgs = s.drain(0.05)
        own = CableRedis.origin
        msgs.each do |m|
          next unless m.is_a?(Array) && m.size >= 3 && m[0].to_s == "message"
          data = m[2].to_s
          v = begin
            JSON.parse_untrusted(data)
          rescue JSON::ParserError
            nil
          end
          next unless v.is_a?(Array) && v.size == 3
          next if v[0].to_s == own
          loop_.cable_deliver(v[1].to_s, v[2].to_s)
        end
      rescue Redis::Error => e
        CableRedis.complain("subscription", e)
        s.close
        @@next_try = now + @@backoff
      end
      nil
    end
  end

  # Facet.cable_adapter :redis, channel_prefix: "shop"
  def self.cable_adapter(name, channel_prefix: "facet", polling_interval: 0.1, message_retention: 86_400)
    n = name.to_s
    raise ArgumentError, "cable_adapter: this app compiled the Redis adapter (Facet.cable_adapter :redis)" unless n == "redis"
    CableRedis.configure(channel_prefix.to_s)
    CableRedis.origin
    $facet_cable_db = true
    nil
  end

  #: (String, String) -> void
  def self.cable_db_publish(stream, payload)
    CableRedis.publish(stream, payload)
  end

  def self.cable_db_poll(loop_, now)
    CableRedis.poll(loop_, now)
  end
end
