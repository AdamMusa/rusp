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

  # The ORM's reads (DB.query, DB.value) report through DB.sql_done when
  # $facet_sql_watched is set: telemetry sets it and chains onto whatever
  # sql_done is (facet/events' when it is loaded).
  module DB
    class << self
      alias_method :facet_sql_done_untraced, :sql_done
    end

    def self.sql_done(sql, t0)
      facet_sql_done_untraced(sql, t0)
      return nil unless $facet_telemetry && !$facet_tm_quiet
      Telemetry.db_query(sql.to_s, ((Time.now.to_f - t0) * 1_000_000.0).to_i, 0)
      nil
    end
  end

  module Telemetry
    # The job runner's heartbeat and process stats (RUNNER_HOOKS).
    def self.runner_tick
      tick(Native.facet_now_ms)
    end
  end

  Telemetry.on_enable do
    $facet_sql_watched = true
    RUNNER_HOOKS << proc { Telemetry.runner_tick }
  end
end
