# The request-log fixture (test/request_log_feature_test.rb).
Rusp::DB.path = ENV["DATABASE_PATH"] || "db/development.sqlite3"

# The instrumentation events, as a log-shipping gem subscribes to them.
if ENV["RL_EVENTS"] == "1"
  Rusp.subscribe("process_action.action_controller") do |e|
    Rusp.logger.info("event #{e.name} #{e["controller"]}##{e["action"]} #{e["status"]} queries=#{e["queries_count"]} " \
                     "cached=#{e["cached_queries_count"]} view=#{e["view_runtime"].nil? ? "n" : "y"} db=#{e["db_runtime"]}")
  end
  Rusp.subscribe("sql.active_record") { |e| Rusp.logger.info("event #{e.name} #{e["name"]} cached=#{e["cached"]}") }
  Rusp.subscribe("render_template.action_view") { |e| Rusp.logger.info("event #{e.name} #{e["identifier"]} #{e["layout"]}") }
end
