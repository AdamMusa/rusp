# Runs before your models and controllers load.

# Who may open /facet/dashboard in production (development needs nothing):
# here, a request carrying the X-Ops-Admin header with OPS_ADMIN_TOKEN, or
# HTTP basic auth with FACET_DASHBOARD_PASSWORD (see the test).
unless ENV["OPS_ADMIN_TOKEN"].to_s.empty?
  Facet.dashboard authorize: ->(c) { Facet.secure_compare(c.request["x-ops-admin"].to_s, ENV["OPS_ADMIN_TOKEN"].to_s) }
end

# Handlers see every event: here, slow orders are logged.
Facet::Telemetry.attach("ops.order") do |m, meta|
  Facet.log("slow order (#{meta["plan"]}): #{m["latency"]} ms") if m["latency"] > 900
end
