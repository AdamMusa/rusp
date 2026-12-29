# Telemetry for apps with a database (`rusp build` adds it after
# rusp/record and rusp/jobs): every SQL statement is timed and
# fingerprinted (literals become ?, so no values are recorded), and the
# job runner samples its own process stats and heartbeat.
#
# DB.execute calls the hook below (DB.sql_ran), as it calls rusp/events':
# off, the cost is a global read per statement.
module Rusp
  # Every statement (DB.execute, and the ORM's reads: DB.query, DB.value,
  # which report when $rusp_sql_watched is set) is timed here: DB.sql_ran's
  # hook, a no-op without telemetry.
  module DB
    #: (String, Integer, Integer) -> void
    def self.telemetry_sql(sql, t0, rows)
      return nil unless $rusp_telemetry && !$rusp_tm_quiet
      Telemetry.db_query(sql.to_s, Native.rusp_now_us - t0, rows)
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
    # (an app without the job queue has no job runner to tick; a quiet hook:
    # the runner reports itself once something starts it)
    if defined?(RUNNER_HOOKS)
      RUNNER_HOOKS << proc { Telemetry.runner_tick }
      $rusp_runner_quiet_hooks = $rusp_runner_quiet_hooks.to_i + 1
    end
  end
end
