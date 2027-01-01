# Integrations

Code that talks to one outside service lives outside the core: cloud
storage, mail APIs, Redis, error trackers, collectors, webhook signers.
Rusp ships it as *integrations*, separate packages:

* Each integration is one self-contained directory,
  `lib/rusp/integrations/<name>/`. It holds its code, an
  `integration.rusp` manifest, a `README.md` and its own `test/`.
  A first-party gem, `gems/rusp_<name>/`, is the same directory plus a
  gemspec (`gems/rusp_hello` is the example): moving an integration there
  changes no code.
* The core never requires or names an integration. Each integration
  registers itself with one of the core's registries when it loads. That
  registration is the only coupling.
* `rusp build` reads the manifests and compiles an integration in only
  when the app's code names it, usually one line in `config/application.rb`, or
  when the app's Gemfile does (`gem "rusp_<name>"`, see
  [tooling.md](tooling.md#gems)). Other apps get none of its code and pay
  nothing at run time.

```
$ rusp integrations
azure            Azure Blob Storage (Shared Key, SAS URLs, direct uploads)
gcs              Google Cloud Storage (service accounts, metadata server, V4 signed URLs, direct uploads)
mail_api         helpers shared by the mail API delivery methods (loaded by mail_*)
...
```

## What is there

| Integration | Turned on by | Registers | Core libraries it needs |
|---|---|---|---|
| `s3` | `Rusp.storage_service :s3` | storage service `s3` | net/http_client, storage |
| `gcs` | `Rusp.storage_service :gcs` | storage service `gcs` | net/http_client, crypto/rsa, storage |
| `azure` | `Rusp.storage_service :azure` | storage service `azure` | net/http_client, storage |
| `redis` | `Rusp.cache_store = :redis`, `Rusp.cable_adapter :redis`, `Rusp.job_queue :redis`, `Rusp.rate_limit_store :redis`, `Rusp.redis` | cache store, cable adapter, job queue and rate-limit store `redis` | net/tcp_client, net/tls, support/cache_stores, cable/adapters |
| `mail_ses` | `Rusp.mail_delivery :ses` | delivery method `ses` | (`mail_api`) |
| `mail_postmark` | `Rusp.mail_delivery :postmark`, `Rusp.mailbox_ingress :postmark` | delivery method and mailbox ingress `postmark` | (`mail_api`), mailer/mailbox |
| `mail_resend` | `Rusp.mail_delivery :resend` | delivery method `resend` | (`mail_api`) |
| `mail_sendgrid` | `Rusp.mail_delivery :sendgrid`, `Rusp.mailbox_ingress :sendgrid` | delivery method and mailbox ingress `sendgrid` | (`mail_api`), mailer/mailbox, net/x509 |
| `mail_mailgun` | `Rusp.mail_delivery :mailgun`, `Rusp.mailbox_ingress :mailgun` | delivery method and mailbox ingress `mailgun` | (`mail_api`), mailer/mailbox |
| `mail_api` | a dependency of the `mail_*` integrations | nothing (shared helpers) | net/http_client |
| `webhooks` | `Rusp::Webhook.verify_stripe` / `verify_github` / `verify_hmac` | nothing (a library) | |
| `sentry` | `Rusp.error_reporter :sentry` | telemetry exporter `sentry` | net/http_client, telemetry/report |
| `otel` | `otlp "..."` in config/telemetry.rb, or `Rusp.telemetry_exporter :otlp` | telemetry exporter `otlp` | net/http_client, telemetry/report |

Each integration's `README.md` covers its configuration, and so do the
guides: storage in [http-and-files.md](http-and-files.md), Redis and
webhooks in [app-services.md](app-services.md), mail in
[views-and-frontend.md](views-and-frontend.md), Sentry and OpenTelemetry
in [telemetry-and-dashboard.md](telemetry-and-dashboard.md).

What stays core: authentication, SMTP, the local
disk, the database job queue, the memory and SQLite caches, broadcasting
(the shared-memory hub and the database cable adapter), the storage
mirror, outgoing webhooks, the TLS client and the crypto (RSA signing
included).

## The registries

| Registry | Base class | Register | Chosen by |
|---|---|---|---|
| Storage services | `Rusp::StorageService` (`put`, `get`, `exists?`, `delete`, `url`, `put_url`, `put_headers`, `verifies_sha256?`, `local?`) | `Rusp.register_storage_service(name, svc)` | `Rusp.storage_service :name` / `RUSP_STORAGE_SERVICE` |
| Mail delivery methods | `Rusp::DeliveryMethod` (`deliver(msg)`) | `Rusp.register_delivery_method(name, m)` | `Rusp.mail_delivery :name, **options` / `RUSP_MAIL_DELIVERY`; options in `Rusp::MAIL_SETTINGS["name.option"]` |
| Cache stores | `Rusp::CacheStore` (the `Rusp.cache` API) | `Rusp.register_cache_store(name, store)` | `Rusp.cache_store = :name` |
| Cable adapters | `Rusp::CableAdapter` (`configure(options)`, `publish`, `poll`) | `Rusp.register_cable_adapter(name, a)` | `Rusp.cable_adapter :name, **options` |
| Job queues | `Rusp::JobQueue` (`push`, `work_one`, `recover`) | `Rusp.register_job_queue(name, q)` | `Rusp.job_queue :name` / `RUSP_JOBS_ADAPTER` |
| Rate-limit stores | `Rusp::RateLimitStore` (`hit(key, window, win)`; -1 means count locally) | `Rusp.register_rate_limit_store(name, s)` | `Rusp.rate_limit_store :name` |
| Mailbox ingresses | a controller | `Rusp.register_mailbox_ingress(name, path, "controller#action")` | `Rusp.mailbox_ingress :name` (mounts the route) |
| Telemetry exporters / error reporters | `Rusp::TelemetryExporter` (`configure(options)`) | `Rusp.register_telemetry_exporter(name, e)` | `Rusp.telemetry_exporter :name, **options` / `Rusp.error_reporter :name, **options` |

Routes an integration mounts go through `Rusp.mount_route(verb, path,
target)`. They are drawn after the app's own routes.

Zero cost when unused:

* The cache store registry (`support/cache_stores.rb`) is compiled only
  into apps whose code says `cache_store`. Otherwise `Rusp.cache` stays
  the memory store, with no dispatch at all.
* The cable adapter registry is compiled only into apps that call
  `Rusp.cable_adapter`.
* The job-queue and rate-limit checks cost one empty-string test per job
  and per rule.
* The storage and mail registries replace the `case` arms they had before.

## Writing one

```
lib/rusp/integrations/acme_storage/
  integration.rusp
  README.md
  acme.rb
  test/acme_feature_test.rb
```

```
# integration.rusp: one directive per line
name acme_storage
summary ACME object storage
use /Rusp\.storage_service\b[^\n]*:acme\b/      # compiled in when the app's code matches (any `use`)
database yes                                     # only in apps with a database (default yes)
needs net/http_client                            # core libraries (lib/rusp/<path>.rb), loaded first
needs storage/storage
depends other_integration when /Rusp\.foo/      # another integration, loaded first (optionally when ...)
file acme.rb                                     # this directory's files, in order
file extra.rb when /Rusp\.acme_extra\b/         # ... only when the app's code matches
```

Three more directives:

```
rewrite /\bfetch_page\(/ rusp_fetch_page(       # the build rewrites the app's controller code, line by
                                                  # line: each match becomes the replacement (\1..\9: groups)
provides some_gem                                 # Rusp's implementation of that gem's API: `gem "some_gem"`
                                                  # in a Gemfile resolves here ("provided by Rusp") and turns
                                                  # the integration on; nothing of the gem is compiled
replaces some_gem                                 # this first-party gem stands in for some_gem with its API:
                                                  # `rusp convert` puts gem "rusp_NAME" in its place
```

`rewrite` lets an integration give the app a call shape Spinel compiles
(a typed method instead of a keyword of `render`, say) without the core
knowing about it; `gems/inertia_rails` uses it for `render inertia:`.
An integration that `provides` a gem is loaded only when the Gemfile
names that gem (it needs no `use` line), so apps without it are built
exactly as before.

A provided gem that brings controllers, views and a mailer, and a model
DSL, as Devise does (`gems/rusp_devise`), has three more:

```
app app                                           # a folder laid out like app/ (controllers, views, mailers,
                                                  # helpers): one more app folder of the build when the Gemfile
                                                  # turns the integration on; the app's own files win (a view
                                                  # of the same name, a subclass of a controller)
model_macro devise password password_confirmation ? rusp_devise_password_required?
                                                  # a model DSL the integration defines (a class method of
                                                  # Rusp::Record): a model that calls it gets these virtual
                                                  # attributes (readers, and writers that also call
                                                  # rusp_macro_assign(macro, attr, value)), assignable with the
                                                  # others, and after `?` the condition methods its
                                                  # validations and callbacks name
test_file test_helpers.rb                         # loaded by `rusp test` only (Devise::Test::IntegrationHelpers)
```

The integrations load after the framework's own libraries, so a provided
gem's methods (Devise's `current_user`) win over the framework's default
hooks of the same name.

A database adapter's manifest adds `adapter postgresql` (the
`config/database.yml` family it serves, as in `gems/rusp_pg`): its
`needs` and `file` lines are loaded with the database setup, before the
app's database config, when the Gemfile names its gem.

```ruby
# acme.rb
module Rusp
  class AcmeService < StorageService
    def put(key, bytes, content_type)
      # ... HTTP.put(...) through Rusp::HTTP
    end

    def get(key)
      # ... the bytes, or nil
    end

    def exists?(key)
      # ...
    end

    def delete(key)
      # ...
    end

    def name
      "acme"
    end
  end

  Rusp.register_storage_service("acme", AcmeService.new)
end
```

* The app's code is matched without its comment lines:
  `app/**/*.rb` and `config/*.rb`, `config/telemetry.rb` included.
* Integration files are loaded after the core's services and telemetry,
  and before `config/application.rb`, so the configuration call finds the
  registration.
* Integrations are searched in `RUSP_INTEGRATIONS_PATH` (colon-separated)
  first, then the app's `vendor/gems/rusp_*`, then `lib/rusp/integrations`,
  then `gems/rusp_*`. The first one found under a name wins, so an app can
  override a shipped integration.
* **Gemfile.** `gem "rusp_<name>"` (in a group the build compiles) turns
  integration `<name>` on whatever the app's code says; its version
  requirement is checked against the directory's gemspec (an in-tree
  integration's version is Rusp's). Without a Gemfile line the `use`
  lines decide, for in-tree integrations and `gems/rusp_*` alike. A
  single-file app (`rusp build APP.rb`) loads only the integrations its
  Gemfile names. `rusp integrations` marks those `(Gemfile: ...)`, and
  `rusp gems:check` lists them with the gems.
* `rusp build --report` shows each integration's code size, and with
  telemetry on, time spent in an integration's classes counts as
  `rusp_<name>` in `rusp.gem.duration` (tooling.md, telemetry-and-dashboard.md).
* An integration's `test/` directory is its own: CRuby fakes and fixture
  apps. `test/framework_rules_feature_test.rb` does not apply the library
  rules there. `test/run_all.sh` runs every
  `lib/rusp/integrations/*/test/*_feature_test.rb`. Unit tests in
  `test/unit/` there run in the framework's unit program
  (`test/unit_framework_test.rb`'s `UNIT_FILES` lists the files they
  test).

Calls to outside services block the calling worker, in every integration.
Each one says so, and the ones on a request's path (the storage
services, the Redis cache, the Redis rate limiter) are there only because
the app asked for them. Call slow services from jobs.
