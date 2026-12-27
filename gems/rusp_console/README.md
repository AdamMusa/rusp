# rusp_console

`rusp console`: IRB with the app's models, against its database.

```ruby
# Gemfile
group :development do
  gem "rusp_console"
end
```

```sh
rusp console              # development
rusp console production   # (or -e production)
rusp console --sandbox    # every change rolled back on exit
```

In the console: the models, `reload!` (writes the sources again and
restarts), `app.get "/path"` (a request through the app; `app.response`,
`app.body`). It runs the app's Ruby on Spinel's interpreter, Fluxpinel
(build it once with `cd $SPINEL_DIR && make fluxpinel`), whose native
calls are the app's own C, so a query in the console is the query the
app makes. `console.rb` here is the console's side, loaded only by
`rusp console`.

Without the gem, `rusp console` says to add it; `rusp runner 'CODE'` runs
one-off code either way.

The gem's version is Rusp's own. It is a development gem: never part of a
release build.

## License

MIT, as Rusp.
