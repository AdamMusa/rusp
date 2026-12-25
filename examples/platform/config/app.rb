# examples/platform: platform features driven by test/platform_feature_test.rb
# (maintenance mode, health probes, feature flags, ...).

# Health: /up also checks the database and a custom probe.
Rusp.health_check "/up", database: true
Rusp.health_probe(:disk) { !File.exist?("tmp/unhealthy") }

# Feature flags.
Rusp.feature(:dark_mode)
Rusp.feature(:search_v2, default: true)
Rusp.feature(:beta_dashboard) { |actor| actor.to_s.start_with?("beta:") }
Rusp.feature(:new_checkout)

# OpenAPI document of the /api routes, at GET /openapi.json (and `rusp openapi`).
Rusp.openapi title: "Platform API", version: "2.1.0", description: "Projects of the platform example."

# App-wide middleware (app/middleware/stamp_middleware.rb).
Rusp.use StampMiddleware.new
Rusp.use OrderMiddleware.new
