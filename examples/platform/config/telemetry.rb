# Telemetry, the dashboard and exporters (docs/telemetry-and-dashboard.md in
# Facet). `facet build` compiles these declarations into plain Ruby
# (build/telemetry.rb): each line is read, not run.
Facet.telemetry do
  # enabled true             # default: on in development only (FACET_TELEMETRY=1/0 overrides)
  # sample_rate 0.1          # share of traces kept (errors and slow ones always are)
  # slow_ms 500              # a request slower than this is "slow"
  # dashboard true           # compile /facet/dashboard into release builds too
  #                          #   (production also needs Facet.dashboard in config/app.rb)
  # prometheus true          # GET /facet/metrics (FACET_METRICS_TOKEN protects it)
  # console every: 10        # a summary line on stderr every 10 s
  # otlp "http://127.0.0.1:4318", service: "myapp", every: 10   # OpenTelemetry (job runner)

  # event "orders.placed"    # Facet::Telemetry.emit("orders.placed", { "total" => 12.5 }, { "plan" => "pro" })
  # counter "orders.placed.count", event: "orders.placed", tags: [:plan]
  # sum "orders.placed.total", event: "orders.placed", measurement: :total
  # distribution "http.latency", event: "facet.request.stop", measurement: :duration, unit: "ms", tags: [:route]
end
