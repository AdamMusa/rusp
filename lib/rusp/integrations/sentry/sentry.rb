# Error reporting to Sentry, or anything that speaks Sentry's envelope
# protocol (GlitchTip, Bugsink, self-hosted Sentry):
#
#   # config/app.rb (`rusp build` compiles this integration in)
#   Rusp.error_reporter :sentry                     # DSN from SENTRY_DSN at run time
#   Rusp.error_reporter :sentry, dsn: "https://...", every: 5   # how often the job runner sends (default 5 s)
#
#   SENTRY_DSN=https://<public key>@o0.ingest.sentry.io/<project id>
#   SENTRY_ENVIRONMENT=production   (default RUSP_ENV)   SENTRY_RELEASE=v42   SENTRY_SERVER_NAME=web-1
#
# Errors are the ones telemetry groups (Rusp.log_error: requests,
# channels, the event loop; failed jobs), so turning it on turns telemetry
# on (unless config/initializers/telemetry.rb says `enabled false`).
# The job runner -- never a request worker -- reads the grouped errors
# every `every` seconds and sends one event per group that occurred since
# its last send (POST /api/<project>/envelope/, X-Sentry-Auth with the
# public key), with the exception's class, message and backtrace frames,
# the request's method and path (query values that look secret
# filtered), the environment, release, server name, the trace id and how
# many times it occurred. Nothing else of the request is sent: no
# cookies, headers, bodies or params. Messages and backtraces went
# through Telemetry.filter_secrets when they were recorded. A 429 or 503
# makes it wait for Retry-After (or a minute).
#
# The exporter needs the job runner, so an app without a database reports
# nothing. It pulls in rusp/http_client; apps that do not name it do not
# link it. Registered in the core's telemetry exporter registry.
module Rusp
  module SentryNative
    ffi_source <<-C
      #include <unistd.h>
      #include <string.h>
      static char rusp_sentry_host[256];
      const char *rusp_sentry_hostname(void) {
        if (gethostname(rusp_sentry_host, sizeof rusp_sentry_host - 1) != 0) rusp_sentry_host[0] = 0;
        rusp_sentry_host[sizeof rusp_sentry_host - 1] = 0;
        return rusp_sentry_host;
      }
    C
    ffi_func :rusp_sentry_hostname, [], :str
  end

  module TelemetrySentry
    $rusp_sentry_next = 0
    $rusp_sentry_hold = 0
    $rusp_sentry_errors = 0
    SENT_AT = {}   # error group (hex) -> last occurrence sent (us)
    SENT_N = {}    # error group -> occurrences counted at that send
    SENT_AT["-"] = 0
    SENT_N["-"] = 0

    @@dsn = ""
    @@every = 5.0

    #: (String, Float) -> void
    def self.configure(dsn, every)
      @@dsn = dsn
      @@every = every
    end

    def self.dsn
      d = ENV["SENTRY_DSN"].to_s
      d.empty? ? @@dsn : d
    end

    # DSN -> [envelope URL, public key, secret key] (nil if malformed).
    #: (String) -> Array[String]?
    def self.parse_dsn(dsn)
      m = dsn.match(%r{\A(https?)://([^:@/]+)(?::([^@/]*))?@([^/]+)(/.*)?/(\w+)/?\z})
      return nil if m.nil?
      path = m[5].to_s
      ["#{m[1]}://#{m[4]}#{path}/api/#{m[6]}/envelope/", m[2].to_s, m[3].to_s]
    end

    def self.tick
      now = Native.rusp_now_ms
      return if now < $rusp_sentry_next || now < $rusp_sentry_hold
      every = @@every
      every = 5.0 if every <= 0
      $rusp_sentry_next = now + (every * 1000).to_i
      d = TelemetrySentry.parse_dsn(TelemetrySentry.dsn)
      return if d.nil?
      $rusp_tm_quiet = true
      begin
        sent = 0
        TelemetryReport.errors.each do |r|
          break if sent >= 20
          group = TelemetryReport.str(r, 8)
          last = TelemetryReport.int(r, 6)
          prev = SENT_AT[group] || 0
          next if last <= prev
          count = TelemetryReport.int(r, 4)
          n = count - (SENT_N[group] || 0)
          n = count if n <= 0
          break unless TelemetrySentry.post(d, TelemetrySentry.event(r, n))
          SENT_AT[group] = last
          SENT_N[group] = count
          sent += 1
        end
      ensure
        $rusp_tm_quiet = false
      end
    end

    #: (String) -> String
    def self.j(s)
      JSON.generate(s.to_s)
    end

    # Backtrace lines -> Sentry frames, oldest call first.
    #: (String) -> String
    def self.frames(bt)
      out = [""]
      out.clear
      bt.split("\n").reverse_each do |line|
        l = line.strip
        next if l.empty?
        m = l.match(/\A(.+?):(\d+)(?::in [`'](.*)')?\z/)
        if m
          f = "{\"filename\":#{j(m[1])},\"lineno\":#{m[2].to_s.to_i}"
          fn = m[3].to_s
          f << ",\"function\":#{j(fn)}" unless fn.empty?
          f << ",\"in_app\":#{m[1].to_s.include?("/lib/rusp/") ? "false" : "true"}}"
          out << f
        else
          out << "{\"filename\":#{j(l)}}"
        end
      end
      "[" + out.join(",") + "]"
    end

    # A path with every segment that looks like a credential replaced:
    # reset and confirmation tokens, magic links, signed ids and storage
    # URLs carry one in the path (/passwords/<token>/edit), and the path
    # leaves for the error service. Token-like: 20 or more of
    # [A-Za-z0-9_-] with a digit and a letter, except a lowercase slug or
    # UUID (words joined by single dashes).
    #: (String) -> String
    def self.scrub_path(path)
      path.split("/", -1).map do |seg|
        if seg.bytesize >= 20 && seg.match?(/\A[A-Za-z0-9_\-=.~%]+\z/) && seg.match?(/\d/) && seg.match?(/[A-Za-z]/) &&
           !seg.match?(/\A[a-z0-9]+(?:-[a-z0-9]+)+\z/)
          "[FILTERED]"
        else
          seg
        end
      end.join("/")
    end

    # A request target as sent: the path scrubbed, the query's secret
    # values filtered.
    #: (String) -> String
    def self.scrub_target(target)
      q = target.index("?")
      return TelemetrySentry.scrub_path(target) if q.nil?
      TelemetrySentry.scrub_path(target[0, q].to_s) + "?" + Telemetry.filter_secrets(target[(q + 1)..].to_s)
    end

    # A context ("GET /x?y", "middleware: POST /z") with its request target scrubbed.
    #: (String) -> String
    def self.scrub_where(where)
      m = where.match(/\A(.*?\b(?:GET|HEAD|POST|PUT|PATCH|DELETE|OPTIONS) )(\S+)\z/)
      return where if m.nil?
      m[1].to_s + TelemetrySentry.scrub_target(m[2].to_s)
    end

    # One Sentry event for a telemetry error group.
    #: (Array[String], Integer) -> String
    def self.event(r, occurrences)
      cls = TelemetryReport.str(r, 0)
      msg = TelemetryReport.str(r, 1)
      where = TelemetrySentry.scrub_where(TelemetryReport.str(r, 2))
      bt = TelemetryReport.str(r, 3)
      last_us = TelemetryReport.int(r, 6)
      tid = TelemetryReport.str(r, 7)
      env = ENV["SENTRY_ENVIRONMENT"].to_s
      env = ENV["RUSP_ENV"].to_s if env.empty?
      env = "development" if env.empty?
      server = ENV["SENTRY_SERVER_NAME"].to_s
      server = SentryNative.rusp_sentry_hostname.to_s if server.empty?
      e = +"{\"event_id\":#{j(SecureRandom.hex(16))},\"timestamp\":#{last_us / 1_000_000}.#{(last_us % 1_000_000).to_s.rjust(6, "0")}"
      e << ",\"platform\":\"ruby\",\"level\":\"error\",\"logger\":\"rusp\",\"environment\":#{j(env)},\"server_name\":#{j(server)}"
      rel = ENV["SENTRY_RELEASE"].to_s
      e << ",\"release\":#{j(rel)}" unless rel.empty?
      e << ",\"sdk\":{\"name\":\"rusp\",\"version\":#{j(Rusp::VERSION)}}"
      e << ",\"exception\":{\"values\":[{\"type\":#{j(cls)},\"value\":#{j(msg)}"
      e << ",\"stacktrace\":{\"frames\":#{TelemetrySentry.frames(bt)}}" unless bt.empty?
      e << "}]}"
      m = where.match(/\A(GET|HEAD|POST|PUT|PATCH|DELETE|OPTIONS) (\S+)\z/)
      if m
        target = m[2].to_s
        q = target.index("?")
        path = q.nil? ? target : target[0, q].to_s
        host = ENV["RUSP_HOST"].to_s.sub(%r{/+\z}, "")
        e << ",\"transaction\":#{j(m[1].to_s + " " + path)},\"request\":{\"method\":#{j(m[1])},\"url\":#{j(host + path)}"
        e << ",\"query_string\":#{j(Telemetry.filter_secrets(target[(q + 1)..].to_s))}" unless q.nil?
        e << "}"
      end
      e << ",\"tags\":{\"rusp.context\":#{j(m.nil? ? where : "request")}}"
      e << ",\"contexts\":{\"trace\":{\"trace_id\":#{j(tid)},\"span_id\":#{j(tid[0, 16].to_s)}}}" if tid.bytesize == 32
      e << ",\"extra\":{\"occurrences\":#{occurrences},\"context\":#{j(m.nil? ? where : m[1].to_s + " " + (m[2].to_s.split("?").first || ""))}}"
      e << "}"
      e
    end

    # Sends one event; false when the server is unreachable or limiting us.
    #: (Array[String], String) -> bool
    def self.post(d, event)
      id = event[13, 32].to_s
      env = "{\"event_id\":#{j(id)},\"sent_at\":#{j(Time.now.utc.strftime("%Y-%m-%dT%H:%M:%SZ"))}}\n" \
            "{\"type\":\"event\",\"length\":#{event.bytesize},\"content_type\":\"application/json\"}\n" + event + "\n"
      auth = "Sentry sentry_version=7, sentry_client=rusp/#{Rusp::VERSION}, sentry_key=#{d[1]}"
      auth += ", sentry_secret=#{d[2]}" unless d[2].empty?
      res = HTTP.post(d[0], body: env, headers: { "Content-Type" => "application/x-sentry-envelope", "X-Sentry-Auth" => auth },
                            timeout: 5, redirects: 0)
      return true if res.ok?
      if res.status == 429 || res.status == 503
        ra = res["retry-after"].to_s.to_i
        $rusp_sentry_hold = Native.rusp_now_ms + (ra > 0 ? ra : 60) * 1000
      end
      complain("HTTP #{res.status}")
      res.status >= 400 && res.status < 500 && res.status != 429 # a refused event is dropped, not retried forever
    rescue => e
      complain("#{e.class}: #{e.message}")
      false
    end

    def self.complain(msg)
      $rusp_sentry_errors += 1
      Rusp.log("telemetry: Sentry report failed: #{msg}") if $rusp_sentry_errors <= 3 || $rusp_sentry_errors % 100 == 0
    end
  end

  # The error reporter registered as "sentry" (Rusp.error_reporter :sentry).
  class SentryReporter < TelemetryExporter
    #: (Hash[String, String]) -> void
    def configure(options)
      ev = options["every"]
      TelemetrySentry.configure(options["dsn"].to_s, ev.nil? ? 5.0 : ev.to_f)
      Telemetry.on_enable do
        RUNNER_HOOKS << proc { TelemetrySentry.tick }
      end
      nil
    end
  end

  Rusp.register_telemetry_exporter("sentry", SentryReporter.new)
end
