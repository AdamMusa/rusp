# Telemetry, the dashboard and exporters (docs/telemetry-and-dashboard.md in
# Rusp). `rusp build` compiles these declarations into plain Ruby
# (build/telemetry.rb): each line is read, not run.
Rusp.telemetry do
  # enabled true             # default: on in development only (RUSP_TELEMETRY=1/0 overrides)
  # sample_rate 0.1          # share of traces kept (errors and slow ones always are)
  # slow_ms 500              # a request slower than this is "slow"
  # dashboard true           # compile /rusp/dashboard into release builds too
  #                          #   (production also needs Rusp.dashboard in config/app.rb)
  # prometheus true          # GET /rusp/metrics (RUSP_METRICS_TOKEN protects it)
  # console every: 10        # a summary line on stderr every 10 s
  # otlp "http://127.0.0.1:4318", service: "myapp", every: 10   # OpenTelemetry (job runner)

  # event "orders.placed"    # Rusp::Telemetry.emit("orders.placed", { "total" => 12.5 }, { "plan" => "pro" })
  # counter "orders.placed.count", event: "orders.placed", tags: [:plan]
  # sum "orders.placed.total", event: "orders.placed", measurement: :total
  # distribution "http.latency", event: "rusp.request.stop", measurement: :duration, unit: "ms", tags: [:route]
end
