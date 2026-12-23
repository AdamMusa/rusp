# Events, listeners and instrumentation (Laravel events, Rails'
# ActiveSupport::Notifications).
#
#   Facet.events.subscribe("order.placed") { |e| Facet.log("order #{e[:order_id]}") }
#   Facet.events.subscribe("order.*") { |e| ... }          # trailing * matches a prefix
#
#   class SendReceipt < Facet::Listener
#     listen "order.placed", queued: true    # runs in the job runner
#     def handle(event)
#       OrderMailer.new.receipt(Order.find(event[:order_id])).deliver_now
#     end
#   end
#
#   Facet.events.emit("order.placed", order_id: 1)
#
#   Facet.instrument("payment.charge", amount: 5) { gateway.charge }   # timed
#
# Built in: "http.request" (method, path, status, duration_ms) and
# "sql.query" (sql, duration_ms), published only while someone listens.
# Facet::LogSubscriber.attach logs them; in development SQL is logged by
# default (FACET_LOG_SQL=0 turns it off, FACET_LOG_SQL=1 on anywhere).
#
# Sync listeners and subscribers run inside `emit` (their errors
# propagate, as in Laravel). Queued listeners get the payload through JSON,
# so its keys come back as Strings; Event#[] accepts either.
module Facet
  # One published event: its name, payload and (for instrumented blocks)
  # duration.
  class Event
    attr_reader :name, :payload
    attr_accessor :duration_ms

    def initialize(name, payload)
      @name = name
      @payload = payload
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

  # Listener class name -> handle(event). `facet build` writes the real
  # table (build/services.rb) as a `case` over the app's listeners.
  def self.facet_listener_handle(name, event)
    raise Error, "listener #{name} is not compiled into this binary (run facet build)"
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
      $facet_sql_events = listening?("sql.query")
      $facet_sql_watched = $facet_sql_events || $facet_telemetry # telemetry hook: it times the ORM's SQL too
      $facet_request_watched = listening?("http.request")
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
      publish(Event.new(name.to_s, Facet.event_payload(payload, kw)))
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
          Facet.facet_listener_handle(l[1], event)
        end
      end
      event
    end

    # For built-in instrumentation: a failing subscriber is logged, never
    # breaks the request or query it observes.
    def publish_safely(event)
      publish(event)
    rescue => e
      Facet.log_error(e, "event subscriber for #{event.name}")
    end
  end

  EVENTS = EventBus.new
  $facet_sql_watched = false
  $facet_sql_events = false
  $facet_request_watched = false
  $facet_instrumenting = false

  def self.events
    EVENTS
  end

  def self.subscribe(pattern, &block)
    EVENTS.subscribe(pattern, &block)
  end

  def self.event_payload(payload, kw)
    h = {}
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
      Facet.facet_listener_handle(args["listener"].to_s, Event.new(args["event"].to_s, h))
    end
  end

  # Logs requests and SQL queries (Rails' log subscribers).
  module LogSubscriber
    INTERNAL = /\b(facet_jobs|facet_job_locks|facet_schedule|facet_presence|facet_cache|schema_migrations)\b|\APRAGMA/

    def self.attach(sql: true, requests: false)
      if sql
        Facet.subscribe("sql.query") do |e|
          q = e["sql"].to_s
          Facet.log("SQL (#{e.duration_ms}ms) #{q.gsub(/\s+/, " ")[0, 300]}") unless q.match?(INTERNAL)
        end
      end
      if requests
        Facet.subscribe("http.request") do |e|
          Facet.log("#{e["method"]} #{e["path"]} -> #{e["status"]} (#{e.duration_ms}ms)")
        end
      end
      nil
    end
  end

  # ---- built-in instrumentation ------------------------------------------------
  # Wrapped around the originals, so the cost when nobody listens is one
  # global read per call.

  module DB
    class << self
      alias_method :facet_execute_uninstrumented, :execute
    end

    def self.execute(sql, binds = [])
      return facet_execute_uninstrumented(sql, binds) unless $facet_sql_events && !$facet_instrumenting
      t0 = Time.now.to_f
      rows = facet_execute_uninstrumented(sql, binds)
      ev = Event.new("sql.query", { "sql" => sql.to_s })
      ev.duration_ms = ((Time.now.to_f - t0) * 1000.0).round(3)
      ev.payload["duration_ms"] = ev.duration_ms
      # A subscriber that queries (or enqueues) must not re-enter here.
      $facet_instrumenting = true
      EVENTS.publish_safely(ev)
      $facet_instrumenting = false
      rows
    end

    # The ORM's reads (DB.query, DB.value) report here when watched.
    def self.sql_done(sql, t0)
      return nil if $facet_instrumenting || !$facet_sql_events
      ev = Event.new("sql.query", { "sql" => sql.to_s })
      ev.duration_ms = ((Time.now.to_f - t0) * 1000.0).round(3)
      ev.payload["duration_ms"] = ev.duration_ms
      $facet_instrumenting = true
      EVENTS.publish_safely(ev)
      $facet_instrumenting = false
      nil
    end
  end

  class App
    alias facet_call_uninstrumented call

    #: (Facet::Request) -> Facet::Response
    def call(request)
      return facet_call_uninstrumented(request) unless $facet_request_watched
      t0 = Time.now.to_f
      response = facet_call_uninstrumented(request)
      ev = Event.new("http.request", { "method" => request.request_method, "path" => request.path,
                                       "status" => response.status })
      ev.duration_ms = ((Time.now.to_f - t0) * 1000.0).round(3)
      ev.payload["duration_ms"] = ev.duration_ms
      EVENTS.publish_safely(ev)
      response
    end
  end

  if ENV["FACET_LOG_SQL"] == "1" || (ENV["FACET_ENV"] == "development" && ENV["FACET_LOG_SQL"] != "0")
    LogSubscriber.attach(sql: true)
  end
end
