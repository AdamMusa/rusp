# Changelog

## Unreleased

### Live views

`Rusp::Live` now works the way Phoenix LiveView does, in Ruby and Rails style ([views-and-frontend.md](docs/views-and-frontend.md#live-views-rusplive)):

- **Static/dynamic diffs.** `rusp build` splits each live template into its static parts and dynamic slots. The statics travel once per socket; an update carries only the slots whose output changed (`{"0":"11"}` for a counter), by index. Branches (`if`/`unless`/`case`) are trees of their own; loops send their body's statics once and then only the items that changed, moved, or are new. The server keeps a 64-bit hash per slot, not the rendered HTML. The browser keeps a copy of the template, merges each diff into it and morphs the DOM.
- **Live pages and navigation.** `live "/products", ProductsLive` in the routes serves a page holding the view. `live_redirect` and `push_navigate` mount another live route over the same WebSocket; `live_patch` and `push_patch` change the URL and call `handle_params`, as do the back and forward buttons. `self.page_title =` sets the document's title.
- **Streams and temporary assigns.** `stream`, `stream_insert` (with `at:` and `limit:`), `stream_delete` and `reset: true` send collection changes without the server keeping the collection; `temporary_assign :name, value` resets an assign after each render.
- **Live components and uploads.** `live_component TodoComponent, id: ..., todo: t` keeps a component's state across renders (`update_assigns` receives the assigns). Events aimed at it (`rusp-target="<%= myself %>"`) re-render only that component. `allow_upload`, `live_file_input` and `consume_uploads` send files over the WebSocket in chunks, with progress, and hand them over as `Rusp::UploadedFile` (for Active Storage's `attach`).
- **Forms and events.** `rusp-change` on a form sends `_target`; `rusp-feedback-for` hides errors until a field is used; `rusp-debounce` (also `"blur"`), `rusp-throttle`, `rusp-disable-with`, loading classes, `rusp-blur`, `rusp-focus`, `rusp-keydown`/`rusp-keyup` (with `rusp-key`), window key events and `rusp-click-away`.
- **`handle_info` on the server.** A `Rusp::Live.broadcast` (or a presence change) is parsed once per worker and runs each subscribed view's `handle_info` there, at the end of the event loop's pass; only the diff goes to the browser, pushed as `[{"0":"11"}]`, and nothing when it changed nothing. The browser no longer receives the broadcast and hands it back: about 71 bytes down and none up per view, against 150 and 36 before. `send_info(message)` hands a message to the view's own `handle_info` the same way, for results from `Rusp.spawn`.
- **Unchanged scalars are not rendered.** A slot that reads only instance variables holding Integers, Floats, Symbols, true, false or nil is skipped when they equal their values at the last render.
- **JS commands and hooks.** `Rusp::JS.show/hide/toggle/add_class/transition/push/...` run in the browser without a round trip. Client hooks (`rusp-hook`, `window.RuspHooks`) get `mounted`, `updated`, `destroyed`, `disconnected` and `reconnected`, with `pushEvent` and `handleEvent`. `track_presence` and `presence_list` work in live views.
- **Reconnects and development.** After a reconnect each view joins again with its URL, and forms with `rusp-change` resend what the user typed. In development an exception in a live view is shown over the page. `Rusp.enableLatencySim(ms)` delays live messages in the browser.
- **Smaller and faster than Phoenix LiveView.** Live views use a short cable identifier, a short message form (`[n, data]`: 28 bytes for a click) and a compact reply (67 bytes for a counter's update, 93 from LiveView). `bench/live_run.rb` compares the two on a counter, 1,000 rows (as a loop and as a stream) and a form: Rusp sends fewer bytes each way, mounts with fewer bytes, and takes a third to a half of LiveView's instructions per event.

Apps written for the previous `Rusp::Live` keep working without changes: the same classes, handlers and attributes. Only the wire protocol between `rusp.js` and the server changed, and a client that puts the token in the subscription identifier still mounts.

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
