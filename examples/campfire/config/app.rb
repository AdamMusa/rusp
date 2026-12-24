# Campfire on Facet: Rails' data and tokens (Facet::RailsCompat), storage where
# the Rails app and its ports keep it: CAMPFIRE_STORAGE_PATH (default
# "storage") with the database in db/ and Active Storage files in files/.
Facet::RailsCompat.enable!("campfire")
db = ENV["CAMPFIRE_DATABASE_PATH"].to_s
if db.empty?
  root = ENV["CAMPFIRE_STORAGE_PATH"].to_s
  db = (root.empty? ? "storage" : root) + "/db/production.sqlite3"
end
Facet::DB.path = db
mb = ENV["CAMPFIRE_RESPONSE_CACHE_MB"].to_s
Facet::PageCache.budget = (mb.empty? ? 64 : mb.to_i) * 1024 * 1024
# A room's message stream is subscribed through RoomMessagesChannel, which
# checks membership; Turbo::StreamsChannel turns those names away
# (config/initializers/turbo_streams_authorization.rb in the Rails app).
Facet::Turbo.guard_streams { |name| !name.end_with?(":messages") }
