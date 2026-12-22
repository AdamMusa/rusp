# Telemetry for apps with a database (`facet build` adds it after
# facet/record and facet/jobs): every SQL statement is timed and
# fingerprinted (literals become ?, so no values are recorded), and the
# job runner samples its own process stats and heartbeat.
#
# DB.execute is wrapped here, as facet/events does, rather than edited:
# off, the cost is one global read per statement.
module Facet
  module DB
    class << self
      alias_method :facet_execute_untraced, :execute
    end

    def self.execute(sql, binds = [])
      return facet_execute_untraced(sql, binds) unless $facet_telemetry && !$facet_tm_quiet
      t0 = TelemetryNative.facet_tm_now_us
      rows = facet_execute_untraced(sql, binds)
      Telemetry.db_query(sql.to_s, TelemetryNative.facet_tm_now_us - t0, rows.size)
      rows
    end
  end

  module Telemetry
    # The job runner's heartbeat and process stats (RUNNER_HOOKS).
    def self.runner_tick
      tick(Native.facet_now_ms)
    end
  end

  Telemetry.on_enable { RUNNER_HOOKS << proc { Telemetry.runner_tick } }
end
