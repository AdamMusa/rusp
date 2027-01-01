# rusp_auth

Authentication for Rusp apps, like Rails 8's authentication generator plus
two-factor sign-in, magic links, OAuth and Django-style permissions.

```ruby
# Gemfile (rusp new writes it; --skip-auth leaves it out)
gem "rusp_auth"
```

- `rusp generate authentication` (`cli.rb`): users, sessions, sign up / in /
  out, password reset, email confirmation, TOTP two-factor sign-in with
  recovery codes, magic links, rate limits. It writes ordinary code into
  the app, which the app owns.
- `rusp generate oauth github google`: "Sign in with ..." on top of it.
- `Rusp::TOTP` (`totp.rb`), `Rusp::OAuth` (`oauth.rb`): compiled in when the
  app's code uses them.
- `Rusp::Authorization` (`authorization.rb`): permissions, groups and
  superusers, compiled in with the admin or when the app's code uses it.

`has_secure_password`, API tokens and `Rusp::Policy` are Rusp's core, as
in Rails. Docs: docs/modules.md#authentication and #authorization.

## Remove it

`rusp new --skip-auth`, or delete the generated files and the gem line.
An app whose code still uses `Rusp::TOTP`, `Rusp::OAuth` or
`Rusp::Authorization` without the gem (or rusp_admin, which depends on it)
stops the build with the line to add.

The gem's version is Rusp's own; the rusp gem carries a copy, so `rusp new`
works before `bundle install`.

## License

MIT, as Rusp.
