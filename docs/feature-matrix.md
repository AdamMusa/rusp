# Feature matrix: Facet against Rails, Laravel and Phoenix

What a full-stack app needs, area by area, and where Facet stands. The
columns for Rails 8, Laravel 11 and Phoenix 1.7 name the built-in (or
first-party) way to do it; "gem"/"package"/"lib" marks the usual
third-party answer where the framework has none.

Status of the Facet column:

* **present**: works as in the reference frameworks, documented and tested;
* **partial**: the common case works, notable parts are missing (see the note);
* **missing**: not implemented.

Counts are at the end. The audit was made on 2026-12-23; rows changed
since carry the commit's feature name in the note.

## Routing

| Feature | Rails | Laravel | Phoenix | Facet | Note |
|---|---|---|---|---|---|
| Resources, singular resources, member/collection | yes | `Route::resource` | `resources` | present | `resources`/`resource`, `only:`/`except:`, `member`/`collection` |
| Nested resources | yes | yes | yes | present | `/posts/:post_id/comments` |
| Shallow nesting | `shallow: true` | `->shallow()` | no | present | on a nested resource or a parent; Rails' helper names |
| Namespaces and scopes | `namespace`, `scope` | `prefix`, `group` | `scope` | present | path + controller module; named helpers prefixed |
| Constraints (segment patterns, subdomain) | `constraints:` | `->where()` | no (plugs) | partial | segment patterns with fall-through (`constraints:`, blocks); no request/subdomain constraints |
| Routing concerns | `concern`/`concerns:` | no | no | present | `concern`, `concerns:`, `concerns` in blocks |
| Redirect routes | `redirect("/x")` | `Route::redirect` | no | present | `to: redirect("/new/%{id}", status:)` |
| Named route helpers | `posts_path` | `route('posts.index')` | `~p` | present | generated methods |
| Route listing | `bin/rails routes` | `route:list` | `mix phx.routes` | present | `facet routes` |
| Health check route | `/up` | `/up` | no | present | `Facet.health_check` renames or removes it |

## Controllers

| Feature | Rails | Laravel | Phoenix | Facet | Note |
|---|---|---|---|---|---|
| Filters (before/after/skip) | yes | middleware | plugs | present | `only:`/`except:`; generated dispatch |
| `around_action` | yes | middleware | plugs | missing | |
| Strong parameters | `require`/`permit` | `$request->validate` | changesets | present | plus Laravel-style `Facet::Validator` rules |
| `rescue_from` | yes | exception handler | `action_fallback` | present | |
| Streaming responses | `ActionController::Live` | `response()->stream` | `chunk/2` | missing | response body is one String |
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
| Asset pipeline (fingerprinting) | Propshaft | Vite | esbuild | partial | fingerprinted, embedded in the binary; no JS bundling |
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
| Multiple databases | `connects_to` | connections | multiple repos | missing | one database per app |
| Encrypted attributes | `encrypts` | `encrypted` cast | lib | present | AES-256-GCM, deterministic option |
| Soft deletes | gem (discard) | `SoftDeletes` | lib | present | `soft_deletes`, `with_deleted`/`only_deleted`, `restore`, `really_destroy!` |
| Pagination | gem (kaminari/pagy) | `paginate` | lib (scrivener) | present | `page`/`per`, `paginate`, `pagination` meta, view helper |
| Full-text search | gem | Scout | lib | partial | SQLite FTS5 (`searchable`); not on PostgreSQL/MySQL |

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
| Jobs dashboard | Mission Control | Horizon | Oban Web | present | in `/facet/dashboard` |

## Mail

| Feature | Rails | Laravel | Phoenix | Facet | Note |
|---|---|---|---|---|---|
| Mailers with templates and layouts | yes | Mailables | Swoosh | present | multipart HTML + text |
| Previews | yes | yes | Swoosh mailbox | present | `/facet/mailers` |
| Attachments | yes | yes | yes | present | |
| Async delivery | `deliver_later` | queued mail | Oban | present | |

## Storage

| Feature | Rails | Laravel | Phoenix | Facet | Note |
|---|---|---|---|---|---|
| Uploads and attachments | Active Storage | Storage | lib | present | signed URLs, range requests |
| Image variants | yes | package | lib | present | vips/ImageMagick/sips |
| S3-compatible service | yes | yes | lib | present | SigV4 over Facet's HTTP/TLS; presigned redirects; R2/MinIO via endpoint |

## Realtime

| Feature | Rails | Laravel | Phoenix | Facet | Note |
|---|---|---|---|---|---|
| Channels / WebSockets | Action Cable | Reverb | Channels | present | Action Cable protocol, cross-worker broadcasts |
| Presence | no | presence channels | Presence | present | |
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
| Versioning | namespaces | prefixes | scopes | partial | by namespace only; no header-based version |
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
| Host authorization | yes | `TrustHosts` | `check_origin` | present | |

## Operations

| Feature | Rails | Laravel | Phoenix | Facet | Note |
|---|---|---|---|---|---|
| Telemetry and live dashboard | no (gems) | Pulse/Telescope | LiveDashboard | present | metrics, traces, Prometheus, OTLP |
| Logging (levels, JSON, request ids) | yes | yes | Logger | present | |
| Health checks | `/up` | `/up` | no | present | `/up`; `database: true` and `Facet.health_probe` checks, 503 + JSON details |
| Maintenance mode | no | `artisan down` | no | present | `bin/<app> down/up`: 503 page, Retry-After, bypass secret, allowed paths |
| Feature flags | no (gem flipper) | Pennant | lib (FunWithFlags) | present | `Facet.feature`, actor/global/percentage overrides, `features` command |

## CLI

| Feature | Rails | Laravel | Phoenix | Facet | Note |
|---|---|---|---|---|---|
| Generators and scaffold | yes | `make:*` | `phx.gen.*` | present | model, scaffold, api, controller, channel, mailer, job, migration, admin, authentication |
| Console | `rails console` | tinker | iex | missing | `facet runner` instead (see docs/tooling.md) |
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
| Multi-channel notifications | Noticed (gem) | Notifications | lib | present | database, mail, broadcast, webhook, Slack, app-defined channels |
| Events and listeners | `ActiveSupport::Notifications` | events | PubSub | present | sync and queued listeners |
| Broadcasting from anywhere | yes | broadcasting | PubSub | present | |
| Task scheduling | Solid Queue recurring | scheduler | Oban cron | present | |

## Counts

Rows of the tables above (108).

| | present | partial | missing |
|---|--:|--:|--:|
| Audit (2026-12-23, before this work) | 81 | 7 | 20 |
| After this work | 100 | 4 | 4 |

Still missing: streaming responses, `around_action`, multiple databases,
an interactive console. Partial: request/subdomain route constraints, JS
bundling, full-text search on PostgreSQL/MySQL, header-based API
versioning.
