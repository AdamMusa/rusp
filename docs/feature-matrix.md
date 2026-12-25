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
| Asset pipeline (fingerprinting, JavaScript) | Propshaft + importmap | Vite | esbuild | present | fingerprinted, embedded in the binary; import maps (`config/importmap.rb`, `javascript_importmap_tags`), Rails 8's default; or a Vite frontend built once by `facet build` and embedded (hashed, immutable, gzip), `vite_javascript_tag` & co. (docs/views-and-frontend.md#javascript-frameworks) |
| JavaScript frameworks: SPA, Inertia, dev server *new* | vite_ruby, inertia-rails (gems) | Vite, Inertia | esbuild (no Inertia) | present | React/Vue/Svelte through Vite with no Node at run time; `spa "/app"`; `render inertia:` (the Inertia protocol for the official adapters); `facet server` runs Vite's dev server (HMR); no Inertia SSR |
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

## Mail

| Feature | Rails | Laravel | Phoenix | Facet | Note |
|---|---|---|---|---|---|
| Mailers with templates and layouts | yes | Mailables | Swoosh | present | multipart HTML + text |
| Previews | yes | yes | Swoosh mailbox | present | `/facet/mailers` |
| Attachments | yes | yes | yes | present | |
| Async delivery | `deliver_later` | queued mail | Oban | present | |
| Inbound email *new* | Action Mailbox | no (package) | no (lib) | present | `Facet::Mailbox`, `Facet.mailbox_routing`, relay ingress, MIME parsing, statuses, processed in the job runner |

## Storage

| Feature | Rails | Laravel | Phoenix | Facet | Note |
|---|---|---|---|---|---|
| Uploads and attachments | Active Storage | Storage | lib | present | signed URLs, range requests |
| Image variants | yes | package | lib | present | vips/ImageMagick/sips |
| S3-compatible service | yes | yes | lib | present | SigV4 over Facet's HTTP/TLS; presigned redirects; R2/MinIO via endpoint |
| Direct uploads *new* | Active Storage direct uploads | `temporaryUploadUrl` | LiveView external uploads | present | `Facet.direct_uploads`, `file_field direct_upload: true`: presigned S3 PUT bound to the checksum, or a signed disk PUT; `attach(signed_id:)` |

## Realtime

| Feature | Rails | Laravel | Phoenix | Facet | Note |
|---|---|---|---|---|---|
| Channels / WebSockets | Action Cable | Reverb | Channels | present | Action Cable protocol, cross-worker broadcasts |
| Presence | no | presence channels | Presence | present | |
| Broadcasts across servers *new* | Solid Cable | Reverb + Redis | PubSub (cluster) | present | `Facet.cable_adapter :database`: broadcasts through the app's database to every server's subscribers (WebSockets, live components, SSE) |
| LiveView-style components | no | Livewire | LiveView | present | |

## Caching

| Feature | Rails | Laravel | Phoenix | Facet | Note |
|---|---|---|---|---|---|
| Fragment caching | yes | package | no | present | |
| Low-level cache | `Rails.cache` | `Cache` | lib (Cachex) | present | memory or SQLite (shared by workers) |
| HTTP caching / ETags | `fresh_when`/`stale?` | middleware | no | present | |

## API mode

| Feature | Rails | Laravel | Phoenix | Facet | Note |
|---|---|---|---|---|---|
| API-only apps | `--api` | yes | `--no-html` | present | `facet new --api` |
| Versioning | namespaces | prefixes | scopes | present | by path (namespaces, scopes) or header: `api_version 2 do ... end` (X-API-Version, Accept vendor type or `version=`, `?api_version`, a default) |
| Serializers / resources | jbuilder, gems | API Resources | views | present | `Facet::Resource` (attributes, blocks, `if:`, collections with meta) |
| Rate limiting | `rate_limit` | throttle | lib | present | shared memory across workers |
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
| Per-environment configuration *new* | `config/environments/*.rb` | `.env` + `config/*.php` | `config/{dev,test,prod,runtime}.exs` | present | `config/environments/*.rb` compiled in, picked by FACET_ENV; `Facet.configure`, `Facet.env.production?`; env vars > config files > defaults; `bin/<app> config` |
| Host authorization | yes | `TrustHosts` | `check_origin` | present | |

## Operations

| Feature | Rails | Laravel | Phoenix | Facet | Note |
|---|---|---|---|---|---|
| Telemetry and live dashboard | no (gems) | Pulse/Telescope | LiveDashboard | present | metrics, traces, Prometheus, OTLP; LiveDashboard's pages (home/OS, metrics, request log, traces, database, sockets, cache, logs, errors, jobs) |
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
| Third-party libraries (Gemfile) | Bundler | Composer | Hex (`mix deps`) | partial | Facet supports a gem only if Spinel compiles it into the binary: a Gemfile resolved from vendor/gems, Facet's first-party `gems/` or the local RubyGems install (no fetching); `facet gems:check` scans each gem and probes it with Spinel (refusals by gem, file and line, with the built-in alternative); C extensions and run-time loading refused; `facet build --report` (size per gem); time per gem in telemetry ([tooling.md](tooling.md#gems)) |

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
| Broadcasting from anywhere | yes | broadcasting | PubSub | present | |
| Task scheduling | Solid Queue recurring | scheduler | Oban cron | present | |

## Counts

Rows of the tables above: 118 (107 from the first audit, 8 added on
2026-12-24, then the Gemfile, JavaScript frameworks and per-environment
configuration rows). A recount of the tables before this round found 107 rows
(99 present), one fewer than the earlier tally of 108 (100 present).

| | present | partial | missing |
|---|--:|--:|--:|
| Audit (2026-12-23, before this work) | 81 | 7 | 20 |
| After the first round (recounted, 107 rows) | 99 | 4 | 4 |
| After this round (115 rows) | 115 | 0 | 0 |
| With the Gemfile row (116 rows) | 115 | 1 | 0 |
| With the JavaScript frameworks and environments rows (118 rows) | 117 | 1 | 0 |

Nothing is missing against the three frameworks' built-in feature sets
as listed; the one partial row is third-party gems (pure Ruby only, by
the nature of an ahead-of-time compiler). What remains different is in each area's
document (for example: no Inertia server-side rendering; a Gemfile compiles pure-Ruby gems only, see
tooling.md#gems; rich text without
embedded attachments; the provider-specific inbound-mail webhooks are not
built in, the relay is).
