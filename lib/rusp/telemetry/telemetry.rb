# Rusp::Telemetry -- events, metrics and traces, built in. See docs/telemetry-and-dashboard.md.
#
#   Rusp::Telemetry.attach("rusp.request.stop") do |measurements, meta|
#     Rusp.log("slow #{meta["route"]}") if measurements["duration"] > 250
#   end
#   Rusp::Telemetry.emit("notes.created", { "bytes" => 120.0 }, { "kind" => "short" })
#   Rusp::Telemetry.span("charge card") { gateway.charge }
#
# Off unless enabled (config/initializers/telemetry.rb `enabled true`, RUSP_TELEMETRY=1,
# or development with the dashboard compiled in). Off, every
# instrumentation point in the framework is one global read:
#
#   Telemetry.request_stop(request, response) if $rusp_telemetry
#
# On, the hot path is a handful of direct C calls into memory shared by
# every process (rusp/telemetry_native): no Ruby allocation per request
# unless a handler or app metric is attached to the request events.
#
# Metrics and handlers declared in config/initializers/telemetry.rb are compiled by
# `rusp build` into plain Ruby (tmp/rusp/telemetry.rb): an event's metrics
# are updated by a generated `case`, never by looking names up at run time.
require_relative "events"
require_relative "native"

$rusp_telemetry = false
$rusp_tm_route = nil
$rusp_tm_req = nil
$rusp_tm_dispatching = false
$rusp_tm_quiet = false
$rusp_tm_next_sample = 0
$rusp_tm_slot = -2

module Rusp
  # A request parks (lib/rusp/server/park.rb): its trace in progress and
  # its telemetry globals are set aside for the requests that run while it
  # waits, and put back when it resumes.
  #: () -> Rusp::TelemetryParked?
  def self.park_telemetry_save
    return nil unless $rusp_telemetry
    TelemetryParked.new($rusp_tm_req, $rusp_tm_route, $rusp_tm_dispatching, $rusp_tm_quiet, TelemetryNative.rusp_tm_park_save)
  end

  #: (Rusp::TelemetryParked?) -> void
  def self.park_telemetry_restore(t)
    return nil if t.nil?
    $rusp_tm_req = t.req
    $rusp_tm_route = t.route
    $rusp_tm_dispatching = t.dispatching
    $rusp_tm_quiet = t.quiet
    TelemetryNative.rusp_tm_park_restore(t.ctx)
    nil
  end

  # The router's routes carry their index in this process's telemetry
  # route table (assigned on first use, per process).
  class Route
    attr_accessor :rusp_tm_id
  end

  class Channel
    # The dashboard's own live refreshes are not traced (rusp/dashboard).
    def rusp_tm_quiet?
      false
    end
  end

  class Request
    # The raw header block to the C side, which reads traceparent and
    # X-Request-Id there without parsing every header. Strings passed to C
    # are copied, so this happens only when the request id or trace context
    # is needed (a log line, a kept trace), not for every request.
    def rusp_tm_headers
      TelemetryNative.rusp_tm_req_headers(@raw, @head_off, @head_len)
    end

    # A kept request's text, for its trace and the recent-requests list.
    def rusp_tm_detail
      TelemetryNative.rusp_tm_req_detail(@raw, @head_off, @head_len, @request_method, @path, @query_string)
    end
  end

  # One declared metric (config/initializers/telemetry.rb).
  class TelemetryMetric
    attr_reader :id #: Integer
    attr_reader :name #: String
    attr_reader :kind #: String
    attr_reader :event #: Integer
    attr_reader :measurement #: String
    attr_reader :tags #: String
    attr_reader :unit #: String
    attr_reader :description #: String

    #: (Integer, String, String, Integer, String, String, String, String) -> void
    def initialize(id, name, kind, event, measurement, tags, unit, description)
      @id = id
      @name = name
      @kind = kind
      @event = event
      @measurement = measurement
      @tags = tags
      @unit = unit
      @description = description
    end
  end

  module Telemetry
    NAMES = TelemetryEvents::NAMES
    REQUEST_START = 0
    REQUEST_STOP = 1
    REQUEST_EXCEPTION = 2
    DB_QUERY = 3
    JOB_ENQUEUE = 4
    JOB_START = 5
    JOB_STOP = 6
    JOB_EXCEPTION = 7
    JOB_RETRY = 8
    CABLE_CONNECT = 9
    CABLE_DISCONNECT = 10
    CABLE_SUBSCRIBE = 11
    CABLE_MESSAGE = 12
    CABLE_BROADCAST = 13
    MAILER_DELIVER = 14
    CACHE_HIT = 15
    CACHE_MISS = 16
    RENDER = 17
    FIRST_APP_EVENT = TelemetryEvents::FIRST_APP_EVENT
    MAX_EVENTS = TelemetryEvents::MAX_EVENTS

    # Span kinds (the waterfall's colours).
    SPAN_REQUEST = 1
    SPAN_ACTION = 2
    SPAN_DB = 3
    SPAN_RENDER = 4
    SPAN_CACHE = 5
    SPAN_JOB = 6
    SPAN_CABLE = 7
    SPAN_MAIL = 8
    SPAN_CUSTOM = 9
    SPAN_NAMES = ["", "request", "action", "db", "render", "cache", "job", "cable", "mail", "span"]

    # Does any handler or metric listen to event id i?
    WATCH = Array.new(MAX_EVENTS, false)
    APP_EVENTS = [""]
    APP_EVENTS.pop
    HANDLER_EVENTS = [0]
    HANDLER_EVENTS.pop
    HANDLER_PROCS = []
    METRICS = []
    # [sample_rate, slow_ms, console every (s), otlp every (s)]
    SETTINGS = [0.1, 500.0, 0.0, 10.0]
    # [otlp endpoint, service name]
    STRINGS = ["", ""]
    # [compiled-in default: 1 on, 0 off, -1 development only; prometheus; dashboard]
    FLAGS = [-1, 0, 0]
    # Run once telemetry is on (now, if it already is): the job runner's
    # heartbeat and the OTLP exporter register here (rusp/telemetry_db,
    # rusp/telemetry_otlp), so turning telemetry on late -- the dashboard
    # mounting after config/app.rb -- still installs them.
    ENABLE_HOOKS = []

    def self.enabled?
      $rusp_telemetry
    end

    # Maps the shared memory (in the master, before workers fork) and turns
    # instrumentation on. One slot per worker: RUSP_WORKERS, else one per
    # core, as the supervisor will start.
    def self.enable!
      return true if $rusp_telemetry
      w = ENV["RUSP_WORKERS"].to_s
      # (as many slots as the supervisor will start workers: a server
      # database's app runs several per core, Rusp.default_workers)
      n = w.empty? ? Rusp.default_workers : w.to_i
      n = Rusp.default_workers if n < 0
      return false if TelemetryNative.rusp_tm_create(n) != 1
      apply_settings
      $rusp_telemetry = true
      ENABLE_HOOKS.each { |h| h.call }
      true
    end

    def self.on_enable(&block)
      ENABLE_HOOKS << block
      block.call if $rusp_telemetry
      nil
    end

    # Run-time overrides: RUSP_TELEMETRY_SAMPLE (0..1), RUSP_TELEMETRY_SLOW_MS,
    # RUSP_TELEMETRY_CONSOLE (seconds, 0 = off), RUSP_OTLP_ENDPOINT ("" = off).
    def self.apply_settings
      r = ENV["RUSP_TELEMETRY_SAMPLE"].to_s
      SETTINGS[0] = r.to_f unless r.empty?
      s = ENV["RUSP_TELEMETRY_SLOW_MS"].to_s
      SETTINGS[1] = s.to_f unless s.empty?
      c = ENV["RUSP_TELEMETRY_CONSOLE"].to_s
      SETTINGS[2] = c.to_f unless c.empty?
      STRINGS[0] = ENV["RUSP_OTLP_ENDPOINT"].to_s if ENV.key?("RUSP_OTLP_ENDPOINT")
      TelemetryNative.rusp_tm_config(SETTINGS[0], (SETTINGS[1] * 1000.0).to_i)
    end

    # Rusp::Telemetry.configure(sample_rate: 0.2, slow_ms: 250)
    def self.configure(sample_rate: nil, slow_ms: nil, console_every: nil)
      SETTINGS[0] = sample_rate.to_f unless sample_rate.nil?
      SETTINGS[1] = slow_ms.to_f unless slow_ms.nil?
      SETTINGS[2] = console_every.to_f unless console_every.nil?
      apply_settings if $rusp_telemetry
      nil
    end

    def self.sample_rate
      SETTINGS[0]
    end

    def self.slow_ms
      SETTINGS[1]
    end

    # Should telemetry be on in this process? RUSP_TELEMETRY=1/0 wins,
    # then config/initializers/telemetry.rb's `enabled`, then: on in development when
    # `dev_default` (the dashboard is compiled in).
    #: (bool) -> bool
    def self.wanted?(dev_default)
      env = ENV["RUSP_TELEMETRY"].to_s
      return env == "1" || env == "true" unless env.empty?
      f = FLAGS[0]
      return f == 1 if f >= 0
      dev_default && ENV["RUSP_ENV"] == "development"
    end

    # ---- events, handlers, metrics (the app's API) ------------------------------------------

    # Registers an app event (tmp/rusp/telemetry.rb does, from config/initializers/telemetry.rb).
    #: (String) -> Integer
    def self.define_event(name)
      i = APP_EVENTS.index(name)
      return FIRST_APP_EVENT + i unless i.nil?
      return -1 if FIRST_APP_EVENT + APP_EVENTS.size >= MAX_EVENTS
      APP_EVENTS << name
      FIRST_APP_EVENT + APP_EVENTS.size - 1
    end

    # Event name (or id) -> id; -1 if unknown.
    def self.event_id(event)
      return event if event.is_a?(Integer)
      name = event.to_s
      i = NAMES.index(name)
      return i unless i.nil?
      j = APP_EVENTS.index(name)
      j.nil? ? -1 : FIRST_APP_EVENT + j
    end

    #: (Integer) -> String
    def self.event_name(id)
      return NAMES[id].to_s if id >= 0 && id < NAMES.size
      j = id - FIRST_APP_EVENT
      j >= 0 && j < APP_EVENTS.size ? APP_EVENTS[j].to_s : "event.#{id}"
    end

    # attach("rusp.request.stop") { |measurements, meta| ... }
    # Measurements are Floats (durations in ms), metadata Strings.
    def self.attach(event, &block)
      id = event_id(event)
      id = define_event(event.to_s) if id < 0
      return -1 if id < 0
      HANDLER_EVENTS << id
      HANDLER_PROCS << block
      WATCH[id] = true
      id
    end

    def self.detach_all
      HANDLER_EVENTS.clear
      HANDLER_PROCS.clear
      i = 0
      while i < MAX_EVENTS
        WATCH[i] = false
        i += 1
      end
      METRICS.each { |m| WATCH[m.event] = true }
      nil
    end

    # emit("notes.created", { "bytes" => 120 }, { "kind" => "short" })
    def self.emit(event, measurements = nil, meta = nil)
      return nil unless $rusp_telemetry
      id = event_id(event)
      return nil if id < 0 || !WATCH[id]
      dispatch_event(id, Telemetry.floats(measurements), Telemetry.strings(meta))
      nil
    end

    #: (untyped) -> Hash[String, Float]
    def self.floats(h)
      out = { "" => 0.0 }
      out.clear
      if h.is_a?(Hash)
        h.each { |k, v| out[k.to_s] = v.to_f }
      end
      out
    end

    #: (untyped) -> Hash[String, String]
    def self.strings(h)
      out = Params.table
      if h.is_a?(Hash)
        h.each { |k, v| out[k.to_s] = v.to_s }
      end
      out
    end

    #: (Integer, Hash[String, Float], Hash[String, String]) -> void
    def self.dispatch_event(id, m, meta)
      return if $rusp_tm_dispatching # a handler's own queries do not re-enter
      $rusp_tm_dispatching = true
      begin
        Telemetry.rusp_metric_dispatch(id, m, meta)
        i = 0
        n = HANDLER_EVENTS.size
        while i < n
          if HANDLER_EVENTS[i] == id
            begin
              HANDLER_PROCS[i].call(m, meta)
            rescue => e
              Rusp.log_error(e, "telemetry handler for #{event_name(id)}")
            end
          end
          i += 1
        end
      ensure
        $rusp_tm_dispatching = false
      end
    end

    # Generated by `rusp build` from config/initializers/telemetry.rb: a `case` over
    # event ids updating each declared metric.
    #: (Integer, Hash[String, Float], Hash[String, String]) -> void
    def self.rusp_metric_dispatch(id, m, meta)
      nil
    end

    #: (String, String, String, String, String, String, String) -> Integer
    def self.define_metric(name, kind, event, measurement, tags, unit, description)
      id = event_id(event)
      id = define_event(event) if id < 0
      METRICS << TelemetryMetric.new(METRICS.size, name, kind, id, measurement, tags, unit, description)
      WATCH[id] = true if id >= 0
      METRICS.size - 1
    end

    # One observation of metric `id` (generated code calls this).
    #: (Integer, String, Float) -> void
    def self.record_sample(id, tags, value)
      TelemetryNative.rusp_tm_metric(id, tags, value)
    end

    # A tag value from metadata: bounded, so a series cannot explode.
    #: (Hash[String, String], String) -> String
    def self.tag_value(meta, key)
      v = meta[key]
      return "" if v.nil?
      v.length > 48 ? v[0, 48].to_s : v
    end

    #: (Hash[String, Float], String) -> Float
    def self.measurement(m, key)
      v = m[key]
      v.nil? ? 0.0 : v
    end

    # Times the block as a span of the current trace (and an event when
    # one is attached): Rusp::Telemetry.span("charge card") { ... }
    def self.span(name)
      return yield unless $rusp_telemetry
      s = TelemetryNative.rusp_tm_span_begin(SPAN_CUSTOM, name.to_s, name.to_s.bytesize)
      begin
        result = yield
      rescue => e
        TelemetryNative.rusp_tm_span_end(s, 1)
        raise e
      end
      TelemetryNative.rusp_tm_span_end(s, 0)
      result
    end

    # The W3C traceparent of the current trace, for outgoing calls
    # ("" outside a trace).
    def self.traceparent
      return "" unless $rusp_telemetry
      read_headers
      TelemetryNative.rusp_tm_traceparent
    end

    def self.request_id
      read_headers
      TelemetryNative.rusp_tm_rid
    end

    # The current request's trace context (traceparent, X-Request-Id), read
    # on first need.
    def self.read_headers
      r = $rusp_tm_req
      r.rusp_tm_headers unless r.nil?
    end

    def self.active?
      TelemetryNative.rusp_tm_active == 1
    end

    # Leaves the current request out of the telemetry (the dashboard's own
    # pages, Prometheus scrapes).
    def self.ignore_request
      TelemetryNative.rusp_tm_discard if $rusp_telemetry
    end

    # Secrets out of free text: values of password/token/secret/... keys
    # (key=value, key: value, "key":"value") become [FILTERED].
    #: (String) -> String
    def self.filter_secrets(s)
      return s if s.empty?
      TelemetryNative.rusp_tm_filter(s, s.bytesize).force_encoding(Encoding::UTF_8)
    end

    # ---- framework instrumentation points (each guarded by $rusp_telemetry) ------------------

    # In a forked child (supervisor): take over this child's slot.
    #: (Integer) -> void
    def self.forked(idx)
      $rusp_tm_slot = TelemetryNative.rusp_tm_attach(idx == 1000 ? -1 : idx)
      TelemetryNative.rusp_tm_reset_live
      TelemetryNative.rusp_tm_sample
      $rusp_tm_next_sample = 0
    end

    # From the master's loop (a master in Ruby: under `rusp server` it holds
    # the program every worker was forked from), once a second: its own
    # memory and CPU in its slot.
    #: (Integer) -> void
    def self.master_tick(now_ms)
      return if now_ms < $rusp_tm_next_sample
      $rusp_tm_next_sample = now_ms + 1000
      TelemetryNative.rusp_tm_sample
    end

    # Ten times a second from each event loop (and the job runner).
    #: (Integer) -> void
    def self.tick(now_ms)
      return if now_ms < $rusp_tm_next_sample
      $rusp_tm_next_sample = now_ms + 1000
      TelemetryNative.rusp_tm_sample
      Telemetry.console_tick(now_ms) if SETTINGS[2] > 0.0
    end

    # The console reporter (rusp/telemetry_report replaces this).
    #: (Integer) -> void
    def self.console_tick(now_ms)
      nil
    end

    #: (Rusp::Request) -> void
    def self.request_start(req)
      $rusp_tm_route = nil
      $rusp_tm_req = req
      TelemetryNative.rusp_tm_req_begin
      if WATCH[REQUEST_START]
        meta = Params.table
        meta["method"] = req.request_method
        meta["path"] = req.path
        dispatch_event(REQUEST_START, Telemetry.floats(nil), meta)
      end
    end

    #: (Rusp::Route) -> void
    def self.route_matched(route)
      $rusp_tm_route = route
      id = route.rusp_tm_id
      if id.nil?
        id = TelemetryNative.rusp_tm_route_register(route.verb, route.pattern, route.controller_path, route.action)
        route.rusp_tm_id = id
      end
      TelemetryNative.rusp_tm_route(id)
    end

    # Counters always; the request's text only when its trace is kept.
    #: (Rusp::Request, Rusp::Response) -> void
    def self.request_stop(req, res)
      req.rusp_tm_detail if TelemetryNative.rusp_tm_req_end(res.status) == 1
      $rusp_tm_req = nil
      request_stop_event(req, res) if WATCH[REQUEST_STOP]
    end

    #: (Rusp::Request, Rusp::Response) -> void
    def self.request_stop_event(req, res)
      m = Telemetry.floats(nil)
      m["duration"] = TelemetryNative.rusp_tm_last_dur / 1000.0
      meta = Params.table
      meta["method"] = req.request_method
      meta["path"] = req.path
      st = res.status
      meta["status"] = st.to_s
      meta["status_class"] = "#{st / 100}xx"
      r = $rusp_tm_route
      if r.nil?
        meta["route"] = "(unmatched)"
        meta["controller"] = ""
        meta["action"] = ""
      else
        meta["route"] = r.verb + " " + r.pattern
        meta["controller"] = r.controller_path
        meta["action"] = r.action
      end
      dispatch_event(REQUEST_STOP, m, meta)
    end

    # Rusp.log_error: an exception somewhere (request, channel, loop).
    #: (Exception, String) -> void
    def self.error_seen(e, context)
      bt = (e.backtrace || []).first(20).join("\n")
      TelemetryNative.rusp_tm_error(e.class.name.to_s, e.message.to_s, context, bt)
      if WATCH[REQUEST_EXCEPTION] && active?
        meta = Params.table
        meta["kind"] = e.class.name.to_s
        meta["reason"] = Telemetry.filter_secrets(e.message.to_s)
        meta["context"] = context
        dispatch_event(REQUEST_EXCEPTION, Telemetry.floats(nil), meta)
      end
    end

    # A template render (Controller#render_template): its span index.
    #: (String) -> Integer
    def self.render_start(name)
      TelemetryNative.rusp_tm_span_begin(SPAN_RENDER, name, name.bytesize)
    end

    #: (Integer, String) -> void
    def self.render_stop(span, name)
      TelemetryNative.rusp_tm_span_end(span, 0)
      return unless WATCH[RENDER]
      m = Telemetry.floats(nil)
      m["duration"] = TelemetryNative.rusp_tm_span_dur(span) / 1000.0
      meta = Params.table
      meta["template"] = name
      dispatch_event(RENDER, m, meta)
    end

    # Rusp::DB.execute (rusp/telemetry_db wraps it).
    #: (String, Integer, Integer) -> void
    def self.db_query(sql, dur_us, rows)
      TelemetryNative.rusp_tm_db(sql, sql.bytesize, dur_us, rows)
      if WATCH[DB_QUERY]
        m = Telemetry.floats(nil)
        m["duration"] = dur_us / 1000.0
        m["rows"] = rows.to_f
        meta = Params.table
        meta["sql"] = sql
        sp = sql.lstrip.index(" ")
        meta["operation"] = (sp.nil? ? sql.lstrip : sql.lstrip[0, sp].to_s).upcase
        dispatch_event(DB_QUERY, m, meta)
      end
    end

    # Mailer.deliver: its span (closed by mail_stop); -1 outside a trace.
    #: (String) -> Integer
    def self.mail_start(subject)
      s = TelemetryNative.rusp_tm_span_begin(SPAN_MAIL, "deliver mail", 12)
      TelemetryNative.rusp_tm_count(1) if s < 0 # outside a trace: still counted
      s
    end

    #: (Integer, String) -> void
    def self.mail_stop(span, subject)
      TelemetryNative.rusp_tm_span_end(span, 0) if span >= 0
      return unless WATCH[MAILER_DELIVER]
      m = Telemetry.floats(nil)
      m["duration"] = TelemetryNative.rusp_tm_span_dur(span) / 1000.0
      meta = Params.table
      meta["subject"] = subject
      dispatch_event(MAILER_DELIVER, m, meta)
    end

    # Cache#fetch: hit or miss.
    #: (String, bool) -> void
    def self.cache_event(key, hit)
      TelemetryNative.rusp_tm_cache(hit ? 1 : 0, key, key.bytesize)
      ev = hit ? CACHE_HIT : CACHE_MISS
      if WATCH[ev]
        meta = Params.table
        meta["key"] = key
        dispatch_event(ev, Telemetry.floats(nil), meta)
      end
    end

    # WebSocket bookkeeping. kind: 1 connect, 2 disconnect, 3 subscribe,
    # 4 unsubscribe, 5 stream_from, 6 stream stopped, 7 broadcast.
    #: (Integer, String) -> void
    def self.cable(kind, name)
      TelemetryNative.rusp_tm_cable(kind, name)
      ev = kind == 1 ? CABLE_CONNECT : kind == 2 ? CABLE_DISCONNECT : kind == 3 ? CABLE_SUBSCRIBE : kind == 7 ? CABLE_BROADCAST : -1
      if ev >= 0 && WATCH[ev]
        meta = Params.table
        meta[kind == 7 ? "stream" : "channel"] = name
        dispatch_event(ev, Telemetry.floats(nil), meta)
      end
    end

    # A client message to a channel: a trace of its own (not for the
    # dashboard's own refreshes).
    #: (Rusp::Channel, String) -> void
    def self.message_start(ch, action)
      quiet = ch.rusp_tm_quiet?
      $rusp_tm_quiet = quiet
      return if quiet
      name = ch.class.name.to_s
      TelemetryNative.rusp_tm_cable(8, name)
      TelemetryNative.rusp_tm_msg_begin(name, action)
    end

    #: (Rusp::Channel, String) -> void
    def self.message_stop(ch, action)
      if $rusp_tm_quiet
        $rusp_tm_quiet = false
        return
      end
      return if TelemetryNative.rusp_tm_active == 0
      TelemetryNative.rusp_tm_msg_end(0)
      return unless WATCH[CABLE_MESSAGE]
      m = Telemetry.floats(nil)
      m["duration"] = TelemetryNative.rusp_tm_last_dur / 1000.0
      meta = Params.table
      meta["channel"] = ch.class.name.to_s
      meta["action"] = action
      dispatch_event(CABLE_MESSAGE, m, meta)
    end

    # Jobs (the job runner).
    #: (String, String) -> void
    def self.job_enqueued(job, queue)
      TelemetryNative.rusp_tm_count(2)
      if WATCH[JOB_ENQUEUE]
        meta = Params.table
        meta["job"] = job
        meta["queue"] = queue
        dispatch_event(JOB_ENQUEUE, Telemetry.floats(nil), meta)
      end
    end

    #: (String, String, Integer, Integer) -> void
    def self.job_start(job, queue, id, attempt)
      TelemetryNative.rusp_tm_job_begin(job, queue, id, attempt)
      if WATCH[JOB_START]
        m = Telemetry.floats(nil)
        m["attempt"] = attempt.to_f
        dispatch_event(JOB_START, m, Telemetry.job_meta(job, queue, ""))
      end
    end

    # outcome: 0 done, 1 will retry, 2 failed for good, 3 discarded
    #: (String, String, Integer, Integer) -> void
    def self.job_stop(job, queue, attempt, outcome)
      TelemetryNative.rusp_tm_job_end(outcome)
      if WATCH[JOB_STOP]
        m = Telemetry.floats(nil)
        m["duration"] = TelemetryNative.rusp_tm_last_dur / 1000.0
        m["attempt"] = attempt.to_f
        res = outcome == 0 ? "ok" : outcome == 1 ? "retry" : outcome == 2 ? "failed" : "discarded"
        dispatch_event(JOB_STOP, m, Telemetry.job_meta(job, queue, res))
      end
    end

    # A job raised: grouped with the other errors, then job_stop.
    #: (Exception, String, String, Integer, Integer, Integer) -> void
    def self.job_failed(e, job, queue, attempt, outcome, wait)
      bt = (e.backtrace || []).first(20).join("\n")
      TelemetryNative.rusp_tm_error(e.class.name.to_s, e.message.to_s, "job " + job, bt)
      if WATCH[JOB_EXCEPTION]
        m = Telemetry.floats(nil)
        m["attempt"] = attempt.to_f
        meta = Telemetry.job_meta(job, queue, "")
        meta["kind"] = e.class.name.to_s
        meta["reason"] = Telemetry.filter_secrets(e.message.to_s)
        dispatch_event(JOB_EXCEPTION, m, meta)
      end
      if outcome == 1 && WATCH[JOB_RETRY]
        m = Telemetry.floats(nil)
        m["attempt"] = attempt.to_f
        m["wait"] = wait.to_f
        dispatch_event(JOB_RETRY, m, Telemetry.job_meta(job, queue, ""))
      end
      job_stop(job, queue, attempt, outcome)
    end

    #: (String, String, String) -> Hash[String, String]
    def self.job_meta(job, queue, result)
      meta = Params.table
      meta["job"] = job
      meta["queue"] = queue
      meta["result"] = result unless result.empty?
      meta
    end

    # Logging.write: into the shared log ring; answers the request id of
    # the trace in progress ("" outside one).
    #: (Integer, String) -> String
    def self.log_line(level, msg)
      active = TelemetryNative.rusp_tm_active == 1
      read_headers if active
      TelemetryNative.rusp_tm_log(level, msg, msg.bytesize)
      active ? TelemetryNative.rusp_tm_rid : ""
    end

    # The revision of Spinel this binary was compiled with (tmp/rusp/telemetry.rb).
    def self.spinel_revision
      ""
    end
  end

  # Telemetry exporters and error reporters (OpenTelemetry, Sentry...) are
  # integrations: each subclasses this and registers an instance by name at
  # load time; config/app.rb turns one on:
  #   Rusp.telemetry_exporter :otlp, endpoint: "http://collector:4318", every: 10
  #   Rusp.error_reporter :sentry, dsn: ENV["SENTRY_DSN"].to_s
  # Turning one on turns telemetry on (unless config/initializers/telemetry.rb says
  # `enabled false`); exporters run in the job runner (Rusp::RUNNER_HOOKS).
  class TelemetryExporter
    # The options given in config/app.rb, as strings.
    #: (Hash[String, String]) -> void
    def configure(options)
      nil
    end
  end

  TELEMETRY_EXPORTERS = {} # name -> Rusp::TelemetryExporter

  #: (String, Rusp::TelemetryExporter) -> void
  def self.register_telemetry_exporter(name, exporter)
    TELEMETRY_EXPORTERS[name.to_s] = exporter
    nil
  end

  def self.telemetry_exporter(name, **options)
    opts = {}
    options.each { |k, v| opts[k.to_s] = v.to_s }
    Rusp.start_telemetry_exporter(name.to_s, opts)
  end

  def self.error_reporter(name, **options)
    opts = {}
    options.each { |k, v| opts[k.to_s] = v.to_s }
    Rusp.start_telemetry_exporter(name.to_s, opts)
  end

  #: (String, Hash[String, String]) -> void
  def self.start_telemetry_exporter(n, opts)
    e = TELEMETRY_EXPORTERS[n]
    raise ArgumentError, "telemetry exporter :#{n} is not compiled in (#{TELEMETRY_EXPORTERS.keys.join(", ")})" if e.nil?
    e.configure(opts)
    Telemetry::FLAGS[0] = 1 if Telemetry::FLAGS[0] < 0
    Telemetry.enable! if Telemetry.wanted?(false)
    nil
  end
end

Rusp::Telemetry.enable! if Rusp::Telemetry.wanted?(false)
