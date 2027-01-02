# rusp-otel: OpenTelemetry export

Traces and metrics from Rusp's telemetry go to an OpenTelemetry collector
as OTLP/HTTP JSON (`POST /v1/traces`, `POST /v1/metrics`, cumulative). The
job runner sends them.

```ruby
# config/initializers/telemetry.rb (the telemetry DSL)
otlp "http://collector:4318", service: "shop", every: 10
# or config/app.rb
Rusp.telemetry_exporter :otlp, endpoint: "http://collector:4318", service: "shop", every: 10
```

`RUSP_OTLP_ENDPOINT` overrides the endpoint at run time (empty turns the
export off). The exporter is registered as the telemetry exporter `otlp`.

Tests: `test/telemetry_feature_test.rb` (core) runs a fake collector that
parses the trace and metric bodies. Docs:
[docs/telemetry-and-dashboard.md](../../../../docs/telemetry-and-dashboard.md#exporters).
