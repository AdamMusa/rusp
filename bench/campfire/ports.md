# Basecamp Campfire ports, built natively on macOS

This covers the official ONCE Campfire ports, built and gated natively on the shared
benchmark Mac: macOS 27 arm64, 8-core M2, 24 GB. Load average was 40–110 throughout because
other agents were building and benchmarking, so every time below is a noisy upper bound.

The clones are in `bench/campfire-ports/<name>`. They are untracked, and each was cloned with
`git clone --depth 1`. The start scripts are in `bench/campfire/apps/<name>.sh`, and each takes
`DATA_DIR PORT`. No load benchmarks were run.

## Summary

| port | revision | build (wall, loaded machine) | deploy size | browser gate (fresh DB) | frontend checks (sidebar-reload / editor-preservation / autocomplete-json) |
|---|---|---|---|---|---|
| rails (HEAD) | `2581117` | 4m17s (bundle install + assets:precompile), plus 10m25s to build Ruby 4.0.10 | app 26.7 MB + gems 202 MB (`vendor/bundle`) | **FAIL**: 8 of 8 runs fail, 7 of them at the same step (see the Rails section) | PASS / PASS / PASS |
| rust | `2c20922` | 11m28s (`cargo build --release`, fat LTO, 1 CGU) | 33 MB binary | PASS | PASS / PASS / PASS |
| go | `c4ab53d` | 1m47s (cold GOCACHE, modules cached) | 29 MB binary | PASS, but flaky: 4 of 6 runs passed (see the Go section) | PASS / PASS / PASS |
| c | `873a51f` | 20 s `make bench` (+300 s deps), with Homebrew epoll-shim and a `-include` compat header, no source edits: see `c-macos/README.md` | 8.4 MB binary | PASS (3 of 3) | PASS / PASS / PASS, run on the served copies in `tests/fixtures/assets` |
| elixir | `58964cf` | 3m10s (reference assets) + 1m44s (`mix release`) | release 42 MB + thrust 12 MB | PASS | PASS / PASS / PASS |
| laravel | `4093bf2` | 33s (composer) | 43 MB (app + vendor) | PASS, **with PHP-FPM + Caddy instead of FrankenPHP** | PASS / PASS / PASS |
| express | `676e89c` | 43s (`npm ci --omit=dev` + build:assets) | 114 MB (includes the 65 MB `reference/` the image copies) | PASS | PASS / PASS / PASS |
| django | `ac50dac` | 53s (venv + pip + build-assets) | app 85 MB (includes 65 MB `reference/`) + venv 111 MB | PASS | PASS / PASS / PASS |

`verification` is at `ec02deb`. Revisions come from each clone's `.git/packed-refs`
(`refs/remotes/origin/{main,master}`).

**Frontend checks.** For go, laravel, express, django and c, the controller files tested are the
digested files each app actually serves. For rails, rust and elixir they are the source or override
files. All three checks fail against the pinned 90b3300 Rails reference, as they should, so the
checks do discriminate.

**Gate runs.** Each run is `node browser/smoke.mjs --base http://127.0.0.1:PORT` against a fresh,
empty `DATA_DIR`. Every app initialised its own database (`/first_run` returned 200), and `/up`
returned 200 on all of them.

## Submodules (`reference/`)

`git submodule` can't run inside the clones. Instead, the pinned gitlinks were read from the GitHub
contents API, the commits were fetched into the scratchpad, and the trees were copied in without
`.git`:

- django, express and laravel use once-campfire `659f957`.
- elixir and rust use once-campfire `90b3300` (the scratchpad `ref` checkout).
- go uses once-campfire-rust `64f8635`, whose own `reference/reference` is once-campfire `90b3300`.

## Topology and the script contract

`apps/common.sh` is shared by every script. Each app script:

- takes `DATA_DIR PORT`;
- creates `DATA_DIR/{db,files,logs}`;
- exports compare.rb's overrides `WEB_CONCURRENCY=3`, `JOB_CONCURRENCY=3`, `RAILS_MAX_THREADS=5`
  and `RAILS_LOG_LEVEL=warn`. These override the seed env file's 1/1/5; `BENCH_*` variables override
  them in turn;
- exports `HTTP_PORT=PORT` and `TARGET_PORT=PORT+1`;
- ends by `exec`-ing the app.

When an app needs Redis, the script starts a private `redis-server` on loopback. A watchdog stops
it when the app exits.

**CPU sizing.** compare.rb runs each container with `--cpuset-cpus` set to 4 cores, and the
published runs used 4 server CPUs. macOS can't pin CPUs, so `BENCH_CPUS` (default 4) sizes the
runtimes that would otherwise auto-size to all 8 cores:

- Go: `GOMAXPROCS`
- Rust: `TOKIO_WORKER_THREADS`
- Express: `WEB_WORKERS`
- Django: `WEB_WORKERS`
- Elixir: `ERL_FLAGS=+S 4:4`
- Laravel: `PHP_WORKERS = 2 × BENCH_CPUS`

Set `BENCH_CPUS=8` to let them use the whole machine.

**Overriding the topology from bench/campfire/compare.rb.** The driver passes the seed env file,
which contains `WEB_CONCURRENCY=1`, `JOB_CONCURRENCY=1` and `RAILS_MAX_THREADS=5`. common.sh
therefore ignores those names and applies compare.rb's 3/3/5.

To change the topology, put the `BENCH_*` names in `<APP>_BENCH_ENV`, for example
`RAILS_BENCH_ENV='{"BENCH_WEB_CONCURRENCY":"4","BENCH_RAILS_MAX_THREADS":"1","BENCH_RAILS_MIN_THREADS":"1"}'`.
The available names are:

- `BENCH_WEB_CONCURRENCY`, `BENCH_JOB_CONCURRENCY`, `BENCH_RAILS_MAX_THREADS`,
  `BENCH_RAILS_MIN_THREADS`, `BENCH_RAILS_LOG_LEVEL`
- `BENCH_CPUS`, `BENCH_WEB_WORKERS`, `BENCH_PHP_WORKERS`, `BENCH_DJANGO_SINGLE`

Native names override directly: `GOMAXPROCS`, `TOKIO_WORKER_THREADS`, `ERL_FLAGS`,
`CAMPFIRE_RESPONSE_CACHE_MB`.

**Published topology differences** (verification `docs/performance-review.md`):

- **Rails.** The published headline used `RAILS_BENCH_ENV` with 4 Puma workers × 1 thread. rails.sh
  keeps compare.rb's 3 × 5 as instructed. For the published topology, use
  `BENCH_WEB_CONCURRENCY=4 BENCH_RAILS_MAX_THREADS=1 BENCH_RAILS_MIN_THREADS=1`.
- **Django.** The published run used 4 Uvicorn workers plus an isolated Redis (`DJANGO_BENCH_ENV`).
  That is django.sh's default. `BENCH_DJANGO_SINGLE=1` gives the image default (1 worker, no Redis).

**Listeners.** Go, Rust, Elixir (thrust) and Rails (thrust) bind the public port on all
interfaces, because the Thruster-style fronts have no bind option. Rails' Puma also binds
`0.0.0.0:PORT+1` (`config/puma.rb`). Express, Django and Laravel bind 127.0.0.1.

**Request logging.** Go, Rust and thrust log every request at info, as Thruster does in the images.

| port | processes / workers | ports used | Redis |
|---|---|---|---|
| rails | thrust → Puma, 3 workers × 5 threads, with BackgroundJobs/resque-pool forked from the master (`JOB_CONCURRENCY=3`) | PORT, +1 (Puma), +2 (Redis) | private, using `config/redis.conf` flags |
| rust | 1 process, 4 tokio workers, 5 SQLite readers, 3 job workers | PORT, +1 | – |
| go | 1 process, `GOMAXPROCS=4` | PORT, +1 | – |
| elixir | thrust → 1 BEAM (`+S 4:4`), with the Resque-compatible worker in the same BEAM (`CAMPFIRE_WORKER=1`) | PORT, +1 (Bandit), +2 (Redis) | private, `appendonly yes`, `everysec` (as `bin/container-start`) |
| laravel | Caddy, php-fpm (static, 8 children), `queue:work`, and `bin/cable` (Workerman) | PORT, +1 (cable), +2 (FPM) | – |
| express | Node cluster: primary (jobs + WAL checkpointer) + 4 HTTP workers | PORT | – |
| django | Uvicorn, 4 workers | PORT, +1 (Redis) | private |

Multi-process apps were checked with a `SIGKILL` to the whole process group, and nothing was left
behind:

- **php-fpm** moves itself into a process group of its own. laravel.sh runs a watchdog in a separate
  group that stops php-fpm when Caddy dies.
- **Rails** doesn't use `bin/boot`, because `bin/boot` spawns every process with `pgroup: true`.

## Per port

### rails (once-campfire HEAD `2581117`)

**Toolchain.** Ruby 4.0.10, built with ruby-build into `~/.rbenv/versions/4.0.10` with
**`--disable-shared`**. With the image's `--enable-shared`, the new Xcode linker (ld-27200) fails
every time with `mis-aligned LINKEDIT string pool ... libruby.4.0.dylib`. YJIT is available.

**Versions in use.** Puma 8.0.5, thruster 0.1.30 (arm64-darwin), Homebrew redis 8.0.3, vips
8.18.3, ffmpeg 9.0.2, jemalloc 5.3.0.

**Build.**
```
BUNDLE_DEPLOYMENT=1 BUNDLE_PATH=vendor/bundle BUNDLE_WITHOUT=development bundle install
SECRET_KEY_BASE_DUMMY=1 RAILS_ENV=production bin/rails assets:precompile
```

**Start.** `rails.sh` does the following:

1. Starts a private Redis on PORT+2.
2. Runs `bin/rails db:prepare`.
3. `exec`s `<gem>/thrust ruby bin/rails server`.

**Deviations from the Dockerfile:**

- **No `bundle exec`.** It puts the locked bundler's path (which contains spaces) into `RUBYOPT`,
  which Ruby can't parse. `bin/rails` loads Bundler itself.
- **jemalloc through `DYLD_INSERT_LIBRARIES`.** The image uses `LD_PRELOAD`. `MALLOC_CONF` drops
  `background_thread:true`, which jemalloc supports only on Linux.
- **`<rails>/storage` is a symlink to `DATA_DIR`.** `Rails.root/storage` is hard-coded, so only one
  Rails instance can run at a time. The clone's original `storage/` was moved to `storage.dist`.
- **`OBJC_DISABLE_INITIALIZE_FORK_SAFETY=YES`.** Without it, macOS aborts Puma workers and job
  children that fork after Objective-C initialization.
- **No HEIF.** Homebrew's libheif → x265 link was already broken, so HEIC uploads won't process.
  This applies to every vips user on this machine.

**Gate: FAIL, deterministic.** It failed in 8 of 8 runs, with both 3 × 5 and 4 × 1.

- Setup, two-tab live messaging, permalinks and editing all pass. The edit also reaches the
  second tab.
- `navigate(first, /searches?q=Edited)` then times out: `page.waitForFunction: Timeout 30000ms
  exceeded` (smoke.mjs:171).
- A debug copy of the smoke test showed `<html data-controller="color-scheme" ...
  aria-busy="true" data-turbo-visit-direction="forward">`, with no network requests pending and no
  page errors. A Turbo Drive visit never completes on the client.
- Rails HEAD's frontend has diverged a long way from the `90b3300` that the harness and fixtures
  pin. More than 20 JS controllers changed or were added, including `color_scheme_controller` on
  `<html>`, and message action menus are now injected lazily.
- The first four runs also showed bursts of `Redis::CannotConnectError: Can't assign requested
  address` to the private Redis. Children forked after Objective-C initialization were aborting
  (macOS fork safety) and reconnecting in a loop. With `OBJC_DISABLE_INITIALIZE_FORK_SAFETY=YES`
  (now in rails.sh, also used by the seed agent's rails-90b3300.sh) the errors are gone, but the
  gate still fails:
  - 3 of 4 runs fail at the same step (smoke.mjs:171).
  - 1 run failed earlier with `duplicate or missing message` (smoke.mjs:145), as Go did under load.

`curl` works normally: `/up` 200, `/session/new` 302, `/first_run` 200.

### rust (`2c20922`)

**Toolchain.** rustc/cargo 1.99.1. The README and Dockerfile pin 1.98.1; rustup wasn't used.
Homebrew vips 8.18.3; the image builds 8.16.1.

**Build.**
```
LIBRARY_PATH=/opt/homebrew/lib JEMALLOC_SYS_WITH_LG_PAGE=14 cargo build --release --locked -p campfire
```
Run it from a space-free symlink to the clone (`CARGO_TARGET_DIR` under that symlink).
tikv-jemalloc-sys's `configure` refuses a prefix that contains spaces. The artefacts still live in
`rust/target`.

**Start.** `campfire server` with `CAMPFIRE_STORAGE_PATH=DATA_DIR`, run from inside `DATA_DIR`.

**Deviations.**

- Linux-only THP/prctl code doesn't run on macOS.
- Native media output differs from the pinned Debian libvips/ffmpeg (byte-golden media vectors are
  not expected to match).

**Gate.** PASS.

### go (`c4ab53d`)

**Toolchain.** go1.27.1 via `GOTOOLCHAIN` (`go.mod`/`mise` pin 1.27.1). Homebrew vips 8.18.3,
ffmpeg 9.0.2 and zstd 1.6.0; the image builds vips 8.16.1 and ffmpeg 7.1.5.

**Build.** `python3 bin/build-assets && go build -tags sqlite_fts5 -trimpath -ldflags='-s -w' -o campfire ./cmd/campfire`

**pkg-config fix.** Homebrew's `vips.pc` lists `/opt/homebrew/opt/libarchive/lib/pkgconfig/libarchive.pc`
by absolute path in `Requires.private`, which pkgconf rejects. A patched copy is in
`go/.cache/pkgconfig/vips.pc`, used with
`PKG_CONFIG_PATH=go/.cache/pkgconfig:/opt/homebrew/opt/libarchive/lib/pkgconfig`. Django reuses it.

**Start.** `campfire server` with `CAMPFIRE_STORAGE_PATH=DATA_DIR`, `GOMAXPROCS=4`, run from inside
`DATA_DIR`.

**Gate.** PASS, but flaky: 4 of 6 runs passed.

- The first 2 runs (load average around 45–110) failed with
  `Error: duplicate or missing message` (smoke.mjs:145). That check counts
  `.messages > .message[data-message-id]` in both tabs.
- The next 4 consecutive runs passed.

### c (`873a51f`): not built

The C port is Linux-only:

- `src/http/loop.c`, `src/http/request.c` and `src/cable/socket.c` include `<sys/epoll.h>` and
  `<sys/eventfd.h>`.
- The Makefile links with GNU ld's `-Wl,--gc-sections`.
- The production image (`bench/image/Dockerfile.c`) wraps a host-built `make bench` binary on
  Fedora.
- Building it natively would mean porting its event loop (kqueue), which is out of scope.

There is no Docker. `limactl`, `colima` and `qemu-system-aarch64` are installed, but a Linux VM
isn't a native build, so none was used. Only the frontend checks ran, against the assets it serves
(`tests/fixtures/assets/public/assets/...`); all PASS.

### elixir (`58964cf`)

**Toolchain.** Elixir 1.20.2 / OTP 29; the Dockerfile pins 1.20.4-otp-29. Ruby 3.4.10 is used for
the reference asset export. Homebrew SQLite 3.55 through `EXQLITE_USE_SYSTEM=1`, and Homebrew vips.

**Build.** This follows `bin/export-assets --local`. That script uses git and Docker, so its steps
were run by hand:

1. In a copy of `reference/` (90b3300) at `elixir/var/reference-assets`:
   `BUNDLE_PATH=var/reference-bundle BUNDLE_WITHOUT=development bundle install`, then
   `RAILS_ENV=production SECRET_KEY_BASE_DUMMY=1 bin/rails assets:precompile`.
2. Copy `public/assets` into `priv/static/assets`, then run `python3 bin/apply-asset-overrides`.
3. Copy `pwa/`, images and the error pages into `priv/`.
4. Build `cc -O2 native/vips.c $(pkg-config ... vips)` to `elixir/var/bin/campfire-vips`.
5. Copy `thrust` 0.1.23 (arm64-darwin, from the reference bundle) to `elixir/var/bin/thrust`.
6. Run `MIX_ENV=prod mix deps.get --only prod && mix deps.compile && mix compile --warnings-as-errors && mix release`.

Step 6 ran in a space-free copy of the tree, `scratchpad/ports-agent/build/elixir`, because
elixir_make breaks on paths that contain spaces. The release was then copied to
`elixir/_build/prod/rel/campfire`.

**Start.** `elixir.sh` mirrors `bin/container-start`:

1. Starts a private Redis on PORT+2 (`appendonly yes`, `everysec`).
2. Sets `CAMPFIRE_WORKER=1` and `CAMPFIRE_BIND=loopback`.
3. Runs `exec thrust _build/prod/rel/campfire/bin/campfire start`.

**Deviations.**

- `RELEASE_DISTRIBUTION=none`. It avoids an `epmd` daemon outliving the process group and
  node-name clashes; compare.rb sets `RELEASE_NODE` for the same clash.
- `ERL_FLAGS=+S 4:4`. The image sets `ERL_FLAGS=""`, and its VM sees a 4-CPU cpuset.

**Gate.** PASS.

### laravel (`4093bf2`)

**Toolchain.** Homebrew PHP 8.5.7 (NTS, CLI + FPM), composer 2.10.1, Caddy 2.11.9 (installed for
this; it has no dependencies). The image uses FrankenPHP 1.13 / PHP 8.4 ZTS / Caddy 2.11.

**Build.**
```
composer install --no-dev --no-scripts --no-autoloader --prefer-dist
composer dump-autoload --no-dev --classmap-authoritative
```

Homebrew's PHP segfaults inside composer's curl-multi downloader, in `SSL_set0_rbio` in `libssl.4`:
its curl links openssl@4 while PHP links openssl@3. That is a pre-existing Homebrew state. The
workaround was `php -d disable_functions=curl_multi_exec,curl_multi_init $(which composer) ...`.
The same mix could hit the app's outbound curl (Web Push, webhooks) at runtime; not exercised.

**DEVIATION: no FrankenPHP/Octane.** It can't be installed without Docker:

- The only Homebrew route is the untrusted third-party tap `dunglas/frankenphp`, which needs the
  `shivammathur/php/php-zts` tap and would pull more shared-library upgrades on this shared machine.
- The static binary would be a raw GitHub download, which the toolchain rules don't allow.

The closest documented alternative is `FRANKENPHP_MODE=classic` semantics, served by PHP-FPM
behind the repository's own `deploy/Caddyfile`:

- `laravel.sh` rewrites the Caddyfile to use `php_fastcgi` to php-fpm in place of FrankenPHP's
  `php_server`, quotes the paths and adds `bind 127.0.0.1`.
- php-fpm runs `pm=static` with `PHP_WORKERS = 2 × BENCH_CPUS = 8` children, using the image's
  `deploy/php.ini` (OPcache, `validate_timestamps=0`).
- Each request boots Laravel; there is no Octane worker.
- `queue:work` and `bin/cable` are supervised as in `bin/start`.
- The `event` PHP extension is missing, so Workerman falls back to `select()` (FD_SETSIZE, about
  1,000 sockets).

Expect throughput below the published FrankenPHP/Octane numbers.

**Per-instance state.** Laravel's own storage (sessions, cache, compiled views, logs,
`jobs.sqlite3`, `vapid.json`) and the cached config live in `DATA_DIR/laravel`, through
`LARAVEL_STORAGE_PATH` and `APP_CONFIG_CACHE`. Blobs are in `DATA_DIR/files` (`STORAGE_PATH`).

**Gate.** PASS (2 of 2).

### express (`676e89c`)

**Toolchain.** Node 24.24.0 (Homebrew `node@24`, keg-only); the image pins 24.21.0.

**Build.** `npm ci --omit=dev && npm run build:assets`

**Start.** `node src/server.js` with `NODE_ENV=production`, `CAMPFIRE_STORAGE_PATH=DATA_DIR`,
`BIND=127.0.0.1` and `WEB_WORKERS=4`.

**Deviations.**

- **WEB_WORKERS.** compare.rb's "auto (cpuset)" equals 4 in the image; auto would be 8 here.
- **Port sharing.** `reusePort` is Linux-only, so on macOS the cluster primary distributes
  connections (Node's round-robin).

**Gate.** PASS.

### django (`ac50dac`)

**Toolchain.** Python 3.14.6 (Homebrew) in `django/.venv`; the image uses 3.14.7. pyvips 3.0.0 runs
in API mode against Homebrew vips 8.18.3.

**Build.**
```
python3.14 -m venv .venv
.venv/bin/pip install -r requirements.txt
.venv/bin/python bin/build-assets
```

**Start.** `python -m campfire.server` (it runs `manage.py prepare`, then uvicorn) with
`CAMPFIRE_STORAGE_PATH=DATA_DIR`, `BIND=127.0.0.1`, `WEB_WORKERS=4` and a private
`REDIS_URL` on PORT+1.

**Gate.** PASS.

## Machine changes made while doing this (please read)

- **`brew install node@24` broke the shared Node.** It upgraded shared dependencies (simdjson,
  abseil, fmt, simdutf, llhttp, ada-url and others). That broke the default `node` (26.4.0 lost
  `libsimdjson.33`) and the linkage of `mysql`, `mysql@8.4` and `protobuf`, which link abseil 2601.
  - Node was fixed with `brew upgrade node`, so it is now **26.15.1**.
  - mysql was fixed by symlinking the old `abseil 20260107.1` `libabsl_*.2601*.dylib` files into
    the current `abseil 20260817.0/lib`, so both sonames resolve. Running mysqld processes were not
    touched.
  - Afterwards, `brew linkage --test` shows only pre-existing breakage: libheif → x265, and
    cocoapods → ruby 3.4.
  - **A later `brew cleanup` of abseil would break mysql again.** `brew upgrade mysql mysql@8.4`
    is the proper fix.
- **Other installs.** `brew install caddy` (no dependencies). Ruby 4.0.10 in
  `~/.rbenv/versions/4.0.10` (built with `--disable-shared`).
- **Ruby 3.4.10.** Another agent installed it; it was reused for the asset exports.
- **Browser and verification files.** Playwright's Chromium headless shell 1243 in
  `~/Library/Caches/ms-playwright`, and `node_modules` in `verification/`.
- **The `dunglas/frankenphp` tap** was tapped to read its formula, then untapped.
- **Scratchpad helpers:**
  - `scratchpad/links/ports`, a space-free symlink to `bench/campfire-ports`
  - `scratchpad/ports-agent/`, holding the Ruby definition files and the Elixir build tree
  - `scratchpad/gate/`, holding `run.sh`, `killtest.sh`, the test env file and debug copies of
    `smoke.mjs`
