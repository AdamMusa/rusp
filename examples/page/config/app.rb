# The room-page benchmark app (bench/page/SPEC.md): it reads the database
# bench/page/seed.rb made, read-only, from PAGE_DB.
Facet::DB.path = ENV["PAGE_DB"] || File.expand_path("../../../bench/page/campfire.sqlite3", __dir__)
Facet::DB.readonly = true # never writes, so never migrates either
