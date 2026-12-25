# Integrations

Code that talks to one outside service lives outside the core: cloud
storage, mail APIs, Redis, error trackers, collectors, webhook signers.
Facet ships it as *integrations*, the way Laravel ships separate packages:

* Each integration is one self-contained directory,
  `lib/facet/integrations/<name>/`. It holds its code, an
  `integration.facet` manifest, a `README.md` and its own `test/`.
  Once Facet has gems, each directory becomes `gems/facet-<name>/` with no
  code change.
* The core never requires or names an integration. Each integration
  registers itself with one of the core's registries when it loads. That
  registration is the only coupling.
* `facet build` reads the manifests and compiles an integration in only
  when the app's code names it, usually one line in `config/app.rb`.
  Other apps get none of its code and pay nothing at run time.

```
$ facet integrations
azure            Azure Blob Storage (Shared Key, SAS URLs, direct uploads)
gcs              Google Cloud Storage (service accounts, metadata server, V4 signed URLs, direct uploads)
mail_api         helpers shared by the mail API delivery methods (loaded by mail_*)
...
```

## What is there

| Integration | Turned on by | Registers | Core libraries it needs |
|---|---|---|---|
| `s3` | `Facet.storage_service :s3` | storage service `s3` | net/http_client, storage |
| `gcs` | `Facet.storage_service :gcs` | storage service `gcs` | net/http_client, crypto/rsa, storage |
| `azure` | `Facet.storage_service :azure` | storage service `azure` | net/http_client, storage |
| `redis` | `Facet.cache_store = :redis`, `Facet.cable_adapter :redis`, `Facet.job_queue :redis`, `Facet.rate_limit_store :redis`, `Facet.redis` | cache store, cable adapter, job queue and rate-limit store `redis` | net/tcp_client, net/tls, support/cache_stores, cable/adapters |
| `mail_ses` | `Facet.mail_delivery :ses` | delivery method `ses` | (`mail_api`) |
| `mail_postmark` | `Facet.mail_delivery :postmark`, `Facet.mailbox_ingress :postmark` | delivery method and mailbox ingress `postmark` | (`mail_api`), mailer/mailbox |
| `mail_resend` | `Facet.mail_delivery :resend` | delivery method `resend` | (`mail_api`) |
| `mail_sendgrid` | `Facet.mail_delivery :sendgrid`, `Facet.mailbox_ingress :sendgrid` | delivery method and mailbox ingress `sendgrid` | (`mail_api`), mailer/mailbox, net/x509 |
| `mail_mailgun` | `Facet.mail_delivery :mailgun`, `Facet.mailbox_ingress :mailgun` | delivery method and mailbox ingress `mailgun` | (`mail_api`), mailer/mailbox |
| `mail_api` | a dependency of the `mail_*` integrations | nothing (shared helpers) | net/http_client |
| `webhooks` | `Facet::Webhook.verify_stripe` / `verify_github` / `verify_hmac` | nothing (a library) | |
| `sentry` | `Facet.error_reporter :sentry` | telemetry exporter `sentry` | net/http_client, telemetry/report |
| `otel` | `otlp "..."` in config/telemetry.rb, or `Facet.telemetry_exporter :otlp` | telemetry exporter `otlp` | net/http_client, telemetry/report |

Each integration's `README.md` covers its configuration, and so do the
guides: storage in [http-and-files.md](http-and-files.md), Redis and
webhooks in [app-services.md](app-services.md), mail in
[views-and-frontend.md](views-and-frontend.md), Sentry and OpenTelemetry
in [telemetry-and-dashboard.md](telemetry-and-dashboard.md).

What stays core, as Laravel keeps it core: authentication, SMTP, the local
disk, the database job queue, the memory and SQLite caches, broadcasting
(the shared-memory hub and the database cable adapter), the storage
mirror, outgoing webhooks, the TLS client and the crypto (RSA signing
included).

## The registries

| Registry | Base class | Register | Chosen by |
|---|---|---|---|
| Storage services | `Facet::StorageService` (`put`, `get`, `exists?`, `delete`, `url`, `put_url`, `put_headers`, `verifies_sha256?`, `local?`) | `Facet.register_storage_service(name, svc)` | `Facet.storage_service :name` / `FACET_STORAGE_SERVICE` |
| Mail delivery methods | `Facet::DeliveryMethod` (`deliver(msg)`) | `Facet.register_delivery_method(name, m)` | `Facet.mail_delivery :name, **options` / `FACET_MAIL_DELIVERY`; options in `Facet::MAIL_SETTINGS["name.option"]` |
| Cache stores | `Facet::CacheStore` (the `Facet.cache` API) | `Facet.register_cache_store(name, store)` | `Facet.cache_store = :name` |
| Cable adapters | `Facet::CableAdapter` (`configure(options)`, `publish`, `poll`) | `Facet.register_cable_adapter(name, a)` | `Facet.cable_adapter :name, **options` |
| Job queues | `Facet::JobQueue` (`push`, `work_one`, `recover`) | `Facet.register_job_queue(name, q)` | `Facet.job_queue :name` / `FACET_JOBS_ADAPTER` |
| Rate-limit stores | `Facet::RateLimitStore` (`hit(key, window, win)`; -1 means count locally) | `Facet.register_rate_limit_store(name, s)` | `Facet.rate_limit_store :name` |
| Mailbox ingresses | a controller | `Facet.register_mailbox_ingress(name, path, "controller#action")` | `Facet.mailbox_ingress :name` (mounts the route) |
| Telemetry exporters / error reporters | `Facet::TelemetryExporter` (`configure(options)`) | `Facet.register_telemetry_exporter(name, e)` | `Facet.telemetry_exporter :name, **options` / `Facet.error_reporter :name, **options` |

Routes an integration mounts go through `Facet.mount_route(verb, path,
target)`. They are drawn after the app's own routes.

Zero cost when unused:

* The cache store registry (`support/cache_stores.rb`) is compiled only
  into apps whose code says `cache_store`. Otherwise `Facet.cache` stays
  the memory store, with no dispatch at all.
* The cable adapter registry is compiled only into apps that call
  `Facet.cable_adapter`.
* The job-queue and rate-limit checks cost one empty-string test per job
  and per rule.
* The storage and mail registries replace the `case` arms they had before.

## Writing one

```
lib/facet/integrations/acme_storage/
  integration.facet
  README.md
  acme.rb
  test/acme_feature_test.rb
```

```
# integration.facet: one directive per line
name acme_storage
summary ACME object storage
use /Facet\.storage_service\b[^\n]*:acme\b/      # compiled in when the app's code matches (any `use`)
database yes                                     # only in apps with a database (default yes)
needs net/http_client                            # core libraries (lib/facet/<path>.rb), loaded first
needs storage/storage
depends other_integration when /Facet\.foo/      # another integration, loaded first (optionally when ...)
file acme.rb                                     # this directory's files, in order
file extra.rb when /Facet\.acme_extra\b/         # ... only when the app's code matches
```

```ruby
# acme.rb
module Facet
  class AcmeService < StorageService
    def put(key, bytes, content_type)
      # ... HTTP.put(...) through Facet::HTTP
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

  Facet.register_storage_service("acme", AcmeService.new)
end
```

* The app's code is matched without its comment lines:
  `app/**/*.rb` and `config/*.rb`, `config/telemetry.rb` included.
* Integration files are loaded after the core's services and telemetry,
  and before `config/app.rb`, so the configuration call finds the
  registration.
* Integrations are searched in `FACET_INTEGRATIONS_PATH` (colon-separated)
  first, then `lib/facet/integrations`, then `gems/facet-*`. The first one
  found under a name wins, so an app can override a shipped integration.
* An integration's `test/` directory is its own: CRuby fakes and fixture
  apps. `test/framework_rules_feature_test.rb` does not apply the library
  rules there. `test/run_all.sh` runs every
  `lib/facet/integrations/*/test/*_feature_test.rb`. Unit tests in
  `test/unit/` there run in the framework's unit program
  (`test/unit_framework_test.rb`'s `UNIT_FILES` lists the files they
  test).

Calls to outside services block the calling worker, in every integration.
Each one says so, and the ones on a request's path (the storage
services, the Redis cache, the Redis rate limiter) are there only because
the app asked for them. Call slow services from jobs.
