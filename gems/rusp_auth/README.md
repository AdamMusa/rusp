# rusp_auth

Authentication for Rusp apps, like Rails 8's authentication generator plus
two-factor sign-in, magic links and OAuth.

```ruby
# Gemfile (rusp new writes it; --skip-auth leaves it out)
gem "rusp_auth"

# config/routes.rb
mount Rusp::Auth => "/"                 # only: [:sign_in, :sign_up, ...] to draw fewer
```

- `auth.rb`: `Rusp::Auth` (the mount, `Rusp::Auth.setup` in
  config/initializers/auth.rb) and `Rusp::Auth::Controller` (current_user,
  Devise's helpers and hooks), included in the app's ApplicationController.
- `app/`: the controllers (`Rusp::Auth::SessionsController` ...), the views
  (`app/views/auth/...`) and the mailer. `rusp build` uses an app file of
  the same path instead; `rusp generate auth:views` and `rusp generate
  auth:controllers` write them.
- `user_macro.rb`: what a model's `auth` line stands for.
- `totp.rb` (`Rusp::TOTP`), `oauth.rb` (`Rusp::OAuth`): compiled in when used.
- `cli.rb`: the generators (`rusp generate authentication`, `oauth`,
  `auth:views`, `auth:controllers`) and the engine's build step.

`has_secure_password`, API tokens, `Rusp::Policy` and `Rusp::Authorization`
(permissions and groups) are Rusp's core. Docs: docs/modules.md#authentication.

## Remove it

`rusp new --skip-auth`, or delete the generated files and the gem line.
An app whose code still uses `Rusp::TOTP` or `Rusp::OAuth` without the gem
stops the build with the line to add.

The gem's version is Rusp's own; the rusp gem carries a copy, so `rusp new`
works before `bundle install`.

## License

MIT, as Rusp.
