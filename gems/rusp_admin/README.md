# rusp_admin

The admin panel, like the Django admin: resource tables with search,
filters, scopes, sorting, bulk actions and CSV export, forms, an audit log,
the Groups page and its own login.

```ruby
# Gemfile (rusp new writes it; --skip-admin leaves it out)
gem "rusp_admin"

# config/routes.rb
mount Rusp::Admin => "/admin"
```

`admin.rb` (with `access.rb`, `controller.rb`, `views.rb`) is the panel;
`audit_migration.rb` is what the db: tasks load; `cli.rb` is its
build-time half (reads `app/admin`, writes `build/admin.rb`) and `rusp
generate admin`. The permissions it enforces (`Rusp::Authorization`) are
Rusp's core, so it works with any authentication: rusp_auth, or the app's own.
Docs: docs/admin.md, docs/modules.md#admin.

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
