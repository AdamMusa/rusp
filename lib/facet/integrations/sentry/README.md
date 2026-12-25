# facet-sentry: error reporting

Errors go to a Sentry-compatible DSN: Sentry, GlitchTip, Bugsink or
self-hosted Sentry.

```ruby
Facet.error_reporter :sentry                 # config/app.rb; SENTRY_DSN at run time
Facet.error_reporter :sentry, dsn: "https://<key>@o0.ingest.sentry.io/42", every: 5
```

```
SENTRY_DSN  SENTRY_ENVIRONMENT (default FACET_ENV)  SENTRY_RELEASE  SENTRY_SERVER_NAME
```

* **What is sent.** The job runner, never a request worker, reads the
  errors that telemetry groups (requests, channels, the event loop, failed
  jobs). Every `every` seconds it posts one envelope per group that
  recurred to `/api/<project>/envelope/`, with `X-Sentry-Auth` (version 7).
* **No secrets.** No cookies, headers, bodies or params are sent. Query
  values that look secret are filtered.
* **Registration.** Registered as the telemetry exporter `sentry`. Turning
  it on turns telemetry on.

Tests: `test/integrations_feature_test.rb` (core) runs a fake Sentry that
checks the auth header, the envelope and that no secrets are sent. Docs:
[docs/telemetry-and-dashboard.md](../../../../docs/telemetry-and-dashboard.md#exporters).
