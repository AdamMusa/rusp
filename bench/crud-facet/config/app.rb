# The CRUD benchmark app (bench/crud/SPEC.md). It uses the database
# bench/crud/seed.rb made (the harness copies a fresh one per run), from
# CRUD_DB. The seed already records this app's migration as applied.
Facet::DB.path = ENV["CRUD_DB"] || File.expand_path("../../crud/crud.sqlite3", __dir__)
# The benchmark's JSON writes < > & and U+2028/U+2029 raw (bench/*/SPEC.md),
# as every other implementation does; Facet escapes them by default
# (Rails' escape_html_entities_in_json), so this API turns that off.
Facet::JSON.escape_html_entities = false
