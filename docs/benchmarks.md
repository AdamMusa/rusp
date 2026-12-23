# Benchmarks

Facet's goal is to beat Rust, Go and Bun on every metric and to come as
close as possible to hand-written C. This document describes the measuring
stick: the workloads, the reference implementations, how to run them
fairly, and how to read the numbers.

Everything lives in `bench/`:

| Path | What |
|---|---|
| `bench/build.sh` | builds every baseline into `bench/bin/`, installs the pinned Bun, seeds the page DB |
| `bench/lock.sh` | machine-wide benchmark lock; every harness refuses to run without it |
| `bench/run.rb` | HTTP micro-benchmark (`/`, `/json`, `/users/:id`) → `bench/results.md` |
| `bench/ws_run.rb` | WebSocket benchmark (Action Cable protocol) → `bench/ws_results.md` |
| `bench/page_run.rb` | room-page benchmark (SQLite + HTML) → `bench/page_results.md` |
| `bench/loadgen` | HTTP/1.1 keep-alive load generator (Go), used for every HTTP server |
| `bench/wsload` | WebSocket load generator (Go, gorilla/websocket), used for every WS server |
| `bench/page/` | page workload: `SPEC.md`, `seed.rb`, golden outputs in `expected/` |
| `bench/c-kqueue`, `bench/c-ws`, `bench/page-c` | the hand-written C ceilings |
| `bench/go-*`, `bench/ws-go`, `bench/page-go` | Go |
| `bench/rust-actix`, `bench/ws-rust`, `bench/page-rust` | Rust |
| `bench/bun-hello`, `bench/ws-bun`, `bench/page-bun`, `bench/bun-runtime` | Bun (pinned version) |
| `bench/ws-node` | Node |

## Reproducing

```sh
bench/build.sh                                   # all baselines (C, Go, Rust, Bun), seeds bench/page
bin/facet build examples/hello/app.rb -o build/hello   # Facet servers (see each harness for the binary it runs);
                                                        # a single-file app with controllers builds through
                                                        # `facet build app.rb` (it generates their dispatch)
spinel examples/wsbench/app.rb -o build/wsbench
(cd examples/page && ../../bin/facet build) && rm -f build/page && cp examples/page/bin/page build/page
                                                 # the room-page app (bench/page/SPEC.md; PORT, PAGE_DB from the environment)

bench/lock.sh run ruby bench/run.rb
bench/lock.sh run ruby bench/ws_run.rb
bench/lock.sh run ruby bench/page_run.rb
```

Useful knobs: `DUR=2` (seconds per cell, default 5), `CONNS=64`,
`HOLD=5000` (WebSocket idle-socket count), `RESULTS=/tmp/x.md` (write the
table elsewhere, e.g. for a smoke run), `-only C,Facet` (ws_run.rb and
page_run.rb: substring filter on server names). Servers whose binaries are
missing are skipped (ws_run.rb, page_run.rb).

Ports: `run.rb` 7300 (Facet), 3001–3005; `ws_run.rb` 7310–7315;
`page_run.rb` 8600–8605. A harness aborts if a port is already taken.

## The benchmark lock

Benchmarks on a shared machine are worthless if two run at once (or one
runs while something compiles). `bench/lock.sh run <cmd...>` takes an
exclusive, machine-wide lock, runs the command, and releases the lock:

```sh
bench/lock.sh run ruby bench/page_run.rb   # waits (up to LOCK_WAIT s, default 7200) if someone else holds it
bench/lock.sh status                        # free / held by pid N (command) / stale
LOCK_WAIT=0 bench/lock.sh run ...           # fail at once (exit 75) instead of waiting
```

The lock is the directory `/tmp/facet-bench.lock` (`mkdir` is atomic;
macOS has no `flock(1)`), containing `owner` (`<pid> <process start time>`)
and `cmd`. A lock whose owner is dead, or whose PID was reused by another
process (start time differs), is stale and taken over. While the command
runs, `FACET_BENCH_LOCK=<pid>` is exported; `bench/bench_lock.rb`, required
by all three harnesses, aborts unless that PID is the current owner.
Humans who know the machine is quiet can bypass it with
`FACET_BENCH_NOLOCK=1`. `bench/page_run.rb -validate-only` needs no lock
(it measures nothing). The lock serializes *benchmarks*; it cannot stop
other work (compiles, browsers) from running, so check the machine is
quiet before a run whose numbers you intend to publish.

## Workloads

### 1. HTTP micro-benchmark (`bench/run.rb`)

`/` (13-byte text), `/json` (`{"message":"Hello, World!"}` serialized per
request), `/users/:id` (dynamic route + JSON). It measures the per-request
overhead of the HTTP stack: parsing, routing, response writing. With 16
requests pipelined per connection the network round trip is amortized and
the server's own cost dominates. Facet vs C (kqueue), Go fasthttp, Go
net/http, Rust actix-web and Bun (`bench/bun-hello`: one process, one
JavaScript thread; Bun has no in-process multi-core HTTP server). CPU per
request is reported in total and as user time alone (the server's own
code, outside the kernel), which is the least noisy signal on a shared
machine. `FACET_HELLO_BIN=path` measures another Facet build and
`ONLY=Facet,C` runs a subset. The C, Go and Rust servers use all cores
(threads sharing one listener), Facet its default of one worker process
per core. How the HTTP path got its numbers: `docs/performance-http.md`.

### 2. WebSockets (`bench/ws_run.rb`)

The Action Cable JSON protocol: welcome on connect; `subscribe` → confirm;
`message` whose data has `"action":"echo"` → reply to the sender;
`"action":"broadcast"` → deliver to every subscriber. Every server parses
the envelope **and** the inner data JSON and re-serializes
`{"identifier":…,"message":<data>}`, as an Action Cable app does.

| Column | Meaning |
|---|---|
| Echo msg/s (64 clients) | request/response round trips, one in flight per client: latency-bound |
| Fan-out/s, 100 / 1,000 subs | deliveries per second, one publisher, at most 8 messages in flight |
| Fan-out/s, 1,000 subs, 64 in flight | the throughput ceiling of broadcast (corking matters here) |
| CPU µs/delivery | server CPU per delivered frame in the 64-in-flight run |
| RSS with N sockets / KB per socket | memory cost of idle subscribed connections (fresh process) |

Servers: Facet, C (hand-written, below), Go (gorilla/websocket, hub
pattern), Rust (tokio-tungstenite, broadcast channel), Bun (built-in
uWebSockets with native pub/sub), Node (`ws`).

`ruby bench/c-ws/protocol_test.rb [port]` checks a server's RFC 6455 and
Action Cable behaviour over raw sockets (handshake accept key, ping/pong,
fragmentation with an interleaved ping, 64-bit lengths, pipelined
messages, close codes, broadcast across all loops). The C server passes
all of it; the last four checks (rejecting unknown channels, unmasked
frames, invalid UTF-8) are strictness the other baselines need not share.

### 3. Room page (`bench/page_run.rb`, spec in `bench/page/SPEC.md`)

What a real Rails-style app does on its most common request, modelled on
ONCE Campfire's room view: look up the room, query the newest 40 messages
joined with their authors (indexed, from a 5,000-message SQLite DB), and
render a 22.5 KB HTML page with every user-supplied string HTML-escaped
(names and bodies are full of `& < > " '` and UTF-8). The JSON variant
returns the same rows (12.2 KB). It measures the whole stack working
together: HTTP, routing, the SQLite driver (statement reuse, row
decoding, string handling), template rendering/escaping, and the cost of
writing a response that no longer fits in one small buffer.

Every server's output is compared **byte for byte** with a reference
rendering made from the DB by the harness before anything is timed
(separately, pipelined, and a 404 for a missing room). A server that
differs is reported INVALID with the first differing bytes and is not
ranked. Golden files: `bench/page/expected/`.

Servers: Facet (`build/page`: `examples/page`, an ordinary Facet app,
see docs/performance-data.md), C (kqueue + sqlite3 C API, hand-written), Go (net/http +
database/sql + mattn/go-sqlite3), Rust (axum + rusqlite), Bun (Bun.serve
routes + bun:sqlite).

### The same page on PostgreSQL and MySQL

`bench/page/load_server.rb` copies the page database into a PostgreSQL or
MySQL server (same rows; timestamps stay text, as SPEC.md has them), and
`bench/page_run.rb -db postgresql|mysql` runs the page against it: Facet
(`examples/page` built with `FACET_DB_ADAPTERS=postgresql,mysql2` into
`build/page-remote`: its own protocol clients, one connection per worker),
Go (net/http + database/sql with jackc/pgx or go-sql-driver/mysql,
`bench/page-go-sql`), Rust (axum + sqlx, `bench/page-rust-sqlx`) and Bun
(Bun.serve + Bun.sql, `bench/page-bun/server-sql.js`), all checked byte
for byte against the same golden files. Every pool has one connection per
core (`PAGE_POOL`). With `PAGE_DB_PID` (the postmaster's or mysqld's pid)
the table also has the database server's CPU per request.

```sh
bench/build.sh page-go-sql page-rust-sqlx bun
PGHOST=127.0.0.1 PGPORT=5432 PGUSER=me ruby bench/page/load_server.rb postgresql
MYSQL_PORT=3306 MYSQL_USER=me MYSQL_PWD=... ruby bench/page/load_server.rb mysql
mkdir -p tmp/page-remote && cp -R examples/page/{app,config,db} tmp/page-remote/
(cd tmp/page-remote && FACET_DB_ADAPTERS=postgresql,mysql2 ../../bin/facet build) && cp tmp/page-remote/bin/page-remote build/page-remote
PAGE_DATABASE_URL=postgres://me:pw@127.0.0.1:5432/campfire PAGE_DB_PID=$(head -1 $PGDATA/postmaster.pid) \
  bench/lock.sh run ruby bench/page_run.rb -db postgresql      # bench/page_results_postgresql.md
PAGE_DATABASE_URL=mysql://me:pw@127.0.0.1:3306/campfire PAGE_DB_PID=<mysqld pid> \
  bench/lock.sh run ruby bench/page_run.rb -db mysql           # bench/page_results_mysql.md
```

## The hand-written C servers

They exist to answer "how far is Facet from the machine?" Each is what a
competent C programmer would write for exactly this job, with no
framework, but doing the same work honestly (parsing what the others
parse, producing byte-identical output).

All three share one threading design: **one event loop per core** (kqueue
on macOS/BSD, epoll on Linux for c-ws and page-c), all registered on **one
shared listening socket**, accepting **one connection per wake-up** so
connections spread over the loops. Per-thread `SO_REUSEPORT` listeners
look equivalent but do not balance on macOS: the kernel hands every
connection to one of the sockets. Until this was fixed, `c-kqueue` (whose
loops each bound their own `SO_REUSEPORT` listener) ran all its traffic on
a single core; the numbers in `bench/results.md` from before
2026-12-22 are from that single-core configuration.

**`bench/c-ws`** (port 7315)
* Embedded SHA-1 and base64 for the handshake; no dependencies at all.
* Frames are parsed straight out of a per-loop 64 KB read buffer; only an
  incomplete tail is copied into a per-connection buffer. Unmasking XORs
  8 bytes at a time. Ping/pong, close (code echoed, then hang up),
  fragmentation (control frames may interleave), 64-bit lengths, UTF-8
  validation of text messages (ASCII fast path), close 1002/1007/1009 on
  violations, 1 MB message limit.
* JSON: a small validating scanner. The envelope's `command`, `identifier`
  and `data` strings are located without copying; `data` is unescaped
  (including `\uXXXX` and surrogate pairs) into a scratch buffer, parsed as
  an object, `action` is found, and the whole value is re-emitted
  compactly (strings copied as escaped tokens, numbers keep their exact
  digits). The reply is built after a 10-byte gap so the frame header is
  written in front of it without a copy.
* Subscriptions are per loop: each loop has an array of its own
  subscribers (O(1) swap-remove on close). A broadcast frame is built once;
  the originating loop copies it into its own subscribers' output buffers
  and appends one refcounted copy to an "outgoing" list. At the end of the
  pass the list is appended to every other loop's inbox under that loop's
  mutex (one lock per loop per pass, not per message) and the loop is
  woken with `EVFILT_USER` (kqueue) or an eventfd (epoll), unless a wake-up
  is already pending (an atomic flag coalesces them). The woken loop swaps
  its inbox out under the lock and delivers to its subscribers.
* Corking: every frame for a socket during one pass is appended to its
  output buffer; at the end of the pass each dirty socket gets exactly one
  `write()`. Partial writes wait for writability; a socket more than 16 MB
  behind is dropped. Output buffers come from a per-loop free list and go
  back once drained, so an idle socket costs ~100 bytes of user memory
  (plus kernel socket buffers, which no RSS number includes).
* The identifier must decode to an object with `"channel":"BenchChannel"`
  (otherwise `reject_subscription`), and `message` commands are honoured
  only for the identifier the socket subscribed with, as Action Cable
  does. No server-side ping timer (none of the baselines has one).

**`bench/page-c`** (port 8601)
* Each loop owns a read-only SQLite connection opened with
  `SQLITE_OPEN_NOMUTEX` (it never leaves its thread) and two statements
  prepared once with `SQLITE_PREPARE_PERSISTENT`, re-bound per request.
  Both queries run on every request; nothing is cached.
* The page is rendered directly from `sqlite3_column_text()` pointers into
  a per-loop body buffer: literal chunks are `memcpy`'d, escaping uses a
  256-entry table and copies unescaped runs whole, integers use a
  hand-rolled itoa. Headers (with the cached once-per-second `Date`) and
  the body are appended to the connection's output buffer; every response
  produced by one read (pipelining) leaves in one `write()`. Partial writes
  wait for writability (16 pipelined 22 KB pages do not fit a socket
  buffer).
* Links the system SQLite (`/usr/lib/libsqlite3.dylib` on macOS).

**`bench/c-kqueue`** (port 3001): the HTTP micro-benchmark ceiling, kqueue
only; one write per read, assumes small responses.

## Fairness: cores, versions, headers

Every server uses all cores by default:

| Server | How it uses the cores |
|---|---|
| Facet | one single-threaded worker process per core (`FACET_WORKERS`, default = cores) plus a supervisor; broadcasts cross processes through shared-memory rings between the workers |
| C | one event-loop thread per core (`THREADS=n` to override) |
| Go | goroutines on `GOMAXPROCS` OS threads, default = cores |
| Rust | tokio multi-threaded runtime, one worker thread per core (actix-web: one worker per core) |
| Bun | **one process, one JavaScript thread** (uWebSockets/IO in native code). Bun has no in-process multi-core HTTP server |
| Node | one process, one thread |

Bun multi-process: `bench/page-bun/cluster.js` starts one Bun process per
core on the same port with `Bun.serve({ reusePort: true })`. Only Linux
balances `SO_REUSEPORT` listeners; on macOS one process receives every
connection (verified: of 4 processes, one used 1.0 s CPU and the others
0.02 s), so `page_run.rb` runs that row only on Linux and lists it as
skipped elsewhere. Facet, the C servers and the others share one listener
instead, which balances everywhere.

Versions: Bun is pinned in `bench/bun-runtime/package.json` (1.5.0) and
installed per project by `bench/build.sh`; the harnesses prefer it over a
global `bun`. The WebSocket results in `bench/ws_results.md` (22:55 UTC)
use that Bun 1.5.0; an earlier table (16:28 UTC) was taken with a global
Bun 1.0.1 (2023). `bench/ws_run.rb` records the machine's load average in
the results file, and measures idle and held memory once RSS has settled. Go
modules and Cargo lockfiles are committed. SQLite: C, Rust and Bun use the
OS's SQLite on macOS; mattn/go-sqlite3 always compiles its bundled copy.

Rust page server: the rusqlite connection lives in a `thread_local!` on
each tokio worker and queries run inline (tens of microseconds), the same
trade the C server makes, rather than via `spawn_blocking` or a pool.
Go: `database/sql` pool of 2×GOMAXPROCS connections, statements prepared
once (re-prepared lazily per pooled connection), rows read as
`sql.RawBytes`. Bun: `db.query()` caches statements, rows fetched with
`.values()`. All escape with their own five-character escaper because the
standard ones differ (Go `&#34;`, `Bun.escapeHTML` `&#x27;`).

Headers: every server sends `Server`, `Date`, `Content-Type` and
`Content-Length` (no chunked encoding) on the HTTP workloads;
`page_run.rb` warns about any server that omits one.

## Reading the numbers

**req/s or msg/s** is what the load generator achieved. The load
generator runs on the same machine and takes cores too, so for the fast
servers throughput is often capped by the machine, not by the server: two
servers can show the same req/s while one burns twice the CPU.

**CPU µs per request** (or per message/delivery) is the fairer comparison
in that regime. The harness reads the cumulative user+system CPU time of
the server's whole process tree (`ps -o time`, all workers/threads) before
and after a cell and divides by the requests served (scaled to include the
1 s warm-up, which is also in the CPU delta). It is roughly "how many
cores' worth of work a request costs": at 10 µs/request one core serves
100k req/s. Caveats: `ps` reports CPU time with 10 ms granularity
(negligible over a 6 s cell), it includes the server's idle/timer work,
and it excludes kernel work charged elsewhere (e.g. loopback TCP
processing attributed to the load generator), so it slightly flatters
everyone equally.

**p50 / p99** are per-request latencies seen by the load generator
(per-batch when pipelined); they include load-generator scheduling delay
on a busy machine.

**Pipelined (p=16)** numbers stress the server's parsing and writing path;
**p=1** is closer to real browsers and is dominated by syscalls and
wake-ups.

**RSS** is the resident set of the whole process tree: idle after startup,
and after the load runs. For WebSockets, memory per socket is measured on a
fresh process holding N subscribed idle sockets.

Noise: run on a quiet machine (no compiles, no browsers), plugged in, and
repeat a run if a result looks off; differences under ~5% between servers
are within run-to-run variation on a laptop.
