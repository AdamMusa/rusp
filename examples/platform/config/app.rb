# examples/platform: platform features driven by test/platform_feature_test.rb
# (maintenance mode, health probes, feature flags, ...).

# Health: /up also checks the database and a custom probe.
Facet.health_check "/up", database: true
Facet.health_probe(:disk) { !File.exist?("tmp/unhealthy") }

# Feature flags.
Facet.feature(:dark_mode)
Facet.feature(:search_v2, default: true)
Facet.feature(:beta_dashboard) { |actor| actor.to_s.start_with?("beta:") }
Facet.feature(:new_checkout)

# OpenAPI document of the /api routes, at GET /openapi.json (and `facet openapi`).
Facet.openapi title: "Platform API", version: "2.1.0", description: "Projects of the platform example."

# App-wide middleware (app/middleware/stamp_middleware.rb).
Facet.use StampMiddleware.new
Facet.use OrderMiddleware.new
