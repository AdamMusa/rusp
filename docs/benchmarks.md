# Benchmarks

Rusp's goal is to beat Rust, Go and Bun on every metric and to come as
close as possible to hand-written C. This document describes the measuring
stick: the workloads, the reference implementations, how to run them
fairly, and how to read the numbers.

Everything lives in `bench/`. The competitor implementations (the C, Go,
Rust, Bun, Node and Phoenix servers described below) and the Go load
generators (`loadgen`, `wsload`, `crudload`) are not part of the published
repository: they are kept locally in `bench/<name>/` (listed in
`.gitignore`), and `bench/rivals.rb` and `bench/build.sh` find them from any
checkout. `RUSP_BENCH_RIVALS=/path/to/checkout` points the harnesses at
another copy.


| Path | What |
|---|---|
| `bench/build.sh` | builds every baseline into `bench/bin/` (Phoenix: releases under each project's `_build/prod/rel/`), installs the pinned Bun, seeds the page and CRUD DBs |
| `bench/lock.sh` | machine-wide benchmark lock; every harness refuses to run without it |
| `bench/run.rb` | HTTP micro-benchmark (`/`, `/json`, `/users/:id`) → `bench/results.md` |
| `bench/ws_run.rb` | WebSocket benchmark (Action Cable protocol) → `bench/ws_results.md` |
| `bench/page_run.rb` | room-page benchmark (SQLite + HTML) → `bench/page_results.md` |
| `bench/crud_run.rb` | CRUD benchmark (JSON API, SQLite reads and writes) → `bench/crud_results.md` |
| `bench/loadgen` | HTTP/1.1 keep-alive load generator (Go), used for every HTTP server |
| `bench/wsload` | WebSocket load generator (Go, gorilla/websocket), used for every WS server |
| `bench/crudload` | the CRUD read/write mix over keep-alive connections (Go) |
| `bench/page/` | page workload: `SPEC.md`, `seed.rb`, golden outputs in `expected/` |
| `bench/crud/` | CRUD workload: `SPEC.md`, `seed.rb` (the pristine `seed.sqlite3`; servers get a fresh copy each) |
| `bench/crud-rusp` | the Rusp CRUD app (an ordinary Rusp app: models, controller, `resources :articles`, migrations) |
| `bench/c-kqueue`, `bench/c-ws`, `bench/page-c`, `bench/crud-c` | the hand-written C ceilings |
| `bench/go-*`, `bench/ws-go`, `bench/page-go`, `bench/crud-go` | Go |
| `bench/rust-actix`, `bench/ws-rust`, `bench/page-rust`, `bench/crud-rust` | Rust |
| `bench/bun-hello`, `bench/ws-bun`, `bench/page-bun`, `bench/crud-bun`, `bench/bun-runtime` | Bun (pinned version) |
| `bench/ws-node` | Node |
| `bench/phoenix-hello`, `bench/ws-phoenix`, `bench/page-phoenix`, `bench/crud-phoenix` | Phoenix 1.8 on Bandit (Elixir; hex packages pinned by each `mix.lock`) |

## Reproducing

```sh
bench/build.sh                                   # all baselines (C, Go, Rust, Bun, Phoenix), seeds bench/page and bench/crud
bin/rusp build examples/hello/app.rb -o build/hello   # Rusp servers (see each harness for the binary it runs);
                                                        # a single-file app with controllers builds through
                                                        # `rusp build app.rb` (it generates their dispatch)
spinel examples/wsbench/app.rb -o build/wsbench
(cd examples/page && ../../bin/rusp build) && rm -f build/page && cp examples/page/bin/page build/page
                                                 # the room-page app (bench/page/SPEC.md; PORT, PAGE_DB from the environment)
bench/build.sh crud-rusp                        # the CRUD app: (cd bench/crud-rusp && ../../bin/rusp build) -> build/crud
                                                 # (bench/crud/SPEC.md; PORT, CRUD_DB from the environment)

bench/lock.sh run ruby bench/run.rb
bench/lock.sh run ruby bench/ws_run.rb
bench/lock.sh run ruby bench/page_run.rb
bench/lock.sh run ruby bench/crud_run.rb
```

The Phoenix baselines need Elixir and Erlang/OTP (`mix`); `bench/build.sh
phoenix` runs `mix deps.get --only prod` and `mix release` with
`MIX_ENV=prod` in each of the four projects (or name one:
`bench/build.sh crud-phoenix`). The harnesses run the release's start
script (`_build/prod/rel/<app>/bin/<app> start`).

Useful knobs: `DUR=2` (seconds per cell, default 5), `CONNS=64`,
`HOLD=5000` (WebSocket idle-socket count), `RESULTS=/tmp/x.md` (write the
table elsewhere, e.g. for a smoke run), `-only C,Rusp` (ws_run.rb,
page_run.rb and crud_run.rb: substring filter on server names; run.rb takes
`ONLY=C,Rusp` from the environment). Servers whose binaries are missing
are skipped.

Ports: `run.rb` 7300 (Rusp), 3001–3006; `ws_run.rb` 7310–7316;
`page_run.rb` 8600–8606; `crud_run.rb` 8700–8705. A harness aborts if a
port is already taken.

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
runs, `RUSP_BENCH_LOCK=<pid>` is exported; `bench/bench_lock.rb`, required
by every harness, aborts unless that PID is the current owner.
Humans who know the machine is quiet can bypass it with
`RUSP_BENCH_NOLOCK=1`. `bench/page_run.rb -validate-only` and
`bench/crud_run.rb -validate-only` need no lock (they measure nothing). The lock serializes *benchmarks*; it cannot stop
other work (compiles, browsers) from running, so check the machine is
quiet before a run whose numbers you intend to publish.

## The scoreboard

`ruby bench/scoreboard.rb` runs every metric for Rusp and every competitor
through the harnesses below and writes [bench/SCOREBOARD.md](../bench/SCOREBOARD.md):
per metric the winner and its margin over the runner-up, Rusp's rank and
value, the load average, and the metrics Rusp loses ranked by how much.
Rusp runs as `rusp build` makes it with no setting but its port (the
defaults, [performance-defaults.md](performance-defaults.md)); every rival
as written.

```sh
ruby bench/scoreboard.rb --plan        # sessions, servers, minutes
ruby bench/scoreboard.rb               # build what is missing, every session, the report
ruby bench/scoreboard.rb --resume      # after a stop: the sessions not finished yet
ruby bench/scoreboard.rb --dry-run     # HTTP at 64 clients and WebSocket echo, 2 s cells
ruby bench/scoreboard.rb --report      # the report again from bench/scoreboard.jsonl
```

In a worktree whose main checkout does not hold the competitors, say where
they are: `--rivals /path/to/checkout` (or `RUSP_BENCH_RIVALS`); the
scoreboard passes it on to every harness.

| Session | Harness | Metrics |
|---|---|---|
| `http` | `run.rb` | hello and JSON: req/s, p50, p99 at 64 and 1,024 clients and 10,000 keep-alive; binary size, startup, idle CPU, idle / peak / after-load footprint and RSS |
| `page`, `crud` | `page_run.rb`, `crud_run.rb` | req/s and p99 at 64 clients; peak footprint |
| `ws` | `ws_rounds.rb` | echo at 64, 1,000 and 10,000 clients, fan-out to 1,000: msg/s and p99 |
| `scale-idle-10k`, `-50k`, `-100k`, `scale-fanout-50k` | `scale_run.rb` | connect rate to 10k, 50k and 100k sockets; memory per idle socket (10k); fan-out to 50,000 at 10 msg/s |
| `campfire` | `campfire/compare.rb` | `room_show`, `messages_page`, posting (256 clients), 1,000-client fan-out; posting's peak RSS |

How it keeps the numbers honest: rounds are interleaved (round 1 of every
session, then round 2; inside a session the server order rotates), values
are medians of 3 rounds (`--rounds`); every session is one acquisition of
the benchmark lock planned under 45 minutes, and skips its remaining steps
rather than run past it; a session starts only when the 1-minute load
average is under 10 (`--max-load`; it waits up to `--wait-quiet` seconds,
then stops, and `--resume` continues); every row records the load average,
and a metric with a row over 10 is marked noisy and gets no winner. Rows
go to `bench/scoreboard.jsonl`: the harnesses write them when `JSONL=path`
is set (`bench/jsonl.rb`), next to their usual tables. Servers that take
their port from `PORT` listen in 10600-10699 (`PORT_BASE` in each
harness); the others where their code says. Campfire runs every app with
`BENCH_CPUS=4` (the verification harness's cpuset, `--campfire-cpus`) and
Rusp's elastic workers on, as shipped.

## Workloads

### 1. HTTP micro-benchmark (`bench/run.rb`)

`/` (13-byte text), `/json` (`{"message":"Hello, World!"}` serialized per
request), `/users/:id` (dynamic route + JSON). It measures the per-request
overhead of the HTTP stack: parsing, routing, response writing. With 16
requests pipelined per connection the network round trip is amortized and
the server's own cost dominates. Rusp vs C (kqueue), Go fasthttp, Go
net/http, Rust actix-web, Bun (`bench/bun-hello`: one process, one
JavaScript thread; Bun has no in-process multi-core HTTP server) and
Phoenix (`bench/phoenix-hello`: a router and one controller on Bandit,
`text/2` and `json/2` with Jason, no request logging). CPU per
request is reported in total and as user time alone (the server's own
code, outside the kernel), which is the least noisy signal on a shared
machine. `RUSP_HELLO_BIN=path` measures another Rusp build and
`ONLY=Rusp,C` runs a subset. The C, Go and Rust servers use all cores
(threads sharing one listener), Rusp its default of one worker process
per core, Phoenix one BEAM scheduler per core. How the HTTP path got its numbers: `docs/performance-http.md`.

On Apple silicon every cell also reports **E-cores**: the share of the
server's instructions that ran on efficiency cores (`bench/bin/pidstat`,
which reads `proc_pid_rusage`'s performance-core count). A request takes
two to four times as long there, and the share moves from run to run with
the machine's other work: on a shared machine Rust axum's page p99 went
from 16 to 130 ms as its share went from 15% to 26%, and Rusp's from 26 to
106 ms as its share went from 18% to 30% (performance-http.md, Part 9). Read a p99 next to its E-cores.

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

Servers: Rusp, C (hand-written, below), Go (gorilla/websocket, hub
pattern), Rust (tokio-tungstenite, broadcast channel), Bun (built-in
uWebSockets with native pub/sub), Node (`ws`), Phoenix (below).

**`bench/ws-phoenix`** (port 7316): Phoenix Channels have their own wire
protocol, so the Action Cable protocol is a raw WebSocket handler: a
Phoenix controller upgrades `/cable` with `WebSockAdapter.upgrade` (Bandit,
`actioncable-v1-json` subprotocol selected, no compression) to a
`WebSock` module, one BEAM process per socket. Envelope and data are
decoded and re-encoded with Jason. Broadcasts go through `Phoenix.PubSub`
(the way a Phoenix app broadcasts; its local registry is partitioned one
per scheduler): the frame is encoded once and the same binary is
delivered to every subscribed socket process, which pushes it. It checks
the channel (`BenchChannel`, else `reject_subscription`) and honours
`message` only for a subscribed identifier, like the C server, and passes
all of `bench/ws_protocol_test.rb`.

`ruby bench/ws_protocol_test.rb [port]` checks a server's RFC 6455 and
Action Cable behaviour over raw sockets (handshake accept key, ping/pong,
fragmentation with an interleaved ping, 64-bit lengths, pipelined
messages, close codes, broadcast across all loops). The C server passes
all of it; the last four checks (rejecting unknown channels, unmasked
frames, invalid UTF-8) are strictness the other baselines need not share
(Phoenix on Bandit passes all of it too).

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

Servers: Rusp (`build/page`: `examples/page`, an ordinary Rusp app,
see docs/performance-data.md), C (kqueue + sqlite3 C API, hand-written), Go (net/http +
database/sql + mattn/go-sqlite3), Rust (axum + rusqlite), Bun (Bun.serve
routes + bun:sqlite), Phoenix (`bench/page-phoenix`: Bandit, Ecto +
ecto_sqlite3 with `preload: [:user]`, i.e. the messages then their users,
a HEEx template for the page, `Jason.OrderedObject` for the JSON so the
keys keep the spec's order; a read-only Ecto pool of 2 connections per
scheduler).

### 4. CRUD (`bench/crud_run.rb`, spec in `bench/crud/SPEC.md`)

A Rails-style JSON API over one resource, the thing most apps are made of:
`resources :articles` with `index` (20 per page, newest first, each with
its author's name), `show`, `create` (validations: title present and at
most 200 characters, author must exist; 201, or 422 with
`{"errors":{"title":["can't be blank"]}}`), `update` (PATCH, partial),
`destroy` (204), 404s; timestamps set by the server. The load
(`bench/crudload`, 64 keep-alive connections, one request in flight each)
is 60% index, 25% show, 10% create, 4% update, 1% delete (of an article the
same connection created), so every server **writes** to one SQLite file in
WAL mode while it serves reads. Each server starts from a fresh copy of
the deterministic seed (50 authors, 10,000 articles); after the run the
harness checks that the article count equals 10,000 + creates − deletes.

Before timing, every server runs a 34-step script on one keep-alive
connection (plus 4 pipelined GETs) against a reference model of the spec:
pagination, escapes, NULLs, `\uXXXX` request escapes, a 200-character title
of 2- and 4-byte characters (valid) and a 201-character one (422),
blank/whitespace titles, missing authors, partial updates, delete then 404,
ids not reused. Bodies must match byte for byte, except that timestamps the
server sets are matched by format (`YYYY-MM-DD HH:MM:SS` UTC) and by clock
(within 2 s of the request) and then must be repeated exactly. Reported:
req/s, p50/p99 overall and for writes alone, CPU µs per request, RSS idle
and after the load, startup.

All servers use WAL, `synchronous = NORMAL`, `foreign_keys = ON` and a
5 s busy timeout. SQLite has one writer at a time; how each server holds
its connections is its own idiomatic choice:

| Server | Connections and writes |
|---|---|
| Rusp (`bench/crud-rusp`, `build/crud`) | the app as `rusp generate api` writes it (`validates`, `belongs_to`, `params.require(:article).permit(...)`, `render json: ..., status: :created`, `head :no_content`); one SQLite connection per worker process (one worker per core); Active Record semantics: the author is loaded for the presence check and the JSON, `includes(:author)` on the index |
| C (`bench/crud-c`) | one read-write connection per event-loop thread, six statements prepared once; each write one autocommit statement; responses rendered from the values in hand; a loop waiting for the write lock blocks its own sockets |
| Go (`bench/crud-go`) | net/http (1.22 patterns), one `database/sql` pool of 2×GOMAXPROCS go-sqlite3 connections, prepared statements; encoding/json in and out (structs in the spec's key order, HTML escaping off) |
| Rust (`bench/crud-rust`) | axum on tokio (one worker per core); one rusqlite connection per worker thread in a `thread_local`, `prepare_cached`, queries inline on the worker (as page-rust); serde_json in and out |
| Bun (`bench/crud-bun`) | `Bun.serve` routes, one bun:sqlite connection, `db.query()` statements; one process, one JavaScript thread |
| Phoenix (`bench/crud-phoenix`) | laid out as `mix phx.gen.json` does: a `Blog` context, an `Article` changeset (`validate_required`, `validate_length(count: :codepoints)`, an author-exists check with Rails' messages), `ArticleJSON` view, `FallbackController`; Ecto + ecto_sqlite3 pool of 2 connections per scheduler (Exqlite runs queries on dirty schedulers), `preload: [:author]`, timestamps stored as text (`datetime_type: :text_datetime`) |

The Rusp app is written as in Rails. (When this benchmark was written,
Rusp stored a JSON `null` for a string column as `""`; it now stores
NULL as Rails does, and `params[:x]` reads nil. The script still sends no
JSON null for a string column, so every server is checked on the same
requests.) Everything else in the app is what
`rusp generate api` produces plus `includes(:author)`, `page`/`offset`
and `to_json_with(include: { author: { only: [:id, :name] } })`.

### The same page on PostgreSQL and MySQL

`bench/page/load_server.rb` copies the page database into a PostgreSQL or
MySQL server (same rows; timestamps stay text, as SPEC.md has them), and
`bench/page_run.rb -db postgresql|mysql` runs the page against it: Rusp
(`examples/page` built with `RUSP_DB_ADAPTERS=postgresql,mysql2` into
`build/page-remote`: its own protocol clients, one connection per worker),
Go (net/http + database/sql with jackc/pgx or go-sql-driver/mysql,
`bench/page-go-sql`), Rust (axum + sqlx, `bench/page-rust-sqlx`) and Bun
(Bun.serve + Bun.sql, `bench/page-bun/server-sql.js`), all checked byte
for byte against the same golden files. Every server gets the same number
of database connections: three per core by default (Rusp runs that many
single-connection workers for a server database, `RUSP_DB_WORKERS_PER_CORE`;
the others' pools are sized by `PAGE_POOL`, which they read); `PAGE_POOL=n`
sets it for all of them. `PAGE_PORT_BASE` moves the four ports (default
8620). With `PAGE_DB_PID` (the postmaster's or mysqld's pid) the table also
has the database server's CPU per request.

```sh
bench/build.sh page-go-sql page-rust-sqlx bun
PGHOST=127.0.0.1 PGPORT=5432 PGUSER=me ruby bench/page/load_server.rb postgresql
MYSQL_PORT=3306 MYSQL_USER=me MYSQL_PWD=... ruby bench/page/load_server.rb mysql
mkdir -p tmp/page-remote && cp -R examples/page/{app,config,db} tmp/page-remote/
(cd tmp/page-remote && RUSP_DB_ADAPTERS=postgresql,mysql2 ../../bin/rusp build) && cp tmp/page-remote/bin/page-remote build/page-remote
PAGE_DATABASE_URL=postgres://me:pw@127.0.0.1:5432/campfire PAGE_DB_PID=$(head -1 $PGDATA/postmaster.pid) \
  bench/lock.sh run ruby bench/page_run.rb -db postgresql      # bench/page_results_postgresql.md
PAGE_DATABASE_URL=mysql://me:pw@127.0.0.1:3306/campfire PAGE_DB_PID=<mysqld pid> \
  bench/lock.sh run ruby bench/page_run.rb -db mysql           # bench/page_results_mysql.md
```

## The hand-written C servers

They exist to answer "how far is Rusp from the machine?" Each is what a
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

**`bench/crud-c`** (port 8701)
* page-c's event loops, listener and output path. Requests with
  `Content-Length` bodies up to 1 MB are parsed from the per-loop read
  buffer (413 beyond, 400 for chunked or malformed requests).
* Each loop owns one read-write SQLite connection (`SQLITE_OPEN_NOMUTEX`,
  WAL, `synchronous=NORMAL`, `foreign_keys=ON`, `busy_timeout` 5000 ms) and
  six statements prepared once with `SQLITE_PREPARE_PERSISTENT`: index
  page and show (articles JOIN authors), author name, INSERT, UPDATE of all
  columns, DELETE. Every write is one autocommit statement: a create is the
  author lookup (validation, and the name for the response) then the
  INSERT (`sqlite3_last_insert_rowid`); an update loads the row, applies
  the keys present, looks up the author, UPDATEs; a delete tells 204 from
  404 by `sqlite3_changes()`. Responses are rendered from the values in
  hand. A loop that finds the write lock taken waits in SQLite's busy
  handler, blocking its own sockets meanwhile, as a single-threaded Rusp
  worker does.
* JSON bodies go through a small validating parser (every escape,
  `\uXXXX` surrogate pairs to UTF-8, unknown keys and nested values
  skipped); malformed JSON or no `article` object is a 400. The `Date`
  header and the timestamp are cached once per second per loop.

**`bench/c-kqueue`** (port 3001): the HTTP micro-benchmark ceiling, kqueue
only; one write per read, assumes small responses.

## Fairness: cores, versions, headers

Every server uses all cores by default:

| Server | How it uses the cores |
|---|---|
| Rusp | one single-threaded worker process per core (`RUSP_WORKERS`, default = cores) plus a supervisor; broadcasts cross processes through shared-memory rings between the workers |
| C | one event-loop thread per core (`THREADS=n` to override) |
| Go | goroutines on `GOMAXPROCS` OS threads, default = cores |
| Rust | tokio multi-threaded runtime, one worker thread per core (actix-web: one worker per core) |
| Bun | **one process, one JavaScript thread** (uWebSockets/IO in native code). Bun has no in-process multi-core HTTP server |
| Node | one process, one thread |
| Phoenix | one BEAM VM, one scheduler per core (the default), plus dirty schedulers for the SQLite NIF; a MIX_ENV=prod release with code reloading off and no per-request or query logging, distribution off (no epmd); the VM's scheduler flags are left at their defaults (its schedulers spin briefly before sleeping, which shows up in CPU per request) |

Bun multi-process: `bench/page-bun/cluster.js` starts one Bun process per
core on the same port with `Bun.serve({ reusePort: true })`. Only Linux
balances `SO_REUSEPORT` listeners; on macOS one process receives every
connection (verified: of 4 processes, one used 1.0 s CPU and the others
0.02 s), so `page_run.rb` runs that row only on Linux and lists it as
skipped elsewhere. Rusp, the C servers and the others share one listener
instead, which balances everywhere.

Versions: Bun is pinned in `bench/bun-runtime/package.json` (1.5.0) and
installed per project by `bench/build.sh`; the harnesses prefer it over a
global `bun`. The WebSocket results in `bench/ws_results.md` (22:55 UTC)
use that Bun 1.5.0; an earlier table (16:28 UTC) was taken with a global
Bun 1.0.1 (2023). `bench/ws_run.rb` records the machine's load average in
the results file, and measures idle and held memory once RSS has settled. Go
modules and Cargo lockfiles are committed. SQLite: C, Rust and Bun use the
OS's SQLite on macOS; mattn/go-sqlite3 always compiles its bundled copy.

Phoenix: Phoenix 1.8, Bandit 1.16, Ecto 3.15 / ecto_sqlite3 (Exqlite
compiles its bundled SQLite), Jason, pinned by each project's `mix.lock`;
built with the Elixir/OTP on the machine (Elixir 1.20, OTP 29 here). Each
endpoint adds a `server: Phoenix` header; Bandit sends `date` and
`content-length` (and `vary`/`cache-control`, which Phoenix adds). The
"binary" in `run.rb`'s footprint table is the release directory (ERTS,
compiled BEAM files, start script). The VM's resident set peaks while it
boots (~200 MB) and falls over the next ~15 s as boot-time memory is given
back (on a busy macOS machine it keeps falling as idle pages are
compressed), so every harness waits `PHOENIX_SETTLE` seconds (default 15)
before taking Phoenix's idle RSS.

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
