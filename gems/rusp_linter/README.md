# rusp_linter

`rusp lint` for Rusp apps: finds, in seconds, what a compile would find
slowly or not at all.

```ruby
# Gemfile
group :development do
  gem "rusp_linter"
end
```

```sh
rusp lint                 # app/, config/, lib/, db/migrate, test/, bin/, docs
rusp lint app/models      # only these paths
rusp lint --fix           # the safe mechanical fixes, then the rest
rusp lint --json
```

Each finding is `FILE:LINE: RULE: message`, the message saying what to
do instead; the exit status is 1 when there is an error. A line ending
in `# rusp:disable RULE` (several, comma-separated, or `all`) is not
checked for those rules.

The rules: constructs Spinel cannot compile (computed `send`,
`define_method` with a computed name, string `eval`, `method_missing`,
...), method names that widen Spinel's dispatch (`group`, `sort`,
`values`, ... and `kind`, `label`, `pid`), SQL or HTML built from request
input, and Rails leftovers (`rails` commands, `Migration[x.y]` tags, files
Rusp does not read). Rusp's docs/tooling.md lists them all.

The gem's version is Rusp's own. It is a development gem: never part of a
release build.

## License

MIT, as Rusp.
