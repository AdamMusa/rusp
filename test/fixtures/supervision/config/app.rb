# The supervision test app (test/supervision_feature_test.rb). Which
# children it declares depends on SV_SET (config/initializers/children.rb).
Rusp.dashboard username: "admin", password: "sv-dashboard-pw"

# Supervision events reach telemetry handlers in the master.
Rusp::Telemetry.attach("rusp.supervisor.group_failed") do |m, meta|
  Rusp.log("telemetry: group #{meta["group"]} failed after #{m["restarts"].to_i} restarts")
end
Rusp::Telemetry.attach("rusp.supervisor.group_retry") do |m, meta|
  Rusp.log("telemetry: group #{meta["group"]} retried")
end
