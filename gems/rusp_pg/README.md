# rusp_pg

PostgreSQL database adapter for Rusp (its own wire-protocol client).

```ruby
# Gemfile
gem "rusp_pg"
```

```yaml
# config/database.yml
production:
  adapter: postgresql
```

`rusp new APP --database=postgresql` writes the Gemfile line and a
`config/database.yml` that reads `DATABASE_URL` / `PGHOST` and friends.

Only the adapters an app's Gemfile names are compiled into its binary.
`rusp gems:check` reports an adapter config/database.yml uses without its
gem, and `rusp gems:check --fix` adds the line. The gem's version is
Rusp's own; it needs no other gem and is never downloaded by a build: an
app resolves it from the Rusp checkout or install.

See Rusp's docs/data-layer.md for what the adapter supports.

## License

MIT, as Rusp.
