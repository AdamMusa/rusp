# The CRUD benchmark app (bench/crud/SPEC.md). It uses the database
# bench/crud/seed.rb made (the harness copies a fresh one per run), from
# CRUD_DB. The seed already records this app's migration as applied.
Rusp::DB.path = ENV["CRUD_DB"] || File.expand_path("../../crud/crud.sqlite3", __dir__)
# The benchmark's JSON writes < > & and U+2028/U+2029 raw (bench/*/SPEC.md),
# as every other implementation does; Rusp escapes them by default
# (Rusp::JSON.escape_html_entities), so this API turns that off.
Rusp::JSON.escape_html_entities = false
# The benchmark's JSON has timestamps in their stored text form
# ("2024-01-01 00:07:07", bench/crud/SPEC.md); Rusp writes datetime columns
# as ISO 8601 by default, so this API asks for the stored text.
Rusp.json_time_format = :db
