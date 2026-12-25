# OpenTelemetry export: OTLP over HTTP with JSON bodies, to a collector:
#
#   # config/telemetry.rb (the telemetry DSL)
#   otlp "http://127.0.0.1:4318", service: "notes", every: 10
#   # or config/app.rb
#   Facet.telemetry_exporter :otlp, endpoint: "http://127.0.0.1:4318", service: "notes", every: 10
#
# Either compiles this integration in (lib/facet/integrations/otel). It runs in the job runner, never in a request
# worker: every `every` seconds it posts the traces kept since the last
# export (POST /v1/traces) and the current metrics (POST /v1/metrics,
# cumulative). This file pulls in facet/http_client and so OpenSSL; apps
# that do not configure `otlp` do not link it.
module Facet
  module TelemetryOTLP
    $facet_otlp_next = 0
    $facet_otlp_cursor = 0
    $facet_otlp_errors = 0

    def self.tick
      now = Native.facet_now_ms
      return if now < $facet_otlp_next
      every = Telemetry::SETTINGS[3]
      every = 10.0 if every <= 0
      $facet_otlp_next = now + (every * 1000).to_i
      $facet_tm_quiet = true
      begin
        export_traces
        export_metrics
      ensure
        $facet_tm_quiet = false
      end
    end

    def self.endpoint
      Telemetry::STRINGS[0].to_s.sub(%r{/+\z}, "")
    end

    #: (String, String) -> bool
    def self.post(path, body)
      res = HTTP.post(endpoint + path, body: body, headers: { "Content-Type" => "application/json" }, timeout: 5)
      return true if res.ok?
      complain("#{path}: HTTP #{res.status} #{res.body[0, 200]}")
      false
    rescue => e
      complain("#{path}: #{e.class}: #{e.message}")
      false
    end

    def self.complain(msg)
      $facet_otlp_errors += 1
      Facet.log("telemetry: OTLP export to #{endpoint} failed: #{msg}") if $facet_otlp_errors <= 3 || $facet_otlp_errors % 100 == 0
    end

    #: (String, String) -> String
    def self.attr(k, v)
      "{\"key\":#{JSON.generate(k)},\"value\":{\"stringValue\":#{JSON.generate(v)}}}"
    end

    #: (String, Integer) -> String
    def self.attr_i(k, v)
      "{\"key\":#{JSON.generate(k)},\"value\":{\"intValue\":\"#{v}\"}}"
    end

    def self.resource
      "{\"attributes\":[#{attr("service.name", Telemetry::STRINGS[1].to_s)},#{attr("telemetry.sdk.name", "facet")}," \
        "#{attr("telemetry.sdk.language", "ruby")},#{attr("telemetry.sdk.version", Facet::VERSION)}]}"
    end

    def self.scope
      "{\"name\":\"facet\",\"version\":#{JSON.generate(Facet::VERSION)}}"
    end

    # Traces kept since the previous export, oldest first.
    def self.export_traces
      heads = TelemetryReport.traces(500).select { |r| TelemetryReport.int(r, 0) > $facet_otlp_cursor }
      return if heads.empty?
      newest = $facet_otlp_cursor
      spans = [""]
      spans.pop
      heads.reverse_each do |hd|
        w = TelemetryReport.int(hd, 0)
        newest = w if w > newest
        recs = TelemetryReport.trace(TelemetryReport.str(hd, 5))
        next if recs.empty?
        trace_spans(recs, spans)
      end
      $facet_otlp_cursor = newest
      return if spans.empty?
      post("/v1/traces", "{\"resourceSpans\":[{\"resource\":#{resource},\"scopeSpans\":[{\"scope\":#{scope},\"spans\":[#{spans.join(",")}]}]}]}")
    end

    #: (Array[Array[String]], Array[String]) -> void
    def self.trace_spans(recs, out)
      t = recs[0]
      tid = TelemetryReport.str(t, 5)
      root = TelemetryReport.str(t, 14)
      parent = TelemetryReport.str(t, 15)
      start_ns = TelemetryReport.int(t, 0) * 1000
      kind = TelemetryReport.int(t, 3)
      flags = TelemetryReport.int(t, 4)
      name = TelemetryReport.str(t, 9).empty? ? TelemetryReport.str(t, 7) : TelemetryReport.str(t, 9)
      name = TelemetryReport.str(t, 6) + " " + TelemetryReport.str(t, 8) if kind == 1 && !TelemetryReport.str(t, 8).empty?
      attrs = [attr("facet.request_id", TelemetryReport.str(t, 13))]
      if kind == 1
        attrs << attr("http.request.method", TelemetryReport.str(t, 6))
        attrs << attr("url.path", TelemetryReport.str(t, 7))
        attrs << attr("http.route", TelemetryReport.str(t, 8))
        attrs << attr_i("http.response.status_code", TelemetryReport.int(t, 2))
      end
      attrs << attr_i("process.pid", TelemetryReport.int(t, 12))
      err = (flags & 1) != 0
      status = err ? "{\"code\":2,\"message\":#{JSON.generate(TelemetryReport.str(t, 11))}}" : "{\"code\":0}"
      okind = kind == 1 ? 2 : kind == 2 ? 5 : 2
      ps = parent == "0000000000000000" ? "" : ",\"parentSpanId\":\"#{parent}\""
      out << "{\"traceId\":\"#{tid}\",\"spanId\":\"#{root}\"#{ps},\"name\":#{JSON.generate(name)},\"kind\":#{okind}," \
             "\"startTimeUnixNano\":\"#{start_ns}\",\"endTimeUnixNano\":\"#{start_ns + TelemetryReport.int(t, 1) * 1000}\"," \
             "\"attributes\":[#{attrs.join(",")}],\"status\":#{status}}"
      ids = recs[1..].to_a.map { |s| TelemetryReport.str(s, 6) }
      recs[1..].to_a.each do |s|
        p = TelemetryReport.int(s, 2)
        pid = p > 0 && p <= ids.size ? ids[p - 1].to_s : root
        sk = TelemetryReport.int(s, 0)
        st = start_ns + TelemetryReport.int(s, 3) * 1000
        en = st + TelemetryReport.int(s, 4) * 1000
        text = TelemetryReport.str(s, 5)
        sattrs = sk == Telemetry::SPAN_DB ? "[#{attr("db.system", "sqlite")},#{attr("db.query.text", text)}]" : "[]"
        sname = sk == Telemetry::SPAN_DB ? "SQL" : text
        sstat = TelemetryReport.int(s, 1) == 1 ? "{\"code\":2}" : "{\"code\":0}"
        out << "{\"traceId\":\"#{tid}\",\"spanId\":\"#{TelemetryReport.str(s, 6)}\",\"parentSpanId\":\"#{pid}\"," \
               "\"name\":#{JSON.generate(sname)},\"kind\":#{sk == Telemetry::SPAN_DB ? 3 : 1}," \
               "\"startTimeUnixNano\":\"#{st}\",\"endTimeUnixNano\":\"#{en}\",\"attributes\":#{sattrs},\"status\":#{sstat}}"
      end
    end

    # Cumulative metrics: requests and latency per route, process stats,
    # SQL, jobs, WebSockets, and the app's declared metrics.
    def self.export_metrics
      all = TelemetryReport.info
      return if all.empty?
      head = all[0]
      procs = all[1..].to_a.reject { |p| p.size < 30 }
      now_ns = TelemetryReport.int(head, 11) * 1000
      start_ns = TelemetryReport.int(head, 2) * 1000
      ts = "\"startTimeUnixNano\":\"#{start_ns}\",\"timeUnixNano\":\"#{now_ns}\""
      ms = [""]
      ms.pop
      routes = TelemetryReport.routes(true)
      unless routes.empty?
        cnt = routes.map { |r| "{\"asInt\":\"#{TelemetryReport.int(r, 3)}\",#{ts},\"attributes\":#{route_attrs(r)}}" }
        ms << "{\"name\":\"http.server.requests\",\"unit\":\"{request}\",\"sum\":{\"aggregationTemporality\":2,\"isMonotonic\":true,\"dataPoints\":[#{cnt.join(",")}]}}"
        bounds = (4..24).map { |n| ((2**n) / 1000.0).to_s }
        hist = routes.map do |r|
          counts = TelemetryReport.str(r, 12).split(",").map(&:to_i)
          b = [0]
          b.pop
          k = 0
          (4..24).each do |n|
            c = 0
            while k <= 2 * n - 1 && k < counts.size
              c += counts[k]
              k += 1
            end
            b << c
          end
          rest = 0
          while k < counts.size
            rest += counts[k]
            k += 1
          end
          b << rest
          "{\"count\":\"#{TelemetryReport.int(r, 3)}\",\"sum\":#{TelemetryReport.int(r, 6) / 1000.0},#{ts},\"bucketCounts\":[#{b.map { |x| "\"#{x}\"" }.join(",")}]," \
            "\"explicitBounds\":[#{bounds.join(",")}],\"attributes\":#{route_attrs(r)}}"
        end
        ms << "{\"name\":\"http.server.request.duration\",\"unit\":\"ms\",\"histogram\":{\"aggregationTemporality\":2,\"dataPoints\":[#{hist.join(",")}]}}"
      end
      rss = procs.map { |p| "{\"asInt\":\"#{TelemetryReport.int(p, TelemetryReport::P_RSS)}\",\"timeUnixNano\":\"#{now_ns}\",\"attributes\":[#{attr("process", TelemetryReport.process_name(p))},#{attr_i("process.pid", TelemetryReport.int(p, TelemetryReport::P_PID))}]}" }
      ms << "{\"name\":\"process.memory.usage\",\"unit\":\"By\",\"gauge\":{\"dataPoints\":[#{rss.join(",")}]}}"
      [["db.client.operations", TelemetryReport::P_DB], ["facet.jobs.completed", TelemetryReport::P_JOBS_OK],
       ["facet.jobs.failed", TelemetryReport::P_JOBS_FAIL], ["facet.websocket.messages", TelemetryReport::P_WS_MSGS],
       ["facet.broadcasts", TelemetryReport::P_BCAST], ["facet.cache.hits", TelemetryReport::P_HIT],
       ["facet.cache.misses", TelemetryReport::P_MISS]].each do |m|
        ms << "{\"name\":\"#{m[0]}\",\"sum\":{\"aggregationTemporality\":2,\"isMonotonic\":true,\"dataPoints\":[{\"asInt\":\"#{TelemetryReport.total(procs, m[1].to_i)}\",#{ts}}]}}"
      end
      ms << "{\"name\":\"facet.websocket.connections\",\"gauge\":{\"dataPoints\":[{\"asInt\":\"#{TelemetryReport.total(procs, TelemetryReport::P_WS_OPEN)}\",\"timeUnixNano\":\"#{now_ns}\"}]}}"
      app_metrics(ms, ts, now_ns)
      post("/v1/metrics", "{\"resourceMetrics\":[{\"resource\":#{resource},\"scopeMetrics\":[{\"scope\":#{scope},\"metrics\":[#{ms.join(",")}]}]}]}")
    end

    def self.route_attrs(r)
      "[#{attr("http.request.method", TelemetryReport.str(r, 0))},#{attr("http.route", TelemetryReport.str(r, 1))},#{attr("facet.action", TelemetryReport.str(r, 2))}]"
    end

    #: (String) -> String
    def self.tag_attrs(tags)
      list = [""]
      list.pop
      tags.split(",").each do |kv|
        eq = kv.index("=")
        list << attr(kv[0, eq].to_s, kv[(eq + 1)..].to_s) unless eq.nil?
      end
      "[" + list.join(",") + "]"
    end

    def self.app_metrics(ms, ts, now_ns)
      return if Telemetry::METRICS.empty?
      rows = TelemetryReport.metrics
      Telemetry::METRICS.each do |m|
        mine = rows.select { |r| TelemetryReport.int(r, 0) == m.id }
        next if mine.empty?
        unit = m.unit.empty? ? "" : ",\"unit\":#{JSON.generate(m.unit)}"
        case m.kind
        when "counter"
          dps = mine.map { |r| "{\"asInt\":\"#{TelemetryReport.int(r, 2)}\",#{ts},\"attributes\":#{tag_attrs(TelemetryReport.str(r, 1))}}" }
          ms << "{\"name\":#{JSON.generate(m.name)}#{unit},\"sum\":{\"aggregationTemporality\":2,\"isMonotonic\":true,\"dataPoints\":[#{dps.join(",")}]}}"
        when "sum"
          dps = mine.map { |r| "{\"asDouble\":#{TelemetryReport.num(r, 3)},#{ts},\"attributes\":#{tag_attrs(TelemetryReport.str(r, 1))}}" }
          ms << "{\"name\":#{JSON.generate(m.name)}#{unit},\"sum\":{\"aggregationTemporality\":2,\"isMonotonic\":true,\"dataPoints\":[#{dps.join(",")}]}}"
        when "last_value"
          dps = mine.map { |r| "{\"asDouble\":#{TelemetryReport.num(r, 6)},\"timeUnixNano\":\"#{now_ns}\",\"attributes\":#{tag_attrs(TelemetryReport.str(r, 1))}}" }
          ms << "{\"name\":#{JSON.generate(m.name)}#{unit},\"gauge\":{\"dataPoints\":[#{dps.join(",")}]}}"
        else
          dps = mine.map do |r|
            "{\"count\":\"#{TelemetryReport.int(r, 2)}\",\"sum\":#{TelemetryReport.num(r, 3)},#{ts},\"quantileValues\":[" \
              "{\"quantile\":0.5,\"value\":#{TelemetryReport.num(r, 8)}},{\"quantile\":0.95,\"value\":#{TelemetryReport.num(r, 9)}}," \
              "{\"quantile\":0.99,\"value\":#{TelemetryReport.num(r, 10)}}],\"attributes\":#{tag_attrs(TelemetryReport.str(r, 1))}}"
          end
          ms << "{\"name\":#{JSON.generate(m.name)}#{unit},\"summary\":{\"dataPoints\":[#{dps.join(",")}]}}"
        end
      end
    end
  end

  Telemetry.on_enable do
    RUNNER_HOOKS << proc { TelemetryOTLP.tick } unless Telemetry::STRINGS[0].to_s.empty?
  end

  # The exporter registered as "otlp" (Facet.telemetry_exporter :otlp, endpoint: ...).
  class OTLPExporter < TelemetryExporter
    #: (Hash[String, String]) -> void
    def configure(options)
      was = Telemetry::STRINGS[0].to_s
      ep = options["endpoint"]
      Telemetry::STRINGS[0] = ep unless ep.nil? || ep.empty?
      sv = options["service"]
      Telemetry::STRINGS[1] = sv unless sv.nil? || sv.empty?
      ev = options["every"]
      Telemetry::SETTINGS[3] = ev.to_f unless ev.nil? || ev.empty?
      # telemetry may already be on with no endpoint then: install the tick now
      RUNNER_HOOKS << proc { TelemetryOTLP.tick } if $facet_telemetry && was.empty? && !Telemetry::STRINGS[0].to_s.empty?
      nil
    end
  end

  Facet.register_telemetry_exporter("otlp", OTLPExporter.new)
end
