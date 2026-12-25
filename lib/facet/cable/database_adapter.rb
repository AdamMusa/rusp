# Broadcasts across machines through the app's database (Rails 8's Solid
# Cable).
#
#   # config/app.rb
#   Facet.cable_adapter :database, polling_interval: 0.1, message_retention: 86_400
#
# Within one machine a broadcast reaches every worker through the shared
# memory hub, at once. With several machines (or several servers on one)
# behind a load balancer, a client's WebSocket or event stream sits on one
# of them; this adapter also writes each broadcast to a table
# (facet_cable_messages), and the first event loop of every worker reads
# the rows other servers wrote, ten times a second (polling_interval), and
# delivers them to its own subscribers: channels, Turbo Streams, live
# components, server-sent event streams. Rows older than
# message_retention seconds are trimmed once a minute.
#
# A server's processes share one origin tag (set at boot, inherited by the
# forked workers and the job runner), so they skip their own rows: those
# went through the hub already. Other processes (a `facet runner`, another
# server) have their own.
#
# Only apps that call Facet.cable_adapter :database compile this file; it is
# registered in the adapter registry (facet/cable/adapters) as "database"
# (and "solid_cable").
require_relative "adapters"

module Facet
  module CableDB
    @@last_id = -1
    @@next_poll = 0
    @@next_trim = 0
    @@interval_ms = 100
    @@retention_s = 86_400
    @@ready = false

    #: (Integer, Integer) -> void
    def self.configure(interval_ms, retention_s)
      @@interval_ms = interval_ms < 10 ? 10 : interval_ms
      @@retention_s = retention_s < 60 ? 60 : retention_s
    end

    # This server's tag: made once by the first process, inherited by
    # every process it forks.
    #: () -> String
    def self.origin
      o = ENV["FACET_CABLE_ORIGIN"].to_s
      return o unless o.empty?
      o = Native.facet_getpid.to_s + "-" + SecureRandom.hex(8)
      ENV["FACET_CABLE_ORIGIN"] = o
      o
    end

    def self.setup
      return if @@ready
      DB.execute("CREATE TABLE IF NOT EXISTS facet_cable_messages (id #{DB.pk_sql}, channel #{DB.kind == 0 ? "TEXT" : "varchar(255)"} NOT NULL, " \
                 "payload TEXT NOT NULL, origin #{DB.kind == 0 ? "TEXT" : "varchar(64)"} NOT NULL, created_at bigint NOT NULL)")
      @@ready = true
    end

    #: (String, String) -> void
    def self.publish(stream, payload)
      CableDB.setup
      DB.execute("INSERT INTO facet_cable_messages (channel, payload, origin, created_at) VALUES (?, ?, ?, ?)",
                 [stream, payload, CableDB.origin, Time.now.to_i])
      nil
    end

    # From the first event loop's tick: the rows other servers wrote since
    # the last look, delivered here.
    def self.poll(loop_, now)
      return if now < @@next_poll
      @@next_poll = now + @@interval_ms
      begin
        CableDB.setup
        if @@last_id < 0
          v = DB.value("SELECT MAX(id) FROM facet_cable_messages")
          @@last_id = v.nil? ? 0 : v.to_i # only what is broadcast from now on
          return
        end
        rows = DB.execute("SELECT id, channel, payload FROM facet_cable_messages WHERE id > ? AND origin <> ? ORDER BY id LIMIT 500",
                          [@@last_id, CableDB.origin])
        rows.each do |r|
          @@last_id = r["id"].to_i
          loop_.cable_deliver(r["channel"].to_s, r["payload"].to_s)
        end
        if now >= @@next_trim
          @@next_trim = now + 60_000
          DB.execute("DELETE FROM facet_cable_messages WHERE created_at < ?", [Time.now.to_i - @@retention_s])
        end
      rescue StandardError => e
        Facet.log_error(e, "cable database adapter")
      end
    end
  end

  class DatabaseCableAdapter < CableAdapter
    #: (Hash[String, String]) -> void
    def configure(options)
      pi = options["polling_interval"]
      mr = options["message_retention"]
      CableDB.configure(pi.nil? ? 100 : (pi.to_f * 1000).to_i, mr.nil? ? 86_400 : mr.to_i)
      CableDB.origin
      nil
    end

    #: (String, String) -> void
    def publish(stream, payload)
      CableDB.publish(stream, payload)
    end

    def poll(loop_, now)
      CableDB.poll(loop_, now)
    end
  end

  Facet.register_cable_adapter("database", DatabaseCableAdapter.new)
  Facet.register_cable_adapter("solid_cable", DatabaseCableAdapter.new)
end
