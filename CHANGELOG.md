# Changelog

## 0.1.0.alpha4 (unreleased)

### Changed

- **New apps load Turbo, as Rails 8 apps do.** `rusp new` pins `"@hotwired/turbo-rails"` (Rusp's vendored Turbo 8) in `config/importmap.rb` and imports it in `app/javascript/application.js`. Links and forms then load the next page without a full reload, a slow page shows Turbo's progress bar, and resting the pointer on a link fetches its page ahead of the click (Turbo's hover prefetch; `data-turbo-prefetch="false"` or `<meta name="turbo-prefetch" content="false">` turns it off). `rusp new --skip-hotwire` leaves Turbo and Stimulus out. `rusp upgrade` to this version adds the pin and the import to an app that loads the import map and names Turbo nowhere; an app that chose otherwise is left as it is. See docs/views-and-frontend.md#turbo.
- `link_to` takes `data:` (`data: { turbo_method: :delete, turbo_confirm: "Sure?" }`) and writes `method: :delete` as `data-turbo-method`; `button_to` takes `form:`, `form_class:` and the button's own attributes. Before, a `data:` Hash given to `link_to` was written as one attribute.
- Turbo Stream answers the Rails way: `format.turbo_stream` in `respond_to` (the action's `.turbo_stream.erb`, or a block) and `render turbo_stream: turbo_stream.replace(...)`. A Turbo form submission's Accept header now reads as `:turbo_stream` (`request.format`), so it gets the stream when an action offers one.
- `request.prefetch?` tells a page fetched ahead of a click (`X-Sec-Purpose: prefetch` from Turbo, `Sec-Purpose` from a browser), for GET actions with side effects.
- The new app's layout marks its stylesheet `"data-turbo-track": "reload"`, so a deploy that changes it reloads open pages fully.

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
