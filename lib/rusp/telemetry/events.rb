# The framework's telemetry events, by id (the index). Shared by the
# runtime (rusp/telemetry) and the CLI (`rusp build` compiles
# config/initializers/telemetry.rb against it). App events get ids from
# FIRST_APP_EVENT on, in declaration order.
module Rusp
  module TelemetryEvents
    NAMES = [
      "rusp.request.start",      # 0  meta: method, path
      "rusp.request.stop",       # 1  duration (ms); method, path, route, controller, action, status, status_class
      "rusp.request.exception",  # 2  meta: kind, reason, method, path
      "rusp.db.query",           # 3  duration (ms), rows; sql, operation
      "rusp.job.enqueue",        # 4  meta: job, queue
      "rusp.job.start",          # 5  attempt; job, queue
      "rusp.job.stop",           # 6  duration (ms), attempt; job, queue, result
      "rusp.job.exception",      # 7  duration (ms), attempt; job, queue, kind, reason
      "rusp.job.retry",          # 8  attempt, wait (s); job, queue
      "rusp.cable.connect",      # 9  meta: path
      "rusp.cable.disconnect",   # 10
      "rusp.cable.subscribe",    # 11 meta: channel
      "rusp.cable.message",      # 12 duration (ms); channel, action
      "rusp.cable.broadcast",    # 13 bytes; stream
      "rusp.mailer.deliver",     # 14 duration (ms); subject
      "rusp.cache.hit",          # 15 meta: key
      "rusp.cache.miss",         # 16 meta: key
      "rusp.render",             # 17 duration (ms); template
      "rusp.supervisor.exit",    # 18 uptime (ms), restarts; child, group, reason, action (restart, held, exited)
      "rusp.supervisor.group_failed", # 19 restarts, within (s), cooldown (s); group, reason
      "rusp.supervisor.group_retry"   # 20 held; group, reason
    ]
    FIRST_APP_EVENT = 32
    MAX_EVENTS = 128
  end
end
