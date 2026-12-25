# Changelog

## 0.1.0 (2026-12-25)

First release of the framework as a gem (pre-release: APIs may change).

- `gem install rusp` installs the `rusp` command. It compiles itself with
  Spinel the first time it runs and caches the result in
  `~/.cache/rusp/<version>`, together with Rusp's compiled SQLite.
- `rusp doctor` prints the steps to install Spinel at the verified revision
  when it is missing.
