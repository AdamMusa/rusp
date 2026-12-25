# Runs before your models and controllers load.

# One cache for every worker process (SQLite), with atomic counters.
Rusp.cache_store = :sqlite

# Gates: authorization checks that are not about one record.
Rusp.gate(:admin) { |user| !user.nil? && user.admin? }

# Instrumentation: built-in events for requests and SQL queries.
$sql_queries = 0
Rusp.subscribe("sql.query") { |e| $sql_queries += 1 }
Rusp.subscribe("http.request") do |e|
  Rusp.cache.increment("requests") if e["path"].to_s.start_with?("/posts")
end
Rusp.subscribe("demo.*") { |e| Rusp.cache.write("last_demo_event", { "name" => e.name, "size" => e["size"], "ms" => e.duration_ms }) }

# A notification channel of the app's own (HookNotification uses it).
Rusp.notification_channel(:sms) do |user, payload|
  Rusp.cache.write("sms:last", payload["text"].to_s + " -> " + payload["to"].to_s)
end

# Inbound email (Action Mailbox): POST /rusp/mailbox/relay with the raw message.
Rusp.mailbox_routing(/\Asupport@/i, to: :support)
Rusp.mailbox_routing(:all, to: :catch_all)
