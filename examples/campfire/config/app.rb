# Campfire on Rusp: the original app's data and tokens (Rusp::RailsCompat), storage where
# the original app and its ports keep it: CAMPFIRE_STORAGE_PATH (default
# "storage") with the database in db/ and the blob files in files/.
Rusp::RailsCompat.enable!("campfire")
db = ENV["CAMPFIRE_DATABASE_PATH"].to_s
if db.empty?
  root = ENV["CAMPFIRE_STORAGE_PATH"].to_s
  db = (root.empty? ? "storage" : root) + "/db/production.sqlite3"
end
Rusp::DB.path = db
mb = ENV["CAMPFIRE_RESPONSE_CACHE_MB"].to_s
Rusp::PageCache.budget = (mb.empty? ? 64 : mb.to_i) * 1024 * 1024
# A room's message stream is subscribed through RoomMessagesChannel, which
# checks membership; Turbo::StreamsChannel turns those names away
# (config/initializers/turbo_streams_authorization.rb in the original app).
Rusp::Turbo.guard_streams { |name| !name.end_with?(":messages") }
