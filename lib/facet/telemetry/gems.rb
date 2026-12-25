# Facet::GemTelemetry -- time spent in each gem's code, for telemetry.
#
# Loaded only by an app with gems whose build instruments them (cli/gems.rb
# writes build/gem_telemetry.rb: plain Ruby wrappers, prepended on the
# gem's classes, that call enter/leave around the gem's own method). Off,
# a wrapper costs one global read; an app without gems, or a build without
# telemetry, has no wrappers at all.
#
# On, the outermost call into a gem (calls the gem makes into itself are
# not counted again) is
#   - a span "gem NAME" in the current trace (the request's waterfall), and
#   - an observation of the summary metric facet.gem.duration (ms), tagged
#     gem= and route= (the dashboard's Metrics page, GET /facet/metrics).
module Facet
  module GemTelemetry
    NAMES = [""]
    SPAN_NAMES = [""]
    DEPTH = [0]
    START = [0]
    SPANS = [0]
    METRIC = [-1]

    # The instrumented gems, in the order the generated wrappers number them.
    #: (Array[String]) -> void
    def self.setup(names)
      NAMES.clear
      SPAN_NAMES.clear
      DEPTH.clear
      START.clear
      SPANS.clear
      names.each do |n|
        NAMES << n
        SPAN_NAMES << "gem " + n
        DEPTH << 0
        START << 0
        SPANS << -1
      end
      # after build/telemetry.rb's own events and metrics (their ids are fixed at build time)
      Telemetry.on_enable { GemTelemetry.define_metric }
      nil
    end

    #: () -> void
    def self.define_metric
      return if METRIC[0] >= 0
      METRIC[0] = Telemetry.define_metric("facet.gem.duration", "summary", "facet.gem.call", "duration", "gem,route", "ms",
                                          "time in a gem's code (outermost calls), by gem and route")
      nil
    end

    #: (Integer) -> Integer
    def self.enter(i)
      return 0 unless $facet_telemetry
      d = DEPTH[i]
      DEPTH[i] = d + 1
      if d == 0
        START[i] = TelemetryNative.facet_tm_now_us
        n = SPAN_NAMES[i]
        SPANS[i] = TelemetryNative.facet_tm_span_begin(Telemetry::SPAN_CUSTOM, n, n.bytesize)
      end
      1
    end

    #: (Integer, Integer) -> void
    def self.leave(i, t)
      return if t == 0
      d = DEPTH[i] - 1
      DEPTH[i] = d
      return if d > 0
      us = TelemetryNative.facet_tm_now_us - START[i]
      s = SPANS[i]
      TelemetryNative.facet_tm_span_end(s, 0) if s >= 0
      return if METRIC[0] < 0
      r = $facet_tm_route
      route = r.nil? ? "-" : r.verb + " " + r.pattern
      Telemetry.record_sample(METRIC[0], "gem=" + NAMES[i] + ",route=" + route, us / 1000.0)
      nil
    end
  end
end
