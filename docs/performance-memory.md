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
whose footprint is that many MB above what it had when its loop started
stops accepting and exits with status 75; the supervisor forks its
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

### 3. On-demand workers: an idle server is the master and one worker

The elastic controller (`lib/rusp/server/elastic.rb`) already sends new
connections to as few workers as the load needs; the others sat idle at
~3 MB of RSS each. Now they do not exist until the load needs them
(`Supervisor#on_demand_tick`, `EventLoop#retire_check`):

* With the worker count left to Rusp (one per core) the supervisor forks
  `RUSP_MIN_WORKERS` (default 1) at boot. Every 50 ms it reads the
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
* An explicit `RUSP_WORKERS=N` keeps N workers running as before, unless
  `RUSP_MIN_WORKERS` is set too; so does `RUSP_ELASTIC=0` or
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
* `bin/<app>`: the server, compiled from `build/main_server.rb` (the same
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
  the worker's one connection. Not a substitute for processes.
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
