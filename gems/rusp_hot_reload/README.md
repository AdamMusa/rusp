# rusp_hot_reload

Reload on save for `rusp server`.

```ruby
# Gemfile
group :development do
  gem "rusp_hot_reload"
end
```

With it, `rusp server` runs the app's Ruby on Spinel's interpreter,
Fluxpinel: a save writes the app's sources again (well under a second)
and the running server reloads them on its listening socket; the next
request sees the change. Code that does not boot leaves the previous
version serving. Fluxpinel comes with the Spinel toolchain (build it once
with `cd $SPINEL_DIR && make fluxpinel`).

Without the gem, `rusp server` recompiles the app on each change (about a
minute) and says how to get reload on save.

The gem's version is Rusp's own. It is a development gem: never part of a
release build.

## License

MIT, as Rusp.
