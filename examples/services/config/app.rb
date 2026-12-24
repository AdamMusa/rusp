# Runs before your models and controllers load.

# One cache for every worker process (SQLite), with atomic counters.
Facet.cache_store = :sqlite

# Gates: authorization checks that are not about one record.
Facet.gate(:admin) { |user| !user.nil? && user.admin? }

# Instrumentation: built-in events for requests and SQL queries.
$sql_queries = 0
Facet.subscribe("sql.query") { |e| $sql_queries += 1 }
Facet.subscribe("http.request") do |e|
  Facet.cache.increment("requests") if e["path"].to_s.start_with?("/posts")
end
Facet.subscribe("demo.*") { |e| Facet.cache.write("last_demo_event", { "name" => e.name, "size" => e["size"], "ms" => e.duration_ms }) }

# A notification channel of the app's own (HookNotification uses it).
Facet.notification_channel(:sms) do |user, payload|
  Facet.cache.write("sms:last", payload["text"].to_s + " -> " + payload["to"].to_s)
end

# Inbound email (Action Mailbox): POST /facet/mailbox/relay with the raw message.
Facet.mailbox_routing(/\Asupport@/i, to: :support)
Facet.mailbox_routing(:all, to: :catch_all)
