# Presence (Phoenix Presence): who is connected to a stream, consistent
# across every worker process.
#
#   class RoomChannel < Facet::Channel
#     def subscribed
#       stream_from "room:#{params[:id]}"
#       Facet::Presence.track("room:#{params[:id]}", connection[:user_id].to_s, { "name" => "Ada" })
#       transmit_presence_state("room:#{params[:id]}")
#     end
#   end
#
#   Facet::Presence.list("room:1")
#   # => {"5" => {"metas" => [{"name" => "Ada", "phx_ref" => "...", "online_at" => 1766400000}]}}
#
# Subscribers of the stream receive diffs, as Facet.broadcast messages:
#   {"type":"presence_diff","joins":{"5":{"metas":[...]}},"leaves":{}}
# and `transmit_presence_state` sends the joining client the full state:
#   {"type":"presence_state","state":{...}}
#
# How it stays consistent: each worker owns the entries it tracked (rows
# in SQLite tagged with its process id). Called from a channel (in
# `subscribed` or an action), an entry belongs to that subscription and is
# untracked when it ends (unsubscribe, socket closed). When a worker dies,
# `list` stops showing its entries at once (its process is gone), and the
# job runner's sweeper (once a second) deletes them and broadcasts their
# leaves, so every worker converges without a central server.
module Facet
  $facet_presence_channel = nil
  $facet_presence_ready = false
  $facet_presence_next_ms = 0

  module Presence
    def self.setup
      return if $facet_presence_ready
      DB.execute("CREATE TABLE IF NOT EXISTS facet_presence (id INTEGER PRIMARY KEY AUTOINCREMENT, stream TEXT NOT NULL, " \
                 "key TEXT NOT NULL, meta TEXT NOT NULL, owner INTEGER NOT NULL, ref TEXT NOT NULL UNIQUE, joined_at INTEGER NOT NULL)")
      DB.execute("CREATE INDEX IF NOT EXISTS index_facet_presence_stream ON facet_presence (stream)")
      $facet_presence_ready = true
    end

    # Answers the entry's ref (pass it to untrack_ref, or let the channel
    # subscription end).
    def self.track(stream, key, meta = {}, channel = nil)
      track_replacing(stream, key, meta, channel, [])
    end

    # Replaces this process's metas for key on stream: one diff that
    # leaves the old metas and joins the new one (as Phoenix does).
    def self.update(stream, key, meta = {})
      setup
      rows = DB.execute("SELECT ref, meta FROM facet_presence WHERE stream = ? AND key = ? AND owner = ?",
                        [stream.to_s, key.to_s, Native.facet_getpid])
      rows.each { |r| DB.execute("DELETE FROM facet_presence WHERE ref = ?", [r["ref"].to_s]) }
      track_replacing(stream, key, meta, nil, rows.map { |r| r["meta"].to_s })
    end

    def self.track_replacing(stream, key, meta, channel, old_metas)
      setup
      ch = channel || $facet_presence_channel
      ref = SecureRandom.hex(8)
      m = {}
      meta.each { |k, v| m[k.to_s] = v }
      m["phx_ref"] = ref
      m["online_at"] = Time.now.to_i
      DB.execute("INSERT INTO facet_presence (stream, key, meta, owner, ref, joined_at) VALUES (?, ?, ?, ?, ?, ?)",
                 [stream.to_s, key.to_s, JSON.generate(m), Native.facet_getpid, ref, Time.now.to_i])
      ch.facet_presence_refs << ref if ch
      joins = {}
      joins[key.to_s] = { "metas" => [m] }
      leaves = {}
      leaves[key.to_s] = { "metas" => old_metas.map { |x| JSON.parse(x) } } unless old_metas.empty?
      Facet.broadcast(stream.to_s, { "type" => "presence_diff", "joins" => joins, "leaves" => leaves })
      ref
    end

    # Removes every entry for key on stream that this process tracked.
    def self.untrack(stream, key)
      setup
      rows = DB.execute("SELECT ref FROM facet_presence WHERE stream = ? AND key = ? AND owner = ?",
                        [stream.to_s, key.to_s, Native.facet_getpid])
      rows.each { |r| untrack_ref(r["ref"].to_s) }
      rows.size
    end

    def self.untrack_ref(ref)
      setup
      rows = DB.execute("SELECT stream, key, meta FROM facet_presence WHERE ref = ?", [ref])
      return false if rows.empty?
      DB.execute("DELETE FROM facet_presence WHERE ref = ?", [ref])
      r = rows[0]
      broadcast_leaves(r["stream"].to_s, [[r["key"].to_s, r["meta"].to_s]])
      true
    end

    def self.broadcast_leaves(stream, pairs)
      leaves = {}
      pairs.each do |p|
        entry = leaves[p[0]]
        if entry.nil?
          entry = { "metas" => [] }
          leaves[p[0]] = entry
        end
        entry["metas"] << JSON.parse(p[1])
      end
      Facet.broadcast(stream, { "type" => "presence_diff", "joins" => {}, "leaves" => leaves })
    end

    # {key => {"metas" => [meta, ...]}}, entries of live processes only.
    def self.list(stream)
      setup
      alive = {}
      out = {}
      DB.execute("SELECT key, meta, owner FROM facet_presence WHERE stream = ? ORDER BY id", [stream.to_s]).each do |r|
        owner = r["owner"].to_i
        ok = alive[owner]
        if ok.nil?
          ok = Presence.alive?(owner)
          alive[owner] = ok
        end
        next unless ok
        k = r["key"].to_s
        entry = out[k]
        if entry.nil?
          entry = { "metas" => [] }
          out[k] = entry
        end
        entry["metas"] << JSON.parse(r["meta"].to_s)
      end
      out
    end

    def self.count(stream)
      list(stream).size
    end

    def self.alive?(owner)
      return true if owner == Native.facet_getpid
      Process.kill(0, owner)
      true
    rescue Errno::ESRCH
      false
    rescue Errno::EPERM
      true
    end

    # The job runner's sweeper: entries of processes that are gone are
    # deleted and their leaves broadcast.
    def self.sweep
      now = Native.facet_now_ms
      return if now < $facet_presence_next_ms
      $facet_presence_next_ms = now + 1000
      setup
      DB.execute("SELECT DISTINCT owner FROM facet_presence").each do |r|
        owner = r["owner"].to_i
        next if alive?(owner)
        rows = DB.execute("SELECT stream, key, meta FROM facet_presence WHERE owner = ? ORDER BY stream", [owner])
        DB.execute("DELETE FROM facet_presence WHERE owner = ?", [owner])
        by_stream = {}
        rows.each { |x| (by_stream[x["stream"].to_s] ||= []) << [x["key"].to_s, x["meta"].to_s] }
        by_stream.each { |s, pairs| broadcast_leaves(s, pairs) }
        Facet.log("presence: process #{owner} is gone; #{rows.size} entr#{rows.size == 1 ? "y" : "ies"} expired")
      end
    end
  end

  RUNNER_HOOKS << proc { Presence.sweep }

  class Channel
    # Presence entries tracked by this subscription (untracked when it ends).
    def facet_presence_refs
      r = @facet_presence_refs
      if r.nil?
        r = [""]
        r.pop
        @facet_presence_refs = r
      end
      r
    end

    # Tracks on this subscription explicitly (any stream; default: the
    # first one it streams from).
    def track_presence(key, meta = {}, stream: nil)
      Presence.track(stream.nil? ? streams.first.to_s : stream.to_s, key, meta, self)
    end

    def transmit_presence_state(stream)
      transmit({ "type" => "presence_state", "state" => Presence.list(stream) })
    end

    # The server calls facet_setup, then subscribed, then rejected?; and
    # facet_perform for actions. Presence.track called meanwhile belongs
    # to this subscription.
    alias facet_setup_without_presence facet_setup
    def facet_setup(connection, identifier, params, loop)
      facet_setup_without_presence(connection, identifier, params, loop)
      $facet_presence_channel = self
    end

    alias facet_rejected_without_presence rejected?
    def rejected?
      $facet_presence_channel = nil
      facet_rejected_without_presence
    end

    alias facet_perform_without_presence facet_perform
    def facet_perform(data)
      $facet_presence_channel = self
      begin
        facet_perform_without_presence(data)
      ensure
        $facet_presence_channel = nil
      end
    end

    alias facet_stop_streams_without_presence stop_all_streams
    def stop_all_streams
      facet_stop_streams_without_presence
      refs = @facet_presence_refs
      return if refs.nil? || refs.empty?
      @facet_presence_refs = nil
      refs.each { |ref| Presence.untrack_ref(ref) }
    end
  end
end
