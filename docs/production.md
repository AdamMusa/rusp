# Running Rusp in production: audit

This page checks Rusp against what teams running Rails, Phoenix or Go
services in production expect. For each area it lists what Rusp has,
what is missing, how much that matters, and what this round changed. It
was written from the code (`lib/rusp`, `cli/`) and the deploy docs
([deploy.md](deploy.md), [settings.md](settings.md),
[fault-tolerance.md](fault-tolerance.md),
[telemetry-and-dashboard.md](telemetry-and-dashboard.md)).

Severity:

* **Critical**: a common production setup cannot run, or one fault takes
  the site down.
* **High**: an operator will hit it in the first weeks, and the fix is a
  workaround outside Rusp.
* **Medium**: expected by mature teams; workarounds are routine.
* **Low**: nice to have.

Security is audited separately in [security.md](security.md), including
its ranked "What remains" list. This page only links to it.

## Top gaps

| # | Gap | Severity | State |
|---|---|---|---|
| 1 | No TLS to PostgreSQL or MySQL: `sslmode=require` was refused, and managed databases (RDS with `rds.force_ssl`, Azure, Neon, Supabase, Heroku) require TLS | Critical for managed databases | **fixed**: PostgreSQL `sslmode` (04da2a8), MySQL `ssl_mode` (fecbb8b) |
| 2 | Migrations had no cross-server lock and no lock timeout: a fleet booting together migrated in parallel, and an `ALTER TABLE` stuck behind a long transaction blocked its table | High | **fixed** (1bd0873) |
| 3 | SIGTERM closed the listener at once: behind a load balancer or in Kubernetes, requests in the seconds before the health check noticed were refused | High | **fixed**: `RUSP_DRAIN_DELAY_MS` (ad2a9b3) |
| 4 | A server setting that did not parse read as 0 (`RUSP_WORKERS=four` meant no supervisor) | High | **fixed** (2cc4111) |
| 5 | HTTP/1.1 requests without `Host` were accepted (RFC 9112 requires 400); two `Host` fields were accepted | High (raised by the security audit) | **fixed** (8d9db24) |
| 6 | The JSON request log built a Hash, formatted it with `JSON.generate` and made one `write` per request | High (cost) | **fixed**: formatted in C, written ten times a second, in builds that ask for JSON logs (`config.log_format = :json`) |
| 7 | No `CREATE INDEX CONCURRENTLY`, and `disable_ddl_transaction!` was a no-op | High for large PostgreSQL tables | **fixed**: `disable_ddl_transaction!`, `algorithm: :concurrently` (PostgreSQL), `algorithm:`/`lock:` (MySQL) |
| 8 | No TLS termination in the binary: a single binary facing clients needed a proxy, and that hop was Rusp's largest cost in the production benchmark | High (cost) | **fixed**: `RUSP_TLS_CERT` with the system's OpenSSL (3cfd1be) |
| 9 | `SECRET_KEY_BASE` missing in production logged a warning and used a random secret per boot instead of refusing to start | High | **fixed**: refuses, exit 78; `SECRET_KEY_BASE_DUMMY=1` for CI |
| 10 | Outbound `Rusp::HTTP` had no retries; it still has no total deadline or circuit breaker, and it blocks the event loop when called from a request | Medium | retries **fixed** (606416a); the rest open |
| 11 | No production readiness command (`bin/<app> doctor --production`: secret, hosts, TLS settings, database reachable, migrations, writable paths) | Medium | open |
| 12 | Unknown `RUSP_*` names (typos) are ignored silently | Medium | open |

## Deploys

| Item | What Rusp has | Missing | Severity |
|---|---|---|---|
| Zero-downtime restarts | SIGHUP: `--check` of the new binary, re-exec in place (same PID, inherited listening socket), new workers before old ones drain; tested under load in `test/ops_feature_test.rb` ([deploy.md](deploy.md#zero-downtime-deploys-sighup)) | none | - |
| Graceful drain | SIGTERM: stop accepting, close idle keep-alive connections, finish in-flight work within `RUSP_SHUTDOWN_GRACE_MS`, tell WebSocket clients to reconnect; the supervision tree stops in reverse order | Before this round, no delay before the listener closed | **fixed**: `RUSP_DRAIN_DELAY_MS` keeps serving with `/up` at 503 `DRAINING` and `Connection: close` on responses |
| Health and readiness | `GET /up` (200; 503 while a supervision group is failed), `health_probe :database` and custom probes next to the route, JSON details | Liveness and readiness share one endpoint. That is enough: readiness fails while draining or failed, and liveness tolerates three misses | Low |
| Dockerfile | Two-stage (Spinel + build, then `debian:bookworm-slim`), unprivileged user, `/data` volume, `HEALTHCHECK` on `/up` | It installs `libssl3`, which the binary does not link. `STOPSIGNAL` is left at the default (SIGTERM, correct) | Low |
| systemd | A documented unit with `ExecReload` (HUP), `KillMode=mixed`, hardening, `LimitNOFILE` | none | - |
| Kamal / other | Kamal is treated as a dev tool in the Gemfile. A Rusp app runs under kamal-proxy like any container (it checks `/up`) | No `config/deploy.yml` template or doc section | Low |
| Kubernetes | Documented this round ([deploy.md](deploy.md#load-balancers-and-kubernetes)): probes, drain delay, grace period | none | - |
| Migration safety | Migrations at boot run once before the workers fork; a failure stops the boot | Before this round: no lock across servers, no lock timeout, no online index builds. Still missing: checks that refuse dangerous operations (a type change that rewrites a table, a column removed while code still uses it) | lock, timeout and online indexes **fixed**; refusals Medium |
| Rollbacks | `bin/<app> db:rollback`, `rusp upgrade` back to a version, previous binary plus SIGHUP | none | - |

## Configuration and secrets

| Item | What Rusp has | Missing | Severity |
|---|---|---|---|
| Per-environment config | `config/environments/<env>.rb` compiled in; environment variables override them; `bin/<app> config` shows each value and its source | none | - |
| Credentials | `config/credentials.yml.enc` + `RUSP_MASTER_KEY` | Rails-format credentials are another agent's work | handed off |
| 12-factor | Everything is an environment variable; `DATABASE_URL`; logs to stderr | none | - |
| Validation at boot | Boot errors for routes, callbacks and migrations; `database.yml` checked by `rusp check` | Before this round, unparseable numbers read as 0. Still missing: unknown `RUSP_*` names are not reported, and production does not refuse to boot without `SECRET_KEY_BASE` | numbers **fixed**; names Medium; secret handed off |

## TLS and HTTP

| Item | What Rusp has | Missing | Severity |
|---|---|---|---|
| TLS termination | This round: in the binary with `RUSP_TLS_CERT`/`RUSP_TLS_KEY` (the system's OpenSSL, loaded at start; [deploy.md](deploy.md#tls-in-the-binary)), or Caddy in front ([deploy.md](deploy.md#tls-with-caddy)) | ACME inside the binary (certbot plus a reload hook does it) | Low |
| HTTP/1.1 conformance | Strict head parser (smuggling, obs-fold, bare CR/LF, field limits), pipelining, chunked bodies, 100-field and 32 KB limits; Host now required ([security.md](security.md)) | none known | - |
| Keep-alive limits | Idle timeout (`RUSP_KEEPALIVE_TIMEOUT_MS`), header timeouts (per read and total), write timeout, connection cap per loop | No requests-per-connection cap. A proxy in front recycles its connections itself | Low |
| HTTP/2 | None | Leave it to the proxy (decision below) | Low |
| Compression | Static assets are gzipped at build and served with a strong ETag per encoding; cached pages keep a gzip copy | Dynamic responses are not compressed. The proxy does it (`encode zstd gzip`) | Low |
| Static caching | Fingerprinted assets `immutable`; others an hour; `public_file_server.headers` | none | - |
| Behind a proxy | `RUSP_TRUST_PROXY`, `RUSP_PROXY_HOPS` (X-Forwarded-For hops), `X-Forwarded-Proto` for `request.ssl?` | none | - |
| Host authorization | `config.hosts` / `RUSP_HOSTS` (403), subdomain wildcards | none | - |

**In-binary TLS: decision.** Rails (Puma's SSL is rarely used), Phoenix
and Go teams alike usually terminate TLS at a load balancer or proxy that
also does ACME, HTTP/2 and 3, and compression, and Rusp still documents
that. But a single binary on a single host should not need a second
server, and the production benchmark showed the proxy hop to be Rusp's
largest cost against servers that terminate TLS themselves. So the
binary terminates TLS too. The choice was between a hand-written TLS 1.3
server (Rusp's client already has the AES-GCM, X25519 and P-256 pieces)
and the system's OpenSSL. Rusp loads OpenSSL with `dlopen`, only when
the server starts with a certificate. A server is a larger and more
exposed state machine than a client, and the system's library is the one
that gets security patches and hardware-accelerated AES. The binary
links nothing, and a build without `RUSP_TLS=1` carries none of it.
The TLS code lives in its own file, which redefines the event loop's socket calls only when it is compiled in, so a build without it is unchanged byte for byte. A server started without `RUSP_TLS_CERT` never loads OpenSSL, so release
binaries need nothing outside the base system. With it set and no
libssl/libcrypto (3.x or 1.1.1) to load, the boot stops with exit status
78 (EX_CONFIG) and a message naming the libraries tried and the package
for the system (`libssl3` on Debian, Ubuntu and Alpine, `openssl-libs` on
Fedora and RHEL, `brew install openssl@3` on macOS), never a raw `dlopen`
error. The documented systemd unit has `RestartPreventExitStatus=78`, so
the failure happens once instead of in a crash loop, and a SIGHUP reload
whose new process cannot load it keeps the old one serving
(`test/tls_server_feature_test.rb` covers this).

**HTTP/2: decision.** Its gains (multiplexing, header compression) show
over high-latency client links with many requests per page. Between a
proxy and the app, on loopback or inside a data centre, HTTP/1.1
keep-alive connections carry the same traffic, and nginx, Caddy and
cloud load balancers speak HTTP/1.1 upstream by default. Rusp leaves
HTTP/2 and HTTP/3 to the proxy.

## Observability

| Item | What Rusp has | Missing | Severity |
|---|---|---|---|
| Structured logs | `RUSP_LOG_FORMAT=json`: time, level, pid, msg; request lines with request id, method, path, status, duration_ms, filtered query, user agent | The request line costs a Hash, `JSON.generate` and a `write(2)` per request (see the benchmark); `duration_ms` is whole milliseconds | High (cost) |
| Request logs (text) | `RUSP_LOG=1`: Started, Processing, filtered Parameters, Redirected to, Completed with view, database and GC times, one write per request, each line with the request id; SQL and template lines at the debug level ([tooling.md](tooling.md#request-logs)); Rails' instrumentation events for gems that subscribe | Source lines name the file and method, not the line (no line table at run time) | Low |
| Request ids | `X-Request-Id` accepted when sane, else generated; echoed; in log lines and traces | none | - |
| Log levels, rotation | `RUSP_LOG_LEVEL`; logs go to stderr (journald, Docker and Kubernetes collect and rotate them) | No log file of its own, so nothing to rotate (by design) | - |
| Metrics | Prometheus text at `/rusp/metrics` (per route, status classes, latency histograms, SQL, jobs, cache, WebSockets, process); OTLP metrics | No StatsD/DogStatsD (OTLP and Prometheus cover the usual collectors) | Low |
| Tracing | W3C `traceparent`, sampled traces, OTLP export from the job runner | none | - |
| Error reporting | Sentry-compatible envelope endpoint (Sentry, GlitchTip, Bugsink) | Apps without a database (no job runner) report nothing | Low |
| Dashboard | `/rusp/dashboard` | Another agent is building `/dashboard` | handed off |
| Slow queries | SQL fingerprints and time in telemetry; slow requests always traced (`RUSP_TELEMETRY_SLOW_MS`) | No slow-SQL log line with a threshold of its own | Medium |

## Reliability

| Item | What Rusp has | Missing | Severity |
|---|---|---|---|
| Request timeout | A stuck event loop is killed after `RUSP_WORKER_STALL_MS` (10 s) and its worker replaced | No per-request deadline that cancels one request alone | Medium |
| DB timeouts | `connect_timeout` (5 s), `read_timeout` (30 s); PostgreSQL `statement_timeout` and any other server setting pass through from `database.yml` keys | none | - |
| Outbound HTTP | `timeout:` per connect and per wait, SSRF guard; this round `retries:` (idempotent requests; timeouts, broken connections, 429/502/503/504; backoff with jitter, Retry-After) | Total deadline, circuit breaker; blocking in a request worker | Medium |
| Backpressure | Paused reads while output is backed up, WebSocket backlog limit, connection caps, elastic workers | none | - |
| Memory limits | `RUSP_WORKER_MAX_MB` (drain and replace), idle recycling | none | - |
| Crash loops | Restart intensity per supervision group, cool-down, `/up` 503 while failed | none | - |
| Pool sizing | `RUSP_DB_POOL`, workers per core for server databases | none | - |
| Replicas / failover | `connects_to` with replica roles, shards | No automatic failover or replica lag checks; DNS failover works through reconnects | Medium |
| SQLite in production | WAL, `synchronous=NORMAL`, busy timeout 5 s, checkpointer in the master, write queue / group commit | Backups are a `sqlite3 .backup` or Litestream recipe, not built in | Medium |
| PostgreSQL / MySQL reconnects | A dropped connection is replaced between requests; idle connections are checked; tested across server restarts | none | - |
| TLS to the database | This round: PostgreSQL `sslmode` and MySQL `ssl_mode` (prefer/require/verify-ca/verify-full), CA bundles, Rusp's own TLS client ([data-layer.md](data-layer.md)) | TLS connections run queries directly (no pipelining of parked requests' reads) | **fixed**; the pipelining Medium |

## Background jobs

| Item | What Rusp has | Missing | Severity |
|---|---|---|---|
| Durability | Rows in the database (or Redis); a dead runner's jobs return to the queue | none | - |
| Retries | `retry_on`, exponential/polynomial/fixed waits, `discard_on` | No jitter in the backoff | Low |
| Idempotency | `unique_for` (same arguments) | none | - |
| Concurrency limits | Queues per runner (`RUSP_QUEUES`) | No per-class concurrency limit | Medium |
| Scheduled / recurring | `set(wait:)`, `config/schedule.rb` | none | - |
| Dead letters | `dead` state, retry/discard from the job monitor | none | - |
| Hung jobs | The runner is supervised | No per-job timeout | Medium |

## Caching

Memory (per worker, LRU), SQLite (shared by workers) and Redis stores;
`race_condition_ttl`; `cache_page`; ETags and `fresh_when`
([caching.md](caching.md)). Nothing missing for production. Invalidation
is key-based, as in Rails.

## Security defaults

See [security.md](security.md) (the security audit of `lib/rusp`, with
its ranked remaining items). From this audit: the missing-Host 400 is
now the default (fixed here). The error budget and bcrypt-off-the-loop
items went to the concurrency agent, and the development dashboard's
exposure went to the modules agent.

## Upgrades

| Item | What Rusp has | Missing | Severity |
|---|---|---|---|
| `rusp upgrade` | Version moves with verified toolchain, CHANGELOG between versions, back is a rollback | none | - |
| Deprecations | none | No deprecation warnings at build | Medium (before 1.0) |
| Stable API for 0.x | none written | A promise (what may change in a 0.x minor, how it is announced) | Medium |

## Operations

| Item | What Rusp has | Missing | Severity |
|---|---|---|---|
| `rusp check` | Toolchain, gems, config files, the build's static checks | No production-environment check of a running deploy (secret, hosts, database reachable, pending migrations, writable paths) | Medium |
| Runbooks | Deploy, reload, maintenance mode, supervision tree ([deploy.md](deploy.md), [fault-tolerance.md](fault-tolerance.md)) | Incident runbooks (crash loop, database down, disk full) | Low |
| Backup / restore | One paragraph (sqlite3 `.backup`, Litestream) | A restore procedure and PostgreSQL/MySQL pointers | Medium |
| Performance tuning | [performance-defaults.md](performance-defaults.md) and the performance pages | none | - |

## Performance in production conditions

`bench/prod_run.rb` in the benchmark checkout (spec: `bench/prod/SPEC.md`)
runs the room page, its JSON, a write and the health check in a fixed mix
over TLS, with JSON access logs, request ids and Prometheus metrics
scraped every second, against PostgreSQL. It compares Rusp with Rust
(axum + sqlx + rustls), Go (net/http + pgx + crypto/tls), Bun (Bun.serve +
Bun.sql), Phoenix (Bandit + Ecto) and hand-written C (OpenSSL + libpq),
each set up the way its community runs it.

### Preliminary results (2026-12-27)

Apple M2, 8 cores. Other agents' builds were still running: the load
average was 25 to 85 during the cells. These are not the quiet-window
numbers. Each value is the better of two interleaved 10 s rounds. Every
server had 24 PostgreSQL connections, and none had any errors.

| Server | req/s | p50 | p99 | µs CPU/req (server) | k instructions/req | DB µs/req |
|---|--:|--:|--:|--:|--:|--:|
| C (kqueue + libpq + OpenSSL, hand-written) | 19,751 | 1.38 ms | 63.7 ms | 75.3 | 418 | 89.6 |
| **Rusp, TLS in the binary** (this round) | 16,455 | 0.83 ms | 176.7 ms | 117.6 | 597 | 92.7 |
| Go (net/http + pgx + crypto/tls) | 12,905 | 3.92 ms | 41.1 ms | 159.0 | 835 | 101.4 |
| Rust (axum + sqlx + rustls) | 10,081 | 6.23 ms | 25.9 ms | 187.4 | 809 | 140.1 |
| Rusp + Caddy (TLS at the proxy) | 10,448 | 3.69 ms | 107.2 ms | 295.4 (Caddy 157.9) | 1,304 | 103.3 |
| Bun (Bun.serve + Bun.sql, 1 process) | 2,925 | 16.69 ms | 98.5 ms | 204.0 | 1,071 | 138.0 |
| Phoenix (Bandit + Ecto) | 2,390 | 20.18 ms | 195.4 ms | 614.5 | 2,976 | 205.9 |

What each Rusp production feature costs, without TLS (same binary and
mix):

| Rusp, no TLS | req/s | p99 | µs CPU/req | k instructions/req |
|---|--:|--:|--:|--:|
| no logs, no metrics | 20,839 | 91.2 ms | 100.7 | 501 |
| JSON request logs only (C formatter) | 17,813 | 99.8 ms | 98.0 | 507 |
| Prometheus metrics only (telemetry on, scraped every second) | 15,802 | 126.4 ms | 113.0 | 535 |
| JSON logs and metrics | 20,526 | 113.8 ms | 105.7 | 521 |

Reading them:

* **TLS.** In the binary, TLS costs Rusp about 76k instructions per
  request (597k against 521k): 10 to 15% of CPU. Behind Caddy, the proxy
  costs 158 µs a request, more than Rusp's own 117, and the extra hop
  caps throughput at about 10k req/s. Before the elastic fix (a77c423),
  every TLS connection stayed on the worker that accepted it, and those
  workers shared a single database connection: 1,512 req/s in the first
  round.
* **JSON request logs** cost about 6k instructions a request, with lines
  written ten times a second.
* **Request logs in text** (`RUSP_LOG=1`, Rails' shape: Started,
  Processing, Parameters, Completed with view, database and GC times).
  Off, which is production's default, each instrumentation point is one
  global read. Measured on 2026-12-28 with one worker, instructions
  counted per process over interleaved rounds (the machine was loaded,
  at a load average of 100 to 190): hello 51.5k instructions a request
  before and after (five rounds each, 50.3-52.4k against 50.4-52.4k), the
  CRUD API's `GET /articles/5` 122.6k against 124.0k and `GET
  /articles?page=3` 292.4k against 285.5k, the room page 401.2k against
  401.8k (three rounds each): within the rounds' spread. On, hello costs
  119.1k instructions a request against 124.3k for the one line per
  request it replaced: the three lines go out in one write, and the
  timestamps are formatted once a second.
* **Metrics** were the most expensive feature. A controlled measurement
  (one worker, three rounds, instructions counted per process) put them
  at about 15k instructions a request; the 34k of the table above was
  noise. Nearly all of it was telemetry fingerprinting each SQL
  statement of every request, sampled or not: a normalization pass and a
  hash of its text, a byte at a time. A per-process cache of statements
  by an 8-byte-a-step hash of their text now skips the fingerprinting.
  Metrics cost about 6k instructions a request (448k against 442k), 1.3%
  of a request. What is left is span bookkeeping: every request is
  traced, so slow and failed ones can always be kept.
* **Against the rivals.** With every production feature on, Rusp serves
  more requests than Go (+27%) and Rust (+63%) and uses less CPU per
  request (118 µs against 159 and 187). Hand-written C still leads:
  19.8k req/s at 75 µs. Rusp's p99 is the weak spot (126 to 177 ms
  against Rust's 26 and Go's 41). Its p50 is the lowest of all.
  Phoenix's logger dropped lines under this load (6,520 of 23,904), its
  default overload protection.

For the quiet-window run, Rusp uses the database settings found to fix
its tail on a database on the same machine: no parking
(`RUSP_DB_PARK=0`) and one worker per core (`RUSP_DB_WORKERS_PER_CORE=1`).
That is the p99 work's change of defaults. The table will then also show
p99.9.

`bench/prod_results_preliminary.md` and
`bench/prod_results_preliminary_rusp.md` in the benchmark checkout hold
the full tables, with the load average before and after each cell.
