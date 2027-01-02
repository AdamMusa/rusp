# Events, listeners and instrumentation.
#
#   Rusp.events.subscribe("order.placed") { |e| Rusp.log("order #{e[:order_id]}") }
#   Rusp.events.subscribe("order.*") { |e| ... }          # trailing * matches a prefix
#
#   class SendReceipt < Rusp::Listener
#     listen "order.placed", queued: true    # runs in the job runner
#     def handle(event)
#       OrderMailer.new.receipt(Order.find(event[:order_id])).deliver_now
#     end
#   end
#
#   Rusp.events.emit("order.placed", order_id: 1)
#
#   Rusp.instrument("payment.charge", amount: 5) { gateway.charge }   # timed
#
# Built in: "http.request" (method, path, status, duration_ms) and
# "sql.query" (sql, duration_ms), published only while someone listens,
# and the instrumentation events of rusp/support/request_log
# (process_action.action_controller, sql.active_record, ...).
# Rusp::LogSubscriber.attach logs them a line each; in development SQL is
# logged in the request log by default (RUSP_LOG_SQL=0 turns it off,
# RUSP_LOG_SQL=1 on anywhere: where requests are not logged in text, a
# line per statement from the log subscriber).
#
# Sync listeners and subscribers run inside `emit` (their errors
# propagate). Queued listeners get the payload through JSON,
# so its keys come back as Strings; Event#[] accepts either.
module Rusp
  # One published event: its name, payload and (for instrumented blocks)
  # duration.
  class Event
    # (The payload holds any values -- durations, exception pairs, ids --
    # whatever one producer passes: a producer that passes only Strings
    # must not narrow it for the others.)
    # @rbs @payload: Hash[String, untyped]
    attr_reader :name, :payload
    attr_accessor :duration_ms

    #: (String, Hash[String, untyped]) -> void
    def initialize(name, payload)
      @name = name
      h = {} #: Hash[String, untyped]
      payload.each { |k, v| h[k] = v }
      @payload = h
      @duration_ms = 0.0
    end

    def [](key)
      @payload[key.to_s]
    end

    def to_h
      @payload
    end

    def duration
      @duration_ms
    end
  end

  class EventSubscription
    attr_reader :id, :pattern, :block

    def initialize(id, pattern, block)
      @id = id
      @pattern = pattern
      @block = block
    end

    #: (String) -> bool
    def matches?(name)
      p = @pattern
      return true if p == "*" || p == name
      p.end_with?("*") && name.start_with?(p[0, p.length - 1].to_s)
    end
  end

  # [event name, listener class name, queued]
  LISTENERS = []

  class Listener
    # listen "order.placed" / listen "order.placed", "order.paid", queued: true
    def self.listen(*events, queued: false)
      events.each { |e| LISTENERS << [e.to_s, name.to_s, queued ? "queued" : "sync"] }
      EVENTS.refresh
    end

    def handle(event)
      nil
    end
  end

  # Listener class name -> handle(event). `rusp build` writes the real
  # table (tmp/rusp/services.rb) as a `case` over the app's listeners.
  def self.rusp_listener_handle(name, event)
    raise Error, "listener #{name} is not compiled into this binary (run rusp build)"
  end

  class EventBus
    def initialize
      @subs = []
      @next_id = 0
      @watched = {} # event name -> anyone listening? (cached; cleared on subscribe)
    end

    # Answers a handle for unsubscribe.
    def subscribe(pattern, &block)
      @next_id += 1
      @subs << EventSubscription.new(@next_id, pattern.to_s, block)
      refresh
      @next_id
    end

    def unsubscribe(handle)
      @subs.reject! { |s| s.id == handle }
      refresh
      nil
    end

    def refresh
      @watched = {}
      $rusp_sql_events = listening?("sql.query")
      $rusp_rl_bus_events = RequestLog::EVENT_NAMES.any? { |n| listening?(n) }
      $rusp_http_events = listening?("http.request")
      RequestLog.refresh_flags # (what the hooks read: $rusp_sql_watched, $rusp_request_watched, ...)
    end

    #: (String) -> bool
    def listening?(name)
      v = @watched[name]
      return v == true unless v.nil?
      any = @subs.any? { |s| s.matches?(name) } || LISTENERS.any? { |l| l[0] == name }
      @watched[name] = any
      any
    end

    # emit("order.placed", order_id: 1) / emit("order.placed", { "order_id" => 1 })
    def emit(name, payload = nil, **kw)
      publish(Event.new(name.to_s, Rusp.event_payload(payload, kw)))
    end
    alias dispatch emit

    def publish(event)
      name = event.name
      @subs.each { |s| s.block.call(event) if s.matches?(name) }
      LISTENERS.each do |l|
        next unless l[0] == name
        if l[2] == "queued"
          ListenerJob.perform_later("listener" => l[1], "event" => name, "payload" => event.payload)
        else
          Rusp.rusp_listener_handle(l[1], event)
        end
      end
      event
    end

    # For built-in instrumentation: a failing subscriber is logged, never
    # breaks the request or query it observes.
    def publish_safely(event)
      publish(event)
    rescue => e
      Rusp.log_error(e, "event subscriber for #{event.name}")
    end
  end

  EVENTS = EventBus.new
  $rusp_sql_watched = false
  $rusp_sql_events = false
  $rusp_request_watched = false
  $rusp_http_events = false
  $rusp_instrumenting = false

  def self.events
    EVENTS
  end

  def self.subscribe(pattern, &block)
    EVENTS.subscribe(pattern, &block)
  end

  #: (untyped, Hash[Symbol, untyped]) -> Hash[String, untyped]
  def self.event_payload(payload, kw)
    h = {} #: Hash[String, untyped]
    if payload.is_a?(Hash)
      payload.each { |k, v| h[k.to_s] = v }
    elsif !payload.nil?
      h["value"] = payload
    end
    kw.each { |k, v| h[k.to_s] = v }
    h
  end

  # Times the block and publishes `name` with the payload plus
  # duration_ms (and "exception" if it raised); answers the block's value.
  def self.instrument(name, payload = nil, **kw)
    return yield unless EVENTS.listening?(name.to_s)
    ev = Event.new(name.to_s, event_payload(payload, kw))
    t0 = Time.now.to_f
    begin
      result = yield
    rescue => e
      ev.payload["exception"] = [e.class.name.to_s, e.message]
      ev.duration_ms = ((Time.now.to_f - t0) * 1000.0).round(3)
      EVENTS.publish(ev)
      raise e
    end
    ev.duration_ms = ((Time.now.to_f - t0) * 1000.0).round(3)
    ev.payload["duration_ms"] = ev.duration_ms
    EVENTS.publish(ev)
    result
  end

  # Runs queued listeners in the job runner.
  class ListenerJob < Job
    queue_as :events

    def perform(args)
      payload = args["payload"]
      h = {}
      payload.each { |k, v| h[k.to_s] = v } if payload.is_a?(Hash)
      Rusp.rusp_listener_handle(args["listener"].to_s, Event.new(args["event"].to_s, h))
    end
  end

  # Logs requests and SQL queries (a subscriber to their events).
  module LogSubscriber
    INTERNAL = /\b(rusp_jobs|rusp_job_locks|rusp_schedule|rusp_presence|rusp_cache|schema_migrations)\b|\APRAGMA/

    def self.attach(sql: true, requests: false)
      if sql
        Rusp.subscribe("sql.query") do |e|
          q = e["sql"].to_s
          Rusp.log("SQL (#{e.duration_ms}ms) #{q.gsub(/\s+/, " ")[0, 300]}") unless q.match?(INTERNAL)
        end
      end
      if requests
        Rusp.subscribe("http.request") do |e|
          Rusp.log("#{e["method"]} #{e["path"]} -> #{e["status"]} (#{e.duration_ms}ms)")
        end
      end
      nil
    end
  end

  # ---- built-in instrumentation ------------------------------------------------
  # Hooks the originals call, so the cost when nobody listens is one or two
  # global reads per call.

  module DB
    # A statement has run (DB.execute, and the ORM's reads when watched):
    # a sql.query event when something listens. A subscriber that queries
    # (or enqueues) does not re-enter here.
    #: (String, Integer) -> void
    def self.events_sql(sql, t0)
      return nil if $rusp_instrumenting || !$rusp_sql_events
      ev = Event.new("sql.query", { "sql" => sql.to_s })
      ev.duration_ms = ((Native.rusp_now_us - t0) / 1000.0).round(3)
      ev.payload["duration_ms"] = ev.duration_ms
      $rusp_instrumenting = true
      EVENTS.publish_safely(ev)
      $rusp_instrumenting = false
      nil
    end
  end

  # The request log's events (rusp/support/request_log) reach Rusp.subscribe.
  module RequestLog
    #: (String) -> bool
    def self.bus_listening?(name)
      EVENTS.listening?(name)
    end

    #: () -> void
    def self.sql_lines_alone
      LogSubscriber.attach(sql: true)
      nil
    end

    #: (String, Hash[String, untyped], Integer) -> void
    def self.bus_publish(name, payload, d)
      ev = Event.new(name, payload)
      ev.duration_ms = (d / 1000.0).round(3)
      ev.payload["duration_ms"] = ev.duration_ms
      EVENTS.publish_safely(ev)
      nil
    end
  end

  class App
    # A request has been answered (App#call, when $rusp_request_watched).
    #: (Rusp::Request, Rusp::Response, Float) -> void
    def events_request(request, response, t0)
      ev = Event.new("http.request", { "method" => request.request_method, "path" => request.path,
                                       "status" => response.status })
      ev.duration_ms = ((Time.now.to_f - t0) * 1000.0).round(3)
      ev.payload["duration_ms"] = ev.duration_ms
      EVENTS.publish_safely(ev)
      nil
    end
  end

end
