# Reading the telemetry back: merged views over every process's slot
# (rusp/telemetry_native renders them as text records), the Prometheus
# text endpoint (GET /rusp/metrics, off by default) and the console
# reporter for development. Used by the dashboard and the exporters;
# compiled in by `rusp build` when one of them is.
module Rusp
  module TelemetryReport
    # Field positions in rusp_tm_info's per-process records.
    P_SLOT = 0
    P_KIND = 1
    P_PID = 2
    P_ALIVE = 3
    P_STARTED = 4
    P_HEARTBEAT = 5
    P_RSS = 6
    P_CPU_USER = 7
    P_CPU_SYS = 8
    P_RESTARTS = 9
    P_REQ = 10
    P_ERR5 = 11
    P_ERR4 = 12
    P_WS_OPEN = 13
    P_WS_CONNECTS = 14
    P_WS_DISCONNECTS = 15
    P_WS_MSGS = 16
    P_WS_SUBS = 17
    P_BCAST = 18
    P_HIT = 19
    P_MISS = 20
    P_MAILS = 21
    P_JOBS_ENQ = 22
    P_JOBS_OK = 23
    P_JOBS_FAIL = 24
    P_JOBS_RETRY = 25
    P_DB = 26
    P_DB_US = 27
    P_RENDERS = 28
    P_RENDER_US = 29
    P_KEPT = 30
    P_STATUS1 = 31
    P_IDX = 36
    P_PRIV = 37 # resident bytes only this process holds (RSS less what it shares)

    # rusp_tm_series fields
    S_T = 0
    S_REQ = 1
    S_ERR5 = 2
    S_ERR4 = 3
    S_DUR = 4
    S_DB = 5
    S_DB_US = 6
    S_JOBS_OK = 7
    S_JOBS_FAIL = 8
    S_WS_IN = 9
    S_BCAST = 10
    S_HIT = 11
    S_MISS = 12
    S_MAIL = 13
    S_RENDERS = 14
    S_P50 = 15
    S_P95 = 16
    S_P99 = 17

    #: (String) -> Array[Array[String]]
    def self.records(text)
      out = [[""]]
      out.clear
      return out if text.empty?
      t = text.dup.force_encoding(Encoding::UTF_8)
      t.split("\x1e").each do |r|
        out << r.split("\x1f", -1) unless r.empty?
      end
      out
    end

    #: (Array[String], Integer) -> Integer
    def self.int(rec, i)
      v = rec[i]
      v.nil? ? 0 : v.to_i
    end

    #: (Array[String], Integer) -> Float
    def self.num(rec, i)
      v = rec[i]
      v.nil? ? 0.0 : v.to_f
    end

    #: (Array[String], Integer) -> String
    def self.str(rec, i)
      v = rec[i]
      v.nil? ? "" : v
    end

    # [header, processes]: header = nslots, nworkers, created us, master
    # pid, os, release, machine, load 1/5/15, cpus, now us, this pid.
    def self.info
      records(TelemetryNative.rusp_tm_info)
    end

    def self.series(res, points)
      records(TelemetryNative.rusp_tm_series(res, points))
    end

    def self.routes(buckets = false)
      records(TelemetryNative.rusp_tm_routes(buckets ? 1 : 0))
    end

    def self.sqls
      records(TelemetryNative.rusp_tm_sqls)
    end

    def self.metrics(buckets = false)
      records(TelemetryNative.rusp_tm_metrics(buckets ? 1 : 0))
    end

    def self.recent(limit, min_dur_us = 0, flags = 0)
      records(TelemetryNative.rusp_tm_recent(limit, min_dur_us, flags))
    end

    def self.traces(limit, text = "", status_class = 0, min_dur_us = 0, kind = 0)
      records(TelemetryNative.rusp_tm_traces(limit, text, status_class, min_dur_us, kind))
    end

    def self.trace(hex)
      records(TelemetryNative.rusp_tm_trace(hex))
    end

    def self.logs(limit, min_level = 0, text = "")
      records(TelemetryNative.rusp_tm_logs(limit, min_level, text))
    end

    def self.errors
      records(TelemetryNative.rusp_tm_errors)
    end

    def self.streams
      records(TelemetryNative.rusp_tm_streams)
    end

    def self.process_name(rec)
      k = int(rec, P_KIND)
      return "job runner" if k == 2
      return "master" if k == 3
      "worker #{int(rec, P_IDX)}"
    end

    # Sum of a per-process counter over every process.
    #: (Array[Array[String]], Integer) -> Integer
    def self.total(procs, field)
      n = 0
      procs.each { |p| n += int(p, field) }
      n
    end

    # The memory of every process with the pages they share counted once:
    # each one's private pages, plus the largest share any one of them
    # holds (RSS less private: the pages of the image the workers were
    # forked from, or of the binary, which every process maps). The sum of
    # the RSS counts those once per process. A process whose private
    # memory is not known counts its RSS.
    #: (Array[Array[String]]) -> Integer
    def self.memory_total(procs)
      n = 0
      shared = 0
      procs.each do |p|
        next unless int(p, P_ALIVE) == 1
        rss = int(p, P_RSS)
        prv = int(p, P_PRIV)
        if prv <= 0 || prv > rss
          n += rss
        else
          n += prv
          shared = rss - prv if rss - prv > shared
        end
      end
      n + shared
    end

    # ---- Prometheus text format (0.0.4) ----------------------------------------------

    #: (String) -> String
    def self.prom_name(s)
      n = s.gsub(/[^a-zA-Z0-9_:]/, "_")
      n = "_" + n if n.empty? || n.match?(/\A[0-9]/)
      n
    end

    #: (String) -> String
    def self.prom_escape(s)
      s.gsub("\\", "\\\\\\\\").gsub("\"", "\\\\\"").gsub("\n", "\\\\n")
    end

    # A float as Prometheus wants it.
    #: (Float) -> String
    def self.prom_num(v)
      return "+Inf" if v > 1e300
      return v.to_i.to_s if v == v.floor && v.abs < 1e15
      format("%.9g", v)
    end

    def self.prometheus
      out = +""
      all = info
      head = all.empty? ? [""] : all[0]
      procs = all.empty? ? [[""]] : all[1..].to_a
      procs = procs.reject { |p| p.size < 30 }
      now = int(head, 11)
      out << "# HELP rusp_uptime_seconds Seconds since the server started.\n# TYPE rusp_uptime_seconds gauge\n"
      out << "rusp_uptime_seconds #{prom_num((now - int(head, 2)) / 1_000_000.0)}\n"
      out << "# HELP rusp_info Rusp and Spinel versions.\n# TYPE rusp_info gauge\n"
      out << "rusp_info{version=\"#{prom_escape(Rusp::VERSION)}\",spinel=\"#{prom_escape(Telemetry.spinel_revision)}\"} 1\n"
      proc_metric(out, procs, "rusp_process_resident_memory_bytes", "gauge", "Resident memory of each process.", P_RSS, 1.0)
      proc_metric(out, procs, "rusp_process_private_memory_bytes", "gauge", "Resident memory only this process holds (not shared with the others).", P_PRIV, 1.0)
      proc_metric(out, procs, "rusp_process_cpu_seconds_total", "counter", "CPU time of each process (user + system).", -1, 1.0)
      proc_metric(out, procs, "rusp_process_restarts_total", "counter", "Times the supervisor restarted this process.", P_RESTARTS, 1.0)
      proc_metric(out, procs, "rusp_process_requests_total", "counter", "Requests each process answered.", P_REQ, 1.0)
      out << "# HELP rusp_http_responses_total Responses by status class.\n# TYPE rusp_http_responses_total counter\n"
      5.times do |i|
        out << "rusp_http_responses_total{status_class=\"#{i + 1}xx\"} #{total(procs, P_STATUS1 + i)}\n"
      end
      routes_prom(out)
      simple(out, "rusp_db_queries_total", "counter", "SQL statements run.", total(procs, P_DB).to_f)
      simple(out, "rusp_db_query_seconds_total", "counter", "Time spent in SQL statements.", total(procs, P_DB_US) / 1_000_000.0)
      simple(out, "rusp_render_seconds_total", "counter", "Time spent rendering templates.", total(procs, P_RENDER_US) / 1_000_000.0)
      simple(out, "rusp_jobs_enqueued_total", "counter", "Jobs enqueued.", total(procs, P_JOBS_ENQ).to_f)
      out << "# HELP rusp_jobs_total Jobs run, by result.\n# TYPE rusp_jobs_total counter\n"
      out << "rusp_jobs_total{result=\"ok\"} #{total(procs, P_JOBS_OK)}\n"
      out << "rusp_jobs_total{result=\"failed\"} #{total(procs, P_JOBS_FAIL)}\n"
      simple(out, "rusp_jobs_retries_total", "counter", "Job attempts that failed and will be retried.", total(procs, P_JOBS_RETRY).to_f)
      simple(out, "rusp_websocket_connections", "gauge", "Open WebSocket connections.", total(procs, P_WS_OPEN).to_f)
      simple(out, "rusp_websocket_subscriptions", "gauge", "Channel subscriptions.", total(procs, P_WS_SUBS).to_f)
      simple(out, "rusp_websocket_messages_total", "counter", "Messages received from clients.", total(procs, P_WS_MSGS).to_f)
      simple(out, "rusp_broadcasts_total", "counter", "Rusp.broadcast calls.", total(procs, P_BCAST).to_f)
      simple(out, "rusp_cache_hits_total", "counter", "Cache fetches answered from the cache.", total(procs, P_HIT).to_f)
      simple(out, "rusp_cache_misses_total", "counter", "Cache fetches that computed the value.", total(procs, P_MISS).to_f)
      simple(out, "rusp_mails_total", "counter", "Mails delivered.", total(procs, P_MAILS).to_f)
      app_metrics_prom(out)
      out
    end

    def self.simple(out, name, type, help, v)
      out << "# HELP #{name} #{help}\n# TYPE #{name} #{type}\n#{name} #{prom_num(v)}\n"
    end

    def self.proc_metric(out, procs, name, type, help, field, scale)
      out << "# HELP #{name} #{help}\n# TYPE #{name} #{type}\n"
      procs.each do |p|
        v = field < 0 ? (int(p, P_CPU_USER) + int(p, P_CPU_SYS)) / 1_000_000.0 : int(p, field) * scale
        out << "#{name}{process=\"#{prom_escape(process_name(p))}\",pid=\"#{int(p, P_PID)}\"} #{prom_num(v)}\n"
      end
    end

    # Per-route request counts, errors and latency histograms (buckets at
    # powers of two microseconds, 16 us .. 16.8 s).
    def self.routes_prom(out)
      rs = routes(true)
      out << "# HELP rusp_http_requests_total Requests answered, by route.\n# TYPE rusp_http_requests_total counter\n"
      rs.each { |r| out << "rusp_http_requests_total{#{route_labels(r)}} #{int(r, 3)}\n" }
      out << "# HELP rusp_http_request_errors_total Error responses, by route and class.\n# TYPE rusp_http_request_errors_total counter\n"
      rs.each do |r|
        out << "rusp_http_request_errors_total{#{route_labels(r)},status_class=\"4xx\"} #{int(r, 4)}\n"
        out << "rusp_http_request_errors_total{#{route_labels(r)},status_class=\"5xx\"} #{int(r, 5)}\n"
      end
      out << "# HELP rusp_http_request_duration_seconds Request latency, by route.\n# TYPE rusp_http_request_duration_seconds histogram\n"
      rs.each do |r|
        labels = route_labels(r)
        counts = str(r, 12).split(",").map(&:to_i)
        cum = 0
        k = 0
        n = 4
        while n <= 24
          hi = 2 * n - 1
          while k <= hi && k < counts.size
            cum += counts[k]
            k += 1
          end
          le = prom_num((2**n) / 1_000_000.0)
          out << "rusp_http_request_duration_seconds_bucket{#{labels},le=\"#{le}\"} #{cum}\n"
          n += 1
        end
        out << "rusp_http_request_duration_seconds_bucket{#{labels},le=\"+Inf\"} #{int(r, 3)}\n"
        out << "rusp_http_request_duration_seconds_sum{#{labels}} #{prom_num(int(r, 6) / 1_000_000.0)}\n"
        out << "rusp_http_request_duration_seconds_count{#{labels}} #{int(r, 3)}\n"
      end
    end

    def self.route_labels(r)
      "method=\"#{prom_escape(str(r, 0))}\",route=\"#{prom_escape(str(r, 1))}\",action=\"#{prom_escape(str(r, 2))}\""
    end

    # Tags "a=1,b=2" -> {a="1",b="2"} (plus extra).
    #: (String, String) -> String
    def self.tag_labels(tags, extra)
      parts = [""]
      parts.pop
      tags.split(",").each do |kv|
        eq = kv.index("=")
        next if eq.nil?
        parts << "#{prom_name(kv[0, eq].to_s)}=\"#{prom_escape(kv[(eq + 1)..].to_s)}\""
      end
      parts << extra unless extra.empty?
      parts.empty? ? "" : "{" + parts.join(",") + "}"
    end

    # The app's metrics (config/initializers/telemetry.rb), by kind.
    def self.app_metrics_prom(out)
      return if Telemetry::METRICS.empty?
      rows = metrics(true)
      Telemetry::METRICS.each do |m|
        name = prom_name(m.name)
        mine = rows.select { |r| int(r, 0) == m.id }
        help = m.description.empty? ? "#{m.kind} of #{Telemetry.event_name(m.event)}#{m.measurement.empty? ? "" : " " + m.measurement}#{m.unit.empty? ? "" : " (" + m.unit + ")"}" : m.description
        case m.kind
        when "counter"
          out << "# HELP #{name} #{help}\n# TYPE #{name} counter\n"
          mine.each { |r| out << "#{name}#{tag_labels(str(r, 1), "")} #{int(r, 2)}\n" }
        when "sum"
          out << "# HELP #{name} #{help}\n# TYPE #{name} counter\n"
          mine.each { |r| out << "#{name}#{tag_labels(str(r, 1), "")} #{prom_num(num(r, 3))}\n" }
        when "last_value"
          out << "# HELP #{name} #{help}\n# TYPE #{name} gauge\n"
          mine.each { |r| out << "#{name}#{tag_labels(str(r, 1), "")} #{prom_num(num(r, 6))}\n" }
        when "summary"
          out << "# HELP #{name} #{help}\n# TYPE #{name} summary\n"
          mine.each do |r|
            t = str(r, 1)
            out << "#{name}#{tag_labels(t, "quantile=\"0.5\"")} #{prom_num(num(r, 8))}\n"
            out << "#{name}#{tag_labels(t, "quantile=\"0.95\"")} #{prom_num(num(r, 9))}\n"
            out << "#{name}#{tag_labels(t, "quantile=\"0.99\"")} #{prom_num(num(r, 10))}\n"
            out << "#{name}_sum#{tag_labels(t, "")} #{prom_num(num(r, 3))}\n"
            out << "#{name}_count#{tag_labels(t, "")} #{int(r, 2)}\n"
          end
        else
          out << "# HELP #{name} #{help}\n# TYPE #{name} histogram\n"
          mine.each { |r| histogram_prom(out, name, r) }
        end
      end
    end

    # Buckets at powers of two over the observed range (value units).
    def self.histogram_prom(out, name, r)
      t = str(r, 1)
      counts = str(r, 11).split(",").map(&:to_i)
      total_n = int(r, 2)
      mx = num(r, 5)
      mn = num(r, 4)
      lo_e = mn > 0 ? Math.log2(mn).floor : -10
      hi_e = mx > 0 ? Math.log2(mx).ceil : 0
      lo_e = -10 if lo_e < -10
      hi_e = 36 if hi_e > 36
      hi_e = lo_e if hi_e < lo_e
      cum = 0
      k = 0
      e = lo_e
      while e <= hi_e
        # bucket k covers [2^(k/2), 2^((k+1)/2)) / 1024: 2^e is the top of k = 2e + 19
        last = 2 * e + 19
        while k <= last && k < counts.size
          cum += counts[k]
          k += 1
        end
        out << "#{name}_bucket#{tag_labels(t, "le=\"#{prom_num(2.0**e)}\"")} #{cum}\n"
        e += 1
      end
      out << "#{name}_bucket#{tag_labels(t, "le=\"+Inf\"")} #{total_n}\n"
      out << "#{name}_sum#{tag_labels(t, "")} #{prom_num(num(r, 3))}\n"
      out << "#{name}_count#{tag_labels(t, "")} #{total_n}\n"
    end

    # ---- console reporter ----------------------------------------------------------------

    # One line every `console every:` seconds, from worker 0 (or the only
    # process): throughput, latency percentiles, errors, SQL.
    def self.console_line(window)
      rows = series(1, window)
      req = 0
      e5 = 0
      db = 0
      p95 = 0.0
      p99 = 0.0
      p50 = 0.0
      rows.each do |r|
        req += int(r, S_REQ)
        e5 += int(r, S_ERR5)
        db += int(r, S_DB)
        if int(r, S_REQ) > 0
          p50 = num(r, S_P50) if num(r, S_P50) > p50
          p95 = num(r, S_P95) if num(r, S_P95) > p95
          p99 = num(r, S_P99) if num(r, S_P99) > p99
        end
      end
      w = window.to_f
      format("telemetry: %.1f req/s, p50<=%.2fms p95<=%.2fms p99<=%.2fms (worst second), 5xx %d, %.1f SQL/s",
             req / w, p50 / 1000.0, p95 / 1000.0, p99 / 1000.0, e5, db / w)
    end
  end

  module Telemetry
    #: (Integer) -> void
    def self.console_tick(now_ms)
      return unless $rusp_tm_slot == 0 || $rusp_tm_slot == -2
      every = (SETTINGS[2] * 1000.0).to_i
      return if now_ms < $rusp_tm_console_next
      first = $rusp_tm_console_next == 0
      $rusp_tm_console_next = now_ms + every
      return if first
      Rusp.log(TelemetryReport.console_line(SETTINGS[2].to_i))
    end

    def self.prometheus?
      FLAGS[1] == 1 || ENV["RUSP_PROMETHEUS"] == "1"
    end
  end
  $rusp_tm_console_next = 0

  # GET /rusp/metrics (Prometheus). Off unless `prometheus true` in
  # config/initializers/telemetry.rb or RUSP_PROMETHEUS=1; RUSP_METRICS_TOKEN, when
  # set, must come as `Authorization: Bearer <token>`.
  class MetricsController < Controller
    def self.rusp_action_id(name)
      name == "show" ? 0 : -1
    end

    def rusp_action(id)
      id == 0 ? show : rusp_no_action(id)
      nil
    end

    def show
      token = ENV["RUSP_METRICS_TOKEN"].to_s
      unless token.empty?
        given = request["authorization"].to_s
        unless Rusp.secure_compare(given, "Bearer " + token)
          render plain: "Unauthorized\n", status: 401
          return
        end
      end
      Telemetry.ignore_request
      $rusp_tm_quiet = true
      body = TelemetryReport.prometheus
      $rusp_tm_quiet = false
      render plain: body, content_type: "text/plain; version=0.0.4; charset=utf-8"
    end
  end

  CONTROLLERS["Rusp::MetricsController"] = MetricsController

  module TelemetryReport
    def self.mount_prometheus
      return unless Telemetry.prometheus?
      Rusp.routes do
        get "/rusp/metrics", to: "rusp/metrics#show"
      end
    end
  end
end
