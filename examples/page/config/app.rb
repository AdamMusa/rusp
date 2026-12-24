# The room-page benchmark app (bench/page/SPEC.md): it reads the database
# bench/page/seed.rb made, read-only, from PAGE_DB.
Facet::DB.path = ENV["PAGE_DB"] || File.expand_path("../../../bench/page/campfire.sqlite3", __dir__)
Facet::DB.readonly = true # never writes, so never migrates either
# The benchmark's JSON writes < > & and U+2028/U+2029 raw (bench/*/SPEC.md),
# as every other implementation does; Facet escapes them by default
# (Rails' escape_html_entities_in_json), so this API turns that off.
Facet::JSON.escape_html_entities = false
