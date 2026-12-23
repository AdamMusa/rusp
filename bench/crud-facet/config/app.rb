# The CRUD benchmark app (bench/crud/SPEC.md). It uses the database
# bench/crud/seed.rb made (the harness copies a fresh one per run), from
# CRUD_DB. The seed already records this app's migration as applied.
Facet::DB.path = ENV["CRUD_DB"] || File.expand_path("../../crud/crud.sqlite3", __dir__)
