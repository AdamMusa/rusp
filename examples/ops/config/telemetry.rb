# Telemetry for the ops example (compiled by `facet build` into build/telemetry.rb).
Facet.telemetry do
  enabled true
  sample_rate 1.0
  slow_ms 200
  dashboard true
  prometheus true
  otlp "http://127.0.0.1:4318", service: "ops", every: 1   # FACET_OTLP_ENDPOINT overrides ("" = off)

  event "ops.order"
  counter "ops.orders.count", event: "ops.order", tags: [:plan]
  sum "ops.orders.total", event: "ops.order", measurement: :total, unit: "usd"
  last_value "ops.orders.last_total", event: "ops.order", measurement: :total
  summary "ops.orders.size", event: "ops.order", measurement: :items, tags: [:plan]
  distribution "ops.orders.latency", event: "ops.order", measurement: :latency, unit: "ms"
  counter "ops.requests.by_status", event: "facet.request.stop", tags: [:status_class]
  distribution "ops.request.duration", event: "facet.request.stop", measurement: :duration, unit: "ms", tags: [:route]
end
