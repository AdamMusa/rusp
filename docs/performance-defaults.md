# Performance defaults

Every setting Rusp reads that changes how fast it is or how much memory it
takes, its default, the measurement behind that default, and whether the
default is the fast choice for a typical production app (an app built by
`rusp build` and started with `RUSP_ENV=production`, as the Dockerfile
`rusp new` writes does). Audited 2026-12-25 against docs/performance-*.md,
docs/telemetry-and-dashboard.md, docs/caching.md and the git log; the
build-flag rows were measured for this audit (below).

Verdicts:

* **fast**: the recorded measurements say the default is the faster (or the
  only sensible) choice. Kept.
* **trade-off**: the default gives up a little of one metric for a larger
  gain in another (usually memory against CPU), with both measured. Kept.
* **needs measurement**: the evidence is missing, or was taken on a machine
  too busy to decide; listed for the scoreboard's quiet-machine run
  (`ruby bench/scoreboard.rb`, [benchmarks.md](benchmarks.md)).

No default was changed by this audit: none had recorded evidence that
clearly called for it. Two documentation errors were fixed: settings.md gave
`RUSP_MIN_WORKERS` a default of `1` (unset forks every worker at boot), and
thirteen settings that lib/ reads were missing from settings.md.

## Server

| Setting | Default | Evidence | Verdict |
|---|---|---|---|
| `RUSP_WORKERS` | one per core (`sysconf(_SC_NPROCESSORS_ONLN)`) | 4 workers answered 36% fewer page requests a second, 6 workers 29% fewer ([performance-memory.md](performance-memory.md#tried-and-not-kept)) | fast on a host. **Needs measurement in a Linux container**: the count ignores cgroup CPU quotas and CPU affinity (`docker --cpus`, `--cpuset-cpus`), so a container limited to 2 CPUs on a 64-core host forks 64 workers |
| `RUSP_THREADS` | `1` (one event loop per process) | threads lost every row: a third of the requests, 2-4x the p99, no memory won ([performance-memory.md](performance-memory.md#threads-instead-of-processes-not-the-default)) | fast |
| `RUSP_MIN_WORKERS` | unset: every worker forked at boot | on-demand workers failed the 5% rule against a fixed pool (page JSON p16 -30%, CRUD show -24%, CRUD index -18% in single rounds) ([performance-http.md](performance-http.md#the-default-worker-pool)) | fast (costs ~3 MB RSS per idle worker) |
| `RUSP_WORKER_IDLE_S` | `5` | applies only with `RUSP_MIN_WORKERS` set | n/a |
| `RUSP_ELASTIC` | on | 24 workers, CRUD show: elastic 79.8k req/s, p99 10.6-11.6 ms; `RUSP_ELASTIC=0` 65.7k, 9.8-31.5 ms; CRUD 64 conns 76.0k against 71.6k ([performance-http.md](performance-http.md#elastic-at-many-connections-and-many-workers)); a starved loop counts as saturated since 2026-12-26: hello's first cell at load 330-400, 37.9k -> 49.4k req/s, eight workers after ~1 s instead of 7 s or never ([performance-http.md](performance-http.md#the-first-cell-after-a-start-a-starved-loop-that-never-looked-saturated)) | fast. Campfire's cable phase dropped sockets with elastic on before WebSocket placement landed; `bench/campfire/apps/rusp.sh` still turns it off. **Needs measurement**: Campfire fan-out with elastic on (the scoreboard runs it on) |
| `RUSP_ELASTIC_ACTIVE` | `0` | pinning 24 active workers: 76.3k against 79.8k | fast |
| `RUSP_WORKER_HTTP` | `2048` | HTTP keep-alive at 50,000: 11,483 -> 12,407 req/s ([performance-http.md](performance-http.md#elastic-at-many-connections-and-many-workers)) | fast |
| `RUSP_WORKER_SPREAD` | `512` | accepts spread evenly at 2,000-8,000 connections (commit be3fade); the value itself was not swept | fast; value untuned |
| `RUSP_WORKER_SOCKETS` | `16384` | WebSocket placement (`RUSP_WS_WORKERS`) now spreads sockets at upgrade; this cap only matters past it | fast |
| `RUSP_WS_WORKERS` | `4` | echo, 64 clients: 96-98k msg/s on 4 workers against 52-84k on one, p99 2.5-2.9 ms against 4.0-17.9; fan-out to 1,000: 12-31% more instructions per delivery, and up to 29% fewer deliveries/s with 64 in flight (load 95-330) ([performance-websockets.md](performance-websockets.md#round-4-2026-12-25-measuring-batches-no-boxed-identity-two-security-fixes)) | trade-off (echo against fan-out). **Needs measurement** on a quiet machine: the open question in performance-websockets.md |
| `RUSP_RECYCLE_MB`, `RUSP_RECYCLE_IDLE_S` | `4`, `10` | an idle worker grown 4 MB is replaced by a fresh fork: memory after load back to the boot level ([performance-memory.md](performance-memory.md#2-idle-workers-hand-their-memory-back-by-being-replaced)); costs a fork after a quiet spell, never under load | trade-off (memory after load) |
| `RUSP_GC_PCT`, `RUSP_GC_HEADROOM_KB` | `25`, `2048` | locked Campfire session (load 127-194): posting peak RSS 287-564 -> 269-350 MiB, 1,508 -> 1,657 req/s, p99 778 -> 543 ms; read routes' CPU per request +7% (room page) and +17% (messages page) from more frequent collections ([performance-memory.md](performance-memory.md#peak-memory-under-load-round-4-posting)) | trade-off. **Needs measurement**: the read routes' CPU cost on a quiet machine |
| `RUSP_GC_BUSY_KB` | `0` | CRUD: 0 -> 8,521 req/s, 44.2 MB peak; 4096 -> 8,733, 85.7 MB ([performance-memory.md](performance-memory.md#results-1)); a raised floor buys 5-17% for floor x workers of memory ([performance-http.md](performance-http.md#gc-settings-crud-64-connections-3-rounds-load-45-rss-3-s-after-the-load)) | trade-off (memory) |
| `SPINEL_GC_FULL_INTERVAL` | `2` | `=8`: no gain (74.7k against 76.0k), more memory after load | fast |
| `RUSP_TEXT_RELEASE` | off | RSS only (footprint unchanged): blog master 3.2 -> 1.5 MB, workers 3.0-4.1 -> 2.2-2.8 MB; remaps the running program's own code, so off for safety, not speed | kept off (the RSS metrics lose ~1-2 MB a process for it) |
| `RUSP_KEEPALIVE_TIMEOUT_MS` | `15000` | not a throughput setting; in line with the rivals' defaults (Bun 10 s, actix 5 s) | fast |
| listen backlog | `65535` (the kernel caps it at `kern.ipc.somaxconn`) | the largest the kernel takes; 1,024-SYN bursts overflowed macOS's default 128 ([performance-http.md](performance-http.md#the-event-loop-and-sqlite-tail-latency-under-the-crud-mix)) | fast |
| `RUSP_MAX_CONNECTIONS` | `100000` per loop | a limit, not a cost | fast |
| `RUSP_HEADER_TIMEOUT_MS`, `RUSP_HEADER_TOTAL_MS`, `RUSP_WRITE_TIMEOUT_MS`, body/header/param limits | see settings.md | security limits checked in the once-a-second sweep or at parse time; no per-request cost measured | fast |
| `RUSP_PAGE_CACHE_MB` | `16` | cut from 64 in the peak-memory round (with entries of an old database version dropped when a newer one is stored) ([performance-memory.md](performance-memory.md#changes-1)); the hit rate at 16 MB was not measured | trade-off (memory); only apps that `cache_page` use it |
| `RUSP_CACHE_MB` (memory store) | `32` per worker, the memory store | the memory store is several times cheaper per hit than the SQLite store ([caching.md](caching.md)); the generation table is mapped only for apps that cache | fast |
| `RUSP_WS_BACKLOG_KB` | `4096` | bounds a slow consumer (a 200-subscriber probe: 1,505 -> 27 MB) and never triggered in the 1,000-client fan-out; fan-out rose 83 -> 149 msgs/s in the same round ([performance-memory.md](performance-memory.md#results-1)) | fast |
| `RUSP_CABLE_PING_MS` | `3000` | Action Cable's heartbeat: about 10% of the 10,000-client echo's instructions and the connect-storm stalls at 100k ([performance-scale.md](performance-scale.md#still-open)); the stock client drops a connection after 6 s without it | kept for correctness, not speed |
| `RUSP_WS_IDLE_TIMEOUT_MS` | `60000` | security (a silent socket is pinged, then closed); runs in the once-a-second sweep, off the message path | fast |
| `RUSP_SECURITY_HEADERS` | on | security; a few hundred bytes per response, never measured alone | kept (security) |
| `RUSP_LOG` | off outside development | request logging is on only when `RUSP_ENV=development` or `RUSP_LOG=1`; a release binary run without `RUSP_ENV` logs nothing | fast |
| `RUSP_TELEMETRY` | off in production (unless `config/initializers/telemetry.rb` says `enabled true`) | off: one predicted branch per hook, within noise of a build without telemetry; on: within noise unpipelined, +0.1-0.2 µs per request pipelined (+5-14% of a 1.6-2.6 µs request) ([telemetry-and-dashboard.md](telemetry-and-dashboard.md#overhead)) | fast |
| gzip | level 6, page cache entries only | compressed once when a page is cached (CRC of later hits from precomputed pieces, commit d64fa14); no response is compressed per request | fast |
| `RUSP_TLS12_REQUIRE_EMS`, `RUSP_BCRYPT_COST` (12) | | security; bcrypt's cost is per login, not per request | n/a |

## Database

| Setting | Default | Evidence | Verdict |
|---|---|---|---|
| SQLite journal | WAL | every server in the benchmarks uses it | fast |
| `synchronous` | `NORMAL` (`SQLITE_DEFAULT_WAL_SYNCHRONOUS=1`) | WAL's safe-against-crash setting; `FULL` fsyncs every commit | fast |
| `cache_size` | SQLite's default (2 MB per connection) | `-256`: -3.4 MB footprint, +6% CPU; `-512`: no gain in the posting peak ([performance-memory.md](performance-memory.md#tried-and-not-kept)) | fast |
| `mmap_size` | `0` (and compiled out: `SQLITE_MAX_MMAP_SIZE=0`) | 256 MB: CRUD mix more CPU (92.8/86.7 against 76.7/54.1 µs), footprint unchanged; 8 MB: -3 MB, +5% CPU ([performance-memory.md](performance-memory.md#tried-and-not-kept), [performance-data.md](performance-data.md#third-round-2026-12-24-static-query-shapes-checkpoints-lone-writes)) | fast |
| `temp_store` | file, `MEMORY` with group commit | a 64-post batch: 91 -> 32 µs per post with `MEMORY` (only batches use savepoints) | fast |
| busy handler | 5 s, sleeps of 20 µs doubling to 1 ms | the finer wait: CRUD 64 conns 30.8k -> 43.1k req/s, p99 9.8 -> 4.2 ms ([performance-http.md](performance-http.md#the-event-loop-and-sqlite-tail-latency-under-the-crud-mix)); spinning first: 21.5k against 29.1k | fast |
| `RUSP_DB_CHECKPOINT_MS` | `200` (the master checkpoints; workers keep `wal_autocheckpoint = 10000`) | CRUD mix 29.1k -> 32.2k req/s (+10.6%) ([performance-data.md](performance-data.md#third-round-2026-12-24-static-query-shapes-checkpoints-lone-writes)) | fast |
| SQLite build | `-O2`, single-threaded, no memory statistics | `-Os`: 0.31 MB smaller, +3-5% CPU per page request ([performance-memory.md](performance-memory.md#tried-and-not-kept)) | fast |
| `RUSP_WRITE_BATCH` (group commit) | off | quiet machine: Campfire posting 4.0k -> 5.9k msg/s with it on; busy machine (load 159-172): 685 against 1,235 msg/s at 64 clients, p99 787 against 338 ms ([performance-data.md](performance-data.md#fourth-round-2026-12-24-rows-in-one-c-call-write-parking)) | **needs measurement** (the quiet-machine A/B that the commit asked for) |
| `RUSP_WRITE_QUEUE` (writers' ticket lock) | off | load 160-200: CRUD mix 4.9k req/s with the queue against 28.7k without ([performance-data.md](performance-data.md#fourth-round-2026-12-24-rows-in-one-c-call-write-parking)) | off is fast on a busy machine; **needs measurement** on a quiet one |
| `RUSP_PARK_WRITES` (SQLite write parking) | on | the loop-side prototype: CRUD 64 conns 55.3k req/s, p99 7.6 ms, against 53.5k / 9.9 ms; 1,024 conns p99 58 against 104 ms; the shipped version (timer list) was not measured separately | fast on the prototype's numbers; **needs measurement** of the shipped version |
| `RUSP_DB_PARK` | where the database is: off on this machine (PostgreSQL: p99 18.8 against parking's 79-92 ms at the same rate, ahead of Go's 26.9), on for a remote one (through a 1 ms proxy: 10.7k req/s, p99 21 ms, p99.9 29-39 ms against blocking's 3.0k and Go's 3.1-3.4k, 53-72 and 112 ms) (performance-http.md, Part 9) | PostgreSQL: +5-14% at 64 connections, 1.6-2.3x Go and Rust; MySQL: ~20 µs more CPU per request, 5.9k against master's 10.4k ([performance-data.md](performance-data.md#parked-requests-and-pipelined-queries-2026-12-25)) | fast. MySQL **needs measurement** since the socket stays in the poller between queries (two kevents fewer per query, unmeasured) |
| `RUSP_DB_WORKERS_PER_CORE` | 1 with the database on this machine; up to 3, grown by the elastic controller only while it pays, with a remote one (PostgreSQL, MySQL) | on this machine the backends need the same cores: 24 workers on 8 cores had 2.5 times the p99.9 of 8 for 15% more requests; a remote database's round trips are what more workers overlap ([performance-http.md](performance-http.md), Part 9) | local swept (8/16/24); remote grown per step (+10% rate, p99 no worse) |
| `RUSP_DB_POOL` | `1` | MySQL, 8 workers x 3 connections: 12.5k against 4.7k for 24 x 1 at c=64 HTML in one run, even in the others | needs measurement (for MySQL with parking on) |
| `RUSP_PG_PIPELINE`, `RUSP_MYSQL_PIPELINE` | `32`, `8` | caps, not swept | fast; values untuned |

## What `rusp new` generates

`config/app.rb` (no performance setting), `config/initializers/telemetry.rb` with every
line commented (telemetry off in production), and a Dockerfile whose
runtime stage sets `RUSP_ENV=production HOST=0.0.0.0 PORT=3000` and nothing
else: every setting above stays at its default. Nothing for the user to set.

## What `rusp build` compiles

| Flag | Default | Evidence | Verdict |
|---|---|---|---|
| optimization | Spinel's `-O2` | hello, `/json` 16 pipelined, `/users/42` 64 clients, `/` 16 pipelined, one worker, 5 interleaved rounds, instructions per request (load 300-380): `-O3` 9,790 / 51,800 / 8,630 against `-O2` 9,915 / 51,672 / 8,662 (within ±1.3%), cycles per request equal or higher (35,266 against 32,648 on `/users/42`), binary +2.4% | fast |
| target CPU | the compiler's default (`arm64-apple-macos`: Apple M1 and later) | `-mcpu=native` on the M2: 9,936 / 51,809 / 8,625 instructions, cycles within noise | fast; `-march=native` would also make a Docker image unportable |
| one unit or split | `rusp build` compiles one part per core (`--jobs=<cores>`; `RUSP_BUILD_JOBS` overrides) | `--jobs=1` (one unit, cross-unit inlining): 9,731 / 51,386 / 8,459 instructions against 9,899 / 51,533 / 8,606 (-0.3 to -1.7%), cycles within noise; binary 2.81 -> 2.76 MB; C compile 40 s -> 75 s. `-flto` on the split did not link. Until 0.1.0.alpha6 a database app never split at all: the coroutine switch and the asset blobs were top-level `asm` blocks that define symbols, which Spinel's split declines (it falls back to one unit without a word); under clang both are now functions | fast (split by default); **needs measurement** on page, CRUD and Campfire, where more of the time is in generated code |
| dead code | `-ffunction-sections -fdata-sections -Wl,-dead_strip`, symbols stripped, only `main` exported (macOS) | export trie: 1,516 symbols, ~100 KB of hello ([performance-memory.md](performance-memory.md#6-binary-size-what-an-app-does-not-use-is-not-linked-footprint-round-2)) | fast |
| unused features | `-D RUSP_WEBSOCKETS=false` without a `cable` route, `-D RUSP_SEARCH=false` without a searchable model; mailer, jobs, FTS5 only when used | ~270 KB of hello's binary; ~95 KB of the page app | fast |
| alignment | `-falign-functions=64 -falign-loops=64` (Spinel) | Spinel's own measurement: optcarrot +4.7%, Campfire req/s unchanged | fast |
| incremental | release builds whole-program (`--incremental` only for `rusp server`, `rusp test`, `rusp runner`) | | fast |

The build-flag measurements used `bench/bin/pidstat` (instructions and
cycles retired by the server process, kernel included) under the benchmark
lock: instruction counts barely move with the machine's load, cycles do.

## For the quiet-machine run

The scoreboard's full run settles these, in order of what they could move:

1. `RUSP_WRITE_BATCH` (group commit), Campfire posting and the CRUD mix.
2. `RUSP_WS_WORKERS` (echo against fan-out), WebSocket cells.
3. Elastic workers in Campfire's cable phase (the scoreboard runs Campfire
   with elastic on, as shipped).
4. `RUSP_GC_PCT`'s CPU cost on read routes.
5. `RUSP_WRITE_QUEUE`, `RUSP_PARK_WRITES` as shipped, MySQL parking.
6. One unit against the split on page, CRUD and Campfire.
7. The worker count in a CPU-limited Linux container.
