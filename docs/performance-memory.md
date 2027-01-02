# Memory

Where a Rusp server's memory goes, what was changed, and what is left.
Measured on an Apple M2 (8 cores, 24 GB, macOS 27) through
`bench/lock.sh`, on a machine other agents were compiling and benchmarking
on at the same time (load average 25–90, memory pressure high enough that
the kernel compressed idle pages). Two numbers are reported throughout:

* **RSS**, summed over every process of the server (`ps`). It counts every
  page a process has resident, including pages it shares: the binary's
  text, the dyld shared cache, and the pages a forked worker still shares
  copy-on-write with the master. Summed over nine processes it counts each
  shared page nine times. Under memory pressure it also *drops* when the
  kernel compresses pages, so it moves with the rest of the machine.
* **Footprint** (`phys_footprint`): the dirty and compressed memory the
  kernel charges each process for, what Activity Monitor and jetsam use.
  No clean text, no shared cache, compressed pages included.

`ruby bench/mem.rb PID [-v]` prints both for a server's process tree (and,
with `-v`, footprint's categories); the four harnesses (`bench/run.rb`,
`bench/page_run.rb`, `bench/crud_run.rb`, `bench/ws_run.rb`) now report
footprint beside RSS.

## Attribution

Default configuration: a master process plus one single-threaded worker per
core (8), and for the CRUD app a job runner (10 processes).

### Idle

| App | RSS | Footprint | Master RSS / fp | Each worker RSS / fp | One process alone (`RUSP_WORKERS=0`) |
|---|--:|--:|--:|--:|--:|
| Hello (`examples/hello`) | 28.4 MB | 17.9 MB | 4.7 / 2.7 | 3.0 / 1.9 | 4.6 / 2.7 |
| Page (`examples/page`) | 32.8 MB | 18.6 MB | 6.5 / 3.0 | 3.3 / 1.9 | 6.5 / 3.0 |
| CRUD (`bench/crud-rusp`) | 38.9 MB | 21.1 MB | 6.8 / 3.0 | 3.6 / 2.0 | 8.7 / 3.7 |
| WebSockets (`examples/wsbench`) | 25.7 MB | 17.3 MB | 4.4 / 2.7 | 2.7 / 1.8 | 4.4 / 2.7 |

For scale, as single processes: the C page server 4.1 MB RSS / 3.3 MB
footprint, the Rust one 2.3 / 1.5 (before its first request opens the
database), the C hello server 1.7 / 1.2.

An idle worker's 1.8 MB of dirty memory (vmmap) is almost all fixed
per-process cost: the allocator's metadata (0.46 MB; macOS's xzone malloc
sets it up per process), page tables (0.29 MB), the binary's and the
system libraries' writable data (0.32 + 0.24 MB), Spinel's object slab
(0.22 MB, plus 0.14 MB compressed), small malloc blocks (0.18 MB). The
slab is not preallocated: Spinel reserves 16 GB of address space and
touches 16 KB chunks only as it carves them (`SPINEL_GC_SLAB_MB` exists
only on wasm). So the idle total is **processes x ~2 MB footprint / ~3 MB
RSS**: 8 workers make it ~8x the cost of one process. The text of the
binary is shared (clean), which is why RSS exceeds footprint by ~1.5 MB
per process.

### Under load

| App | RSS | Footprint | Each worker RSS / fp |
|---|--:|--:|--:|
| Hello, after `/users/42` x16 pipelined | 50.0 MB | 37.4 MB | 5.7 / 4.3 |
| Page, after `/rooms/1` and `.json`, x1 and x16 | 200.3 MB | 168.7 MB | 24.5 / 20.7 |
| CRUD, after `crudload` | 140.1 MB | 90.3 MB | 14.8 / 9.7 |
| WebSockets, 5,000 idle sockets | 45.5 MB | 36.1 MB | 5.2 / 4.2 |

The collector's own heap is small in every case: `SPINEL_GC_STATS=1`
reports ~0.7–1.0 MB live per worker and a trigger of 1.3–1.9 MB. What
grows is around it:

* **Promoted garbage (the largest item).** Spinel's collector is
  generational: minor cycles, a full one every 8th (adaptive between 1 and
  128), and the old generation may grow 4 MB past what the last full found
  live before a full is forced (`SP_GC_OLD_GROWTH_SLACK`). Objects a minor
  cycle finds in flight are promoted, and a request's in-flight objects
  include its 20–50 KB page buffer: the page workers carried 3–5x their
  live heap as dead old objects. Pinning a full collection to every second
  cycle cut the page app's RSS after load from 270–290 MB to 133–145 MB in
  the same runs.
* **Malloc'd buffers.** Strings past 2 KB are malloc'd. A malloc histogram
  of a page worker (a `DYLD_INSERT_LIBRARIES` interposer counting live bytes
  per size class) peaked at 28.6 MB: 13.6 MB in 256–512 KB blocks (the
  connection's output buffer growing 32→64→128→256→512 KB while 16
  pipelined 22.5 KB responses are appended before one write), 5.7 + 2.9 MB
  in the 64–256 KB steps of the same chain, 4.6 MB in 32–64 KB blocks (the
  view's output buffer: `rusp_reserve` asks for the page's size and
  Spinel's growth doubles it, so every request mallocs ~48 KB). macOS 27's
  allocator keeps what was freed: a worker's malloc zone showed 2.9 MB
  allocated in 142 MB of regions, 98% "empty" but still charged
  (`malloc_zone_pressure_relief` returns 0; `rusp_malloc_release` is a
  no-op there).
* **Slab reserve and fragmentation.** At the end of a full cycle the slab
  hands fully free 16 KB chunks back (`MADV_FREE_REUSABLE`), keeping per
  size class as many as the class took during the cycle (at least 4, so up
  to 1.7 MB a worker). A chunk with one live object stays. After a hello
  burst the idle collection walked 2,418 chunks and handed back none.
* **SQLite.** Each worker's connection has SQLite's default page cache
  (`cache_size = -2000`, up to 2 MB). The page database is 1.5 MB, the CRUD
  one 3.8 MB; the CRUD workers' 4–16 KB malloc blocks (page cache entries)
  peaked near 1 MB each. `mmap_size` is 0 (off).
* **Worker multiplication.** Every item above is per process; the load
  spreads over 8 workers, so 8 high-water marks are kept.
* **Per-socket state (WebSockets).** 5,000 idle sockets cost ~19 MB of
  footprint over 8 workers, ~3.9 KB a socket (Connection, channel
  subscription, identifier tables); output buffers are shared while idle.

## Changes

### 1. A full collection every second cycle (`SPINEL_GC_FULL_INTERVAL=2`)

Rusp's binaries set it from a C constructor that runs before Spinel reads
its settings (`lib/rusp/server/memory.rb`), only when the environment
does not name a value.

The pin costs a full mark every other cycle instead of every 8th; a
worker's live heap is ~1 MB, so that is cheap. Interleaved A/B (both
servers up, alternating 3 s cells, CPU of the whole process group):

| Workload | RSS after load | Footprint after load | CPU µs/req |
|---|--:|--:|--:|
| Page `/rooms/1` x16 | 270–290 → 133–145 MB | 260–320 → 150–186 MB | 88.8 → 91.6 (12 rounds, two builds); 90.5 → 91.3 (one binary, env only); 92.2 → 92.0 (order swapped) |
| Page `/rooms/1` x1 | 97 → 85 MB | | 108.2 → 110.0 |
| Page `.json` x1 | 104 → 86 MB | | 113.9 → 114.1 |
| CRUD mix | 138 → 102 MB | 98 → 65 MB | 79.2 → 78.2 |
| Hello `/users/42` x16 | 47 → 40 MB | 41 → 34 MB | 2.3 → 2.3 |
| WebSockets, 5,000 sockets | 44 → 43 MB | 36.1 → 34.9 MB | |

The page workload's CPU moved by +0.9% where only the setting differed
(same binary) and by -0.2% to +3% between builds, inside this machine's
run-to-run spread; CRUD and hello did not move. Cheaper variants were
measured and were no cheaper: every 3rd cycle (+1.8%, 172 MB), every 2nd
with a 1–2 MB young budget (+2.1–2.3%, 163–178 MB).

An app that keeps a large live heap per worker (an in-memory cache of
hundreds of MB) should set `SPINEL_GC_FULL_INTERVAL=8` to get the adaptive
cadence back: a full mark is proportional to the live heap.

### 2. Idle workers hand their memory back by being replaced

`Config#recycle_mb` (`RUSP_RECYCLE_MB`, default 4; `0` = off) and
`RUSP_RECYCLE_IDLE_S` (default 10). A supervised single-loop worker that
has answered nothing for the idle period, holds no connection at all, and
whose footprint is that many MB above what it had in the second it first
served (not right after the fork: the master's pages it copies as it first
runs the code, which a fresh fork copies again, are not growth) stops accepting and exits with status 75; the supervisor forks its
replacement from the booted master at once, without the crash backoff.
Workers are staggered by slot (worker *i* waits 10 + *i* s), so an idle
server never has more than one being replaced. A worker with a WebSocket
or a keep-alive connection open is never replaced (keep-alive connections
close after `RUSP_KEEPALIVE_TIMEOUT_MS` first).

This is the only release that works on macOS 27: the allocator hands
nothing back (`malloc_zone_pressure_relief` answers 0 even in plain C), and
after a burst the slab's full-cycle release found every chunk pinned by a
live object. A fresh fork starts from the master's pages, shared
copy-on-write.

Memory every 2 s after the load stopped (8 workers):

| | After load | +9 s | +12 s | +17 s | +37 s | Idle before load |
|---|--:|--:|--:|--:|--:|--:|
| Page, before (RSS / fp) | 129.1 / 86.5 | 109.6 / 86.5 | 103.9 / 86.5 | 53.6 / 86.5 | 53.7 / 86.5 | 33.3 / 18.2 |
| Page, recycling | 136.2 / 93.7 | 123.0 / 85.4 | 96.3 / 64.1 | 33.9 / 18.7 | 28.9 / 19.1 | 33.5 / 18.5 |
| CRUD, recycling | 107.4 / 65.2 | 95.4 / 58.2 | 81.4 / 49.3 | 35.8 / 21.7 | 36.2 / 23.3 | 38.6 / 21.1 |

(Without recycling RSS falls too, but only because the kernel compressed
the idle pages under the machine's memory pressure: the footprint, which
counts compressed pages, never moved.) The request path is unchanged:
hello x16 2.0 → 2.0 µs/req, page x16 90.1 → 90.6.

### 3. On-demand workers: an idle server is the master and one worker (opt-in: `RUSP_MIN_WORKERS`)

The elastic controller (`lib/rusp/server/elastic.rb`) already sends new
connections to as few workers as the load needs; the others sat idle at
~3 MB of RSS each. Now they do not exist until the load needs them
(`Supervisor#on_demand_tick`, `EventLoop#retire_check`):

* With `RUSP_MIN_WORKERS` set (since round 4 of the HTTP work this is
  opt-in: unset, every worker is forked at boot, see
  docs/performance-http.md Part 6) the supervisor forks that many at boot. Every 50 ms it reads the
  elastic board and forks more: twice as many as run when every
  accepting worker is saturated and none is spare for the controller to
  add; one when no worker can accept (all stuck in a long request, or
  full of WebSockets); one spare when an accepting worker is past 60% of
  a core and none is spare, so that the controller's next step gets a
  worker that has finished starting rather than one forking during the
  probe. Slots fill lowest first, which is the order the controller
  activates them in.
* A worker past the first `RUSP_MIN_WORKERS` that has held no connection
  and answered nothing for `RUSP_WORKER_IDLE_S` (default 5) seconds, while
  no accepting worker is busy, stops itself: the check runs in its event
  loop between events, so no connection can be accepted meanwhile. It
  leaves the board at once (the others take over) and exits with status
  76, which the supervisor does not restart.
* `RUSP_MIN_WORKERS=0` lets the last worker stop too: the master then
  waits on the listener and forks worker 0 when a connection arrives (it
  waits in the listen queue for the ~1-3 ms that takes).
* Connections another worker passed to one that stopped before reading
  them wait in its inbox (the master holds both ends); the supervisor forks
  that slot again when it sees one there.
* Without `RUSP_MIN_WORKERS`, `RUSP_WORKERS=N` (default: one per core)
  keeps N workers running; so does `RUSP_ELASTIC=0` or
  `RUSP_ELASTIC_ACTIVE` (every worker, or a pinned number, accepts).

Hello, `/users/42` x16 for 3 s: 1 -> 2 -> 4 -> 8 workers within ~1 s of
the load starting; 5-6 s after it stopped, the master and one worker.

### 4. A smaller boot heap and no database child for apps without one

`Response::LENGTHS`, a table of the 4,096 Content-Length strings below
4,096, was ~400 KB of every process's heap (4,096 Strings and their
buffers): boot allocated 267 KB of string buffers, now 27 KB. Content-Length
below 10,000 is now written from two tables of 100 strings ("0".."99" and
"00".."99"), still without an allocation. The hello master went from
4.9 to 3.0 MB RSS (2.7 -> 2.2 MB footprint), a worker from 4.2 to 3.2 MB
(2.6 -> 2.2).

`Rusp.run` forked a child to set up the database, and waited for it,
before opening the socket even when the app has no database
(`Rusp.database?`): hello's spawn-to-listen fell by ~1 ms.

### 5. Apps without WebSockets are built without the WebSocket paths

`rusp build` asks Spinel for the files the program loads
(`spinel main.rb --dump-load-graph`, ~65 ms) and looks in them for a
routes-DSL `cable "/path"`: the app's own, or a framework part's (the
dashboard registers one). With none, it compiles with
`-D RUSP_WEBSOCKETS=false`, and the event loop's seven WebSocket branches
(`RUSP_WEBSOCKETS && ...` in `lib/rusp/server/server.rb`) fold away with
everything only they reach: hello 2,724,744 -> 2,343,416 bytes (-14%;
Rust actix-web's is 2,709,744). Such a binary refuses to boot if its
routes register `cable` after all (`Rusp.run`); `RUSP_WEBSOCKETS=1 rusp
build` keeps the paths regardless.

### 6. Binary size: what an app does not use is not linked (footprint round 2)

Measured on master d1bef61 (after the full-stack round): hello 2,426,712
bytes, page 8,668,696, CRUD 8,684,856. A link map of the page app
(`cc ... -Wl,-map`, the generated C compiled by hand) put its 6.9 MB of
code at: 4.66 MB the program (record layer 1.9 MB, of which migrations
0.55 MB; a TLS client with X.509 and X25519 0.25 MB; jobs 0.1 MB; the
mailer and SMTP 0.05 MB), 1.11 MB SQLite (FTS5 0.2 MB of it), 0.39 MB
Spinel's polymorphic cold paths, the rest the runtime. The page app is
read-only and sends no mail; the TLS client was there for the mailer's
STARTTLS.

* `rusp build` requires `rusp/jobs` only when the app has jobs, a
  schedule, a mailer, or mentions one (`perform_later`, `deliver_later`,
  `ApplicationJob`, ...), and `rusp/mailer` (and with it `net/tls`,
  `x509`, X25519) only with `app/mailers`, `app/mailboxes` or a mention of
  a mailer; a service or the dashboard keeps both, and so do test and
  runner builds. `RUSP_JOBS=1` / `RUSP_MAILER=1` force them in.
* SQLite is linked from `build/sqlite/nofts/` (built without FTS5) when no
  file the program loads, nor anything under `db/`, names `searchable` or
  `fts5`; `RUSP_FTS5=1` forces it.
* On macOS only `main` is exported (`-Wl,-exported_symbol,_main`): every
  global function was in the export trie and, exported, a root that
  dead-stripping keeps. Nothing looks its own symbols up by name; Ruby
  backtraces are unchanged. `RUSP_EXPORT_ALL=1` restores it.

| Binary (bytes) | d1bef61 | after | Rust | C | Go |
|---|--:|--:|--:|--:|--:|
| hello | 2,426,712 | **2,343,560** | 2,709,744 | 53 K | 7.9 MB / 7.6 MB |
| page | 8,668,696 | **7,257,416** (-16%) | 860 K | 40 K | 11.1 MB |
| CRUD | 8,684,856 | **7,273,880** (-16%) | 940 K | 50 K | 11.5 MB |

The Rust and C page and CRUD servers link the system SQLite dynamically
(`/usr/lib/libsqlite3.dylib`), so its 0.9 MB is not in their files; Rusp
links its own (vendored, one version and one set of options everywhere).
What is left in the page app's 7.26 MB, and what it would take:

* 0.9 MB SQLite. Linking the system library would match what Rust and C
  measure, but the master now opens the database to checkpoint the WAL,
  and the system SQLite's os_signpost logging is not fork-safe (see
  `Rusp.run`); `-Os` for SQLite alone is 0.3 MB smaller (A/B below).
* 0.55 MB migrations. Seven of the SQLite migration helpers (drop_column,
  add_foreign_key, change_column_null, ...) call `Migration.rebuild_table`
  with a block, and Spinel compiles a method that yields into each caller:
  each carries a ~35 KB copy of the table rebuild (~250 KB in all). Passing
  the block as a Proc, or a mode argument instead of a block, would make it
  one function (record layer; proposed, not done).
* 0.3 MB Spinel polymorphic dispatch (one dispatcher of 40-110 KB per hot
  method name), 0.46 MB generated procs and helpers, 0.72 MB the record
  machinery the three models use.

### 7. Idle footprint, startup and memory after load on d1bef61 (footprint round 2)

**The per-process floor.** An empty C program that has called malloc once
and sleeps is charged 1,568 KB of footprint on this macOS (allocator
metadata 368 KB, page tables 256 KB, system libraries' data ~230 KB, the
rest small); an empty Spinel program 1,760 KB. A Rusp hello process is
2.0-2.1 MB, a page or CRUD process 2.2-2.5 MB: Rusp's own share is 0.3-0.8 MB
(its heap, ~0.5 MB of slab pages for ~0.2 MB of live objects, and the
writable data of a larger binary). Rust's hello server is one process at
2.7 MB. Two processes cannot be below 2 x 1.76 = 3.5 MB, so the idle row is
not reachable while an idle server keeps a master and a worker; with
`RUSP_MIN_WORKERS=0` (section 3) an idle server is the master alone after
`RUSP_WORKER_IDLE_S`, 2.0-2.3 MB, below Rust, at the price of a fork
(~1-2 ms) on the first request after a quiet spell. The default (one
worker kept) belongs to the worker policy and was left alone.

Idle (master + worker 0 after one request; footprint MB, `footprint`):

| | d1bef61 | this round | Rust | C | Go |
|---|--:|--:|--:|--:|--:|
| hello | 2.0 + 2.1 = 4.2 | 2.1 + 2.1 = 4.2 | 2.7 | 1.5 | 3.6-4.5 |
| page | 2.4 + 2.4 = 4.9 | 2.3 + 2.2 = 4.5 | 2.6 | 3.7 | 4.1 |
| CRUD | 2.8 + 2.5 = 5.3 | 2.5 + 2.3 = 4.8 | 1.5 | 3.8 | 3.8 |

(The page and CRUD processes shrank with what section 6 no longer
links: the job and mail classes' constants and tables were part of every
process's heap: 704 -> 544 KB of slab in a page worker.)

**Startup**, traced (`$stderr` marks with the monotonic clock, median of 6
starts, from spawn; an empty C program reaches its first line at 3.95 ms
in the same harness, an empty Spinel program at 3.92):

| hello, d1bef61 | ms |
|---|--:|
| exec, dyld, Spinel runtime init -> first line of lib/rusp.rb | 5.22 (+1.30 over an empty program) |
| top-level code of every file (constants, tables) | +0.48 |
| `APP.boot!` | +0.08 |
| `check_secret` (a random secret, its warning: the first log line) | +0.74 |
| listen, hub and board | +0.09 |
| fork of worker 0 | +0.74 |
| worker 0 setup to its event loop | +0.51 |
| accept to response | +0.24 |
| **first response** | **8.21** |

After this round (same trace, same session): hello's first response
came 1.93 ms after the program's first line instead of 2.99, the page
app's 2.54 ms instead of 4.20, CRUD's 5.41 ms either way. Spawn to first
response with the C probe (posix_spawn, 0.2 ms poll, median of 7, the
second of two passes; load average 17-20):

| ms | Rusp d1bef61 | Rusp now | Rust | C | Go |
|---|--:|--:|--:|--:|--:|
| hello | 4.36 | 4.30 | 3.29 | 3.04 | 5.77 (fasthttp) |
| page | 6.57 | **4.83** | 3.22 | 5.14 | 6.57 |
| CRUD | 7.83 | 7.12 | 3.42 | 5.87 | 7.70 |

Rusp now starts faster than Go everywhere and than C on the page app;
Rust stays ahead by ~1-1.6 ms (3.7 ms on CRUD, whose database-setup child
is 2.5 ms of the path: fork, open, migration check).

The page app (read-only) and CRUD add their database step: CRUD's
database-setup child (fork, open, migration check) took 2.2 ms before
the socket opened; the page app's child is no longer forked (a read-only
database has nothing to set up). The secret's warning and the listening
line are now logged after the first worker is forked. The +1.3 ms before
the program's first line grows with the program (it is ~0 for an empty
one) and is Spinel's (`sp_tu_init` and the runtime setup before the main
body); it is listed with the proposals below.

**Memory after load** (`afterload.rb`: the page harness's four cells, or
crudload for 5 s, then RSS / footprint at once, and 15 s later; MB):

| | right after load | 15 s later | Rust (page_results / crud_results) |
|---|--:|--:|--:|
| page, d1bef61 | 89.9 / 50.6 (9 processes) | 10.3 / 5.3 | 5.9 footprint |
| page, this round | 95.2 / 55.3 (9) | 9.8 / **4.9** | |
| CRUD c=64, d1bef61 | 79.2 / 40.9 (8) | 12.8 / 6.0 | 6.6 |
| CRUD c=64, this round | 66.9 / 34.7 (9) | 11.5 / **5.6** | |
| CRUD c=1024, d1bef61 | 82.7 / 39.7 (8) | 12.6 / 6.0 | 27.4 |
| CRUD c=1024, this round | 73.1 / 40.8 (9) | 11.2 / **5.8** | |

(The published 119.6 MB for the page app predates on-demand workers.)
Fifteen seconds after a load the server is back to the master and a
recycled worker 0, below Rust on every app. Right after it, every worker
the load needed is alive: a busy page worker is ~7 MB (2.2 MB floor, slab
grown from 0.5 to ~1.5 MB -- SPINEL_GC_STATS: 0.4 MB live, a 0.8-0.9 MB
trigger --, ~4 MB of small malloc blocks: SQLite's page cache, which holds
most of the 1.5 MB page database, and the response and view buffers
macOS's allocator keeps). Eight such workers are above a one-process
server's 6 MB whatever each one keeps: 8 x the 2.2 MB floor alone is
17.6 MB.

### 8. After the Rusp rename: one table rebuild, and no setup child (footprint round 2)

Master grew between d1bef61 and the rename (integrations, TLS 1.2, more
record features): the page app built from the merged tree was 7,373,800
bytes before the two changes below.

* `Migration.rebuild_table` is now two plain methods (`rebuild_specs`,
  `rebuild_with`) around a three-line method that yields between them.
  Spinel compiles a yielding method into each caller, so the seven
  migration helpers that rebuild a table each carried the whole rebuild.
  Page app 7,373,800 -> **7,142,520** bytes (-231 KB); CRUD 7,142,552.
  Behaviour unchanged (record layer: flagged for its owner).
* With on-demand workers (the default) and no job queue, the database setup
  (migrations, indexes) runs in worker 0 before its event loop starts,
  instead of in a child the master forks and waits for before it opens the
  socket. No other worker starts until worker 0 serves, since on-demand
  growth reads the elastic board that worker 0 joins. With a fixed pool
  (`RUSP_WORKERS`, `RUSP_MIN_WORKERS` > 1), a job queue (the runner decision
  needs the child's answer) or a `db:` command, the child still runs. If the
  setup fails, worker 0 exits with status 78, and the supervisor stops and
  exits with 1, as before.
* Release builds only get `-Wl,-exported_symbol,_main`.

Startup after both changes, traced the same way as section 7 (median of 6
starts; the machine was loaded, with other agents' jobs and a test suite
running, so an empty program's first line came at 3.8-4.1 ms):

| first line of lib/rusp.rb -> first response, ms | section 7 | now |
|---|--:|--:|
| hello | 1.93 | 1.47 |
| page | 2.54 | 4.68 (fork 2.3 ms in this run; not re-measured) |
| CRUD | 5.41 | **3.17** (no setup child: listen to fork 0.9 ms, against ~2.5 ms for the child) |

The interleaved spawn-to-response probe against Rust, C and Go (`sp2.sh`)
and the first request after an idle spell with `RUSP_MIN_WORKERS=0`
(`firstreq.rb`) were queued behind other jobs and did not run in this round.

### 9. Round 3: SQLite without unused APIs; no search-index setup without a searchable model

* `vendor/sqlite/build.sh` adds `SQLITE_OMIT_AUTHORIZATION`, `_COMPLETE`,
  `_GET_TABLE`, `_TRACE`, `_UTF16`, `_DESERIALIZE`, `_TCL_VARIABLE`,
  `SQLITE_UNTESTABLE` and `SQLITE_MAX_MMAP_SIZE=0`, plus `_INCRBLOB` in
  the archive without FTS5 (FTS5 itself uses the blob API). None of them
  changes the SQL grammar (the grammar-changing `OMIT_*` options need
  SQLite's canonical sources, not the amalgamation), and Rusp calls none of
  those APIs. UTF-16 databases can no longer be opened; Rusp creates UTF-8
  ones. Page app 7,126,056 -> 7,109,480 bytes (-16.6 KB).
* `RUSP_SEARCH`: when no app file declares a searchable model (the same
  test that picks SQLite without FTS5), `rusp build` passes
  `-D RUSP_SEARCH=false`. `Record.ensure_search_indexes!` and
  `ensure_search_ready` then return at once, and the per-model index
  setup is not compiled. Page 7,109,480 -> **7,026,904** (-82.6 KB); CRUD
  7,142,584 -> **7,043,336**.

What is left in the page app's text (5.8 MB, from a link map):
* SQLite: 0.9 MB.
* Spinel's runtime cold paths: ~0.6 MB.
* The app and Rusp: 3.8 MB. Of that:
  * the record layer: ~1.4 MB, of which ~60 KB per model class are
    per-subclass copies of class methods (`load_rows_with` and the like);
  * migrations, the table builder and the `db:` commands: ~250 KB.
    Every app binary carries them because `bin/<app> db:migrate` (and
    rollback, seed, schema dump) is a command of the app itself;
  * polymorphic dispatchers: 223 KB.

Moving the `db:` commands into a separate tasks binary would take
~250 KB out of every server binary; that is a feature decision, proposed
rather than done.

**Measured in round 3 under bench/lock.sh, on a heavily loaded machine.**
The load average was 165-245 while the lock was held, because builds and
suites run outside the lock. Absolute times are inflated; the
comparisons were interleaved in one run.

Spawn to first response (ms, median of 7 starts, two passes, master 8d470b0):

| | Rusp | Rust | C | Go |
|---|--:|--:|--:|--:|
| hello | 9.0 / 9.7 | 5.4 / 6.0 | 6.2 / 8.0 | 10.4 / 10.2 |
| page | 11.1 / 10.7 | 6.5 / 5.7 | 10.8 / 11.1 | 14.4 / 13.0 |
| CRUD | 11.7 / 12.1 | 5.9 / 7.6 | 9.6 / 10.3 | 15.7 / 16.7 |

First request after an idle spell (`firstreq2.rb`: `RUSP_WORKER_IDLE_S=1`,
4 s of quiet before each of 30 requests, footprint of the group just
before). With `RUSP_MIN_WORKERS=0`, the request finds only the master and
waits for a worker to fork. The default keeps worker 0.

| | idle footprint, min 0 / default | first request p50, min 0 / default | p99, min 0 / default |
|---|--:|--:|--:|
| hello | 2.3 / 4.1 MB | 3.36 / 0.53 ms | 28.7 / 3.1 ms |
| page | 2.5 / 5.1 MB | 5.80 / 0.77 ms | 324 / 3.6 ms |
| CRUD | 3.1 / 5.2 MB | 5.37 / 0.63 ms | 233 / 1.4 ms |

The fork costs 2.8 ms (hello) to 5 ms (page, CRUD) at the median on this
machine. An earlier run on a less loaded machine, outside the lock, gave
CRUD +2.9 ms. Under contention the p99 runs to hundreds of milliseconds:
the new worker faults its pages in and opens SQLite while competing for
the CPU. The CRUD master is 3.1 MB, not 2.3, because it keeps SQLite open
to checkpoint the WAL.

### 10. Round 4: the db: commands in a binary of their own (opt-in)

With `RUSP_TASKS_BINARY=1`, a release build of a database app (one
database, no dashboard) is two binaries. The default stays one binary:
deploying is copying one file, a second binary doubles the release build
time, and the 413 KB it saves is not resident unless used, so it saves
no memory. The two binaries are:

* `bin/<app>-tasks`: the whole program as before, with the migration
  classes, `db/schema.rb` and the `db:` commands.
* `bin/<app>`: the server, compiled from `tmp/rusp/main_server.rb` (the same
  program without those) with `-D RUSP_DB_TASKS=false`.

What the server does instead:

* For any `db:` command (`bin/<app> db:migrate`, `db:rollback`, `db:seed`,
  `db:migrate:status`, `db:schema:dump`, ...), it execs
  `bin/<app>-tasks` with the same arguments.
* At boot (the setup child or worker 0), it compares the applied versions
  with the migration versions compiled into it, plus the framework parts'
  own migrations. When one is pending, it runs `bin/<app>-tasks db:migrate`
  and waits for it.
* It finds the tasks binary beside `$0`, or on `PATH` when started by name
  (a container's `CMD`). If the tasks binary is missing and migrations are
  pending, boot fails with an error naming it.

Development builds are unchanged. The generated Dockerfile ships
whatever `bin/` holds.

| bytes | one binary (= bin/<app>-tasks) | bin/<app> | |
|---|--:|--:|--:|
| page | 7,026,936 | 6,613,736 | -413 KB (-5.9%) |
| CRUD | 7,059,904 | 6,646,744 | -413 KB (-5.9%) |

The cut is larger than the ~250 KB of migration symbols counted in
section 9: the migration DSL, the table builder, schema dump and load,
the seeds and the `db:` dispatch take their helpers with them. With the
option on, a release build compiles twice, so `rusp build` takes about
twice as long.

### 11. Round 4: worker 0 stops after a long idle spell

With the default on-demand pool (`RUSP_MIN_WORKERS` unset), worker 0 now
retires too, once it has held no connection and answered nothing for
`RUSP_WORKER0_IDLE_S` seconds. The default is 300; 0 keeps worker 0, and
an explicit `RUSP_MIN_WORKERS` keeps its workers as before. A server
nobody uses is then the master alone, and the next connection forks
worker 0. The master also clears the worker-0 database-setup flag once
worker 0 is on the board, so a worker 0 forked again goes straight to its
event loop. That is the main reason the p99 below is lower than the
`RUSP_MIN_WORKERS=0` row of round 3, where every new worker 0 checked the
migrations again.

Measured under bench/lock.sh with `RUSP_WORKER0_IDLE_S=2` (to keep each
spell short), 30 spells each, at a load average of 270-350:

| | idle, retired / kept | first request p50, retired / kept | p99, retired / kept |
|---|--:|--:|--:|
| hello | 2.3 / 4.3 MB | 3.31 / 0.58 ms | 4.4 / 1.4 ms |
| page | 2.4 / 5.1 MB | 5.31 / 1.06 ms | 10.2 / 1.7 ms |
| CRUD | 3.0 / 5.1 MB | 5.73 / 0.82 ms | 63.9 / 3.1 ms |

Rust's hello server idles at 2.7 MB. A retired Rusp hello or page server
is below that; CRUD's master keeps SQLite open for the WAL checkpoints,
which costs 0.7 MB. Only the first request after five quiet minutes pays
the fork: 3-5 ms at the median on this loaded machine, under 3 ms when
it is quiet (section 9).

**First request after 1, 10 and 60 s of quiet** (under bench/lock.sh, load
average 165-390; 20, 10 and 5 spells; "kept" is worker 0 kept with
`RUSP_WORKER0_IDLE_S=0`, "min 0" is `RUSP_MIN_WORKERS=0` with
`RUSP_WORKER_IDLE_S=1`):

| | quiet | processes | footprint | first request p50 | p99 |
|---|--:|--:|--:|--:|--:|
| page, kept | 1 / 10 / 60 s | 2 | 5.0 / 5.1 / 5.2 MB | 0.89 / 1.16 / 1.08 ms | 14.8 / 4.3 / 2.2 ms |
| page, min 0 | 1 / 10 / 60 s | 2 / 1 / 1 | 4.9 / 2.4 / 2.5 MB | 0.79 / 6.12 / 7.38 ms | 19.1 / 34.0 / 18.0 ms |
| CRUD, kept | 1 / 10 / 60 s | 2 | 4.9 / 5.1 / 5.1 MB | 0.61 / 0.71 / 0.80 ms | 1.8 / 1.6 / 0.8 ms |
| CRUD, min 0 | 1 / 10 / 60 s | 2 / 1 / 1 | 5.3 / 3.1 / 3.1 MB | 0.60 / 5.47 / 6.36 ms | 12.1 / 9.8 / 16.0 ms |

* A kept worker does not get colder with time: after 60 s of quiet its
  first request is as fast as after 1 s, so a supervisor plus one warm
  worker costs no latency.
* It also does not beat the idle numbers: it is the two-process 5 MB
  case.
* The fork costs 5-6 ms at the median on this machine, whenever the
  worker is gone.

So the combination is the one section 11 ships: keep worker 0 warm while
traffic is recent, and retire it only after a long quiet spell (300 s by
default). A busy or recently used server pays nothing. A server idle for
five minutes is at 2.4 MB (page) and pays one fork on its next request.

Delaying the worker's first collection does not help.
`SPINEL_GC_THRESHOLD_KB=16384` saved 0.1 MB after one request (2.62
against 2.74 MB; that is the frozen-literal pages copied by the first
mark), but after 100 requests the heap had grown to 6.4 MB against 3.0.

### 12. Round 4, after master's eager pool: worker 0 first, then retire to one warm worker

Master (25d5d1b) made the default pool fork every worker at boot: an idle
hello server was 9 processes and 18.2 MB of footprint, and the database
setup ran in a boot-step process before any worker. Now, with
`RUSP_WORKERS` and `RUSP_MIN_WORKERS` unset:

* **Boot:** worker 0 is forked alone. It sets the database up itself (no
  boot-step process) and serves. The other workers fork in one go as soon
  as it is on the elastic board (`Supervisor#eager_tick`).
* **Quiet:** after `RUSP_WORKER0_IDLE_S` of quiet (default 300 s), workers
  1..n-1 stop, leaving the master and one warm worker.
* **Traffic again:** the first request after the spell is served by
  worker 0 at once. Worker 0's work count moving makes the master fork the
  others again.

An explicit `RUSP_WORKERS` or `RUSP_MIN_WORKERS` keeps the previous
behaviour.

**Measured under bench/lock.sh at a load average of 470-520** (the
machine was oversubscribed: an empty C program took 15-33 ms to reach its
first line). Read the numbers as comparisons inside one run.

**Startup trace** (first occurrence of each mark, ms from spawn, median of 6):

| | main | +top | +Rusp.run | +booted | +tree/listen | +fork worker 0 | +worker setup | +first response |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| hello | 19.46 | 0.23 | 0.39 | 0.11 | 0.12 | 2.79 | 0.38 | 0.19 |
| page | 37.92 | 0.13 | 0.53 | 0.05 | 0.14 | 22.11 | 0.64 | 4.66 |
| CRUD | 15.58 | 0.11 | 0.49 | 0.08 | 1.68 (+3.0 before spawn) | 7.23 | 11.63 (database setup) | 0.35 |

* Rusp's own work after `main` is about 1 ms.
* The rest is the operating system's: exec and dyld before `main`
  (the hello binary carries 8K pointer fixups and the page binary 49K,
  against 551 for an empty program), and the fork of worker 0.
* On CRUD, worker 0's database setup adds 11.6 ms on this machine: the
  open, the PRAGMAs and the migration check.

**Spawn to first response** (ms, median of 7, two passes):

| | Rusp | Rust | C | Go | Bun |
|---|--:|--:|--:|--:|--:|
| hello | 13.9 / 12.5 | 8.8 / 5.8 | 8.5 / 9.0 | 13.8 / 25.4 | 60.8 / 50.0 |
| page | 13.6 / 42.1 | 8.4 / 12.0 | 12.2 / 16.5 | 14.8 / 13.8 | |
| CRUD | 16.4 / 16.1 | 13.2 / 7.9 | 9.7 / 9.4 | 11.9 / 11.8 | |

**Bursts after quiet** (64 connections for 2 s, no warm-up, 3 bursts
each; medians):
* "kept" is `RUSP_WORKER0_IDLE_S=0`, every worker kept, master's eager
  pool.
* "retire" is `RUSP_WORKER0_IDLE_S=20`, so the 25 s spell is past the
  threshold, as 300 s and more is with the default.

| | quiet | kept: processes, footprint, req/s, p99 | retire: processes, footprint, req/s, p99 |
|---|--:|--:|--:|
| hello | 1 s | 9, 21.2 MB, 54.2k, 22 ms | 9, 20.1 MB, 46.5k, 37 ms |
| hello | 25 s | 9, 21.7 MB, 12.5k, 102 ms | **2, 5.3 MB**, 15.7k, 88 ms |
| page | 1 s | 9, 28.2 MB, 20.4k, 101 ms | 9, 28.0 MB, 18.5k, 102 ms |
| page | 25 s | 9, 28.8 MB, 11.6k, 161 ms | **2, 6.2 MB**, 9.6k, 153 ms |
| CRUD | 1 s | 9, 29.5 MB, 33.0k, 53 ms | 9, 28.1 MB, 44.5k, 32 ms |
| CRUD | 25 s | 9, 29.9 MB, 26.5k, 78 ms | **2, 6.5 MB**, 36.2k, 51 ms |

A burst that finds only the warm worker is within the noise of one that
finds all nine processes, and the quiet server is 4-5 times smaller.

The floor for master plus one worker is about 3.5 MB: two processes
at 1.76 MB each, the size of an empty Spinel process. The measured 5.3 MB
(hello) is above round 4's 4.0 MB because master's binary is 430 KB larger
(the supervision tree; being cut). Rust's 2.7 MB is only reachable with
one process: `RUSP_MIN_WORKERS=1` with `RUSP_WORKER0_IDLE_S` lets worker 0
stop too (2.3-3.0 MB, section 11), at 3-6 ms on the first request after
the spell.

### 13. Round 4: where the time before `main` goes, and a 347 KB reflection table

**A call named `methods`.** `CorsConfig` had `attr_reader :methods`, and
the CORS preflight read `cors.methods`. On a receiver of more than one
class that is Ruby's `Object#methods` too, so Spinel compiled the method
list of every class into the binary (`sp_value_methods_poly.t`,
`sp_value_methods.t`). The reader is now `allow_methods`:

| | bytes | load-time pointer fixups |
|---|--:|--:|
| page app, before | 7,572,312 | 51,956 |
| page app, after | **7,225,528** (-347 KB) | **14,120** (-73%) |

**Fixups are not the startup gap.** To time exec plus dyld plus fixups
alone, I built variants that `_exit(0)` on the first line of `main` when
`PX_EXIT` is set (a `--cc` wrapper; the rest of the program stays linked).
CPU per exec, user plus system, 100 execs each, two or three interleaved
passes, load average ~310, so every figure is inflated:

| | fixups | CPU to `main` |
|---|--:|--:|
| empty C program | 35 | 2.72-3.09 ms |
| empty Spinel program | 551 | 3.13-3.40 ms |
| hello | 8,609 | 3.81-4.06 ms |
| page, before the rename | 51,956 | 4.09-4.16 ms |
| page, after the rename | 14,120 | 3.93-4.25 ms (mean 0.08 ms less) |

Removing 38,000 fixups saved about 0.08 ms, about 2 ns each. Rust's hello
binary has 10,231 fixups, more than Rusp's hello, and starts faster. The
gaps that matter, from the trace in section 12:

* exec and load of a larger binary: hello is about 0.6-0.9 ms over an
  empty C program, and about 0.5 ms of that is Spinel's own runtime;
* about 1 ms of Rusp's work after `main`;
* the fork of worker 0: 2.8 ms on this loaded machine, about 0.5-1 ms
  when quiet.

**CRUD worker setup** (marks inside worker 0, ms, two variants built side
by side, load ~330):

| phase | before | skipping `migrate!` when schema_migrations matches |
|---|--:|--:|
| fork to database open | 0.10 / 0.13 | 0.11 / 0.14 |
| open and PRAGMAs | 0.55 / 1.35 | 0.66 / 2.28 |
| migration check | 0.08 / 0.25 | 0.12 / 0.11 |
| to the event loop | 1.05 / 0.92 | 0.34 / 2.91 |

The migration check costs about 0.1-0.2 ms. Skipping it when every
compiled-in version is applied saves no more than that, so it was not
committed. The cost is the open itself: journal mode, synchronous, foreign
keys, and the first read of the schema.

### 14. Round 6: on-demand by default, an idle server that does not wake, a smaller binary

**The default pool is on demand** (`RUSP_WORKERS` and `RUSP_MIN_WORKERS`
unset; `RUSP_MIN_WORKERS=-1` keeps the eager pool):

* Boot forks worker 0 alone.
* A burst (the running workers hold 16 open connections or more:
  `Supervisor#on_demand_burst`) forks every other worker at once. The
  worker that leaves its idle wait to accept writes to the master's wake
  pipe, so there is no sleep on that path.
* The extras stop after `RUSP_WORKER_IDLE_S` (5 s) of quiet, and worker 0
  after `RUSP_WORKER0_IDLE_S` (5 s). The next connection forks worker 0,
  which serves it.
* The supervisor follows the elastic controller's target only while an
  acceptor is loaded (200 permille or more). Following it while quiet
  forked the extras again as soon as they had stopped.

**An idle server does not wake:**

* A loop with no connection, on the listener, and with nothing done since
  its last wake-up blocks until a connection comes or its next decision is
  due: the quiet spell's retire, or the release steps after a burst. It
  blocks 5 s at most, so a loop whose master was killed still drains.
* The elastic board marks such a loop idle, so its silent heartbeat does
  not count as stuck. A busy loop beats every 100 ms as before, and the
  stall kill (CPU used without a loop pass) is unchanged.
* While every worker is idle, the master sleeps until a child exits, a
  worker wakes or a request comes. With no worker, a connection on the
  listener wakes it. It wakes on the clock only for scheduled work: 50 ms
  for a restart backoff or the web group's cool-down, 1 s while other
  children run, and 5 s when it checkpoints a WAL.
* With telemetry, or broadcasts polled from the database, an idle loop
  still ticks once a second.

**Measured with the scoreboard's method** (`bench/run.rb`: start, one
request, footprint 0.5 s after it, idle CPU over 10 s, a 3 s load with 64
connections, footprint 15 s after), hello, under bench/lock.sh:

| | startup | idle | idle CPU | 15 s after the load |
|---|--:|--:|--:|--:|
| Rusp, eager pool (6c98562) | 11.7-29 ms | 9 processes, 18.1-18.9 MB | 0-0.4% | 9 processes, 18.9-22.3 MB |
| Rusp, round 6 | 5.9-22.3 ms | 2 processes, 4.36-4.45 MB | 0.000% | the master alone, 2.59-2.66 MB |
| Rust | 4.8-13 ms | 2.70-2.84 MB | 0.000% | 4.1-4.5 MB |
| Go | 7.0-27.5 ms | 3.9-4.2 MB | 0.000% | 6.5-6.8 MB |
| C | 4.2-13.6 ms | 1.45-1.53 MB | 0.000% | 2.5-2.6 MB |

Startup times are wall-clock at load averages from 7 to 540 (Rust once took
159 ms at 470, left out). At a load average of 7: Rusp 5.9 ms, Rust 4.8-6.9,
Go 7.0-7.8, C 4.2-4.4.

Instructions retired (start, one request, stop; median of 5; independent of
load): Rusp 23.4-25.9 M, Rust 24.6-26.0 M, C 15.8-17.3 M, Go 36.6-37.4 M.
The eager pool used 48.9 M, because it forks 8 workers at boot.

**Binary size** (bytes; "before" is the split compile, one binary, every
framework part in):

| app | before | one C unit (`rusp build`) | read-only: migrations in `-tasks` | unused layers left out | total |
|---|--:|--:|--:|--:|--:|
| hello | 2,575,784 | 2,525,584 | | 2,393,240 | -7.1% |
| page | 7,225,688 | 6,992,952 | 6,596,344 | 6,530,136 | -9.6% |
| CRUD | 7,242,216 | 7,009,432 | | 6,926,712 | -4.4% |

* **One C unit.** `rusp build` passes `--jobs=1`. Development, test and
  `rusp server` builds stay parallel. `RUSP_BUILD_JOBS=N` splits a release
  build.
* **Read-only apps.** An app with `Rusp::DB.readonly = true` is two
  binaries. `bin/<app> db:...` execs `bin/<app>-tasks`, and the tasks binary
  is compiled in parallel parts.
* **Unused layers.** Templates, cookies/session/flash/CSRF, and multipart
  uploads are left out of an app with no use of them (`RUSP_TEMPLATES`,
  `RUSP_SESSIONS`, `RUSP_UPLOADS`; `=1` forces one in). `rusp build
  --report` lists what detection left out.
* **The reload in C.** The SIGHUP reload's check and exec are C
  (`rusp_sv_reexec_check`, `rusp_sv_reexec`): hello goes from 2,393,240 to
  2,376,520 bytes.

### 15. The lean master: a supervisor that never runs the program

Round 6 left an idle hello server at two processes, 4.36-4.45 MB: the
master 2.40-2.49 MB, worker 0 2.06-2.15 MB. The master was the program
booted like a worker and kept as the template the workers fork from, so it
could release nothing. Crash isolation stays: app code runs only in
workers, so the fix is a master that holds nothing of the program
(`lib/rusp/server/lean_master.rb`):

* A C constructor runs before the runtime's own and forks. The parent is
  the master and stays in C for the server's life; at that point it is an
  empty process (1,120 KB, measured by pausing there).
* The child boots the program and does what the master did before its
  first fork: the shared mappings, the wake pipe, the listening socket.
  It hands the master its numbers through a region the master mapped
  first, and every descriptor it holds over a socket. Then it serves as
  worker 0.
* Every later worker (a burst, a replacement, worker 0 after a quiet
  spell) is a fork of the master that boots the program afresh. The
  shared mappings have tags in that region (`rusp_shared_map`), so the
  boot finds the hub, the board and the rate-limit table the first child
  made instead of making its own.
* The tree's rules are the C of supervision.rb, as before. The loop around
  them is now C too: forks, reaping, the on-demand pool, log lines, the
  published state, SIGHUP and the shutdown.

Not running the program, the master no longer zeroes the supervision board
(a new anonymous mapping reads as zeros; the memset charged the 220 KB
board to whoever ran it), and an app built without WebSockets publishes no
presence records when a worker exits (each wrote a page of every live
worker's ring into the master's footprint).

`rusp build` compiles it into release builds of apps with the fixed tree.
A database app's master work is done by processes the lean master starts:
the database boot step before any worker, the job runner (at boot, or at
the first enqueue), and the SQLite WAL's checkpoints, by a checkpointer
that runs while the WAL grows and stops after 5 s without a change (the
master in Ruby checkpoints in its own process; `RUSP_CHECKPOINTER=process`
keeps one running). Apps with their own children keep the master in Ruby
for now, as do development and test builds and `RUSP_LEAN_MASTER=0`
(docs/settings.md). The measurements below are of hello, before the
database support; page and CRUD under the lean master are not measured
yet.

**Measured with the scoreboard's method** (`bench/run.rb`: start, one
request, footprint 0.5 s after it, idle CPU over 10 s, a 3 s load with 64
connections, footprint 15 s after), hello on integrate-post-alpha,
four rounds in two sessions under bench/lock.sh at a load average of
170-350. "Ruby master" is the same binary with `RUSP_LEAN_MASTER=0`:

| | startup | idle | 15 s after the load |
|---|--:|--:|--:|
| Rusp, lean master | 19.9-283.8 ms | 2 processes, 3.6 MB (all four) | the master alone, 1.4-1.5 MB |
| Rusp, Ruby master | 71.4-81.9 ms | 2 processes, 4.1-4.3 MB | 2.3-2.4 MB |
| Rust | 16.5-141.3 ms | 2.7-2.8 MB | 4.1-4.5 MB |
| Go (fasthttp, net/http) | 15.1-76.9 ms | 3.7-4.3 MB | 11.3-14.5 MB |
| C | 24.8-121.4 ms | 1.4 MB | 1.4 MB |

Idle CPU was 0.000% for every server. Startup times at this load are
noise (C took 121 ms in one round, Rust 141 ms); the lean master's
medians were 35.7 and 138.1 ms in the second session against 71.4 and
73.0 ms for the Ruby master. The first session's lean build still tried
every descriptor number up to the limit at the hand-off (65,536 under the
harness); it now asks the kernel for the open ones.

Per process (footprint, KB, `bench/mem.rb`-style runs outside the lock):

| | master | worker 0 |
|---|--:|--:|
| Ruby master (round 6, d557488) | 2,400-2,490 | 2,064-2,150 |
| lean master | 1,392-1,491 | 2,304-2,425 |

* The master is 1.0 MB smaller. Of its 1.39-1.49 MB, 1.10 MB is what any
  process costs here (an empty C program: 368 KB allocator metadata, 256
  KB page tables, the system libraries' data). The rest is the
  supervision tables (~50 KB of allocations), ~110 KB of written globals,
  and ~110 KB of the shared region it reads (the hand-off, the boards).
* Worker 0 is 0.2-0.3 MB larger: a fresh boot touches every page the boot
  touched (its garbage too), where a fork of a booted master touched only
  what serving needs. A single-process server (`RUSP_WORKERS=0`) is 2.23
  MB, the same order.

**Instructions retired** (start, one request, SIGTERM until exit, the
whole process tree, `/usr/bin/time -l`; five runs each per session under
the lock; medians): lean master 32.65 and 31.46 M, Ruby master 34.85 and
34.22 M, Rust 25.46 and 25.71 M, C 15.7 and 17.27 M. Counted this way Rusp
does not reach Rust's count with either master (round 6's 23-26 M was a
different count); the lean master takes about 2 M off it, the fork of a
booted program.

**The first request after a quiet spell** is served by a worker 0 that
boots afresh instead of a fork of the booted master. Per spell (quiet,
retire, a request, the new worker) it costs the same work: 12.9 M
instructions against 13.1 M with the Ruby master (four spells, minus the
same run without them). The latency is the machine's: under the lock
(load 170-350) the medians of six spells were 24.2 and 12.3 ms for the
lean master (one spell at 203 ms) and 4.5 and 28.0 ms for the Ruby
master; outside it, two sets of ten spells each, 3.0-33.6 ms (medians 7.0
and 6.8) against 2.1-34.6 ms (5.5 and 9.6). The fastest spells differ by about 1 ms: the runtime's
startup and the program's top-level code, which a fork skipped.

**Why idle is not below Rust's 2.7 MB.** Two processes with Spinel's
runtime started cost 2.59 MB before any Ruby runs: the master at its
floor (1.12 MB) plus a process that has run the runtime's initialisers
(1.47 MB, paused at the start of `main`: 192 KB more of written globals
and 112 KB of slab metadata and stack than an empty process). The boot
and one request add ~0.85 MB to the worker: one 16 KB slab chunk per size
class in use (448 KB for hello), ~110 KB more written globals, allocator
growth. The remaining levers are in Spinel (the proposals in "Spinel
proposals: a smaller idle process" below):

* `SPINEL_GC_SLAB=0` (no slab, objects from malloc) takes 180-300 KB off
  a worker, but cost one worker ~15% more CPU per request (12.3-12.6 µs
  against 12.5-15.0 µs, `/users/42`, 16 connections). Not kept.
* The Spinel memory session's merged work (static-literal mark bits,
  large payloads in their own mappings, bounded freeze, packed proc flags;
  mem-up3 on upstream #19715) does not move the idle footprint: the Ruby
  master build measured 2.47-2.49 MB (master), 2.11-2.16 MB (worker) and
  2.28 MB (single process) against 2.40, 2.06-2.15 and 2.23 MB on the
  pinned Spinel.

**The gap to C, by category** (footprint, KB; one process each, the
idle state of the scoreboard; "at the constructor" and "at `main`" are the
hello binary paused there, before the runtime's initialisers and before
any Ruby):

| | total | Untagged | __DATA | system libraries' data | malloc metadata | malloc small + tiny | page tables | stack |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| an empty C program | 1,104 | 32 | 80 | 114 | 368 | 80 | 256 | 32 |
| the C hello server | 1,504 | 48 | 96 | 114 | 416 | 208 | 288 | 176 |
| hello, at the constructor | 1,136 | 32 | 96 | 114 | 368 | 80 | 272 | 32 |
| hello, at `main` | 1,472 | 144 | 288 | 114 | 384 | 80 | 288 | 32 |
| lean master | 1,424 | 112 ¹ | 177 | 114 | 384 | 144 | 304 | 32 |
| worker 0, after one request | 2,304 | 576 ¹ | 387 | 115 | 432 | 288 | 272 | 32 |

¹ Of the shared region: 112 KB (the master) and 80 KB (worker 0) are
pages both touch, counted in each.

Idle is 3,728 KB against C's 1,504 KB; the 2,224 KB between them:

* **1,104 KB: the second process.** Crash isolation is two processes, and
  an empty one costs 1,104 KB here (allocator metadata 368 KB, page tables
  256 KB, the system libraries' written data 194 KB). Two processes are
  at least 2,208 KB, so C's single process is out of reach for any server
  whose supervisor survives its app; Rust's 2.7 MB is not.
* **320 KB: the master above an empty process,** all Rusp's: 112 KB of
  the shared region it reads (the hand-off, the boards), ~97 KB of written
  globals (the supervision tables' statics, spread over pages shared with
  large buffers), 80 KB of allocations (the supervision tables, the
  environment), 48 KB of page tables. Allocating the large supervision
  buffers on first use and keeping what the master reads on one page of
  each board would take it to ~1,150 KB: below C on the row after load.
* **800 KB: worker 0 above the C hello server,** almost all the runtime:
  - ~450 KB of slab: one 16 KB chunk for each of the ~26 size classes the
    boot allocates, plus the arena's header and bitmap pages (`Untagged`).
    A Spinel change that carves small classes from shared pages, or
    touches a class's chunk only when it is first used past a few objects,
    takes most of it.
  - 192 KB of written globals before any Ruby runs (the runtime's
    initialisers: tables filled at startup, and small globals that share
    pages with the large static arrays) and ~100 KB more during the boot
    (literal headers a collection marks, Rusp's globals). Lazy table
    fills and the large arrays in page-aligned sections of their own take
    most of the first.
  - 112 KB of slab metadata and stack touched by the runtime's start, and
    ~100 KB of allocator growth (the mark stack, buffers).

With those Spinel changes worker 0 would be ~1,600 KB; with the master at
~1,150 KB the idle server would be ~2,750 KB (2.7 MB), Rust's figure. Below that the
cost is the two processes themselves.

**Tried and not kept:**

* A small C master that execs the program in a worker role: each start
  pays exec and dyld again (an empty C program alone is 10 M instructions,
  hello 19 M to `main`). Forking the master before the program starts
  gives the same small master without the exec.
* A template child kept booted for fast forks: a third process of 2.4 MB.

### 16. The lean master for database apps; what runs before the first request

On main f4d8e9c with the lean master, unlocked runs (footprint 0.5 s
after one request; instructions for start, one request and SIGTERM to
exit, `/usr/bin/time -l` over the process tree). "Ruby master" is the same
binary with `RUSP_LEAN_MASTER=0`.

**What runs before the first request**, in instructions, from marks that
read the process's own count (`proc_pid_rusage`) at each point of a
probe build of hello, before the changes below:

| | master | first child (worker 0) |
|---|--:|--:|
| map the region, socket, fork | 0.6 + 2.2 M | |
| the fork to `main` (the runtime's initialisers, copy-on-write faults) | | 2.3 M |
| the program's top-level code | | 1.4 M |
| `Rusp.run` to the hand-off (boot, the shared mappings, the socket) | | 1.3 M |
| receive the hand-off, the tree | 1.1 M | |
| the boot lines, the published state | 2.4 M | |
| the event loop's start | | 1.1 M |
| the request, the shutdown | 5.9 M | 0.7 M |

Three of those were not the program's work and are gone:

* **The state file** (`tmp/supervisor.txt`, for `bin/<app> supervisor`)
  was written to a new file and renamed over the old one: 1.7 M
  instructions a time on APFS, measured alone, and the master writes it
  at each change, three or four times on a start and stop. It is now
  written in place on a descriptor kept open (0.05 M), blank lines
  padding a shorter text. This was the master's 2.4 M after the fork and
  most of its 5.9 M over the request and the shutdown, in both masters.
* **A 64 GB shared mapping doubled the cost of a fork** (2.0 M
  instructions against 1.1 M, measured alone; 1 to 16 GB cost 1.1-1.3 M).
  The region is now 4 GB, which holds the hub of 64 workers.
* **A collection during the start.** The runtime starts its collector at
  256 KB, which the boot passes: every process collected once before its
  first response (1 M of the event loop's start). `SPINEL_GC_THRESHOLD_KB`
  now defaults to 2048, Rusp's own room after a collection anyway.

The descriptors of the hand-off also arrive under their own numbers now
(both ends of its socket sit high), so the master no longer moves each one.

| instructions, start + 1 request + stop | before (round 6 method) | now |
|---|--:|--:|
| hello, lean master | 31.5-32.7 M | 24.9-28.9 M |
| hello, Ruby master | 33.9-36.1 M | 28.6-31.9 M |
| notes (SQLite, a job runner), lean master | | 30.9-34.5 M |
| notes, Ruby master | | 41.4-47.9 M |
| Rust (hello) | 24.2-35.2 M | 23.4-25.3 M |

**Idle footprint:**

| | master | worker 0 | job runner | total |
|---|--:|--:|--:|--:|
| hello, lean master | 1,344-1,376 KB | 2,176-2,240 KB | | 3.52-3.62 MB |
| hello, Ruby master | 1,968-1,984 KB | 2,112-2,192 KB | | 4.08-4.18 MB |
| notes, lean master | 1,424 KB | 3,104-3,168 KB | 2,656-2,688 KB | 7.2 MB |
| notes, Ruby master | 2,256-2,288 KB | 2,736-2,768 KB | 2,464-2,512 KB | 7.5 MB |

A process the lean master starts boots the program itself, so it touches
what the boot touches: notes' worker 0 and job runner are 0.3-0.4 MB
larger each than forks of a booted master, which takes most of what the
smaller master saves when a job runner runs too.

**Measured with the scoreboard's method** at this head, two rounds under
bench/lock.sh (load average 160-450):

| | startup | idle | 15 s after the load |
|---|--:|--:|--:|
| Rusp, lean master | 11.2 / 14.6 ms | 3.5 / 3.5 MB | 1.3 / 1.4 MB |
| Rusp, Ruby master | 72.1 / 32.3 ms | 4.2 / 4.0 MB | 2.4 / 2.2 MB |
| Rust | 14.9 / 10.3 ms | 2.7 / 2.7 MB | 4.4 / 4.5 MB |
| Go (fasthttp, net/http) | 17.6-37.0 ms | 3.7-4.0 MB | 11.3-12.5 MB |
| C | 27.2 / 7.4 ms | 1.5 / 1.4 MB | 1.4 / 1.4 MB |

Instructions under the lock (five runs; median): lean master 25.9-27.7 M
(27.34), Ruby master 28.7-31.8 M (29.84), Rust 24.4-36.3 M (25.32), C
15.4-17.4 M (16.35). The first request after 8 s of quiet: 3.4-22.9 ms
(median 15.4) against 3.6-11.9 ms (6.35) for the Ruby master, the same
work per spell (see above) at a load that moved every figure.

**The database app under the lean master:** the database boot step, the
job runner and the WAL checkpointer are processes it starts. The
checkpointer runs while the WAL changes after the boot (not for what the
migrations wrote) and stops after 5 s without a change.

**Then, against Rust's startup** (marks that leave out their own cost,
probe builds of hello):

* **The time zone, twice.** The first `localtime_r` or `gmtime_r` of a
  process loads a zone file: 0.85 M instructions, measured alone. Each
  worker paid it on its first answer (`Time#httpdate` for the `Date`
  header), and the master on its first log line. Both now take the
  calendar fields by arithmetic (`rusp_gmtime`, checked against
  `gmtime_r` over 1811-2223), and the master's local time from the TZ
  rule the runtime sets (checked against `localtime_r` over three years
  of seven rules).
* **The environment.** The master takes the first child's environment;
  comparing ~100 variables pairwise with ~100 cost 0.57 M. Hashed: 0.1 M.
* **The state file** is first written a second after the start: creating
  it costs 0.58 M on APFS and removing it at the stop 0.4 M, for a file
  nothing reads in the first second. The shared mapping is current from
  the start; a server stopped sooner neither creates nor removes it.

What is left of the master's own work is mostly the fork (1.4 M, with
the copy-on-write faults that follow it) and the wake-ups of its loop
(0.1 M each). The first child: 2.3 M from the fork to `main`, 1.0 M of
top-level code, 0.35 M for the application object and four routes,
0.33 M for `App#boot!`, 0.5 M of setup before the hand-off, 0.6 M for
the request and the exit. Routes compiled at build time would save
little of their 0.35 M: Spinel has no static objects, so the `Route`
objects and the trie would still be built at run time, and most of the
cost is the first route's one-time work.

Start, one request, stop, unlocked (eleven runs; median): 22.4-25.9 M
(23.4) against 24.1-27.3 M (26.5) before these three; Rust 23.4-31.7 M
(25.4) in the same minutes. Under bench/lock.sh (five runs, load average
70-180): 23.2-24.9 M (24.01) against Rust's 23.5-39.0 M (23.82) and C's
15.1-16.0 M; the Ruby master 30.5-32.5 M. The scoreboard's rows in the
same run: startup 12.5 / 46.2 ms (Rust 8.0 / 11.2), idle 3.5 / 3.4 MB
(Rust 2.8), 15 s after the load 1.3 / 1.3 MB (Rust 4.1 / 4.5). The first
request after 8 s of quiet: median 4.5 ms (Ruby master 5.6 ms).

The status-code tables are `case` expressions now (`Rusp.status_code`,
`Rusp.reason_phrase`): two hashes of ~47 entries were built at each
process's load.

**The milliseconds before the first answer** (wall-clock marks in a
probe build, under a load average of ~80): the first child handed off,
then waited while the master read the hand-off, applied the environment,
built the tree, launched worker 0 and logged: 10.5 and 18 ms of two traced
starts. It waited only for a "go" the master sends once that is done;
without a database step to run first nothing is decided there, so the
first child now goes on as soon as it has handed off. The listener is
open (and the kernel queues connections) from before the hand-off; what
remains on the way to the first answer is the fork, then the boot in the
first child. Where a start's milliseconds go now (eight starts of a
probe build, from the spawn; typical): 3.3-6.8 ms before the master's
constructor runs (dyld and the system's initialisers, as for any
program), 1-2.7 ms for the fork and the first child's way to `main`
(the runtime's initialisers, its first page faults), 1.3-1.6 ms from
`main` to the event loop (top-level code, boot, setup, hand-off), 0.2-0.3
ms to the answer. The fork is the part Rust does not have, and it is
already the master's first act: before it the constructor only decides
whether to run lean and maps what both sides share (the region, the
socket pair, ~0.1 M instructions); everything the master does after it
runs while the first child boots. What the fork adds is the kernel's
work (0.5-3 ms from `fork()` to a running child on this machine under
load, measured alone with no shared region, 1 GB or 4 GB, which made no
difference that showed) and the child's own page faults: a child's page
tables start empty, so it faults again on pages the master had already
touched. A start with one request and a stop takes ~632 minor faults
against Rust's ~478. The size the collector starts at does not move
them (256 KB to 2 MB: 631-635), nor the instructions.

Under bench/lock.sh at this head (load average 90-200): start, one
request, stop 22.5-25.6 M instructions (median 23.12) against Rust's
23.9-40.7 M (25.34), C 15.6-17.7 M, the Ruby master 28.3-31.7 M. Time to
the first 200 (a C client spawning the binary and retrying at once; six
rounds of four starts each, interleaved): Rusp median 11.2 ms (p25 9.5,
min 8.0), Rust 7.8 ms (p25 6.1, min 5.0). The scoreboard's startup row:
11.6 / 18.7 ms against Rust's 8.2 / 7.8; idle 3.3 / 3.4 MB (Rust 2.8);
15 s after the load 1.3 / 1.3 MB (Rust 4.6 / 4.1).

### 17. Solo: one process until the master's work begins; what hello compiles in

**Solo** (`RUSP_SOLO`, lib/rusp/server/lean_master.rb). A lean-master
release build of an app with no database and no WebSockets (`rusp build`
passes `-DRUSP_SOLO_BUILD=1`) no longer forks at start: the constructor
returns, the original process boots and serves, and it is its own
supervisor until the master has work. Each hand-over runs the program
again by exec in the same process, on the same listening socket, so the pid
a process manager watches stays the server's and the kernel queues
connections meanwhile:

* more load than one worker serves (16 connections, a loop saturated twice
  or busy four times in a row, as the master's on-demand rules): a fork
  keeps serving and drains what the process held, the process runs the
  program under the master, which grows workers;
* SIGHUP: the same, the new binary checked first, solo again;
* `RUSP_WORKER0_IDLE_S` of quiet: the master alone (its first child hands
  off and stops at once);
* a fatal signal, a loop that has not turned for `RUSP_WORKER_STALL_MS` (an
  interval timer armed while the loop works, off while it idles), an
  exception out of the loop: the program under the master;
* what no handler catches (SIGKILL, the OOM killer): a watchdog, a process
  forked at the first quiet moment after the first answers (or a quarter
  second into a busy start) and exec'd at once, whose constructor only
  waits, in C, on a socket the server keeps across its execs, runs the
  program again, solo, in its own process on the same socket. None under systemd or as a container's PID 1, whose
  runtime restarts the process (`RUSP_SOLO_WATCHDOG`). On macOS arm64 the
  watchdog sheds first (`lm_wd_shed`, below).

The crash handlers, the boot lines (written in C, as the master writes
them: Logging's first line loads the time zone's file) and the watchdog
come after the first pass's answers are out. At the first quiet moment
after the first requests the text the boot ran through is released
(`rusp_text_release`, one thread, the event loop only by then).

A race the solo idle hand-over exposed: the master checked its first
child's exit status before reading its hand-off, so a first child that
handed off and stopped at once (the master starting alone) made the
master exit with the child's status. It reads what was sent first now.

Measured with interleaved rounds under bench/lock.sh (load average 10-30;
"to the first answer": the server tree's own counters read by the client
the moment the first 200 arrives):

| | to the first answer: CPU, cycles | idle RSS (median, min) | idle footprint |
|---|--:|--:|--:|
| Rusp alpha4-final (lean master) | 7.3 ms, 21.1 M | 5.48 MB, 4.53 | 3.72 MB |
| Rusp, `RUSP_SOLO=0` | 7.1-7.3 ms, 20.4-22.2 M | 6.16 MB, 4.05 | 3.45 MB |
| Rusp solo, no watchdog | 5.8-6.9 ms, 16.3-20.0 M | 1.89 MB, 1.52 | 2.05 MB |
| Rusp solo + watchdog | 5.6-7.0 ms, 16.3-19.9 M | 3.33-4.47 MB, 1.66 | 3.16-3.17 MB |
| Rust (actix) | 5.8-6.7 ms, 15.7-18.4 M | 2.41-4.41 MB, 2.16 | 2.75-2.80 MB |
| C | 4.8-5.2 ms, 13.3-14.7 M | 0.80 MB | 1.47 MB |

Rust's idle RSS moves between 2.2 and 4.4 MB from round to round with
how much of it the machine has compressed, ours with it; footprints are
steadier. The watchdog costs ~0.85 MB RSS and ~1.15 MB footprint, an
exec'd image or a plain fork of the server alike: what any macOS process
costs (`/bin/sleep`: 0.96 MB RSS, 1.0 MB footprint; a C program that only
reads: 1.5 MB, 1.1 MB), dyld's and libSystem's own pages. The exec'd one
keeps no copy-on-write share of the server's memory. (Since then the
watchdog sheds that floor on macOS arm64, below.) SIGKILL of the solo process with 8
keep-alive clients sending requests: served again in 6.6-10 ms, the 8
requests in flight on the dead process lost (16 when the program run again
saw the load and handed over to the master at once); worker 0 killed under
the master: 3.6-41 ms, 1-8 lost.

The last run under the lock (load average 26-33, nine rounds): startup
median 14.0 ms against Rust's 16.8 (C 11.7, alpha4-final 16.3), CPU to the
first answer 5.56 ms against 7.20 (16.5 M cycles against 19.9); idle RSS
4.47 MB against 4.44 (both uncompressed that run), footprint 3.17 MB
against 2.78.

Where a solo start's instructions go (marks reading the process's own
counters, one build): ~20 M before any initializer of the program (exec,
dyld, libSystem; most of it dyld binding the imports, below), 0.37 M
of constructors, 0.93 M in Spinel's `main` before the program's first
line, 0.25 M for rusp/support/environment, ~0.8 M for the rest of the
framework's and the app's top-level code and routes, 0.25 M for
`App#boot!`, 0.17 M (0.45-0.77 M cycles: socket, bind, listen) to open the
listener, 0.12 M to the event loop, 0.4 M for the first request.

**Solo for a database app.** `rusp build` marks a database app solo too
(no WebSockets, no tree of its own). Its setup -- the check for pending
migrations and the job tables, which worker 0 or the database step runs
under the master -- runs in the process before its socket opens; an app
whose job runner starts lazily (the framework's own jobs, such as mail
delivery; none queued) stays solo until its first enqueue: the job is in
the database, the process flags itself (the wake an enqueue sends a parent
master) and its next tick hands over to the master with the runner
(`RUSP_JOBS_RUNNER=1`), its connections draining in the old generation as
under load; one with job classes of its own, runner hooks or jobs queued
at boot runs under the master from the start; with no master there is no checkpointer
process, so the event loop runs a PASSIVE WAL checkpoint itself on a quiet
tick (no connection, nothing served since the last tick), at most every
`RUSP_DB_CHECKPOINT_MS`, and only when its connection wrote since the last
one (`DB.solo_checkpoint`); SQLite's own automatic checkpoint stays at its
default for a solo process that is never quiet, which hands over to the
master first. Each hand-over closes the connection first, as a master closes its own
before it forks: SQLite keeps a file's shared-memory index mapped and its
locks counted per process, a fork holds the mapping but none of the
locks, and a connection the old generation opened on that state let the
master's first worker reset the index under it (a SIGBUS in the old
generation under load). The old generation and the master's workers then
open connections of their own. The CRUD
benchmark app (bench/crud-rusp), probe of 5 starts at load ~90: one process
plus the watchdog, 3.08 MB idle and 37.2 M instructions to the first answer,
against 4.27 MB and 50.4 M with the master (`RUSP_SOLO=0`, same binary);
Rust (axum) 1.92 MB, 27.0 M.

**Imports bound to the libraries that export them (macOS).** What a
start spends before the program's first constructor is not the same for
every program: a C program that imports nothing reaches its first
constructor in 13.2 M instructions, and the same program importing
hello's 234 functions from libSystem in 21.4-22.5 M. libSystem exports
nothing itself; it re-exports ~40 libraries (libcache, libcommonCrypto,
..., libsystem_c 14th, libsystem_kernel 32nd), and dyld finds each import
bound to it by searching them in turn: ~50 k instructions an import (the
22 of libcommonCrypto, 2nd in the list, cost nothing). Binary size, a
large zero-fill region, 9,000 fixups, thread-locals and classic lazy
binding (`-no_fixup_chains`: dyld binds at launch anyway) made no
difference. Bound to the library that exports it (the SDK's
usr/lib/system/*.tbd before libSystem on the link line), the same program
starts in 12.85 M. `rusp build` does that on macOS (cli/rusp.rb,
`libsystem_parts`, with `-dead_strip_dylibs`: hello keeps 10 of them):
hello at its first constructor 23.4 M -> 15.3 M instructions, to its first
answer 24.9-27.2 M -> 19.4-22.3 M (probe, load ~240). The binary is then
bound to the libraries of the macOS it was built for: a later macOS that
moved one of its functions to another system library would refuse to start
it (rebuild, or `RUSP_DIRECT_BIND=0`).

**The watchdog's shed (macOS arm64).** A bare process's ~1.1 MB of
footprint is what the system's libraries set up before any constructor of
the program runs: malloc's zones and their metadata (~450 KB), the
libraries' written data and dyld's state (~350 KB), and the page tables
for all of it. The watchdog never runs that code again: it needs a stack,
its plan and four system calls. So its constructor makes the plan (the
program's path, argv, the environment it runs the program in, the line it
writes) in a mapping of its own, gives every other written region back by
the kernel's `mach_vm_deallocate` trap -- every region that may be written
to and has dirty or compressed pages, but the stack, the plan and the
kernel's deferred-reclaim ring (the kernel kills a process that unmaps
it) -- and then waits, and at the end execs, with bare `svc` system calls
that read nothing but the stack and the plan. Measured on hello (macOS
27, `footprint`): the watchdog 1,152 KB -> 272 KB (page tables 176 KB,
the stack 32, the plan and dyld's leftovers 48, the reclaim ring 16), a
bare C program shed the same way 1,120 -> 208 KB; a SIGKILLed solo server
is served again as before (the watchdog's exec is unchanged). `vmmap`,
`sample` and `footprint`'s categories cannot read the shed process's
images any more (dyld's state is gone); its footprint, which the kernel
keeps, `footprint`, `top` and Activity Monitor still report.
`RUSP_WATCHDOG_SHED=0` keeps the libraries (the plain wait, ~1.1 MB). Other
platforms wait as before (Linux's bare process is much smaller).

**What hello compiles in.** Release builds leave out, where no file of
the program names them (`part_used?` in cli/rusp.rb; `RUSP_<name>=1`
keeps one): parked requests for an app with no database and no park point
(`RUSP_COROUTINES`), live views (`RUSP_LIVE`), turbo streams
(`RUSP_TURBO`), redirect routes (`RUSP_REDIRECTS`), and the multi-line
request log unless it is configured (`RUSP_REQUEST_LOG`; `RUSP_LOG=1` then
logs one line per request). hello: 2.81 MB (alpha4-final 2.77) to 2.61
MB, 2.64 MB with solo's code; rust-actix is 2.71 MB, alpha3's hello 2.44. The page app 6.91 to 6.88 MB, CRUD 7.47 to 7.44 MB (their databases keep parked requests; the request log goes).
What is left of the growth since alpha3 is mostly the lean master
(~45 KB, C and the Ruby hand-off) and the elastic workers' connection
sharing (~40 KB), and Spinel's `-falign-functions=64 -falign-loops=64`
pads every function: compiled without them hello is 83 KB smaller (a
flag `--cc` cannot override, as Spinel's own flags come after it).

### 18. Under load: workers the controller asks for, and a smaller collector room

Audited on alpha5 (hello, page, CRUD; footprint by category with
`footprint -p`, under bench/lock.sh at load averages of 13-570 from the
other sessions sharing the machine). Each worker under load was the
process floor, ~1.6 MB (allocator metadata 0.41-0.44, page tables
0.25-0.27, the binary's and the system libraries' writable data ~0.75,
the dyld cache's unused area 0.11), plus what it allocates:

| per worker under load | hello `/`, 64 | page `/rooms/1` x16, 64 |
|---|--:|--:|
| Untagged (Spinel's slab) | 1.25-2.39 MB | 1.36-1.94 MB |
| Malloc Small + Tiny | 0.28-0.35 MB | 1.48-6.05 MB |
| floor | ~1.6 MB | ~1.6 MB |

**Workers.** The master forked every worker at 16 open connections
(and on saturation), the solo process handed over at 16, while the
elastic controller starts at one active worker and keeps more only when
its probes pay: under a load one loop carries the others sat idle at
2.3-3.5 MB each. Load now forks only up to the probe's target
(`rusp_el_want`), plus one when no worker can accept; the controller
may start a probe with workers that do not run yet (it waits for them);
the solo process hands over when its loop is saturated or starved of a
core two ticks in a row, or at `RUSP_WORKER_SPREAD` connections; no
spare is kept; and a worker whose load leaves 0 wakes the master.
hello, 64 keep-alive connections with a request on each every 0.3 s:
9 processes and 18.7-19.1 MB before, 2 (the solo process and its
watchdog) and 3.95-3.97 MB after (Rust's hello peak under the
scoreboard's load: 4.64 MB). A closed-loop 64-client cell on this
machine still ends at eight workers in both builds: past a load average
of ~50 the controller sees its loop starved of a core and steps to every
worker (each process is one more share of the cores), even at 1,000
requests a second.

**The collector's room.** The trigger was what survived plus 25%, at
least 2 MB (round 4), and the runtime's floor 2 MB
(`SPINEL_GC_THRESHOLD_KB`): every worker's heap held ~2 MB past its live
set (0.3-0.6 MB) between two collections, pages the slab keeps and
blocks macOS's allocator keeps once freed. A fixed pool of eight
workers (`RUSP_WORKERS=8 RUSP_ELASTIC_ACTIVE=8 RUSP_RECYCLE_MB=0`, so
that the instructions of every worker are counted), the room set by
`RUSP_GC_HEADROOM_KB` and `SPINEL_GC_THRESHOLD_KB` together, two
interleaved rounds, load average 160-400:

| room | page: peak footprint | page: instructions/req (4 cells) | CRUD: peak | CRUD: instructions/req |
|---|--:|--:|--:|--:|
| 2048 KB | 79.3 / 73.6 MB | 364k, 331k, 332k, 308k | 77.9 / 73.0 MB | 300k / 338k |
| 512 KB | 46.6 / 48.6 MB | 372k, 338k, 338k, 294k | 50.5 / 52.6 MB | 310k / 327k |
| 256 KB | 41.0 / 41.3 MB | 379k, 353k, 322k, 321k | 48.2 / 50.0 MB | 320k / 311k |

At 512 KB the page app's and CRUD's instructions per request did not
move beyond this machine's run-to-run spread (5-15% between rounds). A
pipelined hello did: one worker, `/users/42` x50, 13.1-13.2k
instructions a request against 12.5k, the collector 4-5% of the wall
clock against 0.6%. Every collection walks all of the program's globals
and roots whatever the garbage (`SPINEL_GC_PHASES`: 975 collections,
mark 0.229 s, of it 0.134 s globals), ~0.14 ms on hello: a room
collected seven times as often pays that seven times. (A Spinel
proposal with a repro: a minor cycle walking only the global slots
written since the last cycle; 3,000 constants cost 0.3-0.9 ms a cycle.)

So the room is paced (`Native.rusp_gc_collect`, a wrapper around the
runtime's collector that reads the thread's CPU clock before and after
each collection): `RUSP_GC_HEADROOM_KB` (512), doubled while the
collections' own CPU is more than `RUSP_GC_SHARE` permille (15) of the
loop's, up to four times it (2 MB, the old room), and halved once it is
under a quarter of that; the event loop lowers the runtime's floor to
it when it starts (the boot keeps 2 MB, so no process collects while
booting; an operator's `SPINEL_GC_THRESHOLD_KB` is kept). A collection
that waited for a core costs nothing on that clock, so the pace does not
follow the machine's load. The pipelined hello gets 2 MB back (12,346
instructions a request against 12,365, 143 collections against 142). So
does the page app, mostly: its collections take more than 1.5% of its
CPU in 512 KB, which the instruction counts above, 5-15% apart from
round to round, could not show; page_run.rb's default pool peaked at
74.4 / 77.0 MB against 78.7 / 78.2 (load 83-141). The 47-49 MB of a
fixed 512 KB room wait for the Spinel change that makes a collection's
fixed cost small. (A first version paced by the CPU
between collections, 20 ms: a page collects every few milliseconds of
CPU in 512 KB however cheap each collection is, so it went to 2 MB too,
a trigger of 2.5-2.6 MB against 2.0 before, and the page app's peak
rose to 72 MB against 61-65.) Every second cycle stays full
(`SPINEL_GC_FULL_INTERVAL=2`): at 256 KB a full every 8th cycle peaked
at 50 MB, the runtime's adaptive cadence at 65-113 MB (promoted
in-flight garbage).

### 19. Under load on 0.1.0.alpha6: one malloc magazine, JSON at its size, and what is left

Measured on 0.1.0.alpha6 (a78cce59) against C and Rust with the
harnesses' own 64-connection cells (`bench/run.rb`, `page_run.rb`,
`crud_run.rb`; p=1 and p=16), three interleaved rounds with the
machine's three build lanes held (load average 21-44 from work outside
them; the last row from a second set of three rounds at 45-98, where
0.1.0.alpha6 measured 35.89-36.43, 78.85-79.97 and 75.50-78.28 MB and
one magazine 36.08-36.41, 74.75-77.80 and 69.69-71.66):

| peak footprint, MB | hello | page | CRUD |
|---|--:|--:|--:|
| C (threads) | 2.88-3.42 | 6.72-7.02 | 4.33-4.61 |
| Rust (threads) | 7.98-8.58 | 6.95-7.16 | 7.70-7.84 |
| Rusp 0.1.0.alpha6 | 37.35-37.75 | 77.97-79.64 | 74.38-75.88 |
| + one malloc magazine | 36.19-36.33 | 75.52-77.05 | 69.47-72.93 |
| + JSON documents at their last size | 36.27-36.38 | 53.68-55.68 | 54.66-55.64 |

Every rival here is one process with threads; Rusp is a master and
eight workers under these cells (the controller's probes keep each step
that raises the rate). A worker under load (hello, `footprint -p`):
the slab 0.8-2.6 MB, the binary's statics 0.5 MB (23 dirty 16 KB pages
holding 253 KB of small globals between large zero-fill arrays), malloc
0.4-0.6 MB, page tables 0.26 MB, the system libraries' data and the dyld
cache's unused area 0.35 MB. An empty forked process is 1.1-1.3 MB (the
lean master: 1.13): nine processes are 10 MB before they hold anything.

**One malloc magazine** (`lean_master.rb`, `lm_one_magazine`). macOS's
allocator keeps a magazine per CPU and picks it by the CPU the thread is
on; a worker's one thread, moved from core to core, used all eight, each
with its own regions and metadata. With `MallocMaxMagazines=1` Malloc
Metadata went 3.2-3.3 -> 1.6-1.7 MB over nine processes and Malloc Tiny
0.9-1.3 -> 0.7-0.9 (Malloc Small +0.4-0.6): 2.5 MB on page and 4.5 MB
on CRUD at the peak (2-5 MB in the second set), at the same requests a
second; hello 1.4 MB in the first set and nothing in the second (its peak
is the collector's room, below). The
allocator reads the setting once, when the process starts, so the
master runs the program again with it before it forks (one exec before
the first child; a solo process passes it in the environment it hands
over with, and stays as it was started). An operator's own
`MallocMaxMagazines` is kept.

**JSON documents at their last size** (`StreamJson#size_hint`,
`JsonPlan#array_hint` and `#record_hint`). `Relation#to_json_with` built
the page app's 12 KB document from a few bytes by doubling: every request
left a chain of 1.25, 2.5, 5, 10 and 20 KB payloads, retired, freed only
by a full collection, and not counted toward the collector's trigger (the
pinned Spinel counts retired payloads against a 16 MB budget). `heap` on a
worker found 25 such chains at a time, 2.1 MB live in a malloc zone of 5
MB that macOS does not give back. Each document now reserves the size of
the last one written with its plan, as templates already did
(`Escape.view_begin`): the JSON cell alone, 8 workers, 56.9 -> 35 MB
(Malloc Small 36.3 -> 14.1 MB) at the same requests a second; at the
harnesses' peak page 77.3 -> 54.7 MB and CRUD 71.2 -> 55.3 (medians of
three rounds), CPU per request unchanged on page (50-53 us) and lower on
CRUD (68.6 -> 67.0 us, 16.4k -> 21.2k requests a second in those rounds).

**WebSockets: no worker that can take no socket** (`ElasticControl#tick`).
A WebSocket stays on the worker that holds it, and upgrades are placed on
the first `RUSP_WS_WORKERS` (4) workers (`EventLoop#ws_target`), which all
accept while sockets are open. The controller still probed a saturated
WebSocket load like an HTTP one, to every worker at once, and kept the
step whatever the rate did: on bench/fresh's app with 1,000 echoing
sockets the server went from 2 processes to 9, four of them at 2.4 MB
holding no socket (the rate went 36.8k -> 35.6k/s across the probe). Now a
WebSocket load is probed only while sockets arrive, no further than the
workers they go to, and a step counts only if the rate rose or the slots
past those took new sockets. Footprint 4.5 s into each load (busy machine),
0.1.0.alpha6 -> now, with Bun's peak beside it:

| | echo1k | echo10k | fanout1k | fanout10k |
|---|--:|--:|--:|--:|
| 0.1.0.alpha6 | 25.4-26.4 MB (9 processes) | 31.5 | 26.4 | 32.6 |
| now | 14.3-15.2 MB (5 processes) | 20.2-20.6 | 15.5-15.7 | 22.0 |
| Bun (bench/fresh COST.md) | 17.8 | 33.9 | 17.4 | 24.0 |

What is left is the four socket workers a WebSocket load gets at once,
~3.6 MB each under echo load (2.4 MB of process after boot, the rest the
collector's room and buffers). With fewer of them (echo1k, three runs
each, messages in 6 s): two workers ~10 MB and 444-578k messages, one
worker 6.2 MB and 370-426k, against 557-626k with four.

**Not kept.** A 256 KB collector room (`RUSP_GC_HEADROOM_KB=256`): hello
36.21-36.36 MB and CRUD 69.99-73.69 against 36.19-36.33 and 69.47-72.93,
page 73.6-77.25 against 75.52-77.05: within the rounds' spread.

**What is left** on hello: the p=16 cells, where each worker serves
~140k requests a second and its collector room is paced to its 2 MB
ceiling (collections would take more than 1.5% of the loop's CPU in
less): the slab goes from ~1.1 to ~2.6 MB a worker. A pipelined hello
request allocates ~800 bytes (its controller 256, the Request 208, a
`Hash(Symbol)` 128, the Response 72, strings): half of that would halve
the room the pace asks for. Beyond it the floor is structural: nine
processes' page tables, statics and allocator metadata are ~10 MB,
twice Rust's whole peak; a Rust-sized peak needs one process serving
every core, which Spinel's threaded runtime does at two thirds of the
throughput today ("Threads instead of processes").

### Spinel proposal: one body for an inherited class method that calls an override

In the page app, every model class has its own copy of dozens of the
record layer's class methods: Room 59.8 KB (98 methods), User 58.6 KB
(93), Message 50.0 KB (74), ApplicationRecord 30.7 KB (69), on top of the
generic copies in Record (453 KB). Spinel copies an inherited class
method into each subclass whose chain overrides a class method the body
calls on self, directly or through other methods (`table_name`,
`columns`, the generated attribute readers and the like). A model app
overrides several of these in every model, so almost everything that
reaches one is copied once per model.

Minimal repro (`spinel subclass.rb -c -o subclass.c`):

```ruby
class Base
  def self.table_name = "base"
  def self.load_rows(n)
    rows = []
    i = 0
    while i < n
      rows << table_name + ":" + i.to_s
      i += 1
    end
    rows
  end
end
class Room < Base; def self.table_name = "rooms"; end
class User < Base; def self.table_name = "users"; end
class Message < Base; end
puts Room.load_rows(2).size + User.load_rows(3).size + Message.load_rows(1).size
```

The generated C has `sp_Base_s_load_rows(sp_Class _sp_cls, n)`, which
Message uses, plus full copies `sp_Room_s_load_rows(n)` and
`sp_User_s_load_rows(n)`. The copies differ only in the one call
`table_name`, which each binds statically to its own class's override. The
decision is in `src/analyze_scope.c`, `cmethod_needs_specialization_own`:

```c
if (cmethod_reaches_override(c, mi, ci, def_cls, 0)) need = 1;
```

Proposed change (not applied to the pinned Spinel):

1. In `cmethod_needs_specialization_own`, when the override is the only
   reason (no `new`/`allocate`, no class-level `@ivar`, no computed
   `send`), and every override of each reached name returns the same C
   type and takes the same parameter types as the definer's, answer 0:
   keep one body.
2. In codegen of a receiverless call inside a generic class-method body
   (the one that takes `_sp_cls`), when the callee has overrides below
   the definer, emit a switch on `_sp_cls.id` with one arm per overriding
   class and the definer's method as the default:

   ```c
   switch (_sp_cls.id) { case SP_CLS_Room: t = sp_Room_s_table_name(); break;
                         case SP_CLS_User: t = sp_User_s_table_name(); break;
                         default:          t = sp_Base_s_table_name(_sp_cls); }
   ```

   This is the class-side twin of the existing `sp_pd_*` dispatchers: a few
   instructions per call against a full copy of the caller per subclass.
3. Keep the copy where it pays: a body under a small size threshold
   (where inlining the override matters), or a method the profile marks
   hot. A `# spinel: specialize` annotation could force it.

Estimated effect on the page app: the four per-model sets (~200 KB) shrink
to the switches. Each copied method keeps one generic body, and the
generic bodies are already linked because Record and ApplicationRecord use
them.

### Spinel proposal: string tables as offsets, and a warning for reflective names

1. **Offsets instead of pointers.** Spinel's generated and runtime tables
   of names are arrays of `const char *`: `sp_fzl_all` and `__fzl`
   (frozen literals), `sp_sym_names`, the `sp_gen_responds_*` tables,
   `sp_encoding_names`, `sp_sock_constants` and `SP_ERRNO_TAB`. They make
   up most of a hello binary's 8,600 load-time fixups. As one string pool
   plus `uint32_t` offsets they need no fixups, take half the space, and
   their pages stay clean and shared between processes, not dirtied by
   dyld in each one. Each fixup costs only about 2 ns, so this is about
   size and shared pages rather than time.
2. **A warning for reflective names.** A call named `methods`,
   `public_methods` or `instance_variables` on a receiver Spinel cannot
   type to one class makes Spinel emit that table for every class. In
   Rusp's page app that was 347 KB and 38,000 fixups, from an attribute
   reader that happened to be called `methods`. A warning naming the call
   site, or tables limited to the classes that can reach it, would have
   caught it.

### Spinel proposals: a smaller idle process

Measured on hello (master `6c98562` + `d4ca41f`), per process at idle, with
`footprint` (KB):

| category | master | worker 0 | an empty C process (`pause()`) |
|---|--:|--:|--:|
| Untagged (Spinel's GC slabs, 136 regions) | 736 | 480 at start, 512-544 after requests | 32 |
| __DATA (the program's data pages, dirtied) | 449 | 387 (already at start, before any request) | 80 |
| Malloc Metadata + Small + Tiny | 672 | 656 | 432 |
| page table, system libraries' data, dyld, stack | about 600 | about 540 | about 560 |
| **total** | **about 2,500** | **about 2,100** | **about 1,100 (1,480 phys_footprint)** |

Calling `GC.start`, then `malloc_zone_pressure_relief`, then re-mapping the
text in the master after it forks saves 30 KB (2,528 to 2,496 KB).
Rusp cannot release the rest: the master is the fork template for
every later worker, so it keeps its booted heap, and Spinel keeps its slab
regions. Three Spinel changes would cut both processes:

1. **Hand empty slab pages back to the OS.** About 0.5-0.7 MB of slabs
   per process hold about 0.2 MB of live objects (`SPINEL_GC_STATS` in
   section 7: 0.4 MB live in a busy worker against about 1.5 MB of slab).
   After a full collection, a page with no live object would be
   `madvise(MADV_FREE_REUSABLE)` (macOS) or `MADV_DONTNEED` (Linux),
   keeping one page per size class. This is about 0.3-0.5 MB per process.
2. **Keep mark bits for static objects outside them.** A forked worker
   already has 387 KB of __DATA dirty before its first request, against
   80 KB for an empty program; the master has 449 KB. Frozen literals and
   the program's static objects live in __DATA, and their mark bits are
   written in place, so every collection copies those pages into each
   process. A side bitmap for objects in the static range (one bit per
   16 bytes: about 3 KB for 400 KB of __DATA) leaves the pages clean and
   shared. This is about 0.3 MB per process. The Spinel memory session's
   static-literal-mark branch may already do this; I could not find it in a
   local checkout.
3. **Write fewer tables at boot.** Before `main`, hello runs 19.4 M
   instructions against 14.2 M for an empty Spinel program and 10.1 M for
   an empty C one (the minimum of 9 runs, with `/usr/bin/time -l`). Page
   faults (284 against 276 page reclaims) and pointer fixups (about 8
   instructions each: cutting 38,000 of them saved 0.3 M) do not explain
   the extra 5 M. Spinel's static initializers do run before `main`:
   `sp_gc_install_tu_hooks`, `sp_json_install_hooks`,
   `sp_exc_install_at_exit`, `sp_exc_depths_agree`, `sp_gc_debug_env`,
   `sp_alloc_install_hooks`, `sp_alloc_report_boot` and
   `sp_char_cache_fill`, plus Rusp's `rusp_runtime_defaults`. Timing each
   one, and moving table fills to first use, should show where the 5 M
   goes.

## Results

The four harnesses, run the same evening through `bench/lock.sh` on the
build before these changes (Rusp only) and on the current build (every
server); RSS / footprint, MB. The published column is the earlier
`bench/*results*.md` (RSS only, a quieter machine).

| Row | Published | Before | After | Best rival (after run) |
|---|--:|--:|--:|--:|
| Page, idle | 47.6 | 38.3 / 20.3 | 49.6 / 24.0 ¹ | Rust 3.9 / 2.6 |
| Page, after load | 231.5 | 252.8 / 216.3 | 112.9 / 91.6 | Rust 7.5 / 6.0 |
| CRUD, idle | 37.7 | 30.8 / 20.9 | 31.1 / 20.8 | Rust 2.4 / 1.4 |
| CRUD, after load | 139.2 | 99.3 / 70.5 ² | 105.6 / 67.2 ² | Rust 9.6 / 6.4 |
| Hello, idle | 28.6 | 27.6 / 17.5 | 27.7 / 17.6 | Rust 4.4 / 2.7 (C 1.7 / 1.3) |
| Hello, under load | 57 | 51.6 / 45.4 | 41.7 / 36.3 | Rust 8.5 / 7.5 (C 3.4 / 3.6) |
| WebSockets, idle | 25.9 | 25.9 / 17.6 | 26.3 / 17.8 | Rust 2.7 / 2.0 (C 1.8 / 1.3) |
| WebSockets, 5,000 sockets | 48 | 48.9 / 36.3 | 48.1 / 35.2 | Bun 29.5 / 10.6 (Go 292, Rust 650) |
| Page, 17 s after load | — | 53.6 / 86.5 ³ | 33.9 / 18.7 | |
| CRUD, 5–17 s after load | — | 140.2 / 90.4 (+5 s) ³ | 35.8 / 21.7 (+17 s) | |

¹ "Idle" in `page_run.rb` is measured 0.5 s after the validation
requests, on the same process; the after run had load average 76 and a
180 ms startup. Controlled (one machine state, 40 requests then 0.5 s,
three starts each): before 44.6–45.2 MB RSS / 22.9–23.9 MB footprint,
after 39.8–46.2 / 21.2–23.8.
² One 6 s run each; interleaved runs of the same two builds (both servers
up, peak over six rounds) gave 138 → 102 MB RSS and 98 → 65 MB footprint.
³ Before recycling (page: with the GC change, the series above). Only RSS falls, by compression; the footprint stays.

Against the rivals in the after run: with 5,000 WebSockets Rusp beats
every rival but Bun (Go 292 MB and Rust 650 MB there: a task and buffers
per socket); it beats Phoenix on every row by footprint (the
BEAM's RSS swung with compression under the machine's memory pressure),
Node on both WebSocket rows, Go fasthttp on hello under load by RSS. It
does not beat Rust, Go or Bun on the idle rows or on the page and CRUD
after-load rows; see the next section for why.

## Results, round 2 (on-demand workers)

`bench/run.rb`, `bench/page_run.rb` and `bench/crud_run.rb`, every server,
then the build before this round (Rusp only), through `bench/lock.sh` on
2026-12-24 04:00 UTC. The machine was far from quiet (load average 67-92,
another agent's benchmark overlapping part of the run), so the
throughput columns of those files are noise; the memory and startup
columns are what this round is about. Startup is now spawn to the first
HTTP response, the second start of each binary, polled every 0.2 ms
(`Mem.start_server`); "+15 s" is 15 s after the last load cell. RSS /
footprint, MB.

| Hello (`/`, `/json`, `/users/42`) | Binary | Startup | Idle | Under load | +15 s |
|---|--:|--:|--:|--:|--:|
| Rusp, before | 2.6 | 16.6 ms | 26.0 / 23.3 | 42.9 / 35.1 | 28.4 / 35.2 |
| **Rusp, after** | 2.6 ² | **9.5 ms** | **5.7 / 4.2** | **25.4 / 18.3** | **5.4 / 5.2** |
| C (kqueue) | 0.05 | 10.4 ms | 1.0 / 1.5 | 2.2 / 2.6 | 0.8 / 1.6 |
| Rust actix-web | 2.6 | 10.4 ms | 4.4 / 2.7 | 7.5 / 7.7 | 2.0 / 7.7 |
| Go fasthttp | 7.9 | 31.8 ms | 8.7 / 4.5 | 32.5 / 14.9 | 9.0 / 14.9 |
| Go net/http | 7.6 | 17.0 ms | 9.1 / 3.6 | 23.5 / 15.5 | 8.6 / 15.5 |

| Page (`/rooms/1`, `.json`) | Binary | Startup | Idle | After load | +15 s |
|---|--:|--:|--:|--:|--:|
| Rusp, before | 8.2 | 23.2 ms | 49.4 / 27.6 | 97.5 / 71.6 | 39.5 / 24.1 |
| **Rusp, after** | 8.2 | **12.5 ms** | **14.4 / 5.8** | **76.9 / 50.2** | **8.6 / 5.3** |
| C (kqueue + sqlite3) | 0.04 | 14.3 ms | 4.3 / 3.7 | 5.4 / 7.2 | 1.0 / 7.2 |
| Rust (axum + rusqlite) | 0.86 | 10.1 ms | 3.7 / 2.6 | 4.6 / 6.2 | 1.5 / 6.2 |
| Go (net/http + go-sqlite3) | 11.1 | 16.2 ms | 12.1 / 4.1 | 22.7 / 19.8 | 10.1 / 19.8 |
| Phoenix (Bandit + Ecto) | release | 3,590 ms | 14.3 / 132.7 | 66.3 / 176.5 | 15.9 / 157.5 |

| CRUD (`crudload` mix) | Binary | Startup | Idle | After load | +15 s |
|---|--:|--:|--:|--:|--:|
| Rusp, before | 8.2 | 15.8 ms | 46.1 / 26.9 | 104.1 / 60.5 | 39.2 / 30.6 |
| **Rusp, after** | 8.2 | 22.1 ms ¹ | **10.7 / 4.9** | **67.2 / 34.5** | **7.3 / 5.3** |
| C (kqueue + sqlite3) | 0.05 | 12.9 ms | 4.4 / 3.8 | 9.0 / 4.6 | 1.1 / 4.6 |
| Rust (axum + rusqlite) | 0.94 | 6.7 ms | 2.5 / 1.5 | 9.1 / 6.8 | 1.6 / 6.8 |
| Go (net/http + go-sqlite3) | 11.5 | 25.4 ms | 11.8 / 3.8 | 28.5 / 17.5 | 26.1 / 17.4 |
| Phoenix (Bandit + Ecto) | release | 2,539 ms | 102.4 / 150.0 | 155.1 / 193.3 | 52.4 / 171.0 |

² 2.2 (2,343,416 bytes) once section 5 leaves out the WebSocket paths,
after this run; Rust's is 2,709,744 bytes.

¹ A database app still forks its database-setup child before it listens;
the two CRUD startups are one sample each on this machine (15.8 vs 22.1 ms
is inside its spread: hello's ran 9.5-16.6 ms across the evening).

Bun was not measured: the pinned Bun in `bench/bun-runtime` is a broken
symlink in this checkout and the Bun on PATH failed every request of the
hello cells and served 404 for the page app. Its earlier published numbers:
hello 119 ms / 12.3 MB idle, page and CRUD 12-20 MB idle. Phoenix hello's
release is likewise missing here (its earlier numbers: far behind on
memory).

What changed for each row: idle is two processes instead of nine (or ten
with the job runner); under load the workers the load needs, which for
these CPU-bound benchmarks is all of them, but each starts from a heap
without the 400 KB `LENGTHS` table; "+15 s" is the master and worker 0
again, worker 0 recycled (section 2) when the load grew it past 4 MB. The
footprint 15 s after load (5.2-5.3 MB) is now below Rust's (6.2-7.7 MB) and
C's on page (7.2 MB), Go's (15-20 MB) and Phoenix's on every app: those
servers keep their allocator's high-water mark, and their RSS fell only
because the kernel compressed their idle pages under the machine's memory
pressure (the footprint, which counts compressed pages, did not move).

Rusp beats Go, Bun and Phoenix on idle memory in every app, and every
server on footprint 15 s after load except C on hello and CRUD (1.6 /
4.6 MB). It does not beat Rust or C on idle: two Spinel processes cost
~2.1 MB of footprint and ~3 MB of RSS each (see "What is left"). Under
load it does not beat Rust or C either: eight workers each carry their
own heap, allocator and SQLite cache.

Startup: Rusp's spawn-to-first-response is 9.5-12.5 ms in this run and
6-9 ms on a quieter moment with a C probe (posix_spawn, 0.2 ms poll; C
3.9-4.9 ms, Rust 4.2-5.1 ms, Go 9.5-12.7 ms). Of Rusp's: ~3.3 ms is
exec + dyld (an empty C program takes the same), ~1 ms the program's
top-level code and boot, ~0.6 ms from boot to listen, 0.5-2 ms the fork of
the first worker (depending on the machine's load) and ~0.5 ms that
worker's setup before it accepts.

## Peak memory under load (round 3)

Campfire (`bench/campfire/compare.rb`, 4 workers) was the worst case: the
1,000-client WebSocket fan-out peaked at 2.6 GB against 108-143 MB for the
Go and Rust ports, and posting at 582 MB against Elixir's 117 MB.

### What grew

* **Fan-out: a copy of every broadcast frame per slow socket.** A broadcast
  is one frame that idle sockets share, but a socket still writing earlier
  frames had the new one appended to a buffer of its own. Four closed-loop
  posters produce frames faster than a thousand clients on the same
  machine read them, so every socket queued copies up to `WS_MAX_QUEUE`
  (8 MB). `heap` on a worker at the peak (a re-signed, debuggable copy of
  the binary): 50 blocks of 2,992 KB -- one per socket of that worker --
  whose bytes were `RoomMessagesChannel` "append" frames, plus their
  growth chains (16, 24, 48, 96, 192 KB blocks, each step a fresh block;
  Spinel retires a grown String's old payload until the next full mark).
  Freed, they stayed: macOS keeps the pages (`Malloc Small (empty)`, 215 MB
  resident in one worker).
* **Posting: caches full of dead pages.** `Rusp::PageCache` kept up to
  64 MiB a process, entries keyed by `DB.version`; every post moves the
  version, so after a burst of posts each worker held 64 MiB of pages that
  could never be served again. Campfire's per-worker message fragment
  cache allowed 32 MB more.

### Changes

1. **Broadcast frames are queued by reference** (`Connection#q`,
   `EventLoop#ws_flush_queue`). A frame for a socket that is already
   writing goes into its queue as the same frozen String every other
   socket holds; bytes of the socket's own (a `transmit`, a confirmation)
   go into one own buffer at the end of the queue. The writer gathers the
   rest of `out` and the queued frames into one loop-wide buffer, up to
   64 KB, for each write. A socket's queue now costs 8 bytes a frame, and
   the frames once.
2. **Backpressure on broadcasting requests** (`bp_hold`, `bp_update`).
   When a loop's WebSockets have more than `RUSP_WS_BACKLOG_KB` (4096)
   queued (at most 256 KB counted per socket; one that has written
   nothing for 10 s counts no more), the loop sets its flag in the hub and
   the answer of any request that broadcast to a backlogged worker is held
   with its broadcasts -- also a whole group commit's answers -- until the
   sockets are back under a quarter of it. Reads and requests that
   broadcast nothing are never held, nothing is dropped, and answers still
   precede their broadcasts. A worker that is behind also drains the hub
   one ring-load a pass instead of sixteen, so the backlog stays in the
   rings (whose writers are then held, `bp_hub_behind`) rather than in its
   sockets' queues.
3. **PageCache drops a version's entries when a newer one is stored**
   (every entry has the version current when it was stored, so once the
   database moved none can be served), and holds 16 MiB a process by
   default instead of 64 (`RUSP_PAGE_CACHE_MB`). (The measured build also
   capped Campfire's own fragment cache at 4 MB a worker; that is the app's
   code, not the framework's, and was taken back out afterwards: the app
   allows its fragments 32 MB a worker.)
4. **Pages render into the loop's scratch buffer** (`render_template_into`),
   as `render json:` already did: one page-sized String less per request
   (the layout's output), copied into the output buffer and reused.
   `Response#body` still hands a String of its own to anything that reads
   it (PageCache, gzip).
5. **A quiet loop drops its grown buffers** (output, scratch, the WebSocket
   buffer pool) before the collection that follows a burst.
6. **`RUSP_GC_BUSY_KB`**: the collector's floor while a loop is answering
   requests, back to the runtime's own after a quiet second
   (`rusp_gc_floor_kb` sets Spinel's `sp_gc_threshold_init`). Off by default;
   see the A/B below.

### Results

One locked session on 2026-12-25 (09:19-09:48 EST, load average 40-50,
other agents building): `bench/campfire/compare.rb` with master 4a06855
(`rusp`) and this branch (`ruspnew`, a second start script pointing at the
other binary) interleaved with the Go, Rust and Elixir ports, 3 rounds,
every response and write validated; then `afterload.rb` (page: `/rooms/1`
and its JSON at 64 connections, 1 and 16 pipelined; CRUD: `crudload` at 64
for 5 s), 3 rounds interleaved with the Rust servers. Peak RSS is summed
over the process group (Campfire: master, 4 workers, job runner); footprint
(fp) as above.

**Campfire, posting** (`post_message`, 256 clients, 8 s):

| | req/s | p99 ms | CPU ms/req | peak RSS MiB |
|---|--:|--:|--:|--:|
| Rusp master | 2,558 | 231 | 0.286 | 554 |
| **Rusp, this round** | **2,497** | **189** | 0.293 | **196** |
| Go | 1,269 | 905 | 1.192 | 164 |
| Rust | 680 | 441 | 1.269 | 123 |
| Elixir | 169 | 1,834 | 5.332 | 237 |

**Campfire, 1,000-client WebSocket fan-out** (30 paced posts, then 4
closed-loop posters for 8 s; every post delivered to every client):

| | delivered msgs/s | paced p50 / p99 ms | CPU µs/delivery | connected RSS MiB | peak RSS MiB |
|---|--:|--:|--:|--:|--:|
| Rusp master | 83 | 13.1 / 21.6 | 8.46 | 74 | 2,182 (1,329 and 2,181; one round failed) |
| **Rusp, this round** | **149** | **12.0 / 17.2** | **5.65** | 74 | **123** (100-123) |
| Go | 63 | 21.3 / 57.1 | 24.78 | 104 | 143 |
| Rust | -- | -- | -- | -- | (all 3 rounds failed: 174-929 subscriptions refused) |
| Elixir | 13 | 65.4 / 247.6 | 92.18 | 293 | 320 |

Here the queue by reference did the work: with frames no longer copied the
writes kept up, and a diagnostic build logging the backpressure state
(smoke runs, not locked) never saw a worker reach the 4 MB mark. The
backpressure is what bounds a client that really cannot keep up: a probe
(200 subscribers reading through one Ruby thread, 4 closed-loop HTTP
posters, 4 workers) peaked at 1,505 MB on 99ffe80, 46 MB with the
backpressure alone and 27 MB with the queue by reference too, every post
delivered to every client in order.

**Page and CRUD right after load** (footprint MB, 9 processes for Rusp):

| | p16 `/rooms/1` req/s | p99 ms | peak fp | fp after load | fp 15 s later |
|---|--:|--:|--:|--:|--:|
| Page, Rusp master | 48,836-55,977 | 137-155 | 57.6-58.3 | 57.7-58.3 | 9.7-9.9 |
| **Page, this round** | 39,137-56,153 | 141-250 | **53.2-55.9** | **53.2-55.9** | 9.7-9.8 |
| Page, Rust | 24,048-38,437 | 110-244 | 6.0-6.7 | 5.7-5.8 | |
| | crud req/s | p99 ms | | | |
| CRUD, Rusp master | 8,180-8,475 | 33-72 | 45.7-47.4 | 45.8-47.4 | 5.8-11.1 |
| **CRUD, this round** | 7,269-9,357 | 38-105 | **44.5-46.8** | **44.6-46.9** | 5.9-11.3 |
| CRUD, Rust | 23,767-31,642 | 12-21 | 7.5-7.8 | 6.6-6.7 | |

(The CRUD rate of both Rusp builds is a third of what 99ffe80 answered on
the same harness that morning, 17,135-29,471 req/s: something on master
between 99ffe80 and 4a06855, not in this round. Campfire's room page on
4a06855 also renders on every request in a smoke run, 5,000 req/s at
0.55 ms CPU, against 32,000 for a build of 99ffe80.)

**WebSocket micro-benchmark** (`examples/wsbench`, `wsload`, two rounds;
99ffe80 against this branch): echo at 64 connections 26,353-28,207 ->
30,783-32,103 msg/s; fan-out to 1,000 subscribers 325,622-325,916 ->
223,198-325,621 msg/s (one of the two runs slower) at 32.3-32.8 -> 18.8-22.8
MB peak footprint; 5,000 held sockets 35.5-39.3 -> 20.9-27.8 MB.

**`RUSP_GC_BUSY_KB`** (CRUD, one start each): 0 -> 8,521 req/s, 44.2 MB
peak footprint; 1024 -> 8,240, 50.3 MB; 4096 -> 8,733, 85.7 MB. More
memory, no measurable speed: left off by default (the setting stays for an
app that measures otherwise).

### Threads instead of processes: not the default

The question was whether one process with N event-loop threads
(`require "rusp/server/threads"`, `RUSP_WORKERS=1 RUSP_THREADS=8`) should
replace the process per core, for its memory (one heap, one allocator,
one floor instead of eight). Measured through `bench/lock.sh` on
2026-12-25 (load average 6-13), 99ffe80, three starts each, `afterload.rb`
(64 connections; hello `/users/42`, the page app `/rooms/1` and its JSON,
each 1 and 16 pipelined):

| | processes (default) | threads (1 x 8) |
|---|--:|--:|
| hello x1: req/s, p99 | 100,800-102,960, 1.5 ms | 74,573-76,231, 4.1-8.7 ms |
| hello x16: req/s, p99 | 1,396,186-1,422,712, 2.5-4.6 ms | 487,292-549,607, 7.6-12.6 ms |
| hello: peak footprint, right after load | 18.2-18.6 MB, 11.8-14.4 MB | 33.8-34.9 MB, the same |
| hello: 15 s later | 4.6-4.7 MB | 33.8-34.7 MB |
| page `/rooms/1` x16: req/s, p99 | 93,553-117,962, 34-48 ms | 24,116-31,658, 74-198 ms |
| page: errors in 16 s of load | 0 | 325-457 |
| page: peak footprint | 57.2-60.1 MB | 58.2-62.0 MB |

Threads lose on every row: a third of the requests a second, two to four
times the p99, and no memory won -- the threaded runtime keeps a larger
heap per process than eight single-threaded workers keep together, and
nothing hands it back (recycling and on-demand workers are per process).
The page app also failed requests under threads. Why:

* **Spinel's threaded runtime costs per operation, on one thread.** A
  minimal repro (`work.rb`: build a small response String, a Hash and an
  Array per "request", 5 million times), the same code linked with and
  without `Thread`: 144-146 ns/op single-threaded, 230 ns/op on the
  threaded runtime with one thread (1.58x), 452 ns per op per thread with
  4 threads and 922-930 ns with 8 -- 8.7 million ops/s with 8 cores
  against 6.9 million with one. A profile of the one-thread case puts 29%
  of its samples in the collector's stop-the-world handshake (a
  `pthread_cond_broadcast` to wake every idle helper worker, kqueue kicks,
  the sweep handed to workers) against 16% of collection in the
  single-threaded build, and 10% in `_tlv_get_addr`: on macOS every
  thread-local access (`SP_TLS`: the GC root stack each frame pushes, the
  string caches, the allocation pools) is a call through a TLV
  descriptor, whatever `-ftls-model=initial-exec` asks. Proposed to
  Spinel (not applied; Spinel is pinned): load the thread-local block's
  address once per function (or keep it in a register-pinned context
  argument) instead of per access; skip the broadcast to workers that are
  idle outside the world (they are already counted parked); and give each
  worker its own young generation, collected without stopping the others,
  so that eight loops do not stop each other on every minor cycle.
* **Rusp's shared state is per process.** The broadcast path delivers
  through `$rusp_loop`, which is loop 0: a broadcast reaches only the
  subscribers on the first loop, from whichever thread made it (a data
  race on loop 0's tables); the deferred-broadcast lists, `$rusp_in_pass`,
  `PageCache::ENTRIES` and the view caches are globals every loop writes
  without a lock (Spinel's containers are not thread-safe); SQLite is
  built with `SQLITE_THREADSAFE=0`, so the one connection is shared under
  `Rusp.synchronize`, serializing every query; elastic workers, recycling
  and on-demand workers are off with threads. Each is fixable (per-loop
  broadcast inboxes and deferred lists, a connection per loop with
  `THREADSAFE=2`, per-loop caches), but none would recover the runtime's
  1.6-3x.
* **Crash isolation.** A fault in one loop takes the process and all its
  connections; with processes it takes one core's share.

Kept: one single-threaded worker process per core, the supervisor
restarting any that dies. `lib/rusp/server/threads.rb` stays opt-in (for
apps that must share in-process state); a loop that returned because the
server is stopping is no longer restarted at shutdown.

## Peak memory under load (round 4: posting)

Round 3 left Campfire's posting peak (`compare.rb`, `post_message` at 256
clients) at 196 MiB against Rust's 123. This round looked at what a
posting worker holds and at what Rusp itself makes per post.

### What the profile showed

A debuggable copy of the round-3 binary, one posting worker stopped
(`SIGSTOP`) at its peak, `heap --addresses` for every block of 4 KB and up
and the first bytes of each read with `lldb` (smoke runs: no lock, load
average 170-400, memory pressure high enough that `vmmap` showed pages
compressed):

* **12.9 MB malloc'd, 7.6 MB of Spinel slabs, 5.7-11.5 MB of the binary's
  text resident.** In the malloc'd part: 461 blocks of 16 KB holding one
  message's HTML each (9.3 KB in a 16 KB block: a String built by
  appending, `+"" <<`, grows by doubling) -- the app's own fragment cache,
  which it allows 32 MB a worker and which is not the framework's to
  change; **23 blocks of 112 KB, 2.6 MB, each an 11.6 KB JSON string**:
  the broadcast payload of a message (`Rusp.broadcast` ->
  `JSON.generate`), grown for the worst case (six bytes per byte) and then
  doubled by the runtime; 107 blocks of 10 KB; a 512 KB array of
  pointers (the runtime's list of retired payloads, below); the message
  actions' HTML (7 KB blocks); the 64 KB read buffer.
* **The collector lets a worker reach two to three times its live
  bytes.** `SPINEL_GC_STATS=1`: live 2-17 MB per worker during the run,
  trigger up to 27 MB. The runtime's rule is twice the survivors, or twice
  the bytes before the cycle when a cycle freed little (a minor cycle that
  finds the old generation full of garbage), so the trigger ratchets. The
  collector itself is cheap here: 0.7-1.8% of the wall time, 0.5-1.4 ms a
  cycle, 140-180 cycles a worker in a 6 s sample.
* **What a cycle does not count.** A String that grows retires its old
  payload (`sp_fd_retire`); retired payloads are freed only by a full
  cycle and are in no live count until they pass 16 MB. A post's HTML
  built by appending leaves about its final size again in retired
  blocks, so between two full cycles the malloc high-water is the
  trigger plus those.
* Per post Rusp made: the broadcast's JSON (112 KB counted, for a stream
  nobody in the benchmark subscribes to), six unread notices' JSON, the
  response written into the loop's buffer (no copy) and, under group
  commit, one exact copy of it until the COMMIT.

Spinel's own headroom setting, as a probe (`SPINEL_GC_HEADROOM_KB`: the
trigger is the survivors plus at most that much), on the round-3 binary,
three smoke rounds each: peak 131-152 MiB with the default, 102-105 at
1 MB, 94-105 at 2 MB, 104-113 at 4 MB; `SPINEL_GC_FULL_INTERVAL=1` (every
cycle full, so retired payloads go every cycle) 135-140, no better than
the default. The collector's cadence was the lever; the full-cycle
cadence was not.

### Changes

1. **The collector's trigger is what survived plus a quarter of it, at
   least 2 MB more** (`Native.rusp_gc_policy`, installed by each event
   loop; `RUSP_GC_PCT`, `RUSP_GC_HEADROOM_KB`; `RUSP_GC_PCT=0` keeps the
   runtime's rule). Rusp wraps the runtime's retune hook
   (`sp_gc_obj_retune_hook`) and caps the trigger it sets: as often a
   cycle as before for a heap of up to 8 MB, more often above, never the
   "twice what was there before" ratchet. This is the change that moved
   the peak (smoke, posting alone, same binary: off 256-328 MiB, 25%
   123-146, 10% 129-133).
2. **A broadcast nobody subscribes to costs nothing**
   (`EventLoop#listened?`): no JSON, nothing held until the end of the
   pass, when no socket on this loop and no other worker's hub filter
   has the stream. The posting benchmark has no subscriber, so a post
   no longer encodes 11.6 KB of JSON and six unread notices.
3. **JSON, HTML escapes, frames and hub records at their size.** The
   escapers count the escapes and grow once to the exact size (an append
   that is most of the buffer gets its size and an eighth more, not twice
   it); `WS.frame`, `WS.prefixed_frame` and `Hub.record` reserve their
   size first. The broadcast frame every socket shares, and may queue,
   is its size instead of up to twice it; a broadcast's JSON is 12 KB
   instead of 112.
4. **The page cache keeps bodies at their size** (`Escape.fit`), and
   **gzip's match table is one window** (128 KB per process instead of 4
   bytes per byte of the largest page compressed).
5. **Opt-in (`RUSP_TEXT_RELEASE=1`): text pages a process touched once
   are dropped from its resident set** (`Native.rusp_text_release`). Off
   by default: the gain is RSS only (footprint is unchanged), and
   remapping the running program's own code relies on macOS validating
   the code signature of every page it faults back in, which a binary
   signed or loaded another way may not survive. When on: the master once its workers run,
   the job runner when it starts, a worker when its loop starts and when
   it goes quiet. The text segment is mapped again from the program's
   file over itself; the pages stay in the page cache and come back on
   the next call into them, without I/O. This lowers RSS (which counts
   the binary's text once per process) and not footprint (clean pages
   are not in it). Blog example, 2 workers, after load and a quiet
   second: master 3.2-3.3 -> 1.5 MB, workers 3.0-4.1 -> 2.2-2.8 MB;
   Campfire's master in a posting smoke: 8 -> 3 MB.

### Results

One locked session on 2026-12-25 (20:53-21:20 EST, load average 127-194,
other agents compiling), `bench/campfire/compare.rb`, three rounds
interleaved: master 11ceb22 (`rusp`), this branch (`ruspA`: the build
measured had the cap off by default and ran with `RUSP_GC_PCT=25`, the
default now; it also had the text-page release on, since made opt-in,
worth about 5 MB of the posting figure -- the master's boot pages), and
the Go, Rust and Elixir ports as written. Posting,
then the two read routes (`room_show`, `messages_page`) at 256 clients;
then the 1,000-client fan-out, two rounds. Every response and write
validated. (Since 11ceb22 group commit is opt-in, so both Rusp builds
post without it; master's posting peak on this base is much higher than
round 3's 196 MiB, which was measured with group commit on.)

| 256 clients | req/s | p99 ms | CPU ms/req | peak RSS MiB |
|---|--:|--:|--:|--:|
| posting, Rusp master | 1,508 | 778 | 0.905 | 564 (287-564) |
| **posting, this round** | **1,657** | **543** | 0.894 | **350** (269-350) |
| posting, Go | 1,481 | 791 | 1.180 | 163 |
| posting, Rust | 864 | 380 | 1.283 | 116 |
| posting, Elixir | 136 | 2,263 | 5.622 | 156 |
| room page, Rusp master | 2,414 | 402 | 0.536 | 186 |
| **room page, this round** | **2,590** | **266** | 0.577 | **120** |
| room page, Go | 8,519 | 132 | 0.160 | 67 |
| room page, Rust | 12,694 | 144 | 0.091 | 65 |
| room page, Elixir | 791 | 556 | 1.345 | 193 |
| messages page, Rusp master | 35,318 | 97 | 0.029 | 211 |
| **messages page, this round** | **38,042** | **84** | 0.034 | **127** |
| messages page, Go | 7,494 | 180 | 0.161 | 68 |
| messages page, Rust | 10,814 | 136 | 0.092 | 63 |
| messages page, Elixir | 801 | 718 | 1.340 | 133 |

| 1,000-client fan-out | delivered msgs/s | paced p50 / p99 ms | connected RSS MiB | peak RSS MiB |
|---|--:|--:|--:|--:|
| Rusp master | 146-147 | 12.7-16.1 / 19.8-63.4 | 73-74 | 104-112 |
| **this round** | **152-157** | 13.3-17.8 / 51.4-55.4 | 65-66 | **87-88** |
| Go | 74 | 25.5-26.5 / 61.4-81.3 | 101-109 | 142-144 |

No route lost requests a second or p99; CPU per request moved within
the noise on posting (-1%) and rose on the read routes (room page 0.536
-> 0.577 ms, messages page 0.029 -> 0.034: more frequent collections on
a heap that holds the page cache). The posting peak fell by a
third and the read routes' by two fifths, but posting stays above every
port. What is left of it is mostly not the framework's: a posting
worker's live heap at the end of an 8 s sample is 45-53 MB
(`SPINEL_GC_STATS`), about 16 KB for every post it handled -- Campfire's
own message fragment cache (`MESSAGE_FRAGMENTS`, a 9.3 KB String grown
by appending into a 16 KB block per message, cleared at 32 MB of
fragments per worker). Four workers posting 1.9x Rust's rate fill it to
~180 MB within the sample; the cap now adds a quarter on top of that
instead of as much again.

### Tried and not kept (round 4)

* **Shrinking finished HTML in place** (`Rusp.raw` and the page cache
  giving a large String a payload of its size, so an app's cached
  fragment shrinks with it): 3,000 cached 9.3 KB fragments took 77.6 MB
  of footprint against 63.2 MB without. The old payload is retired, not
  freed (a view of it may be held, and the `SafeString` holds the bytes
  it was given), so in a burst both are resident; and a String the
  compiler keeps as a Hash element's handle reaches C as the handle, not
  its bytes. The page cache keeps its copy at the exact size instead
  (`Escape.fit`, commit eb6e9cf).
* **A smaller SQLite page cache** (`PRAGMA cache_size = -512`, 512 KB
  per connection): posting peak 140-180 MiB against 123-146 with the
  same cap (smoke, two rounds): no gain inside the noise. Not kept.
* **Every collection full** (`SPINEL_GC_FULL_INTERVAL=1`, so retired
  payloads go every cycle): 135-140 MiB against 131-152 (smoke). The
  trigger mattered, not the full-cycle cadence.
* **A cap of 10%**: 129-133 MiB against 123-146 at 25% (smoke, posting
  alone) for two and a half times the collections on a large live heap.
  25% kept.
* **`madvise` on the binary's text** (`MADV_DONTNEED`, `MADV_FREE`,
  `MADV_PAGEOUT`, `msync(MS_INVALIDATE)`) to drop pages from a process:
  no effect on macOS (resident size unchanged); mapping the segment
  again from the file is what works (change 5).

### Proposed upstream (Spinel), from round 4

Written down, not applied: Spinel is pinned. Each is something Rusp cannot
do from its own code.

1. **A string arena for payloads of 16 KB and up.** A String's payload is a
   `malloc` block, and every growth past it is a fresh one twice the size
   (`sp_fd_grow_outside`: `need * 2 + 16`). On macOS the allocator keeps
   the pages of the blocks it frees (`Malloc Small (empty)` and the frag
   column of `vmmap`'s zone table: 14 MB of a posting worker's 22 MB), and
   neither `malloc_zone_pressure_relief` nor `MallocSpaceEfficient` gives
   them back at a cost a server can pay. Payloads of 16 KB and up from
   size-classed `mmap` chunks that the runtime owns, with
   `madvise(MADV_FREE_REUSABLE)` on the chunks a full cycle leaves empty
   (or when the program says it is idle), would return what a burst left
   behind without an allocator setting.
2. **Retired payloads counted toward the trigger.** A grown String's old
   payload is retired (`sp_fd_retire`), freed only by a full cycle's
   sweep, and counted nowhere until the retired total passes 16 MB
   (`SP_FD_RETIRED_BUDGET`): a request that builds its page by appending
   leaves its whole growth chain (about the final size again) outside the
   live count, so between two full cycles the malloc high-water is the
   trigger plus that. The retired lists themselves (`r->v`, `r->sz`) grow
   by doubling and never shrink: 512 KB each in a posting worker. Counting
   the retired bytes into `sp_gc_bytes` (and letting the lists shrink
   after a sweep) would bound both.
3. **Page-aligned or lazily mapped large static arrays.** `sp_gc_roots`,
   `sp_gc_remembered`, `sp_alloc_stats`, the exception stacks and
   `sp_bt_line_cache` share 16 KB pages with small, written globals: 17-20
   dirty `__DATA` pages (about 0.3 MB) in every process. In their own
   page-aligned section (or `mmap`ed on first use) only the pages a
   program touches would be dirty.
4. **Frozen-literal mark bits outside the objects.** A collection stamps
   the header of every static frozen String it reaches, so a forked
   worker's first full cycle copies the `__DATA` pages those literals sit
   on. A side bitmap (or a mark epoch kept per page) would leave them
   shared with the master.
5. **Small slab size classes sharing pages.** Each size class takes a 16
   KB slab page of its own at least: 0.2 MB of live objects after boot sit
   in about 0.5 MB of pages, in every process. Packing the rarely used
   classes onto shared pages would save most of the difference.
6. **The xzone allocator's metadata** (`Malloc Metadata` and `Malloc
   Metadata metadata`, about 0.4 MB resident per process, more after a
   burst touches more size classes). A program that allocates its large
   blocks from its own chunks (1.) leaves fewer classes in use, and so
   less of it; Spinel could also ask for the scalable zone's legacy mode
   for processes that allocate little.
7. **Room for what is known.** `s.b` and `+"" << s` give the copy twice
   the room of the original (a 26,000-byte String: 52,016), where `dup`,
   `byteslice`, `String.new(s)` and `+` give it exactly its size; and
   the first growth of an empty String takes twice what the append needs.
   A copy (or a first append) of a known size should get that size.

## Tried and not kept
* **SQLite built with `-Os`** (footprint round 2): 0.31 MB smaller page
  binary, but +3-5% CPU per page request in an interleaved A/B (p=1 HTML
  48.4/50.6 -> 50.8/52.5 µs, JSON 54.6/55.7 -> 56.7). Not kept.
* **SQLite memory-mapped I/O by default** (`SQLITE_DEFAULT_MMAP_SIZE`, 256 MB),
  to keep the database's pages out of each worker's page cache: the page
  app's footprint after load did not move (48.8 / 58.0 MB against 51.6 /
  49.7) and the CRUD mix cost more CPU (92.8 and 86.7 against 76.7 and 54.1 µs, two pairs).
  Not kept.

* **Fewer workers.** `RUSP_WORKERS=4` halves the idle and the after-load
  memory but answered 36% fewer page requests a second (10,960 against
  17,125, same CPU per request); 6 workers, 29% fewer. The load generator
  shares the machine and still Rusp needs all 8 cores. Default kept at one
  worker per core.
* **One worker with threads** (`require "rusp/server/threads"`,
  `RUSP_WORKERS=1 RUSP_THREADS=8`): hello x16 cost 6.8 µs/req against
  2.1 (Spinel's threaded runtime plus one shared event-loop lock) at 275k
  req/s against 957k, and the idle footprint was *higher* (27.9 MB against
  17.3: per-thread stacks and allocator caches); 2 workers x 4 threads,
  41.9 MB idle. A database app would also serialize every SQLite call on
  the worker's one connection. Not a substitute for processes (measured
  again in round 3: "Threads instead of processes" above).
* **Capping a connection's pending output** (`MAX_PENDING_OUT` 1 MB → 64 /
  32 / 16 KB, so pipelined responses are written as they accumulate): no
  memory gained (peak 235 MB against 217) and +6–14% CPU per request.
* **A collection between requests** (an FFI hook at the bottom of the event
  loop collecting when the heap passed 50–75% of its trigger, so that no
  request was in flight when a minor cycle promoted): memory unchanged
  alone, +1.8% CPU with the full-every-2nd setting, and +6–10 MB idle (a
  collection right after fork dirties copy-on-write pages).
* **A smaller SQLite page cache** (`PRAGMA cache_size = -256`, 256 KB per
  connection instead of 2 MB) on CRUD: -3.4 MB footprint, RSS unchanged,
  +6% CPU. **`PRAGMA mmap_size` = 8 MB**: -3 MB footprint, +5% CPU.
* **`SPINEL_GC_HEADROOM_KB=128/256`** (collect at live + 128/256 KB): CRUD
  RSS 132 → 96–100 MB, but +20–40% CPU per request (single runs).
* **`SPINEL_GC_FULL_INTERVAL=1`**: as much memory as every 2nd, +5% CPU.
* **`SPINEL_GC_SLAB=0`** (every object a malloc): more memory and +30%
  CPU.
* **macOS allocator settings** (re-exec with them in the environment):
  `MallocSpaceEfficient=1` cut the page footprint after load from 182 to
  81 MB but not RSS (the pages are marked reusable, not unmapped) and needs
  an extra exec at startup; `MallocAggressiveMadvise`, `MallocDeferredReclaim=0`,
  `MallocXzoneDeferSmall=0`, `MallocXzoneThreadCaching=0`,
  `MallocNanoZone=0`: no consistent gain.
* **Larger GC budgets** (`SPINEL_GC_THRESHOLD_KB=65536`): 28 → 87 MB on
  hello with no speed gain (confirmed the earlier lead).

* **A master that accepts and holds connections while no worker runs**
  (an earlier, unmerged version of on-demand workers): the master polled
  the listener, accepted the first few connections itself, peeked at them
  so that a TCP health check that closed empty forked nothing, and handed
  them to the first worker forked; a partial pool held connections back
  (`accept_all`) until the rest started, behind a fork barrier. With the
  elastic board in place none of it is needed: the elastic controller
  decides which workers accept, the supervisor only forks and the workers
  stop themselves, and the master never touches a client connection.
  Kept from it: the warm, finely polled startup measurement
  (`Mem.start_server`) and skipping the database child without a database.
* **`madvise(MADV_RANDOM)` on the binary's text** (so that a fault maps
  one page, not a read-ahead cluster): no change, the master had 1,648 of
  hello's 2,288 KB of text resident either way.
* **Binary size by compiler flags** (hello's generated C compiled by hand):
  without Spinel's `-falign-functions=64 -falign-loops=64` 2.61 -> 2.54 MB,
  `-falign-functions=16` 2.56 MB, `-Os` 2.51 MB. Spinel aligns for steady
  speed between builds, and Spinel's flags are its own (pinned); 2-4% was
  not worth either. What is in hello's 2.05 MB of code: 1.1 MB of the
  program's own functions (of which ~140 KB WebSockets / Action Cable,
  ~50 KB sessions and crypto, ~30 KB multipart uploads, ~20 KB maintenance
  mode, ~18 KB telemetry that a hello app never calls but that the event
  loop reaches behind run-time flags), 0.3 MB of Spinel's polymorphic cold
  paths, the rest the runtime. The WebSocket part is now left out of apps
  that register no `cable` route (section 5); the others would take the
  same kind of compile-time constant at their call sites.

## What is left, and why

**Round 4 (posting).** Campfire's posting peak is 269-350 MiB against
Rust's 116 on master 11ceb22's base (group commit opt-in), from 287-564.
Most of what remains is the app's message fragment cache (16 KB per post,
up to 32 MB of fragments per worker), which grows with the posting rate;
the framework's share -- the collector's headroom, broadcasts nobody
hears, JSON and frames at twice or twelve times their size -- is what
this round took out (boot-time text pages too, opt-in). Further framework-side gains
need Spinel (proposals in round 4): payloads of known size allocated at
that size, retired payloads counted, and large payloads in chunks the
runtime can hand back.

**Round 3 (memory under load).** The fan-out is now below every port that
completed it (123 MiB against Go's 143), at more than twice Go's delivery
rate. What is still above the best competitor:

* **Posting, 196 MiB against Rust's 123** (Go 164, Elixir 237), at 3.7x
  Rust's posts a second. Six processes each carry their own floor, text
  pages counted once per process by RSS, SQLite page cache and allocator
  high-water mark; in a posting worker `heap` found 10.5 MB live and twice
  that resident in `Malloc Small`, freed blocks macOS keeps. The levers
  left are fewer processes while the load allows (on-demand workers,
  which Campfire's start script turns off) and allocations that reuse
  buffers instead of freeing them.
* **Page and CRUD right after load, ~45-56 MB against Rust's 6-7.** Eight
  workers that each served the burst, each ~5-7 MB (a 2.2 MB floor, its
  slab, ~3-4 MB of allocator blocks). Threads would make it one process,
  but cost two thirds of the throughput and kept more memory (see
  "Threads instead of processes"); 15 s later recycling brings it to
  ~6-10 MB.
* The Spinel proposals above (thread-local access on macOS, a
  stop-the-world handshake only with running workers, per-worker young
  generations) are what would make the threaded model worth measuring
  again.

**Round 2 (on-demand workers).** An idle Rusp server is now two processes,
and the per-process cost is what is left: ~2.1 MB of footprint and ~3 MB of
RSS each for hello (master 3.0 / 2.2, worker 3.2 / 2.2 after this round's
heap change), of which Rusp's own share is small:

* ~0.5 MB of Spinel heap (`Untagged`): 0.2 MB of live objects after boot
  spread over 30-odd 16 KB slab pages, at least one page per size class;
* 0.27-0.32 MB of the binary's writable data: 17-20 dirty 16 KB pages, each
  the first page of one of Spinel's large static arrays (`sp_gc_roots`
  512 KB, `sp_gc_remembered` 512 KB, `sp_alloc_stats` 256 KB,
  `sp_exc_stack` and `sp_catch_stack` 192 KB, `sp_gc_pinned` 128 KB,
  `sp_bt_line_cache` 96 KB) sharing it with small, written globals, plus
  the frozen string literals whose headers a collection marks (found with
  `mincore` over `__DATA` and the link map);
* the rest is the operating system's: allocator metadata (~0.42 MB),
  page tables (~0.3 MB), the system libraries' data (~0.2 MB).

RSS adds the binary's text a process has mapped (1.6 MB of hello's 2.3 MB
in the master, 3.2-4.9 MB of the page app's 7.2 MB), which is shared and
clean but counted once per process.

Proposed upstream (Spinel), from these measurements: place the large
runtime arrays in their own page-aligned section (or `mmap` them on first
use) so that the small globals share as few pages as possible (~150 KB per
process), and keep the mark bits of the frozen literals outside their
objects (two pages copied per forked worker).

**Footprint round 2: Spinel proposals** (written down, not applied to the
pinned Spinel):

1. A method that yields is compiled into each caller. `Migration.rebuild_table`
   (a SQLite table rebuild, ~35 KB of code) is called with a block by seven
   migration helpers, so every database app carries seven copies (~250 KB
   of the page app's 7.3 MB); above a size threshold the method should be
   one function taking the block as a closure.
2. Export only `main` by default on macOS (`-Wl,-exported_symbol,_main`)
   unless the program uses Fiddle or dynamic lookup: every global was a
   dead-stripping root (hello: 1,516 symbols, ~85-100 KB). Rusp now passes
   it itself.
3. Startup: the runtime's setup before the program's first line
   (`sp_tu_init`, and what precedes the main body) costs ~1.3 ms for a
   2.3 MB program and ~0 for an empty one: interning or registering per
   symbol, class or literal at start is worth making lazy or static.
4. The large runtime arrays in `__DATA` (`sp_gc_roots`, `sp_gc_remembered`,
   `sp_alloc_stats`, the exception stacks) share 16 KB pages with small,
   written globals: 17-20 dirty pages (~0.3 MB) a process; page-align them
   or map them on first use.
5. One 16 KB slab page per size class at least: 0.2 MB of live objects
   after boot sit in ~0.5 MB of pages, in every process.
6. Polymorphic dispatchers (`sp_pd_*`) are one function per hot method name
   over every class that answers it (40-110 KB each in the page app).

**Earlier (round 1, before on-demand workers):**


Rusp runs a master and one worker per core, and each process costs
~2 MB of footprint / ~3 MB of RSS idle that is the operating system's
(allocator metadata, page tables, library data) more than Rusp's. The C,
Rust and Bun servers are one process. Every idle row (Rusp 26–39 MB, C
1.7–4.6 MB, Rust 3.8 MB, Bun 12–20 MB) is that difference, and it cannot
close without giving up one of: the process-per-core speed (36% fewer
requests with half the workers, 3x the CPU with threads in Spinel's
runtime today) or crash isolation (a single process has no supervisor to
restart it). One Rusp process alone idles at 4.4–8.7 MB RSS / 2.7–3.7 MB
footprint, within ~1–4 MB of the C servers.

Under load the remaining gap is per-worker high-water marks of malloc'd
buffers that macOS keeps (see "Malloc'd buffers" above), multiplied by 8.
They are owned by the request path and the view layer, and are handed to
those areas with numbers:

* the connection output buffer grows by doubling to 512 KB for 16
  pipelined pages and every step is a separate malloc (13.6 + 5.7 + 2.9 MB
  of the 28.6 MB malloc peak of a page worker before this work);
  appending into a buffer sized once for the batch would make it one;
* `rusp_reserve` in compiled views asks for the page size and Spinel's
  `sp_fd_grow_inline` doubles it (`need * 2 + 16`), so a 22.5 KB page
  mallocs ~48 KB; reserving exactly would halve the per-request block;
* WebSockets: ~3.9 KB of footprint per idle socket (5,000 sockets: +19 MB
  over 8 workers), against Bun's ~3.4 KB.

Proposed upstream (Spinel), with the measurements above as evidence:

1. `SP_GC_OLD_GROWTH_SLACK` (4 MB) should scale with the heap (for example
   max(512 KB, the old generation's live size)) or be settable
   (`SPINEL_GC_OLD_SLACK_KB`): on a 1 MB server heap a constant 4 MB lets the
   old generation reach 5x its live size before a full is forced. With it,
   the adaptive cadence would do what the `FULL_INTERVAL=2` pin does,
   without a fixed cost on large heaps.
2. `GC.start(full_mark: false)` should run a minor collection (today every
   `GC.start` is a full one), so a server can collect at a quiet point.
3. `SP_SLAB_RESERVE` (4 free chunks per size class kept across a full
   cycle, up to 1.7 MB per process) should be dropped to 0–1 when a
   collection is explicit (`GC.start`), so an idle process can return it.
4. On macOS 27 `malloc_trim`'s fallback (`malloc_zone_pressure_relief`)
   frees nothing; blocks past the slab's 2 KB classes would return to the
   system if Spinel allocated them above ~64 KB with `mmap` itself (or used
   `madvise(MADV_FREE_REUSABLE)` on malloc'd ranges it knows are free).
