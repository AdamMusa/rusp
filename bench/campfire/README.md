# Campfire benchmark (native macOS)

Rusp's Campfire against Basecamp's once-campfire and its ports, measured with the shared
[once-campfire-verification](https://github.com/basecamp/once-campfire-verification) harness,
without Docker.

Clones live in `bench/campfire-ports/` of the main checkout (gitignored; `CAMPFIRE_PORTS`
overrides): `verification/`, `rails/` (once-campfire HEAD), the ports (`django laravel express
elixir go rust c`), and `rails-90b3300/` (the revision the seed is built from).

## Seed

```sh
bench/campfire/seed.sh            # -> $CAMPFIRE_PORTS/verification/fixtures/default
```

Reproduces the verification repo's `bin/seed` natively: the public Rails app at
`90b330024dec3e757c79b6a7e6568f93da8e3148` runs `bin/rails db:prepare` and
`bin/rails runner verification/fixtures/seeds/build.rb default` (production env, fresh disposable
credentials generated exactly as `bin/seed` does, a private Redis), then lays the result out as
`bin/seed` does: `db/production.sqlite3` (+ `-wal`/`-shm`), `storage/` (Active Storage files),
`labels.json`, `reference.env` (the fixed env + credentials, mode 600), `source.json`. It checks
`PRAGMA integrity_check` and the labels the benchmark needs, and refuses to overwrite a seed.
One-time setup (Ruby, bundle, assets) is skipped when present.

Differences from the Docker flow:

- **Ruby 3.4.10** is built into `~/.rbenv/versions` from ruby-build's upstream definition
  (Homebrew's ruby-build 20260616 predates 3.4.10) with Apple clang: with Homebrew LLVM first on
  PATH, `llvm-strip` left `libruby.3.4.dylib` with a "mis-aligned LINKEDIT string pool" that
  `ld` rejects. `LDFLAGS`/`CPPFLAGS` pointing at Homebrew's ruby are unset for the same reason.
- **Gems**: the Dockerfile's `BUNDLE_DEPLOYMENT=1 BUNDLE_WITHOUT=development`, with
  `BUNDLE_PATH=rails-90b3300/vendor/bundle` and bundler 4.0.13 (the lockfile's). Assets are
  precompiled as in the image.
- **Storage**: `config/database.yml`/`storage.yml` hard-code `Rails.root/storage/{db,files}`
  (the container mounts there), so `rails-90b3300/storage/db` and `storage/files` are symlinks
  to the build's data directory. The copy has no `.git`; `.verification-revision` records the
  revision (checked out and verified with `git rev-parse` before copying).
- **Redis** is private on 127.0.0.1:31590 (`SEED_REDIS_PORT`), not the container's 6379; no
  jemalloc preload for the seed build (it does not change the content).
- `source.json` has `"image": null` and a `"built"` note instead of the Docker image id.
- Harmless noise: libvips cannot load its HEIF module (Homebrew's libheif wants a missing x265
  dylib; the fixtures have no HEIF), and RubyGems prints "Ignoring ... extensions are not built"
  for gems in `~/.gem/ruby/3.4.0` that an older Ruby built.

## Driver

```sh
cargo build --release --locked --manifest-path $CAMPFIRE_PORTS/verification/loadgen/Cargo.toml   # rustc 1.99.1 works
bench/lock.sh run ruby bench/campfire/compare.rb --apps rails,go,rust,rusp
bench/lock.sh run ruby bench/campfire/compare.rb --apps go,rusp --concurrencies 16,64,256,1024 --cable-clients 1000
ruby bench/campfire/compare.rb --no-lock --apps go --rounds 2 --duration 2 --concurrencies 16 --routes up,room_show --cable-clients 100   # smoke
```

`compare.rb` is the verification repo's `bench/compare.rb` for a Mac: it reuses that repo's
`contracts.rb`, `validate_acks.rb`, `comparison_support.rb`, `http_client.rb` and `loadgen`, and
keeps every check (route contracts on every response, `check_sample`, the acknowledged-write
audits, FTS and rich-text checks, `integrity_check`, the seed's SHA-256). An invalid response or
failed audit fails that app-round; with `--keep-going` the failure is recorded and the run goes
on, but nothing from a failed round is counted. It refuses to run without the benchmark lock
(`RUSP_BENCH_LOCK`, see `bench/lock.sh`) unless `--no-lock` is given.

Apps start through `apps/<app>.sh DATA_DIR PORT` (contract in `apps/README`), each in its own
process group on a fresh copy of the seed. Defaults: all apps, 3 alternating rounds, routes
`room_show,messages_page,sidebar,search,avatar,static_css,up,post_message`, concurrencies
`64,256,1024`, 8 s samples after a 2 s warmup at 4 clients, port 31530 (+1..+9 for the app).

Per app/round/route/concurrency it records loadgen's JSON (req/s, p50/p90/p99/max) plus server
CPU per request (user+sys summed over the process group from `ps -o time`, before/after),
peak RSS (group sum, sampled every 200 ms), generator CPU, and `vm.loadavg` at start and end.
Per boot: startup time (spawn to the first 200 from `/up`) and idle RSS (3 s after ready).

WebSocket fan-out (`--cable-clients N`, default 1000; 0 skips): after each HTTP round, a fresh
data copy and app start; `loadgen cable` connects N clients that subscribe as the room page does
(PresenceChannel, UnreadRoomsChannel, HeartbeatChannel and the page's
`turbo-cable-stream-source` streams from `loadgen scrape`), posts 30 paced messages for delivery
latency, then 4 closed-loop posters for `--cable-secs`. Checked like `bench/check_sample.rb`
(every client subscribed, every post delivered to every client), every acknowledged post is
audited in the database (count, body, search entry), and server CPU/RSS are snapshotted at each
loadgen phase (CPU per delivered message is taken over the saturated phase).

Output: `$CAMPFIRE_PORTS/verification/tmp/bench/native-<UTC timestamp>/` with `raw/` (one JSON
per sample), `<app>-<round>.json`, `logs/<app>-<round>.log` (app output), `metadata.json`,
`summary.json` and `summary.md` (app x route x concurrency medians; Cable table).

Differences from the Linux harness worth knowing when reading numbers:

- No CPU pinning (macOS has no `taskset`/cpusets): the app and loadgen share all cores, and
  other load on the machine shows up in the numbers; `vm.loadavg` is recorded per sample.
  `common.sh` sizes "auto" pools to `BENCH_CPUS=4`, the containers' cpuset.
- CPU from `ps` has 10 ms resolution and misses processes that exit mid-sample. RSS sums the
  group, so memory shared by forked workers is counted once per process.
- The scripts get the seed's `reference.env`; `common.sh` applies compare.rb's topology
  (`WEB_CONCURRENCY=3 JOB_CONCURRENCY=3 RAILS_MAX_THREADS=5 RAILS_LOG_LEVEL=warn`).
  `<APP>_BENCH_ENV='{"K":"V"}'` overrides per app, as in compare.rb.
- `LANG` defaults to `en_US.UTF-8` (contracts.rb fails on non-ASCII bodies under a C locale).

`apps/rails-90b3300.sh` runs the seed revision as its image does (Thruster, Puma, resque-pool,
private Redis on PORT+2, jemalloc via `DYLD_INSERT_LIBRARIES`). It is not a benchmark subject:
the verification contracts follow once-campfire HEAD, whose search orders by message id, while
90b3300 orders by `created_at`, so its `search` preflight fails ("differs from seed SQL"). Its
Cable scenario (no route contracts) passes. Benchmark Rails as `rails` (HEAD).

## Framework changes made for Campfire (2026-12-24)

Each is its own commit on the Campfire branch. Numbers: this machine, `bench/lock.sh`, fresh
seed copy per server, median of 3 interleaved rounds unless noted (load average 12-25 during
the A/B runs, so treat single cells as +-20%).

| Change | Before | After |
|---|---|---|
| `Rusp::RailsCompat`: Rails' signed cookies, signed ids, GlobalIDs/SGIDs, Turbo stream names | Rails' `session_token` cookie and avatar/stream tokens rejected | accepted both ways (vectors from MRI OpenSSL in `test/unit/rails_compat_test.rb`) |
| Assets past 512 bytes embedded with `.incbin`, copied on first use | `build/assets.rb` 35 MB; Spinel build of the app did not finish in 15 min | 204 KB; app builds in 9-16 min |
| `Rusp::DB.version` + `Rusp::PageCache` (whole responses, plain + gzip) + `Rusp::Gzip` | room page 6,170 req/s, sidebar 12,055 (64 clients, cache off) | 73,438 / 92,048 |
| `Params#values` (repeated `user_ids[]`) | a direct room with 3 people got the last one only | all of them |
| SQLite writers queue on an `flock` (DB.transaction; later a FIFO ticket lock, opt-in since `RUSP_WRITE_QUEUE=1`: on a busy machine the CRUD mix ran 4.9k req/s with it against 28.5k without) | posting 3,520 msg/s at 256 clients (without), p99 196 ms | 4,006, p99 140 ms |
| Broadcasts made by a request go out after its response | browser gate "duplicate or missing message" 2 of 5 runs | 0 of 8 |
| macOS: TZ set to the zone's POSIX rule at startup | `localtime`/`strftime` in a forked worker 220 us a call (re-reads the zone file) | 0.9 us; posting 3,096 -> 4,006 msg/s at 256 clients |
| Group commit (opt-in, `RUSP_WRITE_BATCH=1`; it was the default for a while and lost on a busy machine) | 4 workers 4,006 msg/s at 256 clients; 1 worker 3,880 | 5,951; 1 worker 5,853 (16 clients: 3,892 -> 5,794) |
| SQLite mmap/cache knobs (71b12d1) | | reverted: no gain once measured on fresh servers |

Group commit stays off by default: with it on, the browser gate failed "duplicate or missing
message" in 3 of 12 runs (the sender's tab still showed its message as pending when the other
tab had it); not explained yet.

Not fixed here (HTTP/server core, reported): worker recycling (`RUSP_RECYCLE_MB`) and the
elastic handoff stalled this app's requests for 0.5-70 s with every worker idle in `kevent`,
so `apps/rusp.sh` turns both off.
