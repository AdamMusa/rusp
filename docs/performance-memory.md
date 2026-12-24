# Memory

Where a Facet server's memory goes, what was changed, and what is left.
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

| App | RSS | Footprint | Master RSS / fp | Each worker RSS / fp | One process alone (`FACET_WORKERS=0`) |
|---|--:|--:|--:|--:|--:|
| Hello (`examples/hello`) | 28.4 MB | 17.9 MB | 4.7 / 2.7 | 3.0 / 1.9 | 4.6 / 2.7 |
| Page (`examples/page`) | 32.8 MB | 18.6 MB | 6.5 / 3.0 | 3.3 / 1.9 | 6.5 / 3.0 |
| CRUD (`bench/crud-facet`) | 38.9 MB | 21.1 MB | 6.8 / 3.0 | 3.6 / 2.0 | 8.7 / 3.7 |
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
  view's output buffer: `facet_reserve` asks for the page's size and
  Spinel's growth doubles it, so every request mallocs ~48 KB). macOS 27's
  allocator keeps what was freed: a worker's malloc zone showed 2.9 MB
  allocated in 142 MB of regions, 98% "empty" but still charged
  (`malloc_zone_pressure_relief` returns 0; `facet_malloc_release` is a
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

Facet's binaries set it from a C constructor that runs before Spinel reads
its settings (`lib/facet/server/memory.rb`), only when the environment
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

`Config#recycle_mb` (`FACET_RECYCLE_MB`, default 4; `0` = off) and
`FACET_RECYCLE_IDLE_S` (default 10). A supervised single-loop worker that
has answered nothing for the idle period, holds no connection at all, and
whose footprint is that many MB above what it had when its loop started
stops accepting and exits with status 75; the supervisor forks its
replacement from the booted master at once, without the crash backoff.
Workers are staggered by slot (worker *i* waits 10 + *i* s), so an idle
server never has more than one being replaced. A worker with a WebSocket
or a keep-alive connection open is never replaced (keep-alive connections
close after `FACET_KEEPALIVE_TIMEOUT_MS` first).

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

## Results

The four harnesses, run the same evening through `bench/lock.sh` on the
build before these changes (Facet only) and on the current build (every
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

Against the rivals in the after run: with 5,000 WebSockets Facet beats
every rival but Bun (Go 292 MB and Rust 650 MB there: a task and buffers
per socket); it beats Phoenix on every row by footprint (the
BEAM's RSS swung with compression under the machine's memory pressure),
Node on both WebSocket rows, Go fasthttp on hello under load by RSS. It
does not beat Rust, Go or Bun on the idle rows or on the page and CRUD
after-load rows; see the next section for why.

## Tried and not kept

* **Fewer workers.** `FACET_WORKERS=4` halves the idle and the after-load
  memory but answered 36% fewer page requests a second (10,960 against
  17,125, same CPU per request); 6 workers, 29% fewer. The load generator
  shares the machine and still Facet needs all 8 cores. Default kept at one
  worker per core.
* **One worker with threads** (`require "facet/server/threads"`,
  `FACET_WORKERS=1 FACET_THREADS=8`): hello x16 cost 6.8 µs/req against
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

## What is left, and why

Facet runs a master and one worker per core, and each process costs
~2 MB of footprint / ~3 MB of RSS idle that is the operating system's
(allocator metadata, page tables, library data) more than Facet's. The C,
Rust and Bun servers are one process. Every idle row (Facet 26–39 MB, C
1.7–4.6 MB, Rust 3.8 MB, Bun 12–20 MB) is that difference, and it cannot
close without giving up one of: the process-per-core speed (36% fewer
requests with half the workers, 3x the CPU with threads in Spinel's
runtime today) or crash isolation (a single process has no supervisor to
restart it). One Facet process alone idles at 4.4–8.7 MB RSS / 2.7–3.7 MB
footprint, within ~1–4 MB of the C servers.

Under load the remaining gap is per-worker high-water marks of malloc'd
buffers that macOS keeps (see "Malloc'd buffers" above), multiplied by 8.
They are owned by the request path and the view layer, and are handed to
those areas with numbers:

* the connection output buffer grows by doubling to 512 KB for 16
  pipelined pages and every step is a separate malloc (13.6 + 5.7 + 2.9 MB
  of the 28.6 MB malloc peak of a page worker before this work);
  appending into a buffer sized once for the batch would make it one;
* `facet_reserve` in compiled views asks for the page size and Spinel's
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
