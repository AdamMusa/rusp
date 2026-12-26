# rusp_sqlite

SQLite database adapter for Rusp (the vendored SQLite, linked into the binary).

```ruby
# Gemfile
gem "rusp_sqlite"
```

```yaml
# config/database.yml
production:
  adapter: sqlite3
```

SQLite is the database of a new Rusp app (`rusp new`). Its vendored source
(vendor/sqlite in Rusp) is compiled once and linked into the binary.

Only the adapters an app's Gemfile names are compiled into its binary.
`rusp gems:check` reports an adapter config/database.yml uses without its
gem, and `rusp gems:check --fix` adds the line. The gem's version is
Rusp's own; it needs no other gem and is never downloaded by a build: an
app resolves it from the Rusp checkout or install.

See Rusp's docs/data-layer.md for what the adapter supports.

## License

MIT, as Rusp.
