# Feature matrix: Facet against Rails, Laravel and Phoenix

What a full-stack app needs, area by area, and where Facet stands. The
columns for Rails 8, Laravel 12 and Phoenix 1.8 name the built-in (or
first-party) way to do it; "gem"/"package"/"lib" marks the usual
third-party answer where the framework has none.

Status of the Facet column:

* **present**: works as in the reference frameworks, documented and tested;
* **partial**: the common case works, notable parts are missing (see the note);
* **missing**: not implemented.

Counts are at the end. The audit was made on 2026-12-23 and redone
against Rails 8, Laravel 12 and Phoenix 1.8 on 2026-12-24 (rows added
then are marked *new*); rows changed since carry the feature in the note.

## Routing

| Feature | Rails | Laravel | Phoenix | Facet | Note |
|---|---|---|---|---|---|
| Resources, singular resources, member/collection | yes | `Route::resource` | `resources` | present | `resources`/`resource`, `only:`/`except:`, `member`/`collection` |
| Nested resources | yes | yes | yes | present | `/posts/:post_id/comments` |
| Shallow nesting | `shallow: true` | `->shallow()` | no | present | on a nested resource or a parent; Rails' helper names |
| Namespaces and scopes | `namespace`, `scope` | `prefix`, `group` | `scope` | present | path + controller module; named helpers prefixed |
| Constraints (segment patterns, subdomain) | `constraints:` | `->where()`, `Route::domain` | no (plugs) | present | segment patterns; request constraints (`subdomain:`/`host:`/`domain:`, lambdas, `Facet::RouteConstraint` objects) with fall-through to the next route |
| Routing concerns | `concern`/`concerns:` | no | no | present | `concern`, `concerns:`, `concerns` in blocks |
| Redirect routes | `redirect("/x")` | `Route::redirect` | no | present | `to: redirect("/new/%{id}", status:)` |
| Named route helpers | `posts_path` | `route('posts.index')` | `~p` | present | generated methods |
| Route listing | `bin/rails routes` | `route:list` | `mix phx.routes` | present | `facet routes` |
| Health check route | `/up` | `/up` | no | present | `Facet.health_check` renames or removes it |

## Controllers

| Feature | Rails | Laravel | Phoenix | Facet | Note |
|---|---|---|---|---|---|
| Filters (before/after/skip) | yes | middleware | plugs | present | `only:`/`except:`; generated dispatch |
| `around_action` | yes | middleware | plugs | present | numbered at build, nested in declaration order with before/after (Rails' halting); also `prepend_`/`append_`/`skip_*_action` |
| Strong parameters | `require`/`permit` | `$request->validate` | changesets | present | plus Laravel-style `Facet::Validator` rules |
| `rescue_from` | yes | exception handler | `action_fallback` | present | |
| Streaming responses | `ActionController::Live` | `response()->stream` | `chunk/2` | present | `ActionController::Live` on event-loop fibers (chunked, backpressure, `sleep`, `ClientDisconnected`), `Facet::SSE` with broadcast subscriptions, `send_stream`; large `send_file`/blobs streamed from disk with ranges |
| Signed URLs *new* | `signed_id` (records only) | `URL::signedRoute` | `Phoenix.Token` | present | `signed_url(path, expires_in:)`, `require_valid_signature`, `request_signature_valid?` |
| `respond_to` / formats | yes | `wantsJson` | `accepts` | present | suffix or Accept with q-values, 406 |
| Flash | yes | `session()->flash` | `put_flash` | present | |
| Sessions and cookies (signed, encrypted) | yes | yes | yes | present | AES-256-GCM, key rotation |
| CSRF | yes | yes | yes | present | token, Sec-Fetch-Site header strategy |
| Global middleware (app-wide request hooks) | Rack middleware | middleware | endpoint plugs | present | `Facet.use` with `before`/`after` hooks (app/middleware) |

## Views

| Feature | Rails | Laravel | Phoenix | Facet | Note |
|---|---|---|---|---|---|
| Layouts, `content_for` | yes | Blade `@extends` | layouts | present | |
| Partials with locals, strict locals | yes | `@include` | function components | present | |
| Collection rendering | yes | `@each` | `:for` | present | counters, spacer templates |
| Helpers (text, number, date, tag, URL) | yes | helpers | `Phoenix.HTML` | present | |
| Form builder | `form_with` | Blade forms | `.form` | present | nested `fields_for`, errors |
| i18n | yes | `__()` | Gettext | present | pluralization, lazy keys, `l` |
| Turbo / Hotwire | yes | Livewire | LiveView | present | vendored Turbo 8, streams over Facet's cable |
| Components with slots | ViewComponent (gem) | Blade components | function components | present | |
| Live components | no | Livewire | LiveView | present | full-HTML diff morphed by the client |
| Asset pipeline (fingerprinting, JavaScript) | Propshaft + importmap | Vite | esbuild | present | fingerprinted, embedded in the binary; JavaScript through import maps (`config/importmap.rb`, `javascript_importmap_tags`, modulepreload), Rails 8's default; no bundler, as in Rails 8 |
| Fragment caching | `cache` | `@cache` (pkg) | no | present | |

## Active Record / data layer

| Feature | Rails | Laravel | Phoenix | Facet | Note |
|---|---|---|---|---|---|
| Associations incl. polymorphic and `has_many :through` | yes | yes | Ecto assocs | present | plus HABTM, `delegated_type` |
| Validations | yes | yes | changesets | present | every Rails validator |
| Callbacks | yes | model events | no | present | incl. commit/rollback |
| Scopes | yes | local scopes | queries | present | |
| Enums | yes | casts | `Ecto.Enum` | present | |
| STI | yes | no | no | present | |
| Transactions, savepoints | yes | yes | `Repo.transaction` | present | |
| Optimistic and pessimistic locking | yes | `lockForUpdate` | `lock` | present | row locks on PostgreSQL/MySQL; SQLite locks the file |
| Counter caches | yes | no | no | present | |
| Migrations, schema dump/load | yes | yes | yes | present | Rails 8 migration classes |
| Seeds | yes | seeders | `seeds.exs` | present | |
| Multiple databases, replicas | `connects_to` | connections | multiple repos | present | database.yml's three-tier form, `connects_to` writing/reading, `connected_to(role:/database:)`, per-database transactions and migrations (`db:migrate:NAME`), `Facet.database_selector` |
| Horizontal sharding *new* | `connects_to shards:` | no (package) | no (lib) | present | `connects_to shards:`, `connected_to(shard:)`, `current_shard`; each shard migrated with its base database's migrations |
| Encrypted attributes | `encrypts` | `encrypted` cast | lib | present | AES-256-GCM, deterministic option |
| Soft deletes | gem (discard) | `SoftDeletes` | lib | present | `soft_deletes`, `with_deleted`/`only_deleted`, `restore`, `really_destroy!` |
| Pagination | gem (kaminari/pagy) | `paginate` | lib (scrivener) | present | `page`/`per`, `paginate`, `pagination` meta, view helper |
| Full-text search | gem | Scout | lib | present | `searchable`/`search` on SQLite (FTS5), PostgreSQL (GIN + tsvector, `ts_rank`) and MySQL (FULLTEXT, boolean mode) |

## Authentication and authorization

| Feature | Rails | Laravel | Phoenix | Facet | Note |
|---|---|---|---|---|---|
| Authentication generator | `generate authentication` | Breeze/Fortify | `phx.gen.auth` | present | sign up/in/out, sessions table |
| Password reset | yes | yes | yes | present | signed token bound to the digest |
| Email confirmation | gem (devise) | `MustVerifyEmail` | `phx.gen.auth` | present | signed 3-day link, `require_confirmed_email` (auth generator) |
| Remember me | gem (devise) | `remember` | `phx.gen.auth` | present | checkbox: 30-day cookie, else a browser-session cookie (auth generator) |
| Rate-limited login | `rate_limit` | throttle | lib | present | across workers |
| OAuth / social login | gem (omniauth) | Socialite | lib (ueberauth) | present | `facet generate oauth github google`; PKCE + state, presets, identities |
| Two-factor (TOTP) | gem | Fortify | lib | present | `Facet::TOTP`, QR code, recovery codes, replay refused (auth generator) |
| API tokens | gem | Sanctum | `phx.gen.auth` tokens | present | abilities, expiry |
| Passwordless (magic-link) sign-in *new* | gem | starter kits (WorkOS) | `phx.gen.auth` (1.8 default) | present | the authentication generator: 15-minute link, single use (an atomic nonce), a button against link scanners (auth generator) |
| Authorization policies and gates | gem (pundit) | policies, gates | lib | present | |

## Admin

| Feature | Rails | Laravel | Phoenix | Facet | Note |
|---|---|---|---|---|---|
| Admin panel | gem (ActiveAdmin) | Filament/Nova | lib (Backpex) | present | tables, filters, forms, actions, audit log |

## Jobs

| Feature | Rails | Laravel | Phoenix | Facet | Note |
|---|---|---|---|---|---|
| Queues and priorities | Solid Queue | queues | Oban | present | durable, in the app's database |
| Retries with backoff, discard | yes | yes | Oban | present | |
| Scheduling / cron | Solid Queue recurring | scheduler | Oban cron | present | time zones, at-most-once |
| Unique jobs | Solid Queue concurrency | `ShouldBeUnique` | Oban unique | present | |
| Batches | no (gem) | `Bus::batch` | Oban Pro | present | `Facet::Batch`: progress, on_success/on_failure/on_complete, cancel |
| Chains *new* | no (gem) | `Bus::chain` | Oban Pro workflows | present | `Facet::Chain`: one job after another, stops at a failure, `on_failure` |
| Jobs dashboard | Mission Control | Horizon | Oban Web | present | in `/facet/dashboard` |
| Redis job queue *new* | Sidekiq (gem) | `redis` queue driver | no (Oban is PostgreSQL) | present | `Facet.job_queue :redis`: same Job API, atomic Lua claim, heartbeats and at-least-once recovery; the dashboard's jobs page reads the database queue only |

## Mail

| Feature | Rails | Laravel | Phoenix | Facet | Note |
|---|---|---|---|---|---|
| Mailers with templates and layouts | yes | Mailables | Swoosh | present | multipart HTML + text |
| Previews | yes | yes | Swoosh mailbox | present | `/facet/mailers` |
| Attachments | yes | yes | yes | present | |
| Async delivery | `deliver_later` | queued mail | Oban | present | |
| Inbound email *new* | Action Mailbox | no (package) | no (lib) | present | `Facet::Mailbox`, `Facet.mailbox_routing`, relay ingress, MIME parsing, statuses, processed in the job runner |
| Email API delivery (SES, Postmark, Resend, SendGrid, Mailgun) *new* | `delivery_method` + provider gems | mail drivers (SES, Postmark, Resend, Mailgun) | Swoosh adapters | present | `Facet.mail_delivery :ses/:postmark/:resend/:sendgrid/:mailgun`: SES v2 raw message signed with SigV4, each provider's API and auth, Bcc kept; only named providers compiled in |
| Inbound email provider webhooks *new* | Action Mailbox ingresses | no (package) | no (lib) | present | `Facet.mailbox_ingress :mailgun` (HMAC signature, 2-minute window, replayed tokens ignored), `:postmark` and `:sendgrid` (HTTP Basic as in Rails; optional SendGrid ECDSA signature) |

## Storage

| Feature | Rails | Laravel | Phoenix | Facet | Note |
|---|---|---|---|---|---|
| Uploads and attachments | Active Storage | Storage | lib | present | signed URLs, range requests |
| Image variants | yes | package | lib | present | vips/ImageMagick/sips |
| S3-compatible service | yes | yes | lib | present | SigV4 over Facet's HTTP/TLS; presigned redirects; R2/MinIO via endpoint (the s3 integration) |
| Google Cloud Storage *new* | Active Storage GCS service (google-cloud-storage gem) | package (flysystem-google-cloud-storage) | lib | present | `Facet.storage_service :gcs` (the gcs integration): service-account keys (RS256 JWT -> OAuth token, cached), GOOGLE_APPLICATION_CREDENTIALS, the metadata server (+ IAM signBlob), XML API, V4 signed URLs, create-only direct uploads; RSA signing in timing-safe C |
| Azure Blob Storage *new* | Active Storage Azure service (gem, deprecated) | package (flysystem-azure-blob-storage) | lib | present | `Facet.storage_service :azure` (the azure integration): Shared Key, service SAS (read; create-only for direct uploads), connection strings, Azurite endpoints |
| Storage mirror *new* | Active Storage MirrorService | no | no | present | `Facet.storage_service :mirror, primary:, mirrors:`: writes everywhere, reads from the primary, direct uploads mirrored from the job runner |
| Direct uploads *new* | Active Storage direct uploads | `temporaryUploadUrl` | LiveView external uploads | present | `Facet.direct_uploads`, `file_field direct_upload: true`: presigned S3 PUT bound to the checksum, or a signed disk PUT; `attach(signed_id:)` |

## Realtime

| Feature | Rails | Laravel | Phoenix | Facet | Note |
|---|---|---|---|---|---|
| Channels / WebSockets | Action Cable | Reverb | Channels | present | Action Cable protocol, cross-worker broadcasts |
| Presence | no | presence channels | Presence | present | |
| Broadcasts across servers *new* | Solid Cable | Reverb + Redis | PubSub (cluster) | present | `Facet.cable_adapter :database`: broadcasts through the app's database to every server's subscribers (WebSockets, live components, SSE) |
| Redis pub/sub adapter *new* | `redis` cable adapter | Reverb + Redis | `Phoenix.PubSub.Redis` | present | `Facet.cable_adapter :redis`: broadcasts PUBLISHed with an origin tag, read by every worker's loop without blocking (~100 ms) |
| LiveView-style components | no | Livewire | LiveView | present | |

## Caching

| Feature | Rails | Laravel | Phoenix | Facet | Note |
|---|---|---|---|---|---|
| Fragment caching | yes | package | no | present | |
| Low-level cache | `Rails.cache` | `Cache` | lib (Cachex) | present | memory or SQLite (shared by workers) |
| Redis cache store *new* | `:redis_cache_store` | `redis` cache driver | lib (Cachex + Redix) | present | `Facet.cache_store = :redis`: the `Facet.cache` API across servers, namespaced `clear`, atomic counters, fails soft (docs/app-services.md, Redis) |
| HTTP caching / ETags | `fresh_when`/`stale?` | middleware | no | present | |

## API mode

| Feature | Rails | Laravel | Phoenix | Facet | Note |
|---|---|---|---|---|---|
| API-only apps | `--api` | yes | `--no-html` | present | `facet new --api` |
| Versioning | namespaces | prefixes | scopes | present | by path (namespaces, scopes) or header: `api_version 2 do ... end` (X-API-Version, Accept vendor type or `version=`, `?api_version`, a default) |
| Serializers / resources | jbuilder, gems | API Resources | views | present | `Facet::Resource` (attributes, blocks, `if:`, collections with meta) |
| Rate limiting | `rate_limit` | throttle | lib | present | shared memory across workers |
| Rate limits across servers *new* | `rate_limit store:` | throttle on a Redis cache | lib (Hammer + Redis) | present | `Facet.rate_limit_store :redis`: `rate_limit`/`Facet.throttled?` counted in Redis; per-server fallback when Redis is down |
| CORS | gem | built in | lib | present | `Facet.cors` |
| OpenAPI documents | gem | package | lib | present | `Facet.openapi`: from routes, strong params, columns; `/openapi.json`, `facet openapi` |

## Testing

| Feature | Rails | Laravel | Phoenix | Facet | Note |
|---|---|---|---|---|---|
| Unit / model tests | Minitest | PHPUnit | ExUnit | present | `facet test` |
| Integration tests | yes | HTTP tests | ConnTest | present | in-process, real parser, CSRF checked |
| System tests (form-driving) | Capybara | Dusk | LiveViewTest | present | `Facet::SystemTest`: visit, fill_in, click_button, within, assert_selector (no JS) |
| Fixtures | yes | no | no | present | YAML, associations by label |
| Factories | gem (factory_bot) | factories | ExMachina | present | `Facet.factory` in test/factories.rb: build/create/create_list/attributes_for, parents, associations |

## Security

| Feature | Rails | Laravel | Phoenix | Facet | Note |
|---|---|---|---|---|---|
| CSP | yes | package | plug | present | `Facet.content_security_policy` |
| Secure headers | yes | middleware | `put_secure_browser_headers` | present | |
| Encrypted credentials | yes | `.env` encrypt | runtime config | present | Rails' file format |
| Host authorization | yes | `TrustHosts` | `check_origin` | present | |
| Outbound TLS client (HTTP APIs, SMTP) *new* | OpenSSL (Net::HTTP) | OpenSSL (Guzzle/curl) | OpenSSL (`:ssl`) | present | Facet's own: TLS 1.3, and TLS 1.2 restricted to ECDHE (X25519/P-256, constant-time C) with AES-GCM; chain, hostname, ServerKeyExchange and downgrade checks; no CBC/RSA key exchange/renegotiation; no client certificates or resumption |

## Operations

| Feature | Rails | Laravel | Phoenix | Facet | Note |
|---|---|---|---|---|---|
| Telemetry and live dashboard | no (gems) | Pulse/Telescope | LiveDashboard | present | metrics, traces, Prometheus, OTLP; LiveDashboard's pages (home/OS, metrics, request log, traces, database, sockets, cache, logs, errors, jobs) |
| Error reporting (Sentry DSN) *new* | `Rails.error` + sentry-ruby (gem) | package (sentry-laravel) | lib (sentry) | present | `Facet.error_reporter :sentry` (the sentry integration): grouped errors (requests, channels, jobs) to the DSN's envelope endpoint from the job runner; no request secrets |
| Logging (levels, JSON, request ids) | yes | yes | Logger | present | |
| Health checks | `/up` | `/up` | no | present | `/up`; `database: true` and `Facet.health_probe` checks, 503 + JSON details |
| Maintenance mode | no | `artisan down` | no | present | `bin/<app> down/up`: 503 page, Retry-After, bypass secret, allowed paths |
| Feature flags | no (gem flipper) | Pennant | lib (FunWithFlags) | present | `Facet.feature`, actor/global/percentage overrides, `features` command |

## CLI

| Feature | Rails | Laravel | Phoenix | Facet | Note |
|---|---|---|---|---|---|
| Generators and scaffold | yes | `make:*` | `phx.gen.*` | present | model, scaffold, resource, api, controller, channel, mailer, job, migration, admin, authentication, oauth, policy, notification, listener, middleware, component, live, serializer, validator, integration/system tests |
| Console | `rails console` | tinker | iex | present | `facet console [ENV] [--sandbox]`: IRB with the app's models on Spinel's interpreter (Fluxpinel) over the app's database; `app.get`, `reload!` |
| Database tasks | yes | yes | yes | present | migrate, rollback, seed, reset, status, schema |
| Routes listing | yes | yes | yes | present | |

## Deployment

| Feature | Rails | Laravel | Phoenix | Facet | Note |
|---|---|---|---|---|---|
| Release artifact | Kamal image | — | releases | present | one native binary |
| Docker | Dockerfile | Sail | Dockerfile | present | `facet new` writes it |
| Zero-downtime restarts | Kamal | Envoyer | hot upgrades | present | SIGHUP re-exec, inherited socket |

## Other

| Feature | Rails | Laravel | Phoenix | Facet | Note |
|---|---|---|---|---|---|
| Dev-mode reload | yes | yes | code reloader | present | `facet server` rebuilds on change |
| Rich-text editing *new* | Action Text | no (package) | no (lib) | present | `has_rich_text` (sanitized on assignment), `f.rich_text_area` (toolbar editor), `rich_text`; no embedded attachments |
| Multi-channel notifications | Noticed (gem) | Notifications | lib | present | database, mail, broadcast, webhook, Slack, app-defined channels |
| Events and listeners | `ActiveSupport::Notifications` | events | PubSub | present | sync and queued listeners |
| Incoming webhook verification *new* | no (gem per provider) | package (spatie webhook-client) | lib | present | `Facet::Webhook.verify_stripe` (multiple v1, tolerance), `verify_github` (X-Hub-Signature-256), `verify_hmac` (algorithm, hex/base64, prefix, signed timestamp); constant-time |
| Broadcasting from anywhere | yes | broadcasting | PubSub | present | |
| Task scheduling | Solid Queue recurring | scheduler | Oban cron | present | |
| Separately packaged integrations *new* | gems | first-party packages | hex packages | present | `lib/facet/integrations/<name>/` (gem-ready: manifest, README, tests); compiled in only when the app names them; core registries for storage, mail, cache, cable, jobs, rate limits, mailbox ingresses, telemetry exporters (docs/integrations.md) |
| Redis client *new* | redis gem | `Redis` facade (phpredis/predis) | Redix | present | `Facet::Redis`/`Facet.redis`: RESP2/RESP3, AUTH/ACL, TLS, pipelining, reconnect; Facet's own sockets and TLS, fuzzed parser |

## Counts

Rows of the tables above: 129. That is 107 from the first audit, 8 added
earlier on 2026-12-24, and 14 added by the integrations round:

* Google Cloud Storage, Azure Blob Storage and the storage mirror;
* the Redis client, cache store, pub/sub adapter, job queue and rate limits
  across servers;
* the email APIs and the inbound provider webhooks;
* incoming webhook verification and Sentry error reporting;
* the outbound TLS client;
* separately packaged integrations.

A recount of the tables before the first round found 107 rows (99
present), one fewer than the earlier tally of 108 (100 present).

| | present | partial | missing |
|---|--:|--:|--:|
| Audit (2026-12-23, before this work) | 81 | 7 | 20 |
| After the first round (recounted, 107 rows) | 99 | 4 | 4 |
| After the second round (115 rows) | 115 | 0 | 0 |
| After the integrations round (129 rows) | 129 | 0 | 0 |

Nothing is missing or partial against the three frameworks' built-in
feature sets as listed. Remaining differences are described in each
area's document, for example:

* no bundler, as in Rails 8;
* rich text without embedded attachments;
* no Redis Cluster or Sentinel;
* the integrations are directories under `lib/facet/integrations`, not
  yet separate gems.
