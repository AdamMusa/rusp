# Changelog

## 0.1.0.alpha3 (2026-12-27)

Rusp 0.1.0.alpha3 makes the prebuilt toolchain start on any mainstream Linux and on older Macs, runs every development command on Spinel's interpreter (only `rusp build` compiles), and gives the `rusp` command one output style with download progress and retries. It is still an **alpha, for testing**: please report what you find at https://github.com/AdamMusa/rusp/issues.

### Fixed

- **`rusp s` on Fedora, Arch, openSUSE and other distributions.** In 0.1.0.alpha2 the development server stopped at once with `fluxpinel: error while loading shared libraries: libcrypt.so.1: cannot open shared object file`, then printed "server stopped; it starts again after the next change" on every save. The prebuilt Fluxpinel, Spinel's interpreter that `rusp s` runs the app on, was built on Ubuntu 24.04 and loaded Ubuntu's libcrypt, libffi and OpenSSL. It now links them in, and needs nothing but glibc.
- **Linux systems older than Ubuntu 24.04.** Every Linux binary of 0.1.0.alpha2 needed glibc 2.38, so Debian 12, Ubuntu 22.04, RHEL 9 and older could not run them. The Linux toolchain is now built against glibc 2.28: Debian 10, Ubuntu 18.10, RHEL 8, Fedora 29, openSUSE Leap 15.3 and anything newer.
- **macOS 12 to 14, and Macs without Homebrew's OpenSSL.** The macOS binaries needed macOS 15, and Fluxpinel loaded OpenSSL from Homebrew. They now run on macOS 12 (Monterey) and later with only the system's libraries.
- **A program that does not start says why.** When a downloaded program cannot load, `rusp check --fix`, `rusp check` and `rusp s` name the missing library (or the glibc or macOS version it needs) and the package that provides it on your distribution: `sudo dnf install libxcrypt-compat`, `sudo apt install libffi8` and so on. `rusp s` stops with that message instead of looping. `rusp check` now runs each installed program once to check that it starts.
- On Alpine and other musl systems, `rusp check --fix` builds Spinel and the `rusp` command from source instead of downloading glibc binaries ([Alpine and musl](docs/installation.md#alpine-and-musl)).

### Development: only `rusp build` compiles

- **Every development command runs the app on Fluxpinel**, Spinel's interpreter: `rusp server`, `console`, `test`, `runner`, `routes`, the generators and every `db:` task write the app's Ruby (about a second) and run it, a few seconds each. In 0.1.0.alpha2 `rusp db:migrate` and its kin compiled the whole app first, which took over half an hour on a fresh scaffold app. `rusp build` (and `rusp export`) is the one command that compiles. Without Fluxpinel the other commands say how to install it instead of compiling.
- **`rusp s` no longer crashes its workers** with "unsupported a IO::Buffer as an FFI pointer": under the interpreter every worker died at startup and was restarted forever. JSON rendering and streamed template loops no longer stop the app under the interpreter either, and interpreted workers are not recycled every few seconds.
- `rusp check` runs in seconds: it checks the toolchain, `rusp.lock`, the gems, the config files and the build's own steps; `rusp check --deep` adds Spinel's analysis of the whole program and the gem probes. It never deletes or replaces a built binary.
- `rusp build` compiles in stages, one line per phase with its time; what Spinel and the C compiler print goes to `log/build.log` (`rusp build --verbose` shows it too), and a refused construct is shown as a compiler error with the file, line, a caret and the fix.
- `db/schema.rb` is written after migrations in development, and `rusp db:migrate` says when nothing was pending.

### The `rusp` command's output and setup

- **One style for every command**: a right-aligned status column coloured per word (`create`, `identical`, `skip`, `conflict`...), checklists with the fix under each problem in `rusp check` and `rusp doctor`, a Next steps frame after `rusp new`, elapsed times and sizes. Colour only on a terminal, never with `NO_COLOR` or `RUSP_NO_COLOR`; ASCII marks outside a UTF-8 locale.
- **Setting Rusp up says what it does.** A command run before the setup says what Rusp needs and how big it is, and on a terminal asks "Download now? [Y/n]". Each download shows its progress (size, bar, percentage, speed) and then that it was verified; a dropped connection, a timeout or a server error is retried, and Spinel is never built from source without saying so.
- `rusp upgrade 0.1.0.alpha3` adds `gem "rusp_linter"` and `gem "rusp_console"` to the app's development group when its Gemfile lacks them, and moving back to an earlier version takes them out.

### How the release is checked

Before anything is published, CI checks every program and shared library of the toolchain: on Linux it may load only glibc's own libraries and nothing newer than glibc 2.28, and on macOS only `/usr/lib` and `/System`, built for macOS 12. The Linux toolchain is then install-tested on Fedora, Arch, Debian stable, openSUSE Tumbleweed and AlmaLinux 8 with only Ruby and a C compiler added, besides Ubuntu and both macOS architectures. Each runs the whole Getting Started: `rusp check --fix`, `rusp new`, a scaffold, `rusp db:migrate`, `rusp s` serving a page and then a view edited while it runs, `rusp build`, and the built app serving.

### Install or upgrade

```sh
gem install rusp --pre   # 0.1.0.alpha3
rusp check --fix         # downloads and verifies the new toolchain, once
```

In an app made with an earlier alpha, run `rusp upgrade 0.1.0.alpha3`, which moves its `rusp.lock` and Gemfile to this release.

This release uses Spinel 5ce2007b398a from Rusp's fork, github.com/AdamMusa/spinel, where that revision is tagged `rusp-v0.1.0.alpha3`.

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

You need macOS, Linux or Windows with WSL2, Ruby 3.1 or newer (only to install the gem) and a C compiler: `xcode-select --install` on macOS, or `build-essential` on Debian and Ubuntu (WSL2's included).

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

On those platforms `rusp check --fix` downloads the toolchain and compiles nothing. Every download is checked against the sha256 recorded in the gem before it is unpacked. On any other platform `rusp check --fix` builds the toolchain from source, which takes several minutes. On Windows, Rusp runs under WSL2 with the Linux x86_64 toolchain, which CI checks there (`gem install`, `rusp check --fix`, `rusp new`, a scaffold, `rusp server`, `rusp build` and the built app serving); see `docs/installation.md#windows`. Windows itself, without WSL2, is not supported yet.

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
