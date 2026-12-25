# Rusp

**Rusp is the fastest Ruby full-stack web framework: Rails-style Ruby,
compiled ahead of time by [Spinel](https://github.com/matz/spinel) into a
single native binary.** Spinel is Matz's whole-program Ruby → C compiler;
there is no Ruby VM at run time.

* **High performance and low latency from plain Ruby.** On the Campfire
  application, Rusp serves 39-52× Rails' requests per second on the read
  routes, with p99 latency of 4.1-5.2 ms (numbers below).
* **One binary, no runtime dependencies.** The HTTP server, router,
  controllers, ORM, templates, static assets and your app are one
  executable: deploying is copying a file. It starts in 0.12 s and idles at
  35 MiB (Rails: 6.06 s, 303 MiB).
* **Rails' conventions and DSL**, built in: ActiveRecord-style models and
  migrations, controllers, ERB views, Action Cable WebSockets, background
  jobs, mailers, authentication and an admin panel.
* **The hot paths in C** through Spinel's FFI: sockets, kqueue/epoll,
  HTML escaping, crypto kernels and SQLite.

```ruby
class PostsController < ApplicationController
  before_action :set_post, only: [:show, :edit, :update, :destroy]

  def index
    @posts = Post.where(published: true).order(created_at: :desc).to_a
  end

  def create
    @post = Post.new(post_params)
    if @post.save
      PostPublishedJob.perform_later("post_id" => @post.id)
      redirect_to @post, notice: "Post was successfully created."
    else
      render :new, status: :unprocessable_entity
    end
  end

  private

  def set_post
    @post = Post.find(params[:id])
  end

  def post_params
    params.require(:post).permit(:title, :body)
  end
end

Rusp.routes do
  root "pages#home"
  resources :posts do
    member { post :publish }
    resources :comments, only: [:index, :create]
  end
end
```

## Benchmarks

### Campfire: Rusp against Rails, Django, Express and Elixir

The same chat application (Basecamp's ONCE Campfire, its published ports,
and Rusp's port in [examples/campfire](examples/campfire)) on one Apple M2,
each app sized for 4 cores, every response validated against the route
contracts. Requests per second at 64 clients (medians of 3 rounds):

| Route | **Rusp** | Rails | Django | Express | Elixir | Rusp vs Rails |
|---|--:|--:|--:|--:|--:|--:|
| Room page | **64,372** | 1,637 | 1,125 | 24,450 | 4,101 | 39× |
| Messages page | **81,596** | 1,859 | 1,203 | 29,126 | 4,133 | 44× |
| Sidebar | **91,053** | 2,209 | 1,094 | 22,614 | 3,940 | 41× |
| Search | **91,654** | 1,750 | 1,456 | 28,175 | 3,955 | 52× |

p99 latency and server CPU per request at 64 clients:

| Route | **Rusp** p99 | Rails p99 | Django p99 | Express p99 | Elixir p99 | **Rusp** CPU/req | Rails CPU/req | Express CPU/req | Elixir CPU/req |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| Room page | **4.1 ms** | 172 ms | 103 ms | 11.0 ms | 29.6 ms | **0.027 ms** | 2.02 ms | 0.140 ms | 1.05 ms |
| Messages page | **4.5 ms** | 135 ms | 87 ms | 8.9 ms | 33.2 ms | **0.029 ms** | 2.04 ms | 0.115 ms | 0.99 ms |
| Sidebar | **5.2 ms** | 112 ms | 107 ms | 26.0 ms | 29.6 ms | **0.024 ms** | 1.87 ms | 0.100 ms | 1.03 ms |
| Search | **5.1 ms** | 140 ms | 79 ms | 16.6 ms | 29.6 ms | **0.026 ms** | 2.05 ms | 0.105 ms | 1.00 ms |

| | **Rusp** | Rails | Django | Express | Elixir |
|---|--:|--:|--:|--:|--:|
| Startup | **0.12 s** | 6.06 s | 1.23 s | 1.04 s | 0.84 s |
| Idle memory (RSS) | **35 MiB** | 303 MiB | 331 MiB | 520 MiB | 208 MiB |

Notes:

* Posting a message is not like for like yet: the other ports send Web
  Push notifications, and Rusp's port does not yet.
* The read routes use Rusp's response cache, as the published ports also
  do.
* The results come from one machine. Full tables (16 and 64 clients, every
  route, p50, peak memory) and the method:
  [bench/campfire/results/frameworks-2026-12-24.md](bench/campfire/results/frameworks-2026-12-24.md),
  [bench/campfire/README.md](bench/campfire/README.md).

### Against hand-written C, Rust, Go, Bun and Phoenix

Rusp is also measured against hand-written C servers and against Rust,
Go, Bun and Phoenix on the same workloads. It does not beat all of them
everywhere yet; the tables below say where it stands. Method:
[docs/benchmarks.md](docs/benchmarks.md); analysis:
[HTTP](docs/performance-http.md), [data](docs/performance-data.md),
[WebSockets](docs/performance-websockets.md),
[memory](docs/performance-memory.md), [scale](docs/performance-scale.md).

Seven servers, the same workloads, the same load generators, one
benchmark at a time through `bench/lock.sh`, on an Apple M2 (8 cores)
with the load generator on the same machine. Runs of 2026-12-23 on master
(after the PostgreSQL/MySQL, native-dependency and folder merges). Each
run started at load average 4-6; the benchmark itself raises it.
**CPU per request** (all of a server's processes, user + system) is the
steadier figure; requests per second move up to ±30% between runs on
this machine for every server. Every database server's output is
checked byte for byte before it is timed. Full tables:
[bench/results.md](bench/results.md), [bench/page_results.md](bench/page_results.md),
[bench/crud_results.md](bench/crud_results.md), [bench/ws_results.md](bench/ws_results.md);
method: [docs/benchmarks.md](docs/benchmarks.md).

### CRUD: a JSON API over SQLite (the realistic one)

60% paginated index (20 articles with their authors), 25% show, 10%
create (validated), 4% update, 1% delete; 64 connections, one request in
flight each, all writing to one WAL-mode SQLite file
([bench/crud/SPEC.md](bench/crud/SPEC.md)).

| Server | req/s | CPU µs/req | p99 | RSS after load |
|---|--:|--:|--:|--:|
| C (hand-written) | 49,434 | 36.3 | 19.4 ms | 7.7 MB |
| Rust (axum + rusqlite) | 47,017 | 46.1 | 4.3 ms | 10.0 MB |
| **Rusp** | **44,596** | **60.8** | 19.2 ms | 139.2 MB |
| Go (net/http + go-sqlite3) | 33,287 | 151.0 | 8.2 ms | 28.0 MB |
| Bun (one process) | 26,842 | 36.4 | 7.6 ms | 51.2 MB |
| Phoenix (Bandit + Ecto) | 9,948 | 700.3 | 14.2 ms | 209.5 MB |

### Database page: two queries, 40 rows, a 22 KB HTML page

| Server | req/s | CPU µs/req | req/s, 16 pipelined | CPU µs/req, 16 pipelined |
|---|--:|--:|--:|--:|
| C (hand-written) | 71,914 | 50.1 | 155,720 | 42.6 |
| Rust (axum + rusqlite) | 74,424 | 72.1 | 95,881 | 62.9 |
| **Rusp** | **49,470** | **116.9** | **68,647** | **95.3** |
| Go (net/http + go-sqlite3) | 29,494 | 160.5 | 36,336 | 136.0 |
| Bun (one process) | 12,242 | 84.5 | 12,045 | 86.3 |
| Phoenix (Bandit + Ecto) | 4,392 | 1,573.8 | 4,384 | 1,699.7 |

### HTTP: `/`, `/json`, `/users/:id`

| Server | CPU µs/req, one request in flight | CPU µs/req, 16 pipelined | req/s `/users/:id`, 16 pipelined |
|---|--:|--:|--:|
| C (hand-written kqueue) | 11.7-13.6 | 1.13-1.42 | 1,710,425 |
| **Rusp** | **12.7-13.8** | **1.37-2.16** | **1,611,777** |
| Bun (one process) | 7.4-7.5 | 3.75-4.00 | 251,943 |
| Rust actix-web | 20.0-22.4 | 2.36-4.03 | 1,356,268 |
| Go fasthttp | 25.1-26.7 | 1.85-3.15 | 1,393,941 |
| Go net/http | 33.0-34.3 | 16.8-18.3 | 229,830 |
| Phoenix (Bandit) | 46.4-48.3 | 26.3-28.4 | 175,468 |

### WebSockets: the Action Cable protocol

| Server | Echo CPU µs/msg | Fan-out/s, 100 subscribers | Fan-out/s, 1,000 subscribers, 64 in flight | CPU µs/delivery | KB per idle socket |
|---|--:|--:|--:|--:|--:|
| Bun (uWebSockets, C++) | 8.0 | 692,817 | 1,584,331 | 0.30 | 3.5 |
| C (hand-written) | 13.0 | 584,027 | 1,612,395 | 0.42 | 0.2 |
| **Rusp** | **12.8** | **576,593** | **1,602,711** | **0.45** | **4.6** |
| Node (ws) | 11.0 | 209,673 | 206,731 | 4.76 | 10.7 |
| Rust (tokio-tungstenite) | 31.4 | 232,873 | 145,776 | 11.47 | 132.4 |
| Go (gorilla/websocket) | 33.1 | 251,115 | 163,145 | 11.39 | 56.0 |
| Phoenix (Bandit + PubSub) | 40.9 | 215,182 | 93,087 | 15.87 | 33.8 |

### Where Rusp stands, plainly

* **Ahead of Go, Rust and Phoenix** on CPU per request in every HTTP
  and WebSocket test, and of Go and Phoenix on both database
  benchmarks. Phoenix uses 11-18x Rusp's CPU per database request and
  3-20x per HTTP request.
* **Behind Rust on the database benchmarks:** Rust axum uses 24% less CPU
  on CRUD (46 vs 61 µs) and 34-38% less on the page; its throughput is 5%
  (CRUD) to 50% (page) higher.
* **Behind hand-written C** almost everywhere: by 0-15% on HTTP with one
  request in flight (Rusp is cheaper on `/users/:id`), 21-52% pipelined
  (most on dynamic routes), 0-7% on WebSocket fan-out (Rusp's echo is
  slightly cheaper than this C server's), and 1.7-2.3x on the database
  benchmarks. Closing that gap
  is the next piece of work: reading rows and rendering straight into
  the output buffer, as the C server does.
* **Behind Bun** on CPU per HTTP request without pipelining (7.5 vs 13 µs),
  on WebSocket echo (8.0 vs 12.8 µs) and fan-out (693k vs 577k deliveries/s
  to 100 subscribers); Bun runs on one core, so Rusp serves 6x its
  pipelined HTTP and 1.7-5.7x its database throughput.
* **Memory is Rusp's weakest number:** 26-48 MB idle (eight worker
  processes plus a supervisor) and up to 232 MB after the database page
  benchmark, against 2-51 MB for C, Rust, Go and Bun. Only Phoenix uses
  more.
* **Telemetry** (`bench/telemetry_run.rb`, 10% of traces sampled) costs
  +1.5% to +4.3% CPU per request, +13% on pipelined `/`.

Reproduce: `bench/build.sh`, `bin/rusp build examples/hello/app.rb -o build/hello`, then
`bench/lock.sh run ruby bench/run.rb` (details in `docs/benchmarks.md`).

## Quick start

Rusp needs Spinel and a C compiler; the `rusp` command is itself a Spinel
binary:

```sh
git clone https://github.com/matz/spinel && (cd spinel && make deps && make)
SPINEL=$PWD/spinel/spinel cli/build.sh       # in this repository -> bin/rusp
```

```
$ rusp new blog && cd blog
$ rusp generate scaffold Post title:string body:text published:boolean
$ rusp server          # builds bin/blog (one ~6 MB executable) and runs it
$ rusp build           # builds bin/blog only; copy that one file to deploy
```

Or as the JSON backend of a JavaScript or mobile frontend:

```
$ rusp new chat --api && cd chat       # JSON API, token auth, CORS, WebSockets, SPA hosting
$ rusp generate api Message room:string body:text user:references
$ rusp generate channel Chat speak
$ rusp server
```

## Features

* Routing, controllers, ERB views, layouts, partials and form helpers, as
  in Rails ([docs/routing.md](docs/routing.md),
  [docs/views-and-frontend.md](docs/views-and-frontend.md)).
* Active Record on SQLite, PostgreSQL or MySQL: queries, associations,
  validations, callbacks, migrations ([docs/data-layer.md](docs/data-layer.md)).
* Action Cable WebSockets with broadcasts across worker processes, no Redis.
* Background jobs, a scheduler, mailers, notifications, webhooks and a
  shared cache ([docs/app-services.md](docs/app-services.md)).
* Authentication generator (two-factor, OAuth), policies, signed and
  encrypted cookies, CSRF protection and secure defaults
  ([docs/security.md](docs/security.md)).
* API mode with CORS, tokens, rate limits and OpenAPI ([docs/api.md](docs/api.md)).
* An admin panel ([docs/admin.md](docs/admin.md)), telemetry and an
  operations dashboard ([docs/telemetry-and-dashboard.md](docs/telemetry-and-dashboard.md)),
  file uploads and storage ([docs/http-and-files.md](docs/http-and-files.md)).

Feature by feature against Rails, Laravel and Phoenix:
[docs/feature-matrix.md](docs/feature-matrix.md).

## Architecture

```
                 ┌──────────────── master process ─────────────────┐
                 │ boots app, checks routes, runs migrations,      │
                 │ binds the socket, forks + supervises children   │
                 └──┬──────────┬──────────┬───────────────┬────────┘
             worker 0     worker 1   ...  worker N-1    job runner
           ┌──────────┐ ┌──────────┐    ┌──────────┐   ┌──────────┐
           │event loop│ │event loop│    │event loop│   │ SQLite   │
           │kqueue/   │ │kqueue/   │    │kqueue/   │   │ queue    │
           │epoll(FFI)│ │epoll(FFI)│    │epoll(FFI)│   │ poller   │
           └──────────┘ └──────────┘    └──────────┘   └──────────┘
```

* **One event loop per core, one single-threaded process per loop.** Each worker owns a
  kqueue (macOS/BSD) or epoll (Linux) instance and the connections it
  accepted: non-blocking sockets, HTTP/1.1 keep-alive and pipelining, all
  responses of a read batch written with one syscall. Separate processes
  mean separate heaps, so Spinel's stop-the-world GC in one worker never
  pauses another (measured: in one process with 8 loop threads, the
  workers spent most of their time waiting at the GC barrier).
* **The hot path allocates little.** The parser checks framing headers in
  place and keeps the rest of the header block unparsed until asked;
  common methods and versions are interned; params, headers, cookies and
  sessions are built lazily; GET routes without dynamic segments cost one
  Hash lookup; each response is serialized straight into the connection's
  output buffer.
* **Corked writes.** WebSocket frames queued for a socket during one pass
  of the event loop go out in one `write`, so a burst of broadcasts
  costs one syscall per socket rather than one per message.
* **Broadcasts without Redis.** The master maps a block of shared memory
  before it forks: one ring per (sender, receiver) pair of workers and a
  wake pipe per worker, so a message published by any worker or by the
  job runner reaches WebSocket subscribers on all workers without a hop
  through the master. See
  [docs/performance-websockets.md](docs/performance-websockets.md).
* **Fault tolerance in layers.**
  1. A request that raises becomes a 500 (or the `rescue_from` handler's
     response); the connection and the loop carry on.
  2. An error at connection level closes that connection only.
  3. An event loop that fails restarts in place (and its thread is
     restarted by a watcher in threaded mode).
  4. A worker process that dies (crash, abort, `kill -9`, OOM) is
     re-forked by the supervisor, with backoff for crash loops; the job
     runner likewise.
  5. Timeouts close idle keep-alive connections, clients that stall
     mid-headers (slowloris) and writers that never drain; header size,
     body size and connection count are bounded.
  6. SIGTERM/SIGINT drain: stop accepting, finish in-flight requests,
     exit cleanly within a grace period.
* **Memory comes back after a burst.** A worker that has gone idle with
  no connection, holding more than it started with, is replaced by a
  fresh fork (the allocator keeps freed pages otherwise); where the
  memory goes and what each setting costs:
  [docs/performance-memory.md](docs/performance-memory.md).

Several loops sharing one process (for in-memory state) are opt-in:
`require "rusp/server/threads"`, then `RUSP_WORKERS=1 RUSP_THREADS=8`.

Configuration is by environment: `PORT`, `HOST` (default `127.0.0.1`),
`RUSP_WORKERS` (default: one per core; `0` = no supervisor),
`RUSP_THREADS` (event loops per worker, default 1), `RUSP_ENV`,
`DATABASE_PATH`, `DATABASE_URL`, `SECRET_KEY_BASE`, `RUSP_MAIL_DELIVERY`, and limits such
as `RUSP_MAX_BODY_BYTES` and `RUSP_HEADER_TIMEOUT_MS`.

## Building and testing

```sh
# 1. Spinel (https://github.com/matz/spinel)
git clone https://github.com/matz/spinel && cd spinel && make deps && make

# 2. The rusp CLI (a Spinel binary)
SPINEL=/path/to/spinel cli/build.sh          # -> bin/rusp

# 3. Tests (CRuby drives the compiled binaries as black boxes)
bin/rusp build examples/blog/app.rb -o build/blog   # a single-file app
ruby test/integration_test.rb build/blog     # 33 tests: HTTP, routing, controllers, fault tolerance
(cd examples/notes && ../../bin/rusp build)
ruby test/fullstack_test.rb examples/notes/bin/notes   # 11 tests: forms, CSRF, ORM, jobs, mail, API
(cd examples/chat && ../../bin/rusp build)
ruby test/api_cable_test.rb examples/chat/bin/chat     # 18 tests: tokens, CORS, rate limits, SPA, WebSockets
```

Layout of an app (`rusp new`): `app/{models,controllers,views,jobs,mailers}`,
`config/routes.rb`, `config/app.rb`, `db/migrate/`, `public/`. You never
write `require`s: `rusp build` generates the manifest, compiles the
templates and assets, and calls Spinel.

## Working within Spinel

Spinel compiles a large subset of Ruby, ahead of time, with whole-program
type inference. A few of its rules shape Rusp's design:

* **No `eval`.** Templates are compiled to Ruby methods by `rusp build`;
  routes are data resolved once at boot.
* **`method_missing` dispatches only where the receiver's class is known.**
  `rusp build` reads the migrations and generates real attribute methods
  (`post.title`, `post.title=`, `post.published?`) and association
  readers, the way Rails defines attribute methods from the schema.
* **No runtime metaprogramming on the request path.** `rusp build`
  generates each controller's dispatch (a `case` over integer action,
  callback and `rescue_from` ids, resolved once at boot), a literal
  controller registry and real `*_path`/`*_url` methods: no `send`,
  `const_get` or `method_missing` per request. A single-file app builds
  the same way: `rusp build app.rb -o out`. A computed `send` or `to_sym`
  anywhere also makes Spinel treat every String literal as a possible
  method name (see `docs/performance-http.md`).
* **A subclass of `String` boxes every String in the program.** Rusp's
  `SafeString` is therefore a wrapper, not a subclass (this one change
  was worth 3× in throughput).
* **Types flow globally.** Untyped values (for example from a JSON parse)
  can widen unrelated methods that share a name; inline RBS pins
  (`#: (String) -> Integer`) keep the hot path monomorphic.

### Rusp over the OS

Rusp's own Ruby does the work, calling the OS directly through Spinel's
FFI (`ffi_func`; the `ffi_source` C is glue to OS APIs plus the crypto
kernels: AES, GHASH, bcrypt, the hashes). lib/ loads no Spinel package and
links no C library but one (`test/framework_rules_feature_test.rb` fails
on any `require` of anything but Rusp's own files):

| Need | Rusp's | Over |
|---|---|---|
| JSON | `lib/rusp/support/json.rb` (parser + generator, Ruby) | nothing |
| Base64 | `lib/rusp/crypto/base64.rb` (Ruby) | nothing |
| SHA-1/256/384/512, MD5 | `lib/rusp/crypto/digest.rb` | CommonCrypto on macOS; portable C elsewhere |
| random bytes, tokens, UUIDs | `lib/rusp/crypto/secure_random.rb` | `arc4random_buf` (macOS/BSD), `getrandom(2)` (Linux) |
| AES-GCM, HMAC, HKDF | `lib/rusp/crypto/aes_gcm.rb` | CommonCrypto AES on macOS; portable AES elsewhere |
| client sockets (PostgreSQL, MySQL, HTTP client, SMTP) | `lib/rusp/net/socket.rb` (+ `net.rb`'s `TCPClient`) | getaddrinfo, non-blocking connect, poll(2) |
| PostgreSQL / MySQL clients | `lib/rusp/record/adapters/postgresql.rb`, `mysql.rb` (Ruby wire protocols) | the sockets above; SCRAM/caching_sha2 over Rusp's digests |
| server sockets, kqueue/epoll | `lib/rusp/server/native.rb` | the syscalls |
| TLS 1.3 client | `lib/rusp/net/tls.rb`, `x509.rb`, `x25519.rb` (Ruby) | the system CA bundle |
| shared-state lock (opt-in threads) | `lib/rusp/server/threads.rb` | Ruby's core Mutex (Spinel's scheduler must see the wait) |
| database | `lib/rusp/record/adapters/sqlite.rb` | **the one embedded C library**: SQLite, vendored in `vendor/sqlite` |

Application code still writes `JSON.parse`, `Digest::SHA256`,
`SecureRandom.hex` and `Base64`: lib/rusp.rb points those names at
Rusp's modules. (The `rusp` CLI, a build tool that never ships inside an
app, still uses Spinel's `yaml` package to read `config/locales/*.yml`.)

## Status

Pre-release. Rusp is not yet a production framework. It covers a large
part of a Rails/Laravel/Phoenix stack (see
[docs/feature-matrix.md](docs/feature-matrix.md)). Not done yet:

* TLS to PostgreSQL/MySQL, non-blocking database I/O (a query blocks its
  worker, as SQLite calls do); automatic `inverse_of`
  detection, `relation.extending` and association extensions (they add
  methods at run time, which Spinel cannot compile)
* HTTP/2, TLS termination (put a proxy such as Caddy or nginx in front),
  WebSocket compression (permessage-deflate); the outbound TLS client is
  TLS 1.3 only (X25519, AES-GCM; no resumption, no revocation checks)
* Streaming large request bodies to disk (only multipart file parts go to
  temp files); JS bundling (import maps instead, as Rails 8)
* Memory: idle and under-load RSS (see the benchmarks), and p99 latency
  from connections spreading unevenly over workers on macOS

Builds take 30–60 s per app (Spinel compiles the whole program, then the C
compiler optimizes it as one unit).

Rusp was formerly called Facet.

## Repository

One folder per component. `server/native.rb` and the other files with
`ffi_source` blocks are where Rusp calls C and the OS directly; the rest
is the Rails-style surface, compiled by Spinel.

```
lib/rusp.rb              entry point, Rusp.run
lib/rusp/
  server/                 the HTTP server
    native.rb             FFI: sockets, kqueue/epoll, signals, time
    server.rb             event loop, workers, supervisor, zero-downtime reload
    request.rb            HTTP/1.x parser, Request
    response.rb           Response serialization
    params.rb             params (require/permit, nested, JSON bodies)
    threads.rb            opt-in: several event loops per process
  routing/router.rb       routing DSL, trie, inflections
  controller/             controllers, callbacks, rendering; app.rb (boot, dispatch),
                          web.rb (cookies, sessions, flash, CSRF), api.rb (CORS, rate
                          limits), tokens.rb (Sanctum-style), policy.rb, uploads.rb
  view/                   helpers, form builder, escaping (C), Turbo, live views, i18n
  record/                 Active Record: base, relation, associations, attributes,
                          callbacks, validations, errors, json, migration, search, db_tasks
    adapters/             sqlite.rb (vendor/sqlite: the one embedded C library),
                          postgresql.rb, mysql.rb (+ mysql_rsa.rb): wire protocols in Ruby
  net/                    socket.rb (outbound FFI sockets), tcp_client.rb, http_client.rb,
                          tls.rb (TLS 1.3 client), x509.rb, x25519.rb
  crypto/                 aes_gcm.rb (AES-GCM, HMAC, HKDF), bcrypt.rb, digest.rb (SHA, MD5),
                          secure_random.rb, base64.rb, credentials.rb
  cable/                  WebSockets, channels, the shared-memory broadcast hub; presence
  jobs/                   durable background jobs; scheduler
  mailer/                 mailers, SMTP (STARTTLS)
  storage/                Active Storage-style attachments, variants
  telemetry/              metrics, traces, events (shared memory), Prometheus, OTLP,
                          /rusp/dashboard and the job monitor
  admin/                  the admin panel (cli/admin.rb generates its dispatch)
  testing/                Rusp::TestCase and IntegrationTest, for apps' own tests
  support/                JSON, core extensions, logging, events, notifications, cache store
  assets/                 the dashboard's and admin's CSS/JS, Turbo
cli/                      the rusp command
examples/                 hello (benchmark), blog, notes, chat, ops, shop, page, parity, adapters, ...
bench/                    load generators, C/Go/Rust/Bun/Phoenix baselines, runners, results
test/                     the framework's own test suites (black-box)
vendor/sqlite/            the SQLite amalgamation
```

## License

MIT; see [LICENSE](LICENSE).
