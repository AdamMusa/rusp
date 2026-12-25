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
| Routing | `root`, `get/post/put/patch/delete`, `match`, `resources`/`resource` (`only:`/`except:`/`path:`/`param:`/`controller:`), nested and shallow resources, `member`/`collection`, `namespace`, `scope` (`module:`/`as:`), `concern`s, segment `constraints:`, `redirect(...)`, `:param` and `*glob` segments | Static routes are one Hash lookup; dynamic ones a segment trie. Typos in the route table fail at boot. See [docs/routing.md](docs/routing.md). |
| Controllers | actions, `params` (`require`/`permit`/`fetch`), `before_action`/`after_action`/`around_action`/`skip_before_action` (`only:`/`except:`), `rescue_from`, streaming (`ActionController::Live`, server-sent events, `send_stream`), signed URLs, `render` (`json:`, `html:`, `plain:`, templates, `status:`), `head`, `redirect_to` (`notice:`/`alert:`), `redirect_back`, implicit rendering | Only public methods are routable; a missing action is a 404. |
| Views | ERB templates, layouts, partials (`render "posts/form", form: @post`, `render partial: "posts/post", collection: @posts`), auto-escaping `<%= %>`, `<%== %>`, `form_with model:` + form builder, `link_to`, `button_to`, `csrf_meta_tags`, `stylesheet_link_tag`, `image_tag`, `pluralize`, `truncate`, `simple_format`, `time_ago_in_words`, named route helpers (`posts_path`, `edit_post_path(@post)`) | Templates are compiled to Ruby methods at build time (Spinel has no `eval`). |
| Models (Facet::Record) | Active Record on SQLite, PostgreSQL or MySQL (`config/database.yml` / `DATABASE_URL`), written as in Rails 8 (`class ApplicationRecord < ActiveRecord::Base`): the query interface (`where`/`not`/`missing`/`or`/`merge`/`group`/`with`/`in_order_of`/...), persistence (`insert_all`/`upsert_all`, `update_all`, `becomes`, ...), associations (through, polymorphic, `source_type`, `inverse_of`, autosave, nested attributes, STI, `delegated_type`), callbacks with blocks/`if:`/`on:`, every validator, `ActiveModel::Errors`, the attributes API (custom types, `serialize`, `store`, `normalizes`, `encrypts`), `has_secure_password`, `generates_token_for`, `signed_id`, transactions with savepoints, optimistic locking | `facet build` turns Rails' metaprogramming (attribute methods, blocks, lambdas) into plain Ruby; see the compatibility table in [docs/data-layer.md](docs/data-layer.md). SQLite in WAL mode; PostgreSQL (protocol v3, SCRAM) and MySQL (caching_sha2, binary protocol) clients written in Ruby over Facet's own sockets, no libpq/libmysqlclient; one connection per process. |
| Migrations | Rails 8 migration classes (`change`, `up`/`down`, `reversible`, `revert`, `change_table`, check constraints, generated columns, every column type and option); `db:migrate` (`VERSION=`), `db:rollback`, `db:migrate:redo`, `db:schema:dump` (Rails' `schema.rb`) and `db:schema:load` | Pending migrations run once in the master before workers fork, or with `bin/app db:migrate`. |
| Sessions & security | cookies (signed and encrypted, AES-GCM), encrypted session cookie, flash, CSRF protection (`protect_from_forgery`, including Sec-Fetch-Site checks), HTTP basic/digest auth, security headers and CSP, host allow-list, bcrypt passwords, encrypted credentials, constant-time token checks, HTML escaping by default, request smuggling (CL+TE) rejected, header/body limits | |
| Files & HTTP | multipart uploads, Active Storage-style attachments (`has_one_attached`/`has_many_attached`, disk, S3, GCS, Azure or a mirror, signed URLs, direct uploads, image variants), `respond_to` content negotiation, range requests, an outbound HTTP/HTTPS client (`Facet::HTTP.get/post/...`) | See [docs/http-and-files.md](docs/http-and-files.md). |
| Background jobs | `Facet::Job` with `perform_later`, `set(wait:)`, `perform_now`, retries with exponential backoff, dead-job retention, batches (`Facet::Batch`), outgoing webhooks (`Facet::Webhook`, signed, retried); durable in the app's database | Runs in its own supervised process; a crashing job never touches web workers. At-least-once. |
| Mail | `Facet::Mailer`, `mail(to:, subject:, body:/html:)`, `deliver_now`/`deliver_later`; delivery via log, files or SMTP (STARTTLS or implicit TLS through Facet's own TLS 1.3/1.2 client) | |
| Caching | `Facet.cache.fetch(key, expires_in:) { ... }` | Per-process, bounded. |
| WebSockets | RFC 6455 with the Action Cable protocol (welcome, subscribe/confirm/reject, actions, broadcasts, heartbeat), channels with `stream_from`/`stream_for`/`transmit`/`reject`, `ApplicationConnection#connect` for auth, `Facet.broadcast` from controllers, models, jobs | Broadcasts cross worker processes through shared-memory rings (no Redis). The channel registry and action dispatch are generated code (no `const_get`/`send`). Fragmentation, ping/pong, 1 MiB cap, slow-consumer cutoff, reconnect hint on deploy. |
| API mode | `facet new --api`, `Facet.cors` (preflight, credentials), OpenAPI 3.1 documents (`Facet.openapi`, `facet openapi`), Sanctum-style tokens (`HasApiTokens`, `create_token`, abilities, expiry, `authenticate_token!`, `token_can?`), `rate_limit to:, within:` (429 + Retry-After), JSON errors, nested JSON params, `spa_fallback` for client-side routing | Rate-limit counters live in shared memory, so a limit holds across all workers. See [docs/api.md](docs/api.md). |
| Static files | everything in `public/` is embedded in the binary, served with ETag/304 | Deploy is copying one file. |
| CLI | `facet new`, `generate scaffold/model/controller/authentication/oauth/admin/...`, `build`, `server`, `test`, `routes`, `db:migrate`, `down`/`up` (maintenance mode), `features` (feature flags), `openapi` | The CLI is itself a Spinel binary. |
| Telemetry & dashboard | `Facet::Telemetry.attach/emit/span`, metrics declared in `config/telemetry.rb` (counter, sum, last_value, summary, distribution with p50/p95/p99), request/job/WebSocket traces with W3C `traceparent`, request ids in logs, `/facet/dashboard` (processes, metrics, requests, traces with waterfalls, database, WebSockets, cache, logs, errors, a Horizon-style job monitor with retry/discard/pause), Prometheus `/facet/metrics`, OpenTelemetry (OTLP/HTTP JSON) export | Aggregated across every worker through shared memory; off (one global read per hook) unless enabled; see below. |
| Authentication | `facet generate authentication`: sign up/in/out, remember me, email confirmation, password reset, two-factor sign-in (TOTP, QR code, recovery codes), rate-limited sign-in; `facet generate oauth github google` (PKCE); policies and gates | Generated code the app owns; see [docs/app-services.md](docs/app-services.md). |
| Integrations | S3 and S3-compatible stores, Google Cloud Storage, Azure Blob Storage (plus a core storage mirror); Redis (cache, cross-server broadcasts, job queue, rate limits); SES, Postmark, Resend, SendGrid and Mailgun delivery and inbound webhooks; Stripe/GitHub/HMAC webhook verification; Sentry; OpenTelemetry | Each one is a gem-ready directory under `lib/facet/integrations/`. It registers with a core registry, and `facet build` compiles it in only when `config/app.rb` names it. See [docs/integrations.md](docs/integrations.md). |
| Platform | feature flags (`Facet.feature`), maintenance mode (`bin/app down`), health probes, app-wide middleware (`Facet.use`), soft deletes, system tests without a browser (`Facet::SystemTest`), factories, OpenAPI documents, API resources | See [docs/feature-matrix.md](docs/feature-matrix.md) for Facet against Rails, Laravel and Phoenix. |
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
* **Memory comes back after a burst.** A worker that has gone idle with
  no connection, holding more than it started with, is replaced by a
  fresh fork (the allocator keeps freed pages otherwise); where the
  memory goes and what each setting costs:
  [docs/performance-memory.md](docs/performance-memory.md).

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
| **Facet** | **44,596** | **60.8** | 19.2 ms | 139.2 MB |
| Go (net/http + go-sqlite3) | 33,287 | 151.0 | 8.2 ms | 28.0 MB |
| Bun (one process) | 26,842 | 36.4 | 7.6 ms | 51.2 MB |
| Phoenix (Bandit + Ecto) | 9,948 | 700.3 | 14.2 ms | 209.5 MB |

### Database page: two queries, 40 rows, a 22 KB HTML page

| Server | req/s | CPU µs/req | req/s, 16 pipelined | CPU µs/req, 16 pipelined |
|---|--:|--:|--:|--:|
| C (hand-written) | 71,914 | 50.1 | 155,720 | 42.6 |
| Rust (axum + rusqlite) | 74,424 | 72.1 | 95,881 | 62.9 |
| **Facet** | **49,470** | **116.9** | **68,647** | **95.3** |
| Go (net/http + go-sqlite3) | 29,494 | 160.5 | 36,336 | 136.0 |
| Bun (one process) | 12,242 | 84.5 | 12,045 | 86.3 |
| Phoenix (Bandit + Ecto) | 4,392 | 1,573.8 | 4,384 | 1,699.7 |

### HTTP: `/`, `/json`, `/users/:id`

| Server | CPU µs/req, one request in flight | CPU µs/req, 16 pipelined | req/s `/users/:id`, 16 pipelined |
|---|--:|--:|--:|
| C (hand-written kqueue) | 11.7-13.6 | 1.13-1.42 | 1,710,425 |
| **Facet** | **12.7-13.8** | **1.37-2.16** | **1,611,777** |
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
| **Facet** | **12.8** | **576,593** | **1,602,711** | **0.45** | **4.6** |
| Node (ws) | 11.0 | 209,673 | 206,731 | 4.76 | 10.7 |
| Rust (tokio-tungstenite) | 31.4 | 232,873 | 145,776 | 11.47 | 132.4 |
| Go (gorilla/websocket) | 33.1 | 251,115 | 163,145 | 11.39 | 56.0 |
| Phoenix (Bandit + PubSub) | 40.9 | 215,182 | 93,087 | 15.87 | 33.8 |

### Where Facet stands, plainly

* **Ahead of Go, Rust and Phoenix** on CPU per request in every HTTP
  and WebSocket test, and of Go and Phoenix on both database
  benchmarks. Phoenix uses 11-18x Facet's CPU per database request and
  3-20x per HTTP request.
* **Behind Rust on the database benchmarks:** Rust axum uses 24% less CPU
  on CRUD (46 vs 61 µs) and 34-38% less on the page; its throughput is 5%
  (CRUD) to 50% (page) higher.
* **Behind hand-written C** almost everywhere: by 0-15% on HTTP with one
  request in flight (Facet is cheaper on `/users/:id`), 21-52% pipelined
  (most on dynamic routes), 0-7% on WebSocket fan-out (Facet's echo is
  slightly cheaper than this C server's), and 1.7-2.3x on the database
  benchmarks. Closing that gap
  is the next piece of work: reading rows and rendering straight into
  the output buffer, as the C server does.
* **Behind Bun** on CPU per HTTP request without pipelining (7.5 vs 13 µs),
  on WebSocket echo (8.0 vs 12.8 µs) and fan-out (693k vs 577k deliveries/s
  to 100 subscribers); Bun runs on one core, so Facet serves 6x its
  pipelined HTTP and 1.7-5.7x its database throughput.
* **Memory is Facet's weakest number:** 26-48 MB idle (eight worker
  processes plus a supervisor) and up to 232 MB after the database page
  benchmark, against 2-51 MB for C, Rust, Go and Bun. Only Phoenix uses
  more.
* **Telemetry** (`bench/telemetry_run.rb`, 10% of traces sampled) costs
  +1.5% to +4.3% CPU per request, +13% on pipelined `/`.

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
| TLS 1.3 / 1.2 client | `lib/facet/net/tls.rb`, `x509.rb`, `x25519.rb` (Ruby), `p256.rb` (C) | the system CA bundle |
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
  worker, as SQLite calls do); automatic `inverse_of`
  detection, `relation.extending` and association extensions (they add
  methods at run time, which Spinel cannot compile)
* HTTP/2, TLS termination (put a proxy such as Caddy or nginx in front),
  WebSocket compression (permessage-deflate); the outbound TLS client
  speaks TLS 1.3 and 1.2 with ECDHE and AES-GCM only (no resumption, no
  client certificates, no revocation checks)
* Streaming large request bodies to disk (only multipart file parts go to
  temp files); JS bundling (import maps instead, as Rails 8)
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
                          tls.rb (TLS 1.3/1.2 client), x509.rb, x25519.rb, p256.rb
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
