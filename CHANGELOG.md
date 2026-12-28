# Changelog

## Unreleased

### Added

- **Request logs in Rails' shape.** A logged request now reads as it does in a Rails development log: `Started GET "/posts" for 127.0.0.1 at ...`, `Processing by PostsController#index as HTML`, the parameters (filtered), each SQL statement with its name (`Post Load`, `Post Count`, `CACHE Post Load` for the query cache), its time, its bound values and the action, template or partial it ran from, `Rendered posts/_post.html.erb`, `Rendered collection of ... [3 times]`, `Rendered posts/index.html.erb within layouts/application` and `Rendered layout ...` with their duration and GC time, `Redirected to ...`, and `Completed 200 OK in 7ms (Views: 3.4ms | ActiveRecord: 0.6ms (1 query, 0 cached) | GC: 0.5ms)`, with a failed request's error after its Completed line. Jobs (`Enqueued`, `Performing`, `Performed ... in 3.21ms`), mail (`Delivered mail`), fragment caching (`Read fragment`, `Write fragment`) and Action Cable have their lines too. Development shows everything (its log level is now `debug`); production with `RUSP_LOG=1` writes the info lines (Started, Processing, Parameters, Redirected to, Completed), each with the time, the process and the request id. A request's lines, the app's own among them, go out in one write when it ends. SQL lines are colored on a terminal (`NO_COLOR` and `config.colorize_logging = false` turn that off). JSON logs (`RUSP_LOG_FORMAT=json`) are unchanged. See docs/tooling.md, "Request logs".
- **`config.filter_parameters`.** `config.filter_parameters += [:passw, :token]` (Rails' `filter_parameter_logging.rb` initializer included, which `rusp convert` now keeps) sets the names whose values are logged as `[FILTERED]`, in parameters and in the values bound to columns in SQL lines; Rails' list is the default.
- **Rails' instrumentation events.** `process_action.action_controller`, `start_processing.action_controller`, `redirect_to.action_controller`, `sql.active_record`, `render_template.action_view`, `render_partial.action_view`, `render_collection.action_view`, `enqueue.active_job`, `perform.active_job` and `deliver.action_mailer` are published while something subscribes, with Rails' payload keys, through `Rusp.subscribe` and, for gems such as lograge, `ActiveSupport::Notifications.subscribe`.

### Performance

- With request logs off (production's default), every instrumentation point is one global read: hello, the CRUD API and the room page run the same number of instructions per request as before (hello 51.5k either way; docs/production.md). With `RUSP_LOG=1`, a request's info lines cost less than the single line they replace (hello 119k instructions a request against 124k): one write per request, timestamps formatted once a second.

## 0.1.0.alpha2 (2026-12-27)

Rusp 0.1.0.alpha2 makes `rusp s` work after a prebuilt install. It is still an **alpha, for testing**: please report what you find at https://github.com/AdamMusa/rusp/issues. What Rusp is, the platforms, what is in the gems and the known limitations are as in 0.1.0.alpha1 (https://github.com/AdamMusa/rusp/blob/main/CHANGELOG.md).

### Fixed

- **`rusp s` after `gem install rusp --pre` and `rusp check --fix`.** In 0.1.0.alpha1 the development server stopped at once on every platform with `cannot load such file -- io/buffer (LoadError)`. `rusp s` runs the app on Fluxpinel, Spinel's interpreter, and the prebuilt Fluxpinel looked for Spinel's libraries and its C compiler settings in the directories of the machine that built the release. It now finds them beside itself, where `rusp check --fix` unpacks them, so `rusp s` serves the app, reloads on save and compiles the app's C fragments with the compiler on your machine. `rusp build` was not affected.
- **The release is checked the way you use it.** Before anything is published, CI installs the gem on each of the four platforms and runs the whole Getting Started: `rusp check --fix`, `rusp new`, a scaffold, `rusp s` serving `/` and `/posts` and then a view edited while it runs, `rusp build`, and the built app serving.
- On a Ruby for Windows itself (RubyInstaller, MSYS2, Cygwin), `rusp` says that Rusp runs on Windows under WSL2, and how to set that up.
- Building Spinel from source (on a platform with no prebuilt toolchain) with a Ruby older than 3.3 installs the `prism` gem that Spinel's build needs.

### Install or upgrade

```sh
gem install rusp --pre   # 0.1.0.alpha2
rusp check --fix         # downloads and verifies the new toolchain, once
```

In an app made with 0.1.0.alpha1, run `rusp upgrade 0.1.0.alpha2`, which moves its `rusp.lock` and Gemfile to this release.

This release uses Spinel 9ec7349189ae from Rusp's fork, github.com/AdamMusa/spinel, where that revision is tagged `rusp-v0.1.0.alpha2`.

## 0.1.0.alpha1 (2026-12-26)

Rusp 0.1.0.alpha1 is the first public release of Rusp. It is an **alpha, for testing**: things will break, and APIs may still change before 0.1.0. Please report what you find at https://github.com/AdamMusa/rusp/issues. Include `rusp check --json` output and the steps that led to the problem.

Rusp is a Ruby full-stack framework with the conventions of Rails. [Spinel](https://github.com/AdamMusa/spinel), an ahead-of-time Ruby compiler, compiles each app into one native executable. The server, database, assets, jobs and WebSockets are all inside that executable, and nothing else needs to be installed to run it.

### Install

You need macOS or Linux, Ruby 3.1 or newer (only to install the gem) and a C compiler: `xcode-select --install` on macOS, or `build-essential` on Debian and Ubuntu.

```sh
gem install rusp --pre   # an alpha: --pre installs prereleases
rusp check --fix         # downloads and verifies Spinel, its interpreter and Rusp's toolchain, once
rusp new myapp
cd myapp
rusp s                   # http://localhost:3000, reloads on save
rusp build               # bin/myapp: one executable to copy to a server
```

`rusp check` reports anything in your setup or your app that needs attention, each item with its fix. `rusp check --fix` repairs the setup and can be run any time.

### Platforms

Prebuilt toolchains (the Spinel compiler with its Fluxpinel interpreter, the `rusp` command, and SQLite) are provided for:

- macOS on Apple silicon (darwin-arm64)
- macOS on Intel (darwin-x86_64)
- Linux x86_64
- Linux arm64

On those platforms `rusp check --fix` downloads the toolchain and compiles nothing. Every download is checked against the sha256 recorded in the gem before it is unpacked. On any other platform `rusp check --fix` builds the toolchain from source, which takes several minutes. Windows is not supported; WSL2 is untested.

### What's in the gem

- `rusp`: the launcher. The gem is small (about 20 KB) and contains no framework code: the framework, the compiler and the native `rusp` command are downloaded, verified and kept under `~/.cache/rusp`.
- `rusp_sqlite`, `rusp_pg`, `rusp_mysql`: the database adapters. `rusp new` adds the one for your database to the Gemfile.
- `rusp_lsp`: the language server for editors (`rusp lsp`). Add it to your Gemfile's development group.

Every app's `rusp.lock` pins the Spinel revision it is built with. This release uses Spinel 76523c459a8b from Rusp's fork, github.com/AdamMusa/spinel, where that revision is tagged `rusp-v0.1.0.alpha1`.

### Known limitations

- **Gems:** an app can use a gem only if Spinel can compile it into the binary. C extensions and gems that load code at run time are refused. `rusp gems:check` says which gems work and why the others don't. Rusp's own gems (the adapters above) take the place of `sqlite3`, `pg`, `mysql2` and `trilogy`.
- **Run-time code:** code evaluated or loaded at run time, such as `eval`, `instance_eval` with a string, or `require` of a computed path, does not compile. `rusp check` lists each case by file and line, with a suggested fix.
- **Build time:** `rusp build` compiles the whole program, which takes minutes, more on a busy machine. In development, `rusp s` runs on the interpreter and reloads instantly.
- **Upgrades:** an upgrade to the next version is `gem install rusp -v VERSION --pre`, then `rusp upgrade VERSION` in each app.
- **Moving a Rails app:** `rusp convert` copies a Rails app and rewrites what it can. Anything left for a person to do is listed in the new app's `CONVERSION.md`.
- **Docs:** the guides describe only how Rusp differs from the Rails Guides. They live in `docs/` in this repository, starting with `docs/installation.md` and `docs/rails-guides.md`.

### Reporting issues

https://github.com/AdamMusa/rusp/issues. Please include your platform, `rusp --version`, `rusp check --json`, and the smallest app or steps that show the problem.
