# GET and HEAD read from the replica unless this client wrote in the last
# 2 seconds (Rails' automatic role switching).
Facet.database_selector delay: 2 if ENV["DB_SELECTOR"] == "1"
