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
| Models (Facet::Record) | Active Record on SQLite, written as in Rails 8 (`class ApplicationRecord < ActiveRecord::Base`): the query interface (`where`/`not`/`missing`/`or`/`merge`/`group`/`with`/`in_order_of`/...), persistence (`insert_all`/`upsert_all`, `update_all`, `becomes`, ...), associations (through, polymorphic, `source_type`, `inverse_of`, autosave, nested attributes, STI, `delegated_type`), callbacks with blocks/`if:`/`on:`, every validator, `ActiveModel::Errors`, the attributes API (custom types, `serialize`, `store`, `normalizes`, `encrypts`), `has_secure_password`, `generates_token_for`, `signed_id`, transactions with savepoints, optimistic locking | `facet build` turns Rails' metaprogramming (attribute methods, blocks, lambdas) into plain Ruby; see the compatibility table in [docs/data-layer.md](docs/data-layer.md). WAL mode, one connection per process. |
| Migrations | Rails 8 migration classes (`change`, `up`/`down`, `reversible`, `revert`, `change_table`, check constraints, generated columns, every column type and option); `db:migrate` (`VERSION=`), `db:rollback`, `db:migrate:redo`, `db:schema:dump` (Rails' `schema.rb`) and `db:schema:load` | Pending migrations run once in the master before workers fork, or with `bin/app db:migrate`. |
| Sessions & security | cookies, signed session cookie (HMAC-SHA256), flash, CSRF protection (`protect_from_forgery`), constant-time token checks, HTML escaping by default, request smuggling (CL+TE) rejected, header/body limits | |
| Background jobs | `Facet::Job` with `perform_later`, `set(wait:)`, `perform_now`, retries with exponential backoff, dead-job retention; durable in SQLite | Runs in its own supervised process; a crashing job never touches web workers. At-least-once. |
| Mail | `Facet::Mailer`, `mail(to:, subject:, body:/html:)`, `deliver_now`/`deliver_later`; delivery via log, files or SMTP | |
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
`require "facet/threads"`, then `FACET_WORKERS=1 FACET_THREADS=8`.

Configuration is by environment: `PORT`, `HOST` (default `127.0.0.1`),
`FACET_WORKERS` (default: one per core; `0` = no supervisor),
`FACET_THREADS` (event loops per worker, default 1), `FACET_ENV`,
`DATABASE_PATH`, `SECRET_KEY_BASE`, `FACET_MAIL_DELIVERY`, and limits such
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

Same three endpoints on every server (`/` plain text, `/json` serialized
per request, `/users/:id` dynamic route + JSON), same headers (`Server`,
`Date`, `Content-Type`, `Content-Length`), the same load generator
(`bench/loadgen`, Go, keep-alive), 64 connections, 5 s per cell, Apple M2
(8 cores), through `bench/lock.sh`. The load generator runs on the same
machine, and other builds were running (load average 15–25), so absolute
numbers are lower than on an idle machine and moved ±10% between runs;
every server ran under the same conditions, back to back. CPU per request
is the steadier figure; "user" is the part outside the kernel. Full table:
[bench/results.md](bench/results.md); how the HTTP path got here:
[docs/performance-http.md](docs/performance-http.md).

> The C baseline now shares one listener across all cores (it used to run
> on one core on macOS, which made earlier "Facet beats C" claims wrong).
> The WebSocket rows below compared against Bun 1.0.1 (2023); the harness
> now uses Bun 1.5. See `docs/benchmarks.md`.

**No pipelining (one request in flight per connection)**

| Server | `/` req/s | `/json` req/s | `/users/:id` req/s | CPU per request (user) | p99 `/json` |
|---|--:|--:|--:|--:|--:|
| C, hand-written kqueue server | 112,351 | 109,356 | 110,263 | 13.7–14.2 µs (0.8–1.0) | 4.5 ms |
| **Facet (Spinel)** | **103,322** | **100,697** | **105,935** | **14.9–17.1 µs (2.1–3.3)** | 10.4 ms |
| Rust actix-web | 108,866 | 105,925 | 105,616 | 18.1–20.1 µs (4.0–5.6) | 4.7 ms |
| Go fasthttp | 107,003 | 106,841 | 106,368 | 19.0–20.0 µs (3.1–4.5) | 1.5 ms |
| Go net/http | 97,069 | 95,370 | 93,193 | 24.0–25.9 µs (8.8–10.5) | 2.9 ms |
| Bun (one process) | 63,087 | 76,799 | 71,822 | 11.2–12.3 µs (2.1–2.8) | 2.3 ms |

**Pipelined (16 requests in flight per connection; stresses the server, not the network)**

| Server | `/` req/s | `/json` req/s | `/users/:id` req/s | CPU per request (user) |
|---|--:|--:|--:|--:|
| C, hand-written kqueue server | 1,636,252 | 1,617,713 | 1,445,838 | 1.19–1.44 µs (0.30–0.54) |
| Go fasthttp | 1,648,511 | 1,105,403 | 995,928 | 1.47–2.92 µs (0.57–1.93) |
| **Facet (Spinel)** | **1,450,533** | **1,354,032** | **1,231,301** | **1.68–2.22 µs (0.80–1.40)** |
| Rust actix-web | 1,362,849 | 1,235,797 | 992,240 | 2.10–3.47 µs (1.25–2.65) |
| Go net/http | 191,420 | 177,874 | 160,898 | 14.4–17.0 µs |
| Bun (one process) | 86,995 | 84,775 | 86,527 | 5.9–6.2 µs |

| Footprint | Binary | Startup | RSS idle | RSS under load |
|---|--:|--:|--:|--:|
| Facet (8 workers + supervisor) | 2.6 MB | 82 ms | 26 MB | 58 MB |
| C | 0.05 MB | 56 ms | 1.7 MB | 3.5 MB |
| Rust actix-web | 2.6 MB | 111 ms | 4.4 MB | 9.6 MB |
| Go fasthttp | 7.9 MB | 217 ms | 10.3 MB | 30.0 MB |

What the numbers say, plainly:

* Hand-written C is ahead on every HTTP number. The kernel's share of a
  request (`read`, `sendto`, `kevent`) is now the same for Facet and C;
  the difference is Facet's own work (user time 2–3× C's): objects per
  request, routing, the controller.
* Facet uses less CPU per request than Rust actix-web and Go (fasthttp,
  net/http) on every endpoint, pipelined or not, except Go fasthttp on
  pipelined `/` (a static response). Pipelined, it has higher throughput
  than Rust on every endpoint and than fasthttp on `/json` and
  `/users/:id`.
* Without pipelining every server is at the load generator's ceiling
  (~100k req/s): requests per second do not separate them, CPU does.
* Bun runs one process: on one core Facet uses less CPU per request than
  Bun on every endpoint (see docs/performance-http.md); with its default
  8 workers it serves 1.3–1.6× Bun's unpipelined throughput.
* p99 latency is where Facet loses: connections do not spread evenly over
  its 8 single-threaded worker processes on macOS, and a busy worker's
  connections wait for it. Memory: ~3 MB per worker process.
* Against the code this round started from: Facet's own CPU per request
  was cut 43–53%, total CPU per request 10–13% (unpipelined) and 29–42%
  (pipelined), pipelined throughput +22–38% (8 workers) and +72–88% (one
  core).

### WebSockets

The same Action Cable JSON workload on every server: Facet, hand-written
C, Go (gorilla/websocket, hub pattern), Rust (tokio + tokio-tungstenite,
broadcast channel), Bun 1.5 (built-in WebSockets, which are uWebSockets in
C++, with native pub/sub) and Node (`ws`). Every server parses the
client's data and re-serializes it, as an Action Cable app does. Load
generator `bench/wsload` (Go) on the same machine, 5 s per cell. Full
table: [bench/ws_results.md](bench/ws_results.md); how Facet gets there
and where it loses: [docs/performance-websockets.md](docs/performance-websockets.md).

| Server | Echo msg/s (64 clients) | Echo CPU per message | Fan-out deliveries/s, 100 subscribers | Fan-out, 1,000 subscribers | Fan-out, 1,000 subscribers, 64 in flight | CPU per delivery | Memory per idle socket |
|---|--:|--:|--:|--:|--:|--:|--:|
| **Facet (Spinel)** | 102,178 | 16.6 µs | **551,474** | **596,084** | **1,229,372** | 0.53 µs | 4.4 KB |
| C (hand-written) | **103,351** | 14.5 µs | 531,525 | 587,467 | 1,071,125 | 0.61 µs | **0.3 KB** |
| Bun 1.5 (uWebSockets, C++) | 64,271 | **11.2 µs** | 390,972 | 551,390 | 1,112,901 | **0.35 µs** | 3.5 KB |
| Go (gorilla/websocket) | 76,746 | 25.4 µs | 273,299 | 270,773 | 184,466 | 8.12 µs | 56.1 KB |
| Rust (tokio-tungstenite) | 88,028 | 27.2 µs | 261,385 | 292,425 | 296,767 | 7.56 µs | 132.5 KB |
| Node (ws) | 59,938 | 14.7 µs | 157,966 | 157,229 | 159,781 | 5.71 µs | 10.8 KB |

* Facet has the highest fan-out of all six in every column and less CPU
  per delivery than the hand-written C server; it uses less CPU and memory
  than Go and Rust everywhere. Its broadcasts also cross eight processes
  (through shared-memory rings); Bun's and Node's sockets share one thread.
* Bun uses less CPU per message (11.2 µs vs 16.6 µs; about 80% of Facet's
  is the same syscalls Bun makes) and per delivery (0.35 vs 0.53 µs), and
  less memory per socket. Most of Facet's 4.4 KB is ~2 MB of runtime pages
  each of its eight workers touches on its first WebSocket; with one worker
  it is 1.4 KB. C and (in this run) Node also use less CPU per echo.
* The machine was busy with other compiles during these runs: echo
  throughput moved up to ±40% between runs for every server; CPU per
  message much less.
* Against the code before this work, same session: CPU per echo −24%,
  per delivery −21%, memory per socket 15.1 → 4.4 KB.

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

## Status and roadmap

Facet is an experiment, not a production framework. It covers a large
part of a Rails/Laravel stack, but not all of it. Not done yet:

* PostgreSQL/MySQL adapters (SQLite only), associations beyond the basics
  (`has_many :through`, eager loading/`includes`, polymorphic), scopes,
  enum attributes
* HTTP/2, TLS termination (put a proxy such as Caddy or nginx in front),
  WebSocket compression (permessage-deflate)
* Multipart file uploads / storage (Active Storage), image variants
* `respond_to` content negotiation, streaming responses, encrypted
  credentials, i18n
* An asset pipeline / JS bundling, Turbo-style page updates
* Console/REPL, a test helper DSL for app tests, seeds, generators for
  mailers and jobs
* Encrypted (not only signed) session cookies

Builds take 30–60 s per app (Spinel compiles the whole program, then the C
compiler optimizes it as one unit).

## Repository

```
lib/facet.rb            entry point, Facet.run
lib/facet/native.rb     FFI: sockets, kqueue/epoll (the only C glue)
lib/facet/request.rb    HTTP/1.x parser, Request
lib/facet/response.rb   Response serialization
lib/facet/router.rb     routing DSL, trie, inflections
lib/facet/controller.rb controllers, callbacks, rendering, helpers
lib/facet/web.rb        cookies, sessions, flash, CSRF, views, forms, assets, cache
lib/facet/app.rb        boot-time resolution, dispatch, error mapping
lib/facet/server.rb     event loop, worker, supervisor
lib/facet/record.rb     ORM, validations, associations, migrations
lib/facet/jobs.rb       durable background jobs
lib/facet/mailer.rb     mailers
lib/facet/cable.rb      WebSockets, channels, broadcast hub records
lib/facet/api.rb        CORS, rate limiting, API-only errors
lib/facet/tokens.rb     personal access tokens (Sanctum-style)
lib/facet/threads.rb    opt-in: several event loops per process
lib/facet/telemetry*.rb events, metrics, traces (shared memory), Prometheus, OTLP
lib/facet/dashboard*.rb /facet/dashboard and the job monitor
lib/facet/admin*.rb     the admin panel (cli/admin.rb generates its dispatch)
cli/                    the facet command
examples/hello          benchmark app
examples/blog           API + HTML example (in-memory store)
examples/notes          generated full-stack app (scaffold + job + mailer + API)
examples/chat           generated API-mode app: tokens, WebSockets, plain-JS SPA
examples/ops            telemetry, dashboard and job monitor (test/telemetry_feature_test.rb)
examples/shop           generated app with authentication, policies and the admin panel
bench/                  load generator, C/Go/Rust baselines, runner, results
test/                   black-box test suites
```
