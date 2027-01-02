# rusp_mail

The development mailbox, like letter_opener_web: every mail the app sends
in development, with its HTML, text, source and attachments.

```ruby
# Gemfile (rusp new writes it; --skip-mailbox leaves it out)
group :development do
  gem "rusp_mail"
end

# config/routes.rb
mount Rusp::Mailbox => "/mail" if Rusp.env.development?
```

`inbox.rb` is the mailbox; it is compiled into development builds only.
Sending mail (`Rusp::Mailer`, `ActionMailer::Base`) and receiving it
(Action Mailbox) are Rusp's core. Docs: docs/modules.md#mailbox.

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
