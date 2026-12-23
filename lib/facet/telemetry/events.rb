# The framework's telemetry events, by id (the index). Shared by the
# runtime (facet/telemetry) and the CLI (`facet build` compiles
# config/telemetry.rb against it). App events get ids from
# FIRST_APP_EVENT on, in declaration order.
module Facet
  module TelemetryEvents
    NAMES = [
      "facet.request.start",      # 0  meta: method, path
      "facet.request.stop",       # 1  duration (ms); method, path, route, controller, action, status, status_class
      "facet.request.exception",  # 2  meta: kind, reason, method, path
      "facet.db.query",           # 3  duration (ms), rows; sql, operation
      "facet.job.enqueue",        # 4  meta: job, queue
      "facet.job.start",          # 5  attempt; job, queue
      "facet.job.stop",           # 6  duration (ms), attempt; job, queue, result
      "facet.job.exception",      # 7  duration (ms), attempt; job, queue, kind, reason
      "facet.job.retry",          # 8  attempt, wait (s); job, queue
      "facet.cable.connect",      # 9  meta: path
      "facet.cable.disconnect",   # 10
      "facet.cable.subscribe",    # 11 meta: channel
      "facet.cable.message",      # 12 duration (ms); channel, action
      "facet.cable.broadcast",    # 13 bytes; stream
      "facet.mailer.deliver",     # 14 duration (ms); subject
      "facet.cache.hit",          # 15 meta: key
      "facet.cache.miss",         # 16 meta: key
      "facet.render"              # 17 duration (ms); template
    ]
    FIRST_APP_EVENT = 32
    MAX_EVENTS = 128
  end
end
