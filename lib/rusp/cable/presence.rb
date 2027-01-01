# Presence: who is connected to a stream, consistent
# across every worker process.
#
#   class RoomChannel < Rusp::Channel
#     def subscribed
#       stream_from "room:#{params[:id]}"
#       Rusp::Presence.track("room:#{params[:id]}", connection[:user_id].to_s, { "name" => "Ada" })
#       transmit_presence_state("room:#{params[:id]}")
#     end
#   end
#
#   Rusp::Presence.list("room:1")
#   # => {"5" => {"metas" => [{"name" => "Ada", "phx_ref" => "...", "online_at" => 1766400000}]}}
#
# Subscribers of the stream receive diffs, as Rusp.broadcast messages:
#   {"type":"presence_diff","joins":{"5":{"metas":[...]}},"leaves":{}}
# and `transmit_presence_state` sends the joining client the full state:
#   {"type":"presence_state","state":{...}}
#
# How it stays consistent: every worker holds a replica of every entry, in
# memory (no database write per join or leave). An entry belongs to the
# process that tracked it; called from a channel (in `subscribed` or an
# action) it belongs to that subscription and is untracked when it ends
# (unsubscribe, socket closed). Joins and leaves travel over the broadcast
# hub (Rusp::Hub) just ahead of the presence_diff they cause, so a worker
# has applied a change before any of its clients hears of it. A worker that
# starts (or restarts) asks the others for their entries. When a worker
# dies, the master tells the others; each drops the entries the dead process
# owned and sends its own subscribers the leaves, and `list` never shows
# entries of a process that is gone.
module Rusp
  $rusp_presence_channel = nil

  class PresenceEntry
    attr_reader :stream    #: String
    attr_reader :key       #: String
    attr_reader :ref       #: String
    attr_reader :owner     #: Integer
    attr_reader :meta_json #: String

    #: (String, String, String, Integer, String) -> void
    def initialize(stream, key, ref, owner, meta_json)
      @stream = stream
      @key = key
      @ref = ref
      @owner = owner
      @meta_json = meta_json
    end

    #: () -> Hash[String, untyped]
    def meta
      m = JSON.parse(@meta_json)
      m.is_a?(Hash) ? m : CableScanner.table
    end
  end

  module Presence
    JOIN = "\0presence:join"
    LEAVE = "\0presence:leave"
    SYNC = "\0presence:sync"
    DOWN = "\0presence:down"

    #: () -> Hash[String, Rusp::PresenceEntry]
    def self.ref_table
      t = { "" => PresenceEntry.new("", "", "", 0, "") }
      t.delete("")
      t
    end

    #: () -> Hash[String, Array[Rusp::PresenceEntry]]
    def self.stream_table
      t = { "" => [PresenceEntry.new("", "", "", 0, "")] }
      t.delete("")
      t
    end

    BY_REF = Presence.ref_table       # ref -> entry, every process's
    BY_STREAM = Presence.stream_table # stream -> entries, in join order

    # Answers the entry's ref (pass it to untrack_ref, or let the channel
    # subscription end).
    def self.track(stream, key, meta = {}, channel = nil)
      none = [CableScanner.table]
      none.pop
      track_replacing(stream.to_s, key.to_s, meta, channel, none)
    end

    # Replaces this process's metas for key on stream: one diff that
    # leaves the old metas and joins the new one.
    def self.update(stream, key, meta = {})
      s = stream.to_s
      k = key.to_s
      old = [CableScanner.table]
      old.pop
      own(s, k).each do |e|
        old << e.meta
        remove(e.ref)
        Rusp.hub_send(LEAVE, e.ref)
      end
      track_replacing(s, k, meta, nil, old)
    end

    def self.track_replacing(stream, key, meta, channel, old_metas)
      ch = channel || $rusp_presence_channel
      ref = SecureRandom.hex(8)
      m = CableScanner.table
      meta.each { |k, v| m[k.to_s] = v }
      m["phx_ref"] = ref
      m["online_at"] = Time.now.to_i
      json = JSON.generate(m)
      e = add(stream, key, ref, Native.rusp_getpid, json)
      ch.rusp_presence_refs << ref if ch
      Rusp.hub_send(JOIN, join_record(e))
      joins = CableScanner.table
      joins[key] = { "metas" => [e.meta] }
      leaves = CableScanner.table
      leaves[key] = { "metas" => old_metas } unless old_metas.empty?
      Rusp.broadcast(stream, { "type" => "presence_diff", "joins" => joins, "leaves" => leaves })
      ref
    end

    # Removes every entry for key on stream that this process tracked.
    def self.untrack(stream, key)
      list = own(stream.to_s, key.to_s)
      list.each { |e| untrack_ref(e.ref) }
      list.size
    end

    def self.untrack_ref(ref)
      e = remove(ref.to_s)
      return false if e.nil?
      Rusp.hub_send(LEAVE, e.ref)
      leaves = CableScanner.table
      leaves[e.key] = { "metas" => [e.meta] }
      Rusp.broadcast(e.stream, { "type" => "presence_diff", "joins" => CableScanner.table, "leaves" => leaves })
      true
    end

    # {key => {"metas" => [meta, ...]}}, entries of live processes only.
    def self.list(stream)
      out = CableScanner.table
      entries = BY_STREAM[stream.to_s]
      return out if entries.nil?
      alive = { 0 => true }
      alive.delete(0)
      entries.each do |e|
        ok = alive[e.owner]
        if ok.nil?
          ok = Presence.alive?(e.owner)
          alive[e.owner] = ok
        end
        next unless ok
        entry = out[e.key]
        if entry.nil?
          entry = { "metas" => [] }
          out[e.key] = entry
        end
        entry["metas"] << e.meta
      end
      out
    end

    def self.count(stream)
      list(stream).size
    end

    def self.alive?(owner)
      return true if owner == Native.rusp_getpid
      Process.kill(0, owner)
      true
    rescue Errno::ESRCH
      false
    rescue Errno::EPERM
      true
    end

    # ---- the replica ---------------------------------------------------------

    #: (String, String, String, Integer, String) -> Rusp::PresenceEntry
    def self.add(stream, key, ref, owner, meta_json)
      e = BY_REF[ref]
      return e if e
      e = PresenceEntry.new(stream, key, ref, owner, meta_json)
      BY_REF[ref] = e
      list = BY_STREAM[stream]
      if list.nil?
        BY_STREAM[stream] = [e]
      else
        list << e
      end
      e
    end

    #: (String) -> Rusp::PresenceEntry?
    def self.remove(ref)
      e = BY_REF.delete(ref)
      return nil if e.nil?
      list = BY_STREAM[e.stream]
      if list
        list.delete(e)
        BY_STREAM.delete(e.stream) if list.empty?
      end
      e
    end

    # This process's entries for key on stream.
    def self.own(stream, key)
      me = Native.rusp_getpid
      out = [PresenceEntry.new("", "", "", 0, "")]
      out.pop
      list = BY_STREAM[stream]
      list.each { |e| out << e if e.owner == me && e.key == key } if list
      out
    end

    #: (Rusp::PresenceEntry) -> String
    def self.join_record(e)
      JSON.generate({ "s" => e.stream, "k" => e.key, "r" => e.ref, "o" => e.owner, "m" => e.meta_json })
    end

    # Hub records from the other processes.
    #: (String, String) -> void
    def self.hub_message(kind, payload)
      if kind == JOIN
        h = begin
          JSON.parse(payload)
        rescue JSON::ParserError
          nil
        end
        return unless h.is_a?(Hash)
        add(h["s"].to_s, h["k"].to_s, h["r"].to_s, h["o"].to_i, h["m"].to_s)
      elsif kind == LEAVE
        remove(payload)
      elsif kind == SYNC
        # A worker (re)started: it hears our entries as joins.
        me = Native.rusp_getpid
        BY_REF.each_value { |e| Rusp.hub_send(JOIN, join_record(e)) if e.owner == me }
      elsif kind == DOWN
        owner_down(payload)
      end
    end

    # A process is gone (the master's notice, "pid:logging worker"): its
    # entries go, and this worker's subscribers hear the leaves.
    def self.owner_down(payload)
      colon = payload.index(":") || payload.bytesize
      pid = payload[0, colon].to_i
      logger = payload[(colon + 1)..].to_s.to_i
      gone = [PresenceEntry.new("", "", "", 0, "")]
      gone.pop
      BY_REF.each_value { |e| gone << e if e.owner == pid }
      return if gone.empty?
      by_stream = { "" => CableScanner.table }
      by_stream.delete("")
      gone.each do |e|
        remove(e.ref)
        leaves = by_stream[e.stream]
        if leaves.nil?
          leaves = CableScanner.table
          by_stream[e.stream] = leaves
        end
        entry = leaves[e.key]
        if entry.nil?
          entry = { "metas" => [] }
          leaves[e.key] = entry
        end
        entry["metas"] << e.meta
      end
      l = $rusp_loop
      if l
        by_stream.each do |s, leaves|
          l.cable_deliver(s, JSON.generate({ "type" => "presence_diff", "joins" => CableScanner.table, "leaves" => leaves }))
        end
      end
      if logger == $rusp_hub_slot
        Rusp.log("presence: process #{pid} is gone; #{gone.size} entr#{gone.size == 1 ? "y" : "ies"} expired")
      end
    end
  end

  def self.hub_control(stream, payload)
    Presence.hub_message(stream, payload)
  end

  def self.hub_joined
    hub_send(Presence::SYNC, "")
  end

  class Channel
    # Presence entries tracked by this subscription (untracked when it ends).
    def rusp_presence_refs
      r = @rusp_presence_refs
      if r.nil?
        r = [""]
        r.pop
        @rusp_presence_refs = r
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

    # Presence.track called while `subscribed` runs, or an action, belongs
    # to this subscription; its entries are untracked when the
    # subscription ends. The cable calls rusp_subscription once per
    # subscription step (Channel::SUB_SETUP, SUB_READY, SUB_END), never per
    # message; an action is rusp_perform, cable.rb's wrapper around the
    # channel's generated rusp_perform_action, redefined here so the
    # per-message path of an app without presence stays as it is.
    #: (Integer) -> void
    def rusp_subscription(step)
      if step == SUB_SETUP
        $rusp_presence_channel = self
      elsif step == SUB_READY
        $rusp_presence_channel = nil
      else
        refs = @rusp_presence_refs
        return if refs.nil? || refs.empty?
        @rusp_presence_refs = nil
        refs.each { |ref| Presence.untrack_ref(ref) }
      end
    end

    #: (String, Hash[String, untyped]) -> void
    def rusp_perform(action, data)
      $rusp_presence_channel = self
      begin
        rusp_perform_action(action, data)
      ensure
        $rusp_presence_channel = nil
      end
    end

    # (the same for an action run on a message's view)
    #: (String, Rusp::CableData) -> bool
    def rusp_run_view(action, data)
      $rusp_presence_channel = self
      begin
        rusp_perform_view(action, data)
      ensure
        $rusp_presence_channel = nil
      end
    end
  end
end
