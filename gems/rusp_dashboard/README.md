# rusp_dashboard

The live dashboard, like Phoenix LiveDashboard: requests, processes,
memory, the database, jobs and the app's own metrics.

```ruby
# Gemfile (rusp new writes it; --skip-dashboard leaves it out)
gem "rusp_dashboard"

# config/routes.rb
mount Rusp::Dashboard => "/dashboard"
```

`dashboard.rb` (and `dashboard_db.rb` in an app with a database) reads
Rusp's telemetry, which is core (lib/rusp/telemetry). It opens without a
sign-in in development and test, and is closed elsewhere until the routes
let people in. Docs: docs/telemetry-and-dashboard.md, docs/modules.md#dashboard.

## Remove it

Delete the gem line and the mount line. `rusp build` compiles the tool in
only when the routes mount it and the Gemfile names the gem, so the binary
is byte for byte the one the app would have had without it
(`test/modules_feature_test.rb` checks). A mount line whose gem the
Gemfile lacks stops the build with the line to add (`rusp gems:check
--fix` adds it).

The gem's version is Rusp's own; the rusp gem carries a copy, so `rusp new`
works before `bundle install`.

## License

MIT, as Rusp.
