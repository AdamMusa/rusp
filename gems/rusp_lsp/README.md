# rusp_lsp

`rusp lsp`, the Rusp language server: red and yellow underlines while you
type, completion of the names your app defines, go to definition, hover
and an outline, in any editor that speaks LSP.

```ruby
# Gemfile
group :development do
  gem "rusp_lsp"
end
```

```sh
rusp lsp                    # what editors start: LSP over stdin/stdout
rusp lsp --build            # install it now (otherwise on first use)
rusp lsp --check .          # every file's diagnostics, one per line (exit 1 on errors)
```

The server is a Spinel program, compiled when Rusp is released for each
platform: `rusp lsp` downloads it (sha256-checked) into the per-user cache
once per version, and `rusp check --fix` and bin/setup install it ahead. A
clone of Rusp compiles it instead. Editor setup (VS Code, Neovim, Zed, Helix) and the
list of diagnostics: Rusp's docs/tooling.md, "Editor support".

The gem's version is Rusp's own. It is a development gem: never part of a
release build.

## License

MIT, as Rusp.
