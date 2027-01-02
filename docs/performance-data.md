# Performance: the data path

How a database-backed page gets from SQLite to the socket in Rusp, what
was changed to make that fast, what it measures against hand-written C,
Rust, Go and Bun, and what still costs. The workload is the room page of
`bench/page/` (see `bench/page/SPEC.md`): `GET /rooms/1` renders the newest
40 of 5,000 messages with their authors as a 22.5 KB escaped HTML page,
`GET /rooms/1/messages.json` the same rows as 12.2 KB of JSON. The Rusp
entry is `examples/page`, an ordinary Rusp app (models, a controller, an
ERB view, a JSON action) built with `rusp build`:

```ruby
class Room < ApplicationRecord
  has_many :messages
  def latest_messages(n = 40)
    messages.includes(:user).order(created_at: :desc, id: :desc).limit(n)
  end
end

class RoomsController < ApplicationController
  before_action :set_room
  def show
    @messages = @room.latest_messages   # a relation: the view streams it
  end
  def messages
    render json: @room.latest_messages.to_json_with(only: [:id, :body, :created_at], include: { user: { only: [:id, :name] } })
  end
  private
  def set_room
    @room = Room.find(params[:id])
  end
end
```

```sh
bench/build.sh                                    # baselines + bench/page/campfire.sqlite3
(cd examples/page && ../../bin/rusp build)       # -> examples/page/bin/page
RUSP_PAGE_BIN=$PWD/examples/page/bin/page bench/lock.sh run ruby bench/page_run.rb
```

## Streamed reads (2026-12-24)

The measured gap to C (docs/plan-typed-object-model.md, "Phase 0") was
building records and one String per TEXT cell that the page only turns
back into text. A relation whose records would only be written out is now
not turned into records at all (docs/data-layer.md, "Streamed reads"):

* `relation.to_json_with(...)` (page JSON, CRUD index) writes each cell
  from the statement into the JSON buffer, when every `include:` is a
  joined belongs_to;
* `rusp build` gives a display-only `@messages.each` loop of a template a
  streamed twin (columns and joined belongs_to columns only, the variable
  used nowhere else); at run time it is used only when the relation can be
  streamed (compiled models matching their migrations, no STI, no load
  hooks, every association read joined, ...), else the loop runs as
  written;
* both select only the columns they write and join only the associations
  they read; `m.created_at.to_s[11, 5]` of an ASCII cell is written in
  place.

Other changes on the same branch: unscoped `belongs_to` readers load by
primary key through `find`'s cached statement (no Relation); JSON plans
cache their columns per model and `only:`/`except:`; relations start with
shared empty lists and copy only the list a builder changes; a SQLite busy
handler that sleeps 25 µs doubling to 1 ms (SQLite's own sleeps 1, 2, 5,
10 ms, stalling the whole worker on each write conflict); `id_value`
without the regexp VM.

Instructions retired per request, one worker, interleaved runs of master
(34f8f72, with the memory and native-audit work) against this branch
merged with it (instructions are stable under the machine's background
load where CPU time is not; `proc_pid_rusage`):

| Request | master | branch | change |
|---|--:|--:|--:|
| page HTML, 1 in flight | 831.8 k (222.9 k cycles) | 475.8 k (132.3 k) | -43% (-41%) |
| page JSON, 1 in flight | 861.7 k (336.8 k) | 481.7 k (179.7 k) | -44% (-47%) |
| page HTML, 16 pipelined | 861.7 k (216.8 k) | 471.1 k (123.2 k) | -45% (-43%) |
| page JSON, 16 pipelined | 882.4 k (212.2 k) | 471.5 k (114.5 k) | -47% (-46%) |
| CRUD index (`/articles?page=3`) | 589.4 k (156.7 k) | 380.5 k (101.0 k) | -35% (-36%) |
| CRUD show | 167.2 k (56.1 k) | 119.7 k (43.1 k) | -28% (-23%) |
| CRUD mix (crudload) | 498.9 k (205.5 k) | 352.9 k (148.0 k) | -29% (-28%) |

(medians of 3-4 alternating 2 s cells, 64 connections; RSS of the one
worker after the runs was the same within noise: page 26.0 -> 27.8 MB,
CRUD 26.2 -> 26.7 MB.)

Where a streamed page request still goes (one worker, instructions /
cycles, from routes of an experiment app): HTTP and a 22 KB response
~64 k / 34 k; `Room.find` ~28 k / 14 k; building the relation and the
stream ~44 k / 4 k; the 40-row query itself (SQLite stepping) ~143 k /
41 k; writing the 40 rows (literals, escaped cells) the rest, ~200 k /
70 k.

What was tried and dropped (no measured gain, or a loss): a C "row
program" writing a whole run of literals and cells in one call (+17%
instructions: two passes over the cells cost more than the calls they
saved); exact-size template reservation instead of Spinel's doubling
growth (+1.7% instructions, no RSS gain in the A/B); `INSERT ...
RETURNING *` instead of the re-read after an insert (no change on the
CRUD mix); memoized qualified column names and `:asc`/`:desc` fast paths
(no change).

Full runs (bench/page_results.md, bench/crud_results.md, 64
connections; 256 and 1,024 connections below) were taken on a machine
running other agents' builds and test suites (load average 17-27), so
every server's numbers are depressed and noisy (Rust's page HTML read
44k req/s at 64 connections and 64k at 256 in the same session); CPU µs
per request is the more comparable figure. In that session Rusp beat
Rust on the pipelined page (HTML 79.0k vs 43.5k req/s, JSON 85.3k vs
58.1k at 64 connections) and on 1,024-connection HTML (42.9k vs 43.6k is
a tie; JSON 48.5k vs 56.5k is not), and lost the one-in-flight page
(HTML 37.4k vs 44.2k, JSON 37.5k vs 47.3k) and CRUD (38.6k vs 40.9k at
64; 32.9k vs 43.3k at 256). Rusp's p99 is the weak spot: 33-38 ms on the
one-in-flight page and 141 ms on CRUD at 256 connections, against Rust's
6-7 ms and 23 ms.

### Second round (2026-12-24)

* **Compiled streamed rows.** `rusp build` writes each run of a streamed
  loop's literals and cells as one C function (`RuspRows.rusp_row_N`
  in build/views.rb: the literals are C constants, each cell is read and
  escaped in place). A FLOAT or BLOB cell, a missing association or a
  slice it cannot take in place abandons the row before anything counts
  (the buffer's length moves only at the end) and the generic code writes
  it. Page HTML 483.7k -> 443.1k instructions/req (-8.4%). (An earlier
  version that interpreted a row "program" at run time cost +17%.)
* **Streamed JSON** writes each key and its cell in one call: page JSON
  -4.5%, CRUD index -4.9%, CRUD mix -2.9%.
* **Saves of a model with no callbacks** run the block alone: CRUD mix
  -0.7%.
* **`Rusp::JSON.escape_html_entities = false`**: the security merge made
  JSON escape `< > &` and U+2028/2029 (Rails' default), which made both
  benchmark apps INVALID (their SPECs require raw JSON, as every other
  implementation writes it); the two apps opt out, the default stays on.

Measured and not kept: a typed copy of the joined-load segments (native
audit #1; no change on `/x/msgs`); `INSERT ... RETURNING` (no p99 or
throughput change); `wal_autocheckpoint = 10000` and an external process
running PASSIVE checkpoints every 100 ms (no change). One measurement
stands out: with `wal_autocheckpoint = 0` (no checkpoints at all) the
CRUD mix ran +10-15% req/s (two interleaved runs, 4 cells each) -- the
checkpoint (copying pages back and fsync, 3.6% of samples plus fsync
3.1%) runs in whichever worker's COMMIT crosses the threshold, on its
event loop. A WAL that is never checkpointed grows without bound, so
that is not a setting; checkpointing off the request path (the
supervisor process calling a passive checkpoint every few hundred ms,
workers keeping a large `wal_autocheckpoint` as the safety net) needs a
hook in the server (see the report). The rest of a write is SQLite's own
work: one `pwrite` per WAL frame (6.3% of the mix's samples), the
per-transaction locks (`fcntl`, 4.5%).

What is left, by size: the 40-row query itself (~30% of a page's cycles,
the same SQLite work C does); the HTTP layer and the socket (~20%); the
per-cell append calls of a streamed row (~15%); `Room.find` and building
the relation (~10%). The tails come from a worker being one event loop:
a write that waits for SQLite's lock (now in 25 µs-1 ms sleeps) or a
full GC stalls every connection of that worker, where Rust's other
threads keep serving; and at 256+ connections the kernel resets
connections that overflow the listen queue (every server shows some),
which on a POST that already committed makes the harness's article count
disagree. Both are server-side (event loop, backlog, GC scheduling)
rather than in the record layer.

### Third round (2026-12-24): static query shapes, checkpoints, lone writes

* **Checkpoints off the request path.** Under the supervisor the master
  runs `PRAGMA wal_checkpoint(PASSIVE)` every 200 ms
  (`Rusp::DB.checkpoint_interval_ms`, `RUSP_DB_CHECKPOINT_MS`, 0 = off),
  from `Rusp.master_tick` (one call per turn of `Supervisor#run`); its
  connection is closed by `before_fork` like any other. Workers forked
  under it keep `wal_autocheckpoint = 10000` as a safety net. CRUD mix
  29.1k -> 32.2k req/s (+10.6%), 154.7k -> 144.2k cycles/request.
* **BEGIN IMMEDIATE / COMMIT / SAVEPOINT through the statement cache**
  (not `sqlite3_exec`, which parses each time): -2.2% instructions on the
  mix.
* **Relation sites** (`Rusp::RelationSite`, `gen_relation_sites` /
  `gen_class_sites` in cli/rusp.rb). A model method whose body is one
  chain of builders with literal arguments on a plain has_many
  (`messages.includes(:user).order(created_at: :desc, id: :desc).limit(n)`)
  is built once per worker and Integer argument, then copied per owner with
  the owner's key as its one bind; a controller line
  `x = Model.<builders>.limit(e).offset(e)` gets the same for its fixed
  prefix (such a controller is compiled from build/controllers). The copies
  share a `StreamMemo`: the joined associations and the SQL of a streamed
  read are worked out once. A template is kept only when nothing could
  build the chain differently for another call (no scoping block, default
  scope, association scope or `as:`, STI, enum or typed foreign key,
  unsaved owner, preloaded association).
* **Streamed loops**: the column lists are `RuspRows::RS<k>_*` constants;
  a loop-invariant `@x.col` (a column reader no model defines a method for)
  is written once, on the first row, into a String the compiled row copies:
  the page's row is one C function (it was two, with an `out_into`
  dispatch between them on every row).
* **JSON plans kept** per model and options (`JsonPlan.for`,
  `StreamJson`), found by walking copies of the options (nothing
  allocated); quoted table names and qualified column names memoized.
* **Lone writes**: a save or destroy that is exactly one statement (no
  transaction open, no callbacks, counter caches, touches, autosave,
  nested attributes or dependents) runs as its own transaction instead of
  `BEGIN IMMEDIATE ... COMMIT`: SQLite's write lock is held for the
  statement only, not across the Ruby code between BEGIN and COMMIT (the
  re-read of an inserted row runs after it). INSERT/UPDATE/DELETE SQL is
  cached per table and stepped without a row list (`DB.write`).
* **PostgreSQL / MySQL**: INTEGER and NULL cells go into an Integer list
  (`remote_int_cell`): no String per cell, no `to_i` when read.
* **One read transaction per GET.** In WAL mode every SQLite transaction
  takes and drops a read-mark lock on the shared-memory index with
  `fcntl`; with one connection per worker process none of those calls is
  absorbed in process (the C and Rust servers' threads share one process),
  and they were ~18% of the page's samples. A GET's reads now share one
  lazily begun read transaction (`Rusp.request_begin` / `request_done`
  around `Controller#rusp_process`; a write, a transaction or `execute`
  ends it first). Page -2.1 to -2.7% instructions, -3.6 to -5.4% cycles;
  CRUD show -8.4%; the one-query CRUD index +0.7%. For every request it
  cost the CRUD mix +2.5% (BEGIN/COMMIT around the reads next to a write),
  hence GETs only.

Allocations per request (`SPINEL_ALLOC_REPORT`, objects and payloads
counted separately): page HTML 117 -> 44, page JSON 157 -> 40, CRUD index
126 -> 38, CRUD show 60 -> 34. What remains on the page is mostly the HTTP
and controller layer (Request, Response, Params, the controller, router
slices, `render`'s template name, the Content-Length digits); the data
path keeps `Room.find` (bind list, result list, the record and its three
TEXT cells) and the site copy (a Relation, its bind list and `eq_defaults`
pair, the RowStream).

Measured and dropped: binding LIMIT and OFFSET (`LIMIT ? OFFSET ?`, one
statement for every page): SQLite runs it slower than literals, +60-80k
instructions a request on the CRUD index and +80-100k on the page (a
Python `sqlite3` loop over the same query agrees: 0.72 s vs 0.60 s for
3,000 runs); `mmap_size = 256 MB` (no change on the mix); `sched_yield`
spins before the busy handler's first sleep (21.5k vs 29.1k req/s).

### Fourth round (2026-12-24): rows in one C call, write parking

* **Streamed JSON rows in one call.** `rusp_sq_json_cells` writes a whole
  row of a streamed `to_json_with` -- the cells, booleans, the included
  records and their NULL case -- from one descriptor (`"KKK<key>CCCt"`
  per cell, made once per plan: `StreamJson#row_desc`), at one write
  position through the buffer handle, committing at the end (a cell that
  needs the generic path abandons the row with nothing written). An
  earlier version that appended cell by cell (a check pass, then one
  buffer lookup per append) cost the page JSON +4.9%; written at one
  position: CRUD index 314.1k -> 246.3k instructions (-21.6%; C 237.8k,
  Rust 345.4k), page JSON p1 -8.8%, p16 -12.4%.
* **An included belongs_to written from its row.** A record's
  `to_json_with(include: { author: ... })` whose author is not loaded
  reads the author's columns straight into the JSON (`JsonInclude#row_plan`,
  `Record#rusp_json_row_into`: no record, no Strings), under the same
  conditions as a streamed read. CRUD show 98.7k -> 93.9k (with the row
  writer; Rust 96.7k, C 71.3k).
* **LIMIT/OFFSET texts kept** per page on a site relation's memo.
* **Write parking (record side).** A request's first write (outside a
  transaction) can try SQLite's lock without waiting, or wait only as long
  as the event loop allows (`$rusp_park_wait_ms`), and unwind with
  `Rusp::WriteBusy` (`App::PARKED`) when another worker holds it, nothing
  written. A loop-side prototype that kept the request bytes and re-ran
  the request every pass (2 ms of non-waiting retries, then 2 ms slices in
  the busy handler, failing at the 5 s busy timeout) measured, CRUD mix:
  64 connections 55.3k req/s, p99 7.6 ms, writes p99 12.2 ms, against
  53.5k / 9.9 / 12.4 without it (Rust 37.7k / 5.2 / 20.0); 1,024
  connections p99 58 ms against 104 without (Rust 134); +11% instructions
  and +16% cycles for the retries. It was taken out again: setting
  requests aside and resuming them is the shared parking mechanism of the
  event loop (also for the PostgreSQL/MySQL clients' socket waits); the
  record layer's side stays, inert until that mechanism sets
  `$rusp_park_wait_ms`.
* **The writers' queue is FIFO.** The flock beside the database (Campfire
  merge) woke whichever waiter the kernel picked; it is now a ticket lock
  in a small shared file (`rusp_sq_wlock`, same interface): waiters are
  served in arrival order, each polls its own turn (a short spin, then
  sleeps of 20 us doubling to 500 us: no herd when the lock frees), and a
  turn whose process is gone is skipped. Campfire posting at 1,024
  clients had p99 7.7 s with the flock; the measurement with the ticket
  lock is pending (the benchmark lock was held by other runs for hours).
* **Group commit and broadcasts.** With `RUSP_WRITE_BATCH=1` the
  after-commit callbacks of a batch ran at its COMMIT, before the answers
  it held were flushed, so the writer could hear the broadcast of its own
  write before its answer (the ordering whose absence made the browser
  gate fail "duplicate or missing message" without group commit); they
  are now deferred until the held answers are out, and none go out
  mid-pass while answers are held. Browser gate (the verification repo's
  `browser/smoke.mjs`, a fresh data directory each run, 4 workers) with
  group commit on: 12 of 12 in a row on the renamed build; 34 of 35 on the
  round-4 build, the one failure a 30 s timeout at smoke.mjs:250 waiting
  for the room settings form that the page was showing (a polling stall
  in the harness, not the pending message); 20 of 20 with it off,
  interleaved. Group commit is now the default (`RUSP_WRITE_BATCH=0`
  turns it off). Two fixes came with that, both found by the suite: a
  record whose class has after_commit callbacks commits the batch when
  its transaction block returns (a lone write at once), so the callbacks
  have run when the code after the write looks (apps without such
  callbacks, Campfire among them, keep the batching); and there is no
  batching with several databases (a batch's statements could route to
  another connection than its COMMIT).
* **The writers' queue is opt-in; group commit adapts.** Measured on a
  machine at load 160-200 (other agents' work), CRUD mix at 64
  connections, 3 interleaved rounds: master 4a06855 4.9k req/s, 99ffe80
  5.6k, the round-3 base (no queue) 28.7k. The writers' ticket lock
  hands the lock to the next writer in line, which must be scheduled to
  take it; on a busy machine the lock sat idle between writers (with
  `RUSP_WRITE_QUEUE=0` the same build ran 21-27k). A successor that spins
  instead of sleeping did not help (5.1k). The queue is now off unless
  `RUSP_WRITE_QUEUE=1`; writers compete in SQLite's busy handler as
  before the Campfire merge. Group commit batches a pass only when, over
  the last 32 requests, at least half ran a transaction (Campfire
  posting: all; the CRUD mix: 15%), since a batch holds the write lock to
  the end of the pass while it also answers reads. Result: 28.5k (25.2k
  with `RUSP_WRITE_BATCH=0`); show unchanged (46-50k, the same noise for
  every build).
* **Group commit is opt-in again** (`RUSP_WRITE_BATCH=1`; the adaptive
  rule above still applies when it is on). Campfire posting, 2 rounds,
  load 172 -> 159, msg/s and p99:

  | clients | group commit on (adaptive) | off | Go | Rust |
  |---|---|---|---|---|
  | 64 | 685, 787 ms | 1,235, 338 ms | 761, 372 ms | 391, 390 ms |
  | 256 | 722, 2,914 ms | 1,216, 1,893 ms | 611, 1,844 ms | 359, 1,297 ms |
  | 1,024 | 831, 7,418 ms | 1,074, 7,883 ms | 615, 6,076 ms | 310, 3,843 ms |

  A batch holds SQLite's write lock to the end of the pass; on a busy
  machine the other workers sleep in the busy handler and the lock sits
  idle between batches (the writers' queue lost the same way). The 4.0k ->
  5.9k msg/s gain of the first measurement was on a quiet machine; it
  gets another A/B there before it is the default again. Browser gate with
  the adaptive default: 10 of 10 (the one failure in 25 runs, with it on
  and off alike, was a 30 s page-load timeout at load 200).
* **Errors.** bench/crud_results.md (2026-12-24 01:57 UTC) showed Rusp
  with 607 and 14,532 errors at 256 and 1,024 connections and the article
  count off. With a crudload that sorts its errors (dial, write, read
  timeout/EOF/reset, `Connection: close`, status), the binary of that
  commit (2554b0a), the round-3 base and today's branch all ran 0 errors
  with the count matching at 256 and 1,024 (two runs each), as did C, Rust
  and Go; the harness at 256/1,024 today: Rusp 0 errors, count matching,
  Rust 28 errors at 1,024. Those errors came from that session (every
  server had some), not from a write lost or applied twice.

## Results (before the streamed reads)

Apple M2, 8 cores, macOS; `bench/lock.sh run ruby bench/page_run.rb`
(64 keep-alive connections, 5 s per cell after 1 s of warm-up, every
server's output checked byte for byte first; `bench/page_results.md`).
The machine was shared with other builds while these ran (load average
20-40), so absolute numbers are inflated for every server; CPU µs per
request is the comparable figure. This run is after merging the HTTP core
work, with which every Rusp app, database apps included, links Spinel's
single-threaded runtime.

| Server | HTML req/s | HTML µs CPU/req | JSON req/s | JSON µs CPU/req |
|---|--:|--:|--:|--:|
| **1 in flight** | | | | |
| Rusp | 26,107 | 115.9 | 23,845 | 117.4 |
| C (kqueue + sqlite3) | 39,717 | 45.7 | 46,704 | 42.9 |
| Go (net/http + go-sqlite3) | 21,641 | 144.6 | 23,996 | 134.5 |
| Rust (axum + rusqlite) | 40,903 | 67.7 | 39,469 | 57.1 |
| Bun (1 process) | 3,395 | 134.5 | 5,726 | 71.9 |
| **16 pipelined** | | | | |
| Rusp | 23,927 | 103.6 | 23,840 | 100.9 |
| C | 71,442 | 36.3 | 103,110 | 33.0 |
| Go | 23,763 | 136.1 | 25,984 | 130.5 |
| Rust | 42,758 | 56.7 | 47,129 | 48.7 |
| Bun (1 process) | 2,908 | 144.4 | 5,776 | 72.7 |

Rusp now uses less CPU per request than Go and Bun on the HTML page and
serves more requests per second than both; it uses ~1.7-2x Rust's CPU per
request and ~2.5x C's, and Bun's JSON (72 µs) is cheaper than Rusp's.

Before (master: Spinel's `sqlite3` package, Hash rows, `Rusp.out`; the
same app with a hand-built JSON action, run under the lock the same way,
before the HTTP merge):

| | HTML req/s | HTML µs CPU/req | JSON req/s | JSON µs CPU/req |
|---|--:|--:|--:|--:|
| before, 1 in flight | 475 | 6,063 | 416 | 5,668 |
| before, 16 pipelined | 617 | 7,030 | 662 | 6,758 |
| after (this branch before the HTTP merge), 1 in flight | 29,029 | 132 | 27,851 | 133 |
| after, merged, 1 in flight | 26,107 | 116 | 23,845 | 117 |

(The before binary also linked the threaded runtime and the system
`libsqlite3`.)

## What a request does now

1. `Room.find(1)`: one cached statement (`SELECT * FROM "rooms" WHERE "id"
   = ? LIMIT 1`), no Relation.
2. `room.messages.includes(:user).order(...).limit(40).to_a`: the relation
   is built copy-on-write (a builder that does not touch the conditions
   shares them with its parent), the SQL is assembled in one buffer, the
   statement is the cached one, and the 40 rows are read off it straight
   into 40 `Message` objects: each column into its own generated instance
   variable (`rusp_fill_cols`, generated by `rusp build` from the
   migrations), no Hash, no slot Array.
3. `includes(:user)` is part of that query (since 2026-12-23): the
   relation's conditions and ordering all name their table, so the users
   come by `LEFT OUTER JOIN "users" "rusp_j0" ON "rusp_j0"."id" =
   "messages"."user_id"`, and each row fills a `Message` and, from the
   columns after it, its `User` (one object per id, found in a small
   Integer table; the column maps are kept on the cached statement). On
   SQLite this costs the same as the separate preload query it replaced
   (`SELECT "users".* FROM json_each(?) CROSS JOIN "users" ...`, still
   used when a relation has string fragments); on PostgreSQL and MySQL it
   saves a round trip: +11.5% req/s on PostgreSQL, +9.8% on MySQL
   (interleaved A/B, 64 connections, same machine).
4. The view (compiled ERB): literal text is appended to the buffer;
   `<%= value %>` becomes `Rusp.out_into(__o, value)`, which escapes a
   String *into the buffer* in C (16 bytes at a time with NEON/SSE2 while
   nothing needs escaping, one growth to the worst case, runs copied whole)
   and writes Integers in decimal in place. `m.user` is a cached
   association read through a slot the generated reader keeps.
5. The JSON action: `to_json_with` writes the array directly: keys
   rendered once per call (`"id":`), Strings escaped into the buffer
   in C, Integers in place, the included user nested with its own
   plan.

## The changes, and why each mattered

HTML CPU per request at each step (`bench/page_run.rb`, 1 in flight;
the machine was shared and its load varied between runs, so the steps are
indicative), with `sample(1)` call trees of one process to find each
next cost:

| Step | HTML µs/req (multi-worker) | Main effect |
|---|--:|---|
| master: `sqlite3` package, Hash rows, `Rusp.out` | 6,063 | |
| own binding, slot storage, first page app | 775 | correct but slow: every `<%= %>` copied the whole page buffer (see "pointer slots") |
| escaping through pointer slots | 212 | the 54% that was buffer copies is gone |
| typed record lists, `allocate` for rows, COW relations, json_each preload, cached `find` | ~180 | fewer dynamic dispatches and allocations |
| no `Controller#method_missing` (generated route helpers) | ~150 | every call on an untyped value checked nine controller classes |
| SIMD escaping, generated ivar storage, allocation-free association cache | ~145 | |
| templates reserve last render's size (no buffer doubling) | 132 | |
| merged with the HTTP core (single-threaded runtime, faster writes) | 116 | |

### Own SQLite binding (`lib/rusp/record/adapters/sqlite.rb`, `vendor/sqlite`)

Spinel's bundled `sqlite3` package (the gem's API) had three costs:
its fork tracking holds a `Mutex`, which links the threaded Spinel runtime
into every database app; it links the system SQLite, which on macOS calls
`os_signpost` and crashed forked workers; and every row came back as a
Hash. The binding is a few dozen C wrappers (`ffi_source`) over the
amalgamation, compiled once (`vendor/sqlite/build.sh`) with
`SQLITE_THREADSAFE=0`, `SQLITE_DEFAULT_MEMSTATUS=0` (no lock and counters
per malloc), `SQLITE_DEFAULT_WAL_SYNCHRONOUS=1`, `SQLITE_DQS=0`,
`SQLITE_OMIT_DEPRECATED`, `SQLITE_LIKE_DOESNT_MATCH_BLOBS`,
`SQLITE_USE_ALLOCA`, `SQLITE_OMIT_SHARED_CACHE`,
`SQLITE_OMIT_LOAD_EXTENSION`, `SQLITE_OMIT_PROGRESS_CALLBACK`, FTS5.
Handles are Integers, so prepared statements live in an ordinary Hash
keyed by SQL text, per connection.

### Pointer slots (escaping into the buffer)

The first version passed the output buffer to C as a `:str` argument.
Spinel hands C a String's live bytes there only when no Ruby code can run
behind the call's back; Rusp installs signal handlers (`trap`), so every
such call got a *copy* of the buffer: rendering became quadratic in the
page size. A String in a `:ptr` slot is handed over as its bytes, always;
C finds the String that owns them (the payload header names it), checks it
is a live, mutable buffer, and grows it through the runtime's own growth
path. When it is not (a frozen String), C declines and Ruby appends an
escaped copy.

### Typed values and dynamic dispatch

Spinel compiles a call on a value of unknown type as a dispatch over every
class that could answer it. Two things made that expensive:

* `Rusp::Controller#method_missing` (named route helpers): every class
  with a `method_missing` is a candidate for every call, so each call on
  an untyped value (a record from the ORM, a controller ivar read in a
  view) first compared the receiver against nine controller classes
  (`sp_class_eq`, ~20% of the page). The route helpers the app's code
  names (`notes_path`, `edit_note_path`, `root_url`, ...) are now
  generated as plain methods and the `method_missing` is gone (the
  generated C of the chat app halved). This branch did it in the view
  generator; the HTTP core did the same in `build/dispatch.rb`, and the
  merge keeps theirs.
* Records in untyped containers. `Relation#to_a` answers a list of
  `Rusp::Record`s and the preload works on such lists, so calls on them
  dispatch over the models only. A block given to `Relation#each` is
  compiled as a Proc whose parameter is untyped: iterate `.to_a` (an
  Array) in hot templates.

### No per-row allocations beyond the values

A record is allocated with `allocate` (no `initialize`, which takes
keyword options and allocated closure cells), its compiled columns are
ivars, and errors, dirty tracking, the association cache and extra
values are created on first use. What remains per row is the record and
one String per text column.

## Where the time goes now

A `sample(1)` call tree of one Rusp process serving the HTML page
(profile build, 16 connections, before the HTTP merge, so the last two
rows have since shrunk), by share of the process's CPU:

| Share | What |
|--:|---|
| ~18% | SQLite executing the three statements (room, messages, users); C and Rust run two (one JOIN) |
| ~16% | rows into records: `Statement#value` (a type call and a value call per column), one String per text column (`sp_String_new_inline_len`: the runtime gives a 200-byte body a 416-byte payload), the record object |
| ~7% | the preload around its query: the id list, the by-id table, caching each message's user |
| ~26% | the template: escaping in C (~9%), `Rusp.out_into` and the dispatch on each value, `m.user` (cached association), `created_at.to_s[11, 5]` (a new String per message) |
| ~15% | HTTP: reading the request, writing the 22.5 KB response (`rusp_write` / `sendto`), the event loop |
| ~8% | garbage collection (a collection every few requests: the live set is ~1 MB, so the trigger is ~2 MB) |
| ~7% | thread-local storage lookups (`_tlv_get_addr`): the threaded runtime (see below) |

## What still loses, and why

* **Against C and Rust (~1.7-2.5x CPU per request).** Their row loop reads
  each column once into a struct or straight into the output buffer
  (`sqlite3_column_text` pointers are written escaped into the page, no
  String is made); they run two statements, not three; they allocate
  nothing per row (C) or a few owned Strings with no collector (Rust).
  Rusp makes a record and a String per text column per row, runs a
  preload query, and dispatches each value of unknown type through
  `out_into`. The remaining Rusp cost is spread over many small items:
  there is no single hot spot left in the data path.
* **The threaded runtime: fixed.** Before the merge every Rusp app,
  hello included, linked Spinel's threaded runtime (~7% of this page in
  `_tlv_get_addr`). With the HTTP core's fix and this branch, database apps
  link the single-threaded one: `nm bin/app | grep -c sp_sched` is 9 for
  `examples/hello`, `examples/page` and `examples/library` alike (it was 20
  for a database app on the `sqlite3` package), and `otool -L` shows no
  `libsqlite3`. The data layer adds no `Mutex`, `Thread` or `to_sym` (a
  `to_sym` anywhere lets every String literal name a method, which can pull
  in `Thread#pid`): model and job callbacks are dispatched by name String.
* **Garbage collection (~8%).** Spinel's adaptive trigger is twice the
  live set; a ~1 MB live set means a collection every few requests.
  `SPINEL_GC_HEADROOM_KB` only caps the trigger. A larger floor (a runtime
  option, or the supervisor exporting one before it execs workers) would
  cut this.
* **HTTP (~15%)**, the HTTP core's: the response is written from the body
  String; reading the request allocates a String per read.
* **Typed views.** A block given to `Relation#each` is compiled as a Proc
  whose parameter is untyped, so a template that iterates a Relation
  (rather than `.to_a`) dispatches every call on the record dynamically.
  Controller ivars read in views are untyped too (`@room.id` costs a
  dispatch; it is cheap now that no class has a `method_missing`).
* **Bun's JSON (72 µs vs 117).** Bun builds the JSON with its native
  serializer over rows the SQLite binding hands out as objects in one
  call; Rusp still makes a record and Strings per row first.

Ideas not done: a C row reader that fills a record's ivars in one call;
creating column Strings at their exact size; a JOIN-based `includes` for
`belongs_to` (one statement, no preload); a per-request read transaction
(one WAL lock/unlock instead of one per statement).

## After the Active Record parity work

The ORM gained most of Active Record's API (see docs/data-layer.md).
Measured A/B against master (74e06df) under `bench/lock.sh`, two rounds
of 5 s cells, CPU µs per request: HTML 1-in-flight 114.7 → 117.7
(+2.7%), JSON 113.7 → 117.4 (+3.3%), HTML 16-pipelined 91.2 → 94.5
(+3.6%), JSON 16-pipelined 89.8 → 96.1 (one master cell read 87.2, the
other 92.4; +4.5% against the higher one). What keeps the hot path where
it was:

* typed, serialized, encrypted and normalized attribute values live beside
  the record's slots (`RecordMore`), so the column ivars keep the narrow
  set of types SQLite returns and the generated readers stay ivar reads;
* the rarely used parts of a record (flags, built records, validation
  context) and of a relation (`none`, readonly/strict, WITH, FROM,
  annotations, `create_with`) sit in side objects created on first use;
* no `instance_eval` of blocks whose origin Spinel cannot trace: `rusp
  build` rewrites block-form migrations into classes, and the model
  blocks and lambdas Rails would `instance_exec` become generated
  methods (an untraced `instance_eval` made every block in the program
  a dynamically dispatched proc: the page app's C grew from 11 MB to
  69 MB and its CPU per request by ~15% before this was fixed);
* `blank?`/`present?`/`5.minutes` (reopened core classes) are compiled in
  only when the app uses them.

## PostgreSQL and MySQL adapters

The adapters (docs/data-layer.md, "PostgreSQL and MySQL") reuse the SQLite
row loop: a network adapter buffers its rows in `Rusp::SQLite::Statement`
(remote mode), and each reader (`step`, `type`, `value`, ...) first tests a
boolean ivar. The adapter is picked once per statement (`DB.kind`), never
per row, and record loading stays monomorphic.

SQLite page benchmark, A/B under `bench/lock.sh` on a machine shared with
other sessions (hence above the quiet-machine 117 µs), three alternating
rounds of 5 s cells, µs CPU per request, mean of the three:

| | master (3864f11) | adapters branch |
|---|--:|--:|
| HTML, 1 in flight | 132.4 (131.4 / 134.0 / 131.8) | 132.2 (140.7 / 130.0 / 125.8) |
| JSON, 1 in flight | 130.1 (133.1 / 132.3 / 125.0) | 128.7 (121.4 / 128.7 / 136.1) |
| HTML, 16 pipelined | 99.4 (96.4 / 98.3 / 103.5) | 102.2 (103.6 / 96.7 / 106.2) |
| JSON, 16 pipelined | 106.0 (101.0 / 100.8 / 116.1) | 102.2 (100.6 / 100.8 / 105.2) |

No difference beyond the round-to-round noise (±5% here). A SQLite app's
binary grows by ~0.2 MB (8.17 -> 8.37 MB for `examples/page`): the
configuration, the abstract `Rusp::RemoteDB` and the migration branches;
the protocol clients (`pg.rb`, `mysql.rb`, `db_remote.rb`, `db_net.rb`) are
compiled in only when database.yml names them (`examples/page` with both:
9.13 MB). Every app still links the single-threaded runtime
(`nm bin/app | grep -c sp_sched` = 9 for SQLite, PostgreSQL and MySQL
builds alike).

On a server (`bench/page_results_postgresql.md`, `bench/page_results_mysql.md`;
same page, same machine, the database on the same host) Rusp's CPU per
request is in the range of Go's and Rust's clients (PostgreSQL, HTML, one
in flight: Rusp 176 µs, Go/pgx 145, Rust/sqlx 167, Bun.sql 144; plus the
server's own ~95-145 µs), but its throughput is lower (13.3k req/s against
Go's 17.4k): a Rusp worker blocks on its database socket while the query
runs, so at most one query per worker is in flight, where Go and Rust keep
many going. Non-blocking database I/O in the event loop is the next step
(see "PostgreSQL and MySQL round" below for what was done meanwhile).

### PostgreSQL and MySQL round (2026-12-24)

The setup: a private PostgreSQL 18.4 and a private MySQL 9.7.1 on the
same machine (TCP on 127.0.0.1, SCRAM / caching_sha2_password), loaded by
`bench/page/load_server.rb`. Every server got the same number of database
connections (24: Rusp's 24 workers with one connection each, and
`PAGE_POOL=24` for Go, Rust and Bun, which read it). No rival's code was
changed. Runs were interleaved (each round starts every server in turn)
on the shared 8-core M2, with other agents' builds and suites running
(load average 15-25); CPU per request is the steadier figure.

**Where it went.** Both queries already used named prepared statements
cached per connection, and the page is two round trips, as in Go and
Rust (`includes(:user)` on a belongs_to is a JOIN in the streamed read).
What cost was the client:

* every cell of a result was a Ruby String (one per TEXT cell, one per
  row's packet on MySQL, one per column name on every MySQL execution),
  read in a per-cell Ruby loop, and the streamed page escaped each cell
  through the generic `Rusp.out_into` (a compiled streamed row was
  skipped for remote statements);
* small Strings on the send path (a String per byte of every wire
  integer);
* and, the larger part, the worker waiting: a one-worker profile of the
  PostgreSQL page (16 connections, 4.4k req/s) has the worker in `poll()`
  on its database socket for 80% of its samples, ~45 µs of CPU per
  request against ~180 µs of waiting.

**What changed.**

1. *Rows parsed in C into a C result store* (`rusp_rr_*` in the SQLite
   binding; `PGNative` in postgresql.rb, `MyNative` in mysql.rb). A
   remote statement's result is one buffer of cell bytes plus a cell table
   (type, decoded integer or double, or offset and length). PGNative parses
   BindComplete / DataRow / CommandComplete / ReadyForQuery straight out
   of the socket's input buffer; MyNative parses the column definitions
   MySQL resends with every execution (names compared in C, Strings made
   only when they change), the binary rows and the EOF/OK after them. A
   remote statement's handle is the store's address with the low bit set,
   so `html_into`, `json_kv_into` and the compiled streamed row write
   cells from the store exactly as they do from a SQLite statement (the
   `__st.remote? ||` guard is gone from `rusp build`'s output). Errors,
   notices, 16 MB packets and FLOAT columns still take the Ruby path.
2. *Send path*: PostgreSQL's Bind header is made once per statement and
   the Execute/Sync tail is a constant; a MySQL command is one packet
   String; little-endian integers come from one C call.
3. *One system call less per query*: the socket polls before its first
   read after a request (the answer cannot be there yet).
4. *Three workers per core for a server database*
   (`RUSP_DB_WORKERS_PER_CORE`, default 3, at most 60 in all), each with
   its own connection, so the cores have requests to run while workers
   wait; elastic workers still decide how many accept.

Allocations per page request (`SPINEL_ALLOC_REPORT`, one process, 50
requests, the difference against 0 requests):

| | before | after |
|---|--:|--:|
| PostgreSQL, page HTML | 413.8 | 72.7 |
| PostgreSQL, page JSON | 335.1 | 69.9 |
| MySQL, page HTML | 559.8 | 83.5 |
| MySQL, page JSON | 480.1 | 80.7 |

**Results.** Two interleaved sessions per database (3 rounds of 5 s
cells, median per cell; req/s, p99, µs of server CPU per request). The
first was taken at load average 22-25, the second (with the pre-round
binary, "before") at 22-35, so the absolute numbers move by up to 40%
between sessions and even between rounds; compare within a session.

PostgreSQL, session 1 (Rusp 24 workers; Go, Rust 24 connections):

| | HTML 64 | JSON 64 | HTML 256 | JSON 256 |
|---|--:|--:|--:|--:|
| Rusp | 18,544 / 10.5 ms / 72 µs | 21,023 / 10.0 ms / 75 µs | 20,741 / 40.7 ms / 83 µs | 22,753 / 52.4 ms / 89 µs |
| Go (pgx) | 16,572 / 14.6 ms / 144 µs | 20,130 / 8.5 ms / 137 µs | 19,625 / 39.7 ms / 144 µs | 20,539 / 38.2 ms / 135 µs |
| Rust (sqlx) | 12,854 / 9.5 ms / 203 µs | 13,362 / 7.7 ms / 199 µs | 12,353 / 33.6 ms / 203 µs | 12,764 / 33.0 ms / 202 µs |

PostgreSQL, session 2:

| | HTML 64 | JSON 64 | HTML 256 | JSON 256 |
|---|--:|--:|--:|--:|
| Rusp before (8 workers, Ruby rows) | 16,806 / 19.2 ms / 83 µs | 19,737 / 31.0 ms / 81 µs | 19,129 / 96.9 ms / 100 µs | 20,031 / 78.9 ms / 92 µs |
| Rusp after | 16,897 / 12.1 ms / 62 µs | 18,354 / 17.3 ms / 68 µs | 19,831 / 97.2 ms / 75 µs | 17,036 / 88.3 ms / 78 µs |
| Go (pgx) | 14,612 / 15.3 ms / 130 µs | 12,834 / 21.2 ms / 118 µs | 12,483 / 68.7 ms / 130 µs | 15,059 / 58.1 ms / 128 µs |
| Rust (sqlx) | 9,534 / 20.8 ms / 146 µs | 10,132 / 18.2 ms / 148 µs | 9,985 / 44.8 ms / 153 µs | 10,197 / 50.0 ms / 148 µs |
| Bun (Bun.sql) | 4,270 / 93.3 ms / 204 µs | 5,121 / 64.9 ms / 104 µs | 4,370 / 140.3 ms / 207 µs | 7,576 / 74.5 ms / 99 µs |

MySQL, session 1:

| | HTML 64 | JSON 64 | HTML 256 | JSON 256 |
|---|--:|--:|--:|--:|
| Rusp | 13,905 / 10.5 ms / 81 µs | 15,717 / 9.7 ms / 93 µs | 15,579 / 83.7 ms / 100 µs | 15,302 / 63.4 ms / 101 µs |
| Go (go-sql-driver) | 13,042 / 21.4 ms / 132 µs | 13,887 / 17.8 ms / 120 µs | 14,887 / 54.6 ms / 126 µs | 15,249 / 55.9 ms / 116 µs |
| Rust (sqlx) | 11,262 / 11.4 ms / 197 µs | 11,755 / 9.2 ms / 210 µs | 10,353 / 43.5 ms / 216 µs | 11,140 / 36.4 ms / 208 µs |

MySQL, session 2:

| | HTML 64 | JSON 64 | HTML 256 | JSON 256 |
|---|--:|--:|--:|--:|
| Rusp before | 11,292 / 33.2 ms / 86 µs | 12,651 / 38.4 ms / 96 µs | 10,047 / 179.1 ms / 108 µs | 11,023 / 154.6 ms / 97 µs |
| Rusp after | 10,878 / 75.8 ms / 67 µs | 13,377 / 47.3 ms / 79 µs | 13,295 / 108.5 ms / 86 µs | 14,086 / 137.4 ms / 85 µs |
| Go | 10,755 / 32.7 ms / 126 µs | 10,692 / 35.9 ms / 117 µs | 11,593 / 94.1 ms / 117 µs | 11,626 / 96.0 ms / 104 µs |
| Rust | 8,494 / 23.5 ms / 163 µs | 9,055 / 18.4 ms / 153 µs | 9,754 / 42.0 ms / 168 µs | 9,908 / 57.6 ms / 167 µs |
| Bun | 4,657 / 33.4 ms / 189 µs | 9,161 / 18.5 ms / 90 µs | 5,106 / 103.4 ms / 182 µs | 9,084 / 72.9 ms / 82 µs |

What is solid: Rusp's CPU per request fell by 20-25% (PostgreSQL 81-100
→ 62-78 µs, MySQL 86-108 → 67-86 µs in the same session) and is now about
half of Go's and a third to a half of Rust's; Rusp led every throughput
cell in both sessions on both databases (by 0-59% over Go, 23-99% over
Rust). What is not: p99. In the quieter session Rusp's p99 at 64
connections (10-11 ms) was below Go's on HTML and at Rust's level, but at
256 connections it was 40-84 ms against Rust's 33-44 ms and Go's 38-56 ms,
and in the loaded session Rusp's tail moved by 2-5x from round to round
(MySQL HTML at 64: 54-98 ms). The bench/page_results_postgresql.md and
bench/page_results_mysql.md tables are one bench/page_run.rb pass each
(not interleaved), taken in the same loaded hours: PostgreSQL, one in
flight, HTML / JSON: Rusp 18,943 / 21,478 req/s (p99 14.0 / 15.8 ms,
63 / 72 µs CPU), Go 11,361 / 12,379 (39.0 / 28.3 ms, 137 / 130 µs), Rust
12,656 / 11,088 (8.8 / 14.1 ms, 182 / 174 µs), Bun 4,116 / 6,255; 16
pipelined, Rusp 23,811 / 24,172 against 11-12k for Go and Rust. MySQL,
one in flight: Rusp 10,950 / 14,264 (p99 84.8 / 66.2 ms, 63 / 78 µs),
Go 13,544 / 12,792 (16.6 / 21.1 ms, 121 / 112 µs), Rust 8,012 / 7,583
(26.9 / 35.4 ms), Bun 4,791 / 8,173; 16 pipelined, Rusp 14,550 / 15,097,
Go 13,562 / 13,036, Rust 10,006 / 10,298. (Before this round, on
2026-12-23: PostgreSQL HTML Rusp 13,283 at p99 47.9 ms and 176 µs, Go
17,393; MySQL HTML Rusp 8,546 at 85.7 ms and 204 µs, Go 15,113.)

Also measured: all 24 workers accepting (`RUSP_ELASTIC=0` or
`RUSP_ELASTIC_ACTIVE=24`) gives p50 0.8-1.4 ms but p99 45-90 ms at 64
connections and 150-310 ms at 256: connections pile onto some workers and
starve, so the elastic default (which evens them out) stays. Against 8
workers, 16, 24 and 32 were within the noise on this saturated machine.

**What still loses, and why.** The tail. A Rusp worker still runs its
connections' requests one at a time, and each request holds the worker
for its two database round trips (~80% of its wall time): a request that
arrives behind three others on the same worker waits for six round trips
it has nothing to do with. Go's goroutines and Rust's tasks give every
request its own wait. More workers spread the connections thinner but add
runnable processes on a machine whose cores are already the bottleneck
(24 Rusp workers + 24 database backends + the load generator + other
agents' jobs). The fix is in the server, not in the adapters: run a
request on a Fiber (Spinel has them), let the database client yield on
EAGAIN with its socket registered in the worker's kqueue/epoll, and
resume it when the answer arrives; with that, one connection per worker
can also carry several requests' queries pipelined (PostgreSQL's extended
protocol allows any number of Bind/Execute/Sync in flight). That needs
changes to lib/rusp/server/server.rb's event loop (owned elsewhere).


### Parked requests and pipelined queries (2026-12-25)

What the previous round left: a Rusp worker ran its requests one at a
time, and each held the worker through its database round trips (~80% of
the worker's wall time on the PostgreSQL page). A request queued behind
others on the same worker waited for their round trips too.

**The mechanism** (`lib/rusp/server/park.rb`, owned by this round; the
SQLite write parking reuses it). When the app may block on a database
(`Rusp.park_requests?`), `EventLoop#process` makes one test of
`$rusp_park_on` and hands the request to `park_call`, which runs it on a
stack of its own. Where the database client would wait it parks instead:

* `Rusp.park_wait` / `Rusp.park_wake(pr)`: until woken (the
  PostgreSQL/MySQL pipeline wakes a request when its answer is complete);
* `Rusp.park_sleep(ms)`: until a timer;
* `Rusp.park_watch_fd(fd, on)`: the loop watches a descriptor and calls
  `Rusp.park_fd_ready(fd)` when it is readable.

Woken requests resume in the order they were woken, timers in the order
they were set (no per-pass retry of every parked request, which starved
3d47af9's parked writes at 1,024 connections). The parked connection
holds what arrives (pipelined requests are answered after it, in order)
and is never handed to another worker (elastic moves skip it); the
locale, deferred broadcasts and telemetry's trace in progress
(`rusp_tm_park_save` / `restore`) are kept across the wait; parked
requests get their own scratch buffer for `render json:`.

**SQLite writes** take the other form on the same timer list
(`EventLoop#park_try`, driving the record layer's `Rusp::DB.park_wait`):
a request that may write runs with `$rusp_park_wait_ms` set -- no wait in
SQLite's busy handler for its first 2 ms, then 2 ms plus 1 ms per 200 ms
waited (at most 5 ms), -2 (the busy timeout's error stands) at 5 s, -1
while draining. When its first write meets another worker's lock the
request unwinds with nothing written (`Rusp::WriteBusy`, `App::PARKED`);
the loop keeps its bytes and runs it again 1 ms later, behind every
request set aside before it. `RUSP_PARK_WRITES=0` turns it off.

**The Fiber trap.** The first version ran the request on `Fiber.new` in
`park_call`, a method the common path never enters. It still cost every
request of every app: Spinel treats any `Fiber.new` in a program as a
place where Ruby may run while a method holds a String's buffer
(`an_ruby_runs_unseen`, "deliberately coarse") and then copies every
String argument of every FFI call, program-wide. The generated C of hello
grew from 4.2 MB to 9.5 MB. A fiber-backed `Enumerator` (a generator:
`next` runs it until its yielder takes a value) switches only where
`Rusp.park_yield` tells it to, never inside a C call, so the copies are
not needed and Spinel does not make them. Streaming actions
(`Rusp::LiveStream`) used `Fiber.new` too and now run the same way;
`test_no_fiber_new_in_lib` keeps it out of lib/. A second, smaller trap: a
block's captured locals are allocated when the method holding the block
is entered, so the generator's block lives in `park_spawn`, which only a
request that parks enters (CRUD show 25.12 -> 22.12 allocations per
request, master's).

What the common path pays, measured against master with
`proc_pid_rusage` instructions and Spinel's allocation report (one
worker, 16 requests pipelined per connection, the difference between 3
and 1 bursts of 3,200 requests, two rounds; the SQLite apps run with
write parking compiled in and on):

| Request | master insn/req | this branch | master allocs/req | this branch |
|---|--:|--:|--:|--:|
| hello `/json` | 13,096 / 13,147 | 13,257 / 13,207 | 4.13 | 4.13 |
| SQLite room page `/rooms/1` | 349,603 / 349,830 | 349,926 / 350,414 | 27.13 | 27.13 |
| SQLite CRUD show `/articles/1` | 71,185 / 71,387 | 70,961 / 71,011 | 22.12 | 22.13 |

Allocations are master's. Instructions: the SQLite GETs are within the
run-to-run spread (+0.1% and -0.4%); hello's `/json` is about 110
instructions (0.8%) above master in both rounds, the loop's few added
tests (`$rusp_park_on`, `c.parked` where a connection is held or
flushed, `@park_n` once per pass). The `Fiber.new` version cost hello
4.13 -> 10.25 allocations and 13.1k -> 17.0k instructions, the SQLite
page 31.1 -> 41.3 allocations and 353k -> 366k instructions.

**The pipeline** (`RemoteBase#run_pipelined`). In a parked request,
outside a transaction, a prepared SELECT/INSERT/UPDATE/DELETE is sent at
once behind the queries other parked requests have in flight on the
worker's connection, and the request waits parked. PostgreSQL allows any
number of Bind/Execute/Sync in flight (each answered by its own
ReadyForQuery, an error skips only to its own Sync); MySQL's server reads
the next command only after answering the previous one, so commands sent
ahead wait in the socket and the answers come back in order (MariaDB's
connectors pipeline the same way; no Sync, so an error answers only its
own command). The loop watches the socket, the C row parsers take what
has arrived (non-blocking reads), and each request is woken as its answer
completes, in the order sent. A busy cached statement is cloned (same
server-side statement, its own result store, pooled per SQL text). A
transaction first waits parked for the pipeline to empty, then runs
alone; preparing a statement, `exec`, DDL and the catalog queries drain it
first. `RUSP_DB_POOL=n` gives each worker up to n connections for
parked reads (the least busy one is used; writes and transactions stay on
the first).

**Measured** (bench/page, 24 workers and 24 database connections per
server, `PAGE_POOL=24` for the rivals; 3 interleaved rounds of 5 s
cells, medians). The machine was shared with other agents' jobs and its
load is given with each table; at these loads every server's p99 is
mostly the operating system's (a loop pass of under 1 ms of CPU taking
60-155 ms of wall time, measured at load 15-22 by the HTTP work), so
the tails below say more about the machine than about any server.

First run, load average 47-57 (PostgreSQL) and 52-62 (MySQL); req/s and
p99:

| PostgreSQL | c=64 HTML | c=64 JSON | c=256 HTML | c=256 JSON |
|---|--:|--:|--:|--:|
| master (no parking) | 16,586 / 120 ms | 18,489 / 72 ms | 18,346 / 287 ms | 19,118 / 292 ms |
| Rusp, parked + pipelined | 18,049 / 100 ms | 19,414 / 62 ms | 19,687 / 289 ms | 19,851 / 282 ms |
| Go | 11,661 / 30 ms | 11,174 / 39 ms | 10,887 / 105 ms | 11,502 / 95 ms |
| Rust | 7,883 / 36 ms | 8,586 / 31 ms | 8,468 / 63 ms | 8,770 / 65 ms |
| Bun | 1,964 / 124 ms | 3,488 / 130 ms | 1,970 / 210 ms | 4,406 / 153 ms |

| MySQL | c=64 HTML | c=64 JSON | c=256 HTML | c=256 JSON |
|---|--:|--:|--:|--:|
| master (no parking) | 13,782 / 88 ms | 13,753 / 97 ms | 13,826 / 252 ms | 13,821 / 297 ms |
| Rusp, parked + pipelined | 4,652 / 116 ms | 12,540 / 119 ms | 12,353 / 188 ms | 11,584 / 187 ms |
| same, 8 workers x 3 connections | 12,493 / 115 ms | 12,699 / 108 ms | 12,084 / 241 ms | 12,011 / 196 ms |
| Go | 9,369 / 39 ms | 9,393 / 42 ms | 9,375 / 100 ms | 9,738 / 109 ms |
| Rust | 6,622 / 37 ms | 6,665 / 35 ms | 6,641 / 85 ms | 6,912 / 78 ms |
| Bun | 1,529 / 197 ms | 3,653 / 126 ms | 1,734 / 273 ms | 4,124 / 160 ms |

Second run, with parked waits counted as load for the elastic
controller, and every worker accepting (`RUSP_ELASTIC=0`) as a control;
load average 61-99 (PostgreSQL) and 132-152 (MySQL):

| PostgreSQL | c=64 HTML | c=64 JSON | c=256 HTML | c=256 JSON |
|---|--:|--:|--:|--:|
| master | 10,906 / 186 ms | 11,901 / 170 ms | 11,930 / 324 ms | 14,179 / 310 ms |
| Rusp, parked + pipelined | 12,397 / 187 ms | 13,176 / 171 ms | 12,108 / 287 ms | 12,217 / 313 ms |
| same, `RUSP_ELASTIC=0` | 6,931 / 175 ms | 8,933 / 191 ms | 13,807 / 338 ms | 11,883 / 365 ms |
| master, `RUSP_ELASTIC=0` | 11,424 / 187 ms | 12,023 / 182 ms | 11,992 / 386 ms | 15,593 / 316 ms |
| Go | 6,618 / 60 ms | 7,287 / 58 ms | 6,028 / 183 ms | 7,693 / 147 ms |
| Rust | 5,698 / 50 ms | 6,062 / 47 ms | 5,102 / 138 ms | 5,384 / 123 ms |

| MySQL | c=64 HTML | c=64 JSON | c=256 HTML | c=256 JSON |
|---|--:|--:|--:|--:|
| master | 10,386 / 145 ms | 10,604 / 168 ms | 10,934 / 256 ms | 11,040 / 300 ms |
| Rusp, parked + pipelined | 5,890 / 252 ms | 7,580 / 211 ms | 8,829 / 270 ms | 9,051 / 297 ms |
| same, 8 workers x 3 connections | 9,873 / 169 ms | 9,460 / 162 ms | 9,676 / 314 ms | 8,388 / 304 ms |
| Go | 6,290 / 77 ms | 6,100 / 80 ms | 6,227 / 196 ms | 7,420 / 154 ms |
| Rust | 5,282 / 65 ms | 5,579 / 51 ms | 4,086 / 191 ms | 5,267 / 142 ms |

With one worker, parking doubles what the worker serves (PostgreSQL,
c=16: 6,263 -> 11,485 req/s, p99 5.7 -> 2.7 ms; c=64: 6,292 -> 11,725,
p99 18.8 -> 9.2 ms; MySQL c=16: 4,614 -> 8,820, p99 9.5 -> 3.4 ms).

**What is ours and what is the machine's.**

* Ours, and won: on PostgreSQL the parked worker serves 5-14% more than
  master's at 64 connections and 1.6-2.3x Go's and Rust's, at the
  lowest p50 (0.5-0.7 ms against Go's 3.6-4.6 ms and Rust's 5.5-8.4 ms).
* Ours, and lost: on MySQL the parked path costs about 20 us of CPU per
  request more than the blocking one (92-101 against 70-79 us), and with
  24 workers each has too few connections for overlapping the waits to
  pay for it: master's blocking workers serve more (10.4k against 5.9k at
  64 connections in the second run). The elastic controller was not the
  cause (counting parked waits as load did not recover it, nor did every
  worker accepting). Parking is therefore opt-in with MySQL
  (`RUSP_DB_PARK=1`); the database socket now stays in the poller between
  pipelined queries (two kevent calls fewer per query), not measured yet.
* The machine's: p99. Master without parking has the same tail as the
  parked builds in every cell, and the round before (2026-12-24, load
  22-25) measured Rusp's p99 at 14-16 ms on the same page against Go's
  28-39 ms. A Rusp loop owns its connections; when the core it needs is
  taken (load 50-150 on 8 cores), every request on its connections waits,
  where Go's and Rust's schedulers hand ready work to whichever thread
  runs. Pinning four workers (`RUSP_ELASTIC_ACTIVE=4`) or turning the
  elastic controller off does not remove it. The p99 target -- at or
  below the best rival -- was not met in these runs, and they cannot say
  whether it is met on a quiet machine.

## C coroutines

A parked request, a Live stream and a `Rusp::Task` each run on a C
coroutine (`lib/rusp/server/coroutine.rb`). It is a stack of its own and
a saved stack pointer, switched by a few lines of assembly (aarch64 and
x86_64: the callee-saved registers and sp, no system call). Until
2026-12-27 these ran on Spinel's Enumerator stacks, which carry a full
Spinel fiber (state for `Fiber` semantics, thread interrupts and storage
that a parked request never uses) and an Enumerator and a block per
request.

- **Compact parking** (the default). Coroutines run on shared 1 MB run
  stacks, each with a guard, mapped as needed up to `RUSP_CO_RUN_STACKS`
  (64). A coroutine stays bound to the one it started on. A parked coroutine's frames stay in place until another
  coroutine needs its stack. Then the bytes it used (from its stack
  pointer to the top) are copied out, and on resume they are copied back
  to the same addresses. Up to 64 coroutines that hand work to each other
  (a request and its task, a ring of stages) therefore switch without
  copying. Past that, a clock hand picks the one to copy out. A run stack
  in use keeps about 80 KB resident once requests have run on it, so the
  default bounds that at about 5 MB. `RUSP_CO_RUN_STACKS=1024` suits rings
  of hundreds of hot coroutines. A parked
  coroutine therefore costs its depth, not a page of stack: a task parked
  on a `Rusp::TaskChannel` keeps 1,824 bytes. While it is parked, the GC reads
  its roots (root frames included) and its proc-return chain through the
  copy, translating each address on the run stack to the same offset in
  the copy.
- **Batches.** The coroutines the scheduler resumes one after another
  hand the runtime's state straight to each other. The loop's own roots
  and handlers are saved once at the start of the batch and put back once
  at the end. A task's wait and wake go to C directly; only a parked
  request or a Live stream is dispatched through its Ruby owner.
- **Private stacks.** A coroutine started while every run stack holds a
  running coroutine (nested resumes) gets a stack of its own, as every
  coroutine does with `RUSP_CO_COMPACT=0`. These are mmap'd
  (`RUSP_CO_STACK_KB`, 256 KB of virtual space, 128 KB at least) with a
  PROT_NONE guard, and finished ones go back to a warm pool
  (`RUSP_CO_POOL`, 64).
- **What a switch carries.** The switch carries the GC's shadow root stack
  (each coroutine has its own, from index 0) and the exception context
  (the armed rescue/ensure handlers, catch and break scopes, the
  proc-return chain), the way Spinel's own fibers do. While a coroutine is
  parked, a GC hook marks its saved roots, chained after Spinel's hook.
- **Overflow.** While a coroutine runs, the thread's stack bounds are its
  own. A recursion that runs into the guard therefore raises
  SystemStackError inside that request: the request answers 500 and the
  worker carries on.
- **No FFI copies.** No switch happens inside an FFI call that borrows a
  String, so Spinel keeps passing Strings to C uncopied. A `Fiber.new` or
  an `ffi_callback` would make Spinel copy every String argument
  program-wide.
- **Entry.** The trampoline enters Ruby by calling `Rusp.co_entry`
  directly, under its generated C name. `test/coroutine_feature_test.rb`
  compiles that call on every run, so a change in Spinel's naming fails
  the build instead of misbehaving.
- **Fallback.** `RUSP_CO=0`, and threaded builds (`RUSP_THREADS` > 1),
  keep the Enumerator stacks.

Measured on the development machine at a load average near 200 (so the
wall-clock figures are only indicative; the memory and instruction
figures are not affected by the load):

| | compact (default) | private stacks |
|---|---:|---:|
| memory per parked unit, all-in (`bench/conc-rusp`, `spawn 100000`, `Rusp.spawn`) | 1.83 KB | 18 KB |
| spawn, per unit | 0.5–0.6 µs | 8.7 µs |
| fan-out of 10,000 short tasks, one round | 4.5 ms | 200 ms |
| memory per held long-poll request (5,000 held, `RUSP_PARK=1`, connection state included) | 10 KB | 20 KB |
| instructions per task for spawn + park + wake + exit, 100,000 tasks | 8.8k | |

What a parked unit holds, by part: a 688-byte copy of its stack, a
424-byte exception context (one armed handler: the coroutine's base),
64 bytes of saved roots, the 128-byte coroutine, and about 520 bytes of
Ruby objects (its job, the block and its captures) and allocator slack.
`RUSP_CO_FRAMES=n` prints the frames a parked coroutine keeps, with their
sizes. A `Rusp::Task` adds its object and one more handler (its rescue,
which keeps the exception for `#value`).

Against the other stacks, measured with `bench/sup_run.rb` (one round,
load average about 150). These are instructions retired by the whole
process and its peak memory footprint, figures the load does not change:

| | Rusp | Go | Rust (tokio) | Elixir (BEAM) | C (stackless) |
|---|---:|---:|---:|---:|---:|
| memory per parked unit, 100,000 units | **1.85 KB** | 2.76 KB | 0.33 KB | 2.81 KB | 0.05 KB |
| instructions, `pingpong 1000000` | **2.30 G** | 2.63 G | 2.06 G | 8.18 G | 0.07 G |
| instructions, `ring 1000 1000000` (`RUSP_CO_RUN_STACKS=1024`; 1.84 G with the default 64) | **1.32 G** | 1.64 G | 1.32 G | 5.62 G | 0.04 G |
| memory per held long-poll request, 20,000 held (`bench/fault-rusp`, `RUSP_PARK=1`) | **10.6 KB** | 21.0 KB | 16.9 KB | 7.1 KB | 5.2 KB |
| instructions, `fanout 10000 20` | **0.69 G** | 2.24 G | 1.22 G | 15.9 G | 0.21 G |
| instructions, `restart one_for_all 100 20` | **39 M** | 58 M | 44 M | 2.72 G | 2.76 G (fork) |
| instructions, `storm 5 1000 20000` | **112 M** | 268 M | 4.97 G | 9.94 G | 24.5 G (fork) |
| restart one_for_all, 100 children (median) | 85 µs | 70 µs | 80 µs | 424 µs | 450 ms (fork) |

The last row is wall-clock time, and at that load it is indicative only.
Bold marks the cases where Rusp beat Go (and, except for the held
requests, the BEAM). Phoenix held only 18,148 of the 20,000 long-polls;
it reset the rest.

`Rusp.spawn { ... }` (fire and forget), `Rusp::Task.spawn { ... }` and
`Rusp::TaskChannel` run on the same engine,
scheduled by a FIFO ready queue and a timer heap in C. While parked
requests wait, the loop runs them in its park pass. `Task#value` parks the
caller, not the loop. `Task#cancel` raises `Rusp::Cancelled` at the
task's park point, so its ensure blocks run. `Rusp::TaskSupervisor`
restarts crashed tasks one-for-one, one-for-all or rest-for-one, within
a restart intensity. A password hash (bcrypt) in a request that runs on a
coroutine goes to a small thread pool (`RUSP_CPU_THREADS`) while the
request parks, instead of holding its worker for a quarter of a second.

## Lightweight processes

`bench/procs_run.rb` runs the same programs on Rusp (`Rusp::Actor` and
`Rusp.spawn`), C, Rust (tokio), Go, Elixir (the BEAM), Bun and Node:
memory per parked unit at 10k, 100k and 1M units (each waits for one
message), spawn + exit, ping-pong (1M round trips), a ring of 1,000 units
passing a token 1M hops, and monitor and link (100k units watched by one,
each then crashes and the watcher takes the Down or Exit). Each cell is the
median of three runs under `/usr/bin/time -l`, with every build lane held;
instructions per operation are net of the same program run with one unit.
Full tables: [bench/procs_results.md](../bench/procs_results.md).

| | Rusp::Actor | Rusp.spawn | C | Rust | Go | Elixir | Bun | Node |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| Memory per parked unit, 100k (B) | 149 | 1,276 | 48 | 326 | 2,773 | 2,844 | 568 | 1,311 |
| Memory per parked unit, 1M (B) | 125 | 1,266 | 48 | 329 | 2,239 | 884 | 462 | 622 |
| Memory per monitored unit, 100k (B) | 277 | - | 48 | 335 | 2,766 | 2,902 | - | - |
| Memory per linked unit, 100k (B) | 323 | - | 48 | 335 | 2,764 | 2,935 | - | - |
| Spawn, park, wake, end (instructions, 100k) | 2,857 | 4,378 | 419 | 3,787 | 16.2k | 26.1k | 8,028 | 15.9k |
| Spawn and end (instructions, 100k) | 2,057 | 2,194 | 389 | 2,345 | 2,250 | 15.2k | 2,514 | 5,481 |
| Ping-pong, a round trip (instructions) | 794 | 1,544 | 54 | 2,943 | 3,497 | 5,687 | 3,036 | 1,768 |
| Ring of 1,000, a hop (instructions) | 514 | 1,451 | 25 | 1,501 | 1,794 | 3,062 | 1,597 | 864 |
| Monitor: crash and Down (instructions) | 5,275 | - | 460 | 256k | 20.3k | 25.4k | - | - |
| Link: crash and Exit (instructions) | 6,154 | - | 408 | 256k | 22.3k | 28.9k | - | - |

An actor keeps its object and a table slot while it waits: the rest of
the 125-149 B is the handles array the program holds (8 B a unit), the
ring's slot, and the allocator's and collector's slack. A monitored or
linked actor adds its box (128 B) and, for a link, the watcher's entry
(about 16 B). Rust's crash rows are a panic caught at the task's boundary;
C's programs are step functions with no runtime at all, the floor.
