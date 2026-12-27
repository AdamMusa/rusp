# Telemetry for apps with a database (`rusp build` adds it after
# rusp/record and rusp/jobs): every SQL statement is timed and
# fingerprinted (literals become ?, so no values are recorded), and the
# job runner samples its own process stats and heartbeat.
#
# DB.execute is wrapped here, as rusp/events does, rather than edited:
# off, the cost is one global read per statement.
module Rusp
  module DB
    class << self
      alias_method :rusp_execute_untraced, :execute
    end

    def self.execute(sql, binds = [])
      return rusp_execute_untraced(sql, binds) unless $rusp_telemetry && !$rusp_tm_quiet
      t0 = TelemetryNative.rusp_tm_now_us
      rows = rusp_execute_untraced(sql, binds)
      Telemetry.db_query(sql.to_s, TelemetryNative.rusp_tm_now_us - t0, rows.size)
      rows
    end
  end

  # The ORM's reads (DB.query, DB.value) report through DB.sql_done when
  # $rusp_sql_watched is set: telemetry sets it and chains onto whatever
  # sql_done is (rusp/events' when it is loaded).
  module DB
    class << self
      alias_method :rusp_sql_done_untraced, :sql_done
    end

    def self.sql_done(sql, t0)
      rusp_sql_done_untraced(sql, t0)
      return nil unless $rusp_telemetry && !$rusp_tm_quiet
      Telemetry.db_query(sql.to_s, TelemetryNative.rusp_tm_wall_us - (t0 * 1_000_000.0).to_i, 0)
      nil
    end
  end

  module Telemetry
    # The job runner's heartbeat and process stats (RUNNER_HOOKS).
    def self.runner_tick
      tick(Native.rusp_now_ms)
    end
  end

  Telemetry.on_enable do
    $rusp_sql_watched = true
    # (an app without the job queue has no job runner to tick)
    RUNNER_HOOKS << proc { Telemetry.runner_tick } if defined?(RUNNER_HOOKS)
  end
end
