# Facet

**Rails-style web apps, compiled to one native executable by [Spinel](https://github.com/matz/spinel).**

Facet is an experimental full-stack web framework written entirely in Ruby
that Spinel (Matz's whole-program Ruby → C compiler) turns into a single
self-contained binary. There is no Ruby VM at run time: the HTTP server,
router, controllers, ORM, templates and your app are all C, produced from
Ruby. Where Facet needs the operating system (sockets, kqueue/epoll) it
calls C directly through Spinel's FFI.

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

Facet.routes do
  root "pages#home"
  resources :posts do
    member { post :publish }
    resources :comments, only: [:index, :create]
  end
  namespace :api do
    resources :posts, only: [:index, :show]
  end
end
```

```
$ facet new blog && cd blog
$ facet generate scaffold Post title:string body:text published:boolean
$ facet server          # builds bin/blog (one ~6 MB executable) and runs it
```

Or as the backend of any JavaScript frontend (React, Vue, Svelte, mobile),
Laravel-style:

```
$ facet new chat --api && cd chat       # JSON API, token auth, CORS, WebSockets, SPA hosting
$ facet generate api Message room:string body:text user:references
$ facet generate channel Chat speak
$ facet server
```

```ruby
class ChatChannel < Facet::Channel        # Action Cable protocol: works with @rails/actioncable
  def subscribed
    stream_from "chat:#{params[:room]}"
  end

  def speak(data)
    Message.create(room: params[:room], body: data["body"], user_id: connection[:user_id])
  end
end

class Message < ApplicationRecord
  after_create { Facet.broadcast("chat:#{room}", as_json) }   # reaches every worker's sockets
end
```

## What is in the box

| Area | Facet | Notes |
|---|---|---|
| Routing | `root`, `get/post/put/patch/delete`, `match`, `resources`/`resource` (`only:`/`except:`), nested resources, `member`/`collection`, `namespace`, `scope`, `:param` and `*glob` segments | Static routes are one Hash lookup; dynamic ones a segment trie. Typos in the route table fail at boot. |
| Controllers | actions, `params` (`require`/`permit`/`fetch`), `before_action`/`after_action`/`skip_before_action` (`only:`/`except:`), `rescue_from`, `render` (`json:`, `html:`, `plain:`, templates, `status:`), `head`, `redirect_to` (`notice:`/`alert:`), `redirect_back`, implicit rendering | Only public methods are routable; a missing action is a 404. |
| Views | ERB templates, layouts, partials (`render "posts/form", form: @post`, `render partial: "posts/post", collection: @posts`), auto-escaping `<%= %>`, `<%== %>`, `form_with model:` + form builder, `link_to`, `button_to`, `csrf_meta_tags`, `stylesheet_link_tag`, `image_tag`, `pluralize`, `truncate`, `simple_format`, `time_ago_in_words`, named route helpers (`posts_path`, `edit_post_path(@post)`) | Templates are compiled to Ruby methods at build time (Spinel has no `eval`). |
| Models (Facet::Record) | Active Record on SQLite, PostgreSQL or MySQL (`config/database.yml` / `DATABASE_URL`), written as in Rails 8 (`class ApplicationRecord < ActiveRecord::Base`): the query interface (`where`/`not`/`missing`/`or`/`merge`/`group`/`with`/`in_order_of`/...), persistence (`insert_all`/`upsert_all`, `update_all`, `becomes`, ...), associations (through, polymorphic, `source_type`, `inverse_of`, autosave, nested attributes, STI, `delegated_type`), callbacks with blocks/`if:`/`on:`, every validator, `ActiveModel::Errors`, the attributes API (custom types, `serialize`, `store`, `normalizes`, `encrypts`), `has_secure_password`, `generates_token_for`, `signed_id`, transactions with savepoints, optimistic locking | `facet build` turns Rails' metaprogramming (attribute methods, blocks, lambdas) into plain Ruby; see the compatibility table in [docs/data-layer.md](docs/data-layer.md). SQLite in WAL mode; PostgreSQL (protocol v3, SCRAM) and MySQL (caching_sha2, binary protocol) clients written in Ruby over Facet's own sockets, no libpq/libmysqlclient; one connection per process. |
| Migrations | Rails 8 migration classes (`change`, `up`/`down`, `reversible`, `revert`, `change_table`, check constraints, generated columns, every column type and option); `db:migrate` (`VERSION=`), `db:rollback`, `db:migrate:redo`, `db:schema:dump` (Rails' `schema.rb`) and `db:schema:load` | Pending migrations run once in the master before workers fork, or with `bin/app db:migrate`. |
| Sessions & security | cookies (signed and encrypted, AES-GCM), encrypted session cookie, flash, CSRF protection (`protect_from_forgery`, including Sec-Fetch-Site checks), HTTP basic/digest auth, security headers and CSP, host allow-list, bcrypt passwords, encrypted credentials, constant-time token checks, HTML escaping by default, request smuggling (CL+TE) rejected, header/body limits | |
| Files & HTTP | multipart uploads, Active Storage-style attachments (`has_one_attached`/`has_many_attached`, disk storage, signed URLs, image variants), `respond_to` content negotiation, range requests, an outbound HTTP/HTTPS client (`Facet::HTTP.get/post/...`) | See [docs/http-and-files.md](docs/http-and-files.md). |
| Background jobs | `Facet::Job` with `perform_later`, `set(wait:)`, `perform_now`, retries with exponential backoff, dead-job retention; durable in the app's database | Runs in its own supervised process; a crashing job never touches web workers. At-least-once. |
| Mail | `Facet::Mailer`, `mail(to:, subject:, body:/html:)`, `deliver_now`/`deliver_later`; delivery via log, files or SMTP (STARTTLS or implicit TLS through Facet's own TLS 1.3 client) | |
| Caching | `Facet.cache.fetch(key, expires_in:) { ... }` | Per-process, bounded. |
| WebSockets | RFC 6455 with the Action Cable protocol (welcome, subscribe/confirm/reject, actions, broadcasts, heartbeat), channels with `stream_from`/`stream_for`/`transmit`/`reject`, `ApplicationConnection#connect` for auth, `Facet.broadcast` from controllers, models, jobs | Broadcasts cross worker processes through shared-memory rings (no Redis). The channel registry and action dispatch are generated code (no `const_get`/`send`). Fragmentation, ping/pong, 1 MiB cap, slow-consumer cutoff, reconnect hint on deploy. |
| API mode | `facet new --api`, `Facet.cors` (preflight, credentials), Sanctum-style tokens (`HasApiTokens`, `create_token`, abilities, expiry, `authenticate_token!`, `token_can?`), `rate_limit to:, within:` (429 + Retry-After), JSON errors, nested JSON params, `spa_fallback` for client-side routing | Rate-limit counters live in shared memory, so a limit holds across all workers. |
| Static files | everything in `public/` is embedded in the binary, served with ETag/304 | Deploy is copying one file. |
| CLI | `facet new`, `generate scaffold/model/controller`, `build`, `server`, `routes`, `db:migrate` | The CLI is itself a Spinel binary. |
| Telemetry & dashboard | `Facet::Telemetry.attach/emit/span`, metrics declared in `config/telemetry.rb` (counter, sum, last_value, summary, distribution with p50/p95/p99), request/job/WebSocket traces with W3C `traceparent`, request ids in logs, `/facet/dashboard` (processes, metrics, requests, traces with waterfalls, database, WebSockets, cache, logs, errors, a Horizon-style job monitor with retry/discard/pause), Prometheus `/facet/metrics`, OpenTelemetry (OTLP/HTTP JSON) export | Aggregated across every worker through shared memory; off (one global read per hook) unless enabled; see below. |
| Admin panel | `facet generate admin`: resource tables (search, filters, scope tabs, sorting, pagination, bulk actions, CSV export), show pages with associated records, forms (validation errors, belongs_to selects, uploads), custom actions, dashboard widgets, global search, audit log; access through `Facet::Admin.authorize`, policies and CSRF | Generated dispatch, no reflection; see [docs/admin.md](docs/admin.md). |

## Admin panel

```
$ facet generate admin            # app/admin/<model>_admin.rb for every model + config/admin.rb
$ facet build                     # then open /admin
```

```ruby
class ProductAdmin < Facet::Admin::Resource
  columns :id, :name, :category, :price, :status, :featured, :created_at
  search :name, :description                 # FTS5 when the model is `searchable`
  filters :category, :status, :featured, :created_at
  scopes :published, :draft
  form :name, :description, :category, :price, :status, :featured, :image
  action :publish, label: "Publish"

  def publish(product)
    product.update(status: "published") && "Published."
  end
end

# config/admin.rb
Facet::Admin.authorize { |request, user| !user.nil? && user.admin? }
```

A Filament/ActiveAdmin-style back office with no gem: tables with search,
filters, scope tabs, sorting, pagination, bulk delete and bulk actions, CSV
export and inline toggles (Turbo Streams); show pages with has_many
records; forms with validation errors, searchable belongs_to selects,
file uploads and optimistic locking; a dashboard with widgets; global
search; and an audit log of who changed what. Access goes through your
`current_user` (the authentication generator's), model policies and CSRF;
forms write only declared fields. `facet build` reads `app/admin` and the
schema and writes the dispatch as plain Ruby. Example: `examples/shop`.
Details: [docs/admin.md](docs/admin.md).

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

Several loops sharing one process (for in-memory state) are opt-in:
`require "facet/server/threads"`, then `FACET_WORKERS=1 FACET_THREADS=8`.

Configuration is by environment: `PORT`, `HOST` (default `127.0.0.1`),
`FACET_WORKERS` (default: one per core; `0` = no supervisor),
`FACET_THREADS` (event loops per worker, default 1), `FACET_ENV`,
`DATABASE_PATH`, `DATABASE_URL`, `SECRET_KEY_BASE`, `FACET_MAIL_DELIVERY`, and limits such
as `FACET_MAX_BODY_BYTES` and `FACET_HEADER_TIMEOUT_MS`.

## Telemetry and the operations dashboard

```ruby
# config/telemetry.rb -- compiled by `facet build` into plain Ruby
Facet.telemetry do
  enabled true
  dashboard true                       # /facet/dashboard in release builds too
  prometheus true                      # GET /facet/metrics
  event "orders.placed"
  counter "orders.count", event: "orders.placed", tags: [:plan]
  distribution "http.latency", event: "facet.request.stop", measurement: :duration, unit: "ms", tags: [:route]
end

# config/app.rb -- who may see the dashboard in production (development: everyone)
Facet.dashboard authorize: ->(c) { User.find_by(id: c.session[:user_id])&.admin? }

Facet::Telemetry.emit("orders.placed", { "total" => 12.5 }, { "plan" => "pro" })
Facet::Telemetry.attach("facet.request.stop") { |m, meta| Facet.log(meta["route"]) if m["duration"] > 250 }
```

Every process writes its own slot of a shared-memory region mapped before
the workers fork, so the dashboard, Prometheus and the OpenTelemetry
exporter see the whole server; counters survive a worker restart. The
dashboard updates live over Facet's own WebSockets, with hand-written
CSS/JS embedded in the binary. Secrets (cookies, `Authorization`, values of
`password`/`token`/`secret`-like parameters) are never recorded. Details,
the events table and measured overhead:
[docs/telemetry-and-dashboard.md](docs/telemetry-and-dashboard.md).

## Benchmarks

Every server runs the same workload through the same load generator, on
an Apple M2 (8 cores) with the load generator on the same machine, 5 s per
cell, one benchmark at a time through `bench/lock.sh`. These are the runs
of 2026-12-22 on master after the Active Record merge. The HTTP and page
runs started on a quiet machine (load average 3.5 and 4.3); the WebSocket
run started at 13. CPU per request (all of the server's processes, user +
system) is the steadier figure; "user" is the part outside the kernel.
Full tables: [bench/results.md](bench/results.md),
[bench/page_results.md](bench/page_results.md),
[bench/ws_results.md](bench/ws_results.md).

### HTTP: `/` (plain text), `/json`, `/users/:id` (dynamic route + JSON)

**No pipelining (one request in flight per connection, 64 connections)**

| Server | `/` req/s | `/json` req/s | `/users/:id` req/s | CPU per request (user) | p99 `/json` |
|---|--:|--:|--:|--:|--:|
| C, hand-written kqueue server | 133,866 | 133,964 | 133,340 | 6.5–6.6 µs (0.5–0.6) | 0.58 ms |
| Bun (one process) | 121,568 | 126,143 | 128,264 | 7.7–8.0 µs (1.6) | 0.97 ms |
| **Facet (Spinel)** | **112,661** | **114,076** | **114,411** | **14.4–14.8 µs (2.0–2.8)** | 0.80 ms |
| Go net/http | 121,489 | 124,107 | 112,475 | 20.8–25.2 µs (7.4–9.3) | 1.67 ms |
| Rust actix-web | 106,962 | 106,760 | 105,632 | 20.0–22.3 µs (4.3–6.2) | 0.75 ms |
| Go fasthttp | 105,524 | 104,001 | 105,237 | 26.0–27.5 µs (4.4–5.8) | 0.83 ms |

**Pipelined (16 requests in flight per connection; stresses the server, not the network)**

| Server | `/` req/s | `/json` req/s | `/users/:id` req/s | CPU per request (user) | p99 `/json` |
|---|--:|--:|--:|--:|--:|
| C, hand-written kqueue server | 1,937,005 | 1,913,185 | 1,550,017 | 0.51–0.64 µs (0.19–0.36) | 1.0 ms |
| **Facet (Spinel)** | **1,683,813** | **1,664,162** | **1,624,203** | **1.53–2.15 µs (0.68–1.28)** | 1.7 ms |
| Rust actix-web | 1,664,435 | 1,668,553 | 1,257,767 | 2.39–3.77 µs (1.37–2.95) | 5.9 ms |
| Go fasthttp | 1,628,479 | 1,516,351 | 1,419,289 | 1.94–3.07 µs (0.68–1.89) | 3.0 ms |
| Bun (one process) | 269,948 | 260,901 | 249,414 | 3.73–4.04 µs | 7.6 ms |
| Go net/http | 266,440 | 242,117 | 229,560 | 13.5–15.1 µs | 20.7 ms |

| Footprint | Binary | Startup | RSS idle | RSS under load |
|---|--:|--:|--:|--:|
| Facet (8 workers + supervisor) | 2.7 MB | 157 ms | 28.8 MB | 56.9 MB |
| C | <0.1 MB | 62 ms | 1.7 MB | 3.3 MB |
| Rust actix-web | 2.6 MB | 63 ms | 4.4 MB | 9.3 MB |
| Go fasthttp | 7.9 MB | 62 ms | 10.4 MB | 25.1 MB |
| Bun | 132.3 MB | 118 ms | 12.4 MB | 27.8 MB |

### Database page: two SQLite queries, 40 rows, a 22 KB HTML page or 12 KB of JSON

The same Campfire-style room page from the same SQLite file; every
server's output is checked byte for byte before it is timed
([bench/page/SPEC.md](bench/page/SPEC.md)).

| Server | HTML req/s | HTML CPU/req | JSON req/s | JSON CPU/req | HTML req/s, 16 pipelined | HTML CPU/req, 16 pipelined |
|---|--:|--:|--:|--:|--:|--:|
| C (kqueue + sqlite3, hand-written) | 77,754 | 54.5 µs | 97,889 | 47.9 µs | 147,261 | 41.3 µs |
| Rust (axum + rusqlite) | 72,238 | 68.4 µs | 81,706 | 61.2 µs | 92,634 | 61.0 µs |
| **Facet (Spinel)** | **48,784** | **117.0 µs** | **51,279** | **117.7 µs** | **68,991** | **96.4 µs** |
| Go (net/http + go-sqlite3) | 34,833 | 137.2 µs | 36,940 | 127.1 µs | 38,890 | 127.4 µs |
| Bun (bun:sqlite, one process) | 12,240 | 85.1 µs | 20,842 | 49.6 µs | 12,070 | 85.9 µs |

### WebSockets (Action Cable JSON protocol)

Every server parses the client's data and re-serializes it, as an Action
Cable app does. Load generator `bench/wsload` (Go). How Facet gets there:
[docs/performance-websockets.md](docs/performance-websockets.md).

| Server | Echo msg/s (64 clients) | Echo CPU per message | Fan-out deliveries/s, 1,000 subscribers | Same, 64 in flight | CPU per delivery | Memory per idle socket |
|---|--:|--:|--:|--:|--:|--:|
| Bun 1.5 (uWebSockets, C++) | 125,895 | 7.8 µs | 760,993 | 1,503,505 | 0.29 µs | 3.5 KB |
| C (hand-written) | 124,819 | 10.3 µs | 494,923 | 1,491,592 | 0.42 µs | 0.2 KB |
| **Facet (Spinel)** | **118,919** | **12.1 µs** | **653,205** | **1,463,550** | **0.48 µs** | **4.1 KB** |
| Go (gorilla/websocket) | 112,311 | 24.8 µs | 216,986 | 123,852 | 13.93 µs | 57.9 KB |
| Rust (tokio-tungstenite) | 106,962 | 26.3 µs | 314,238 | 191,779 | 9.71 µs | 132.5 KB |
| Node (ws) | 91,798 | 11.0 µs | 212,680 | 214,905 | 4.66 µs | 11.3 KB |

### What the numbers say, plainly

* **Against Rust and Go, Facet wins on HTTP and WebSockets.** It uses
  less CPU per HTTP request and per WebSocket message than Rust and both Go
  servers, and less per database page than Go. Pipelined, its HTTP
  throughput beats them on every endpoint (it ties Rust on `/json`), and
  its WebSocket fan-out is 2–3× theirs. The clear loss: on the database
  page, Rust axum serves 1.5× Facet's requests on 58% of its CPU.
* **Hand-written C is still ahead** on CPU everywhere. Facet's throughput
  is higher only on pipelined `/users/:id` and on WebSocket fan-out.
  Facet's own work per HTTP request (user time) is 3.5–4.5× C's.
* **Bun beats Facet on CPU without pipelining** (7.7 µs vs 14.4 µs per
  request) and on every WebSocket number. Bun runs in one process, so
  Facet serves 6× Bun's pipelined HTTP throughput and 4–6× its database
  pages.
* **Memory is Facet's weakest number:** 29 MB idle for 9 processes, 57 MB
  under HTTP load, and 262 MB after the database page benchmark (Rust:
  7.5 MB). Startup to first accept is 157 ms, against ~60 ms for the
  compiled baselines.
* **Telemetry** (`bench/telemetry_run.rb`, 10% of traces sampled) costs
  from nothing to +9% CPU per request depending on the cell; the target
  is ≤3%.

Reproduce: `bench/build.sh`, `bin/facet build examples/hello/app.rb -o build/hello`, then
`bench/lock.sh run ruby bench/run.rb` (details in `docs/benchmarks.md`).

## Building and testing

```sh
# 1. Spinel (https://github.com/matz/spinel)
git clone https://github.com/matz/spinel && cd spinel && make deps && make

# 2. The facet CLI (a Spinel binary)
SPINEL=/path/to/spinel cli/build.sh          # -> bin/facet

# 3. Tests (CRuby drives the compiled binaries as black boxes)
bin/facet build examples/blog/app.rb -o build/blog   # a single-file app
ruby test/integration_test.rb build/blog     # 33 tests: HTTP, routing, controllers, fault tolerance
(cd examples/notes && ../../bin/facet build)
ruby test/fullstack_test.rb examples/notes/bin/notes   # 11 tests: forms, CSRF, ORM, jobs, mail, API
(cd examples/chat && ../../bin/facet build)
ruby test/api_cable_test.rb examples/chat/bin/chat     # 18 tests: tokens, CORS, rate limits, SPA, WebSockets
```

Layout of an app (`facet new`): `app/{models,controllers,views,jobs,mailers}`,
`config/routes.rb`, `config/app.rb`, `db/migrate/`, `public/`. You never
write `require`s: `facet build` generates the manifest, compiles the
templates and assets, and calls Spinel.

## Working within Spinel

Spinel compiles a large subset of Ruby, ahead of time, with whole-program
type inference. A few of its rules shape Facet's design:

* **No `eval`.** Templates are compiled to Ruby methods by `facet build`;
  routes are data resolved once at boot.
* **`method_missing` dispatches only where the receiver's class is known.**
  `facet build` reads the migrations and generates real attribute methods
  (`post.title`, `post.title=`, `post.published?`) and association
  readers, the way Rails defines attribute methods from the schema.
* **No runtime metaprogramming on the request path.** `facet build`
  generates each controller's dispatch (a `case` over integer action,
  callback and `rescue_from` ids, resolved once at boot), a literal
  controller registry and real `*_path`/`*_url` methods: no `send`,
  `const_get` or `method_missing` per request. A single-file app builds
  the same way: `facet build app.rb -o out`. A computed `send` or `to_sym`
  anywhere also makes Spinel treat every String literal as a possible
  method name (see `docs/performance-http.md`).
* **A subclass of `String` boxes every String in the program.** Facet's
  `SafeString` is therefore a wrapper, not a subclass (this one change
  was worth 3× in throughput).
* **Types flow globally.** Untyped values (for example from a JSON parse)
  can widen unrelated methods that share a name; inline RBS pins
  (`#: (String) -> Integer`) keep the hot path monomorphic.

### Facet over the OS

Facet's own Ruby does the work, calling the OS directly through Spinel's
FFI (`ffi_func`; the `ffi_source` C is glue to OS APIs plus the crypto
kernels: AES, GHASH, bcrypt, the hashes). lib/ loads no Spinel package and
links no C library but one (`test/framework_rules_feature_test.rb` fails
on any `require` of anything but Facet's own files):

| Need | Facet's | Over |
|---|---|---|
| JSON | `lib/facet/support/json.rb` (parser + generator, Ruby) | nothing |
| Base64 | `lib/facet/crypto/base64.rb` (Ruby) | nothing |
| SHA-1/256/384/512, MD5 | `lib/facet/crypto/digest.rb` | CommonCrypto on macOS; portable C elsewhere |
| random bytes, tokens, UUIDs | `lib/facet/crypto/secure_random.rb` | `arc4random_buf` (macOS/BSD), `getrandom(2)` (Linux) |
| AES-GCM, HMAC, HKDF | `lib/facet/crypto/aes_gcm.rb` | CommonCrypto AES on macOS; portable AES elsewhere |
| client sockets (PostgreSQL, MySQL, HTTP client, SMTP) | `lib/facet/net/socket.rb` (+ `net.rb`'s `TCPClient`) | getaddrinfo, non-blocking connect, poll(2) |
| PostgreSQL / MySQL clients | `lib/facet/record/adapters/postgresql.rb`, `mysql.rb` (Ruby wire protocols) | the sockets above; SCRAM/caching_sha2 over Facet's digests |
| server sockets, kqueue/epoll | `lib/facet/server/native.rb` | the syscalls |
| TLS 1.3 client | `lib/facet/net/tls.rb`, `x509.rb`, `x25519.rb` (Ruby) | the system CA bundle |
| shared-state lock (opt-in threads) | `lib/facet/server/threads.rb` | Ruby's core Mutex (Spinel's scheduler must see the wait) |
| database | `lib/facet/record/adapters/sqlite.rb` | **the one embedded C library**: SQLite, vendored in `vendor/sqlite` |

Application code still writes `JSON.parse`, `Digest::SHA256`,
`SecureRandom.hex` and `Base64`: lib/facet.rb points those names at
Facet's modules. (The `facet` CLI, a build tool that never ships inside an
app, still uses Spinel's `yaml` package to read `config/locales/*.yml`.)

## Status and roadmap

Facet is an experiment, not a production framework. It covers a large
part of a Rails/Laravel/Phoenix stack; see the table at the top. Not done
yet:

* TLS to PostgreSQL/MySQL, non-blocking database I/O (a query blocks its
  worker, as SQLite calls do), FTS on the servers; automatic `inverse_of`
  detection, `relation.extending` and association extensions (they add
  methods at run time, which Spinel cannot compile)
* HTTP/2, TLS termination (put a proxy such as Caddy or nginx in front),
  WebSocket compression (permessage-deflate); the outbound TLS client is
  TLS 1.3 only (X25519, AES-GCM; no resumption, no revocation checks)
* Streaming responses and streaming large request bodies to disk (only
  multipart file parts go to temp files)
* An interactive console (`facet console` is disabled; `facet runner`
  works), JS bundling
* Memory: idle and under-load RSS (see the benchmarks), and p99 latency
  from connections spreading unevenly over workers on macOS

Builds take 30–60 s per app (Spinel compiles the whole program, then the C
compiler optimizes it as one unit).

## Repository

One folder per component. `server/native.rb` and the other files with
`ffi_source` blocks are where Facet calls C and the OS directly; the rest
is the Rails-style surface, compiled by Spinel.

```
lib/facet.rb              entry point, Facet.run
lib/facet/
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
                          /facet/dashboard and the job monitor
  admin/                  the admin panel (cli/admin.rb generates its dispatch)
  testing/                Facet::TestCase and IntegrationTest, for apps' own tests
  support/                JSON, core extensions, logging, events, notifications, cache store
  assets/                 the dashboard's and admin's CSS/JS, Turbo
cli/                      the facet command
examples/                 hello (benchmark), blog, notes, chat, ops, shop, page, parity, adapters, ...
bench/                    load generators, C/Go/Rust/Bun/Phoenix baselines, runners, results
test/                     the framework's own test suites (black-box)
vendor/sqlite/            the SQLite amalgamation
```
