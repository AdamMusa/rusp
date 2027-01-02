# Telemetry, tracing and the operations dashboard

Rusp has telemetry (events, handlers, metric definitions in
`config/initializers/telemetry.rb`), request tracing with W3C `traceparent`, an
operations dashboard at `/rusp/dashboard`, and a
job monitor, all built in: no package, no agent, no
external service, no CDN.

Everything shown is **for the whole server**: every worker process, the
job runner and the master write their own slot of one shared-memory
region (mapped before the supervisor forks), and whichever worker serves
the dashboard reads and merges all of them.

- [Turning it on](#turning-it-on)
- [Events and handlers](#events-and-handlers)
- [Metrics (`config/initializers/telemetry.rb`)](#metrics-configinitializerstelemetryrb)
- [Tracing](#tracing)
- [Time per gem](#time-per-gem)
- [The dashboard](#the-dashboard)
- [Jobs](#jobs)
- [Exporters: Prometheus, console, OpenTelemetry, Sentry](#exporters)
- [Security](#security)
- [Overhead](#overhead)
- [How it works](#how-it-works)
- [Limits](#limits)

## Turning it on

An app made by `rusp new` mounts the dashboard in `config/routes.rb`
(`mount Rusp::Dashboard => "/dashboard"`): it is compiled into every
build, development and release, and shown only to signed-in admins
unless the app gives it another rule ([modules.md](modules.md#access-to-the-dashboard-and-the-job-monitor)).
Deleting the line leaves it out. The table below is for apps without the
mount line.

| Where | Telemetry | Dashboard |
|---|---|---|
| `rusp server` (development build, `RUSP_ENV=development`) | on | on, no login for clients on this machine (others: as in production; `RUSP_DEV_NETWORKS`) |
| release build (`rusp build`), no configuration | off | not compiled in |
| `enabled true` in `config/initializers/telemetry.rb` | on | as below |
| `dashboard true` in `config/initializers/telemetry.rb` | on when the dashboard is | compiled in; in production shown only to who `Rusp.dashboard` (or basic-auth credentials) allows, otherwise 404 (an app that mounts it: `authenticate ... do mount Rusp::Dashboard ... end` in its routes, docs/modules.md) |
| `RUSP_TELEMETRY=1` / `RUSP_TELEMETRY=0` | forces on / off at run time | - |

`config/initializers/telemetry.rb` (below) is written by the app when it has settings
(`rusp new` writes none: its app mounts the dashboard in
`config/routes.rb`, docs/modules.md). `rusp doctor` reports what
is on.

## Events and handlers

```ruby
# config/application.rb (or anywhere that runs at boot)
Rusp::Telemetry.attach("rusp.request.stop") do |measurements, meta|
  Rusp.log("slow: #{meta["route"]}") if measurements["duration"] > 250
end

# anywhere
Rusp::Telemetry.emit("orders.placed", { "total" => 12.5 }, { "plan" => "pro" })
Rusp::Telemetry.span("charge card") { gateway.charge(order) }   # a span in the current trace
Rusp::Telemetry.traceparent    # "00-<trace id>-<span id>-01" for an outgoing call ("" outside a trace)
Rusp::Telemetry.request_id     # the current request id (X-Request-Id or the trace id)
```

Measurements are Floats (durations in milliseconds), metadata Strings.
A handler that raises is logged and never breaks the request. Handlers run
in the process where the event happened. When no handler and no metric is
attached to an event, the framework does not even build its Hashes.

Framework events (ids are fixed, `lib/rusp/telemetry/events.rb`):

| Event | Measurements | Metadata |
|---|---|---|
| `rusp.request.start` | - | method, path |
| `rusp.request.stop` | duration | method, path, route (`GET /posts/:id`), controller, action, status, status_class |
| `rusp.request.exception` | - | kind (class), reason (filtered message), context |
| `rusp.db.query` | duration, rows | sql, operation (`SELECT`, ...) |
| `rusp.job.enqueue` | - | job, queue |
| `rusp.job.start` | attempt | job, queue |
| `rusp.job.stop` | duration, attempt | job, queue, result (`ok`, `retry`, `failed`, `discarded`) |
| `rusp.job.exception` | attempt | job, queue, kind, reason |
| `rusp.job.retry` | attempt, wait (s) | job, queue |
| `rusp.cable.connect` / `rusp.cable.disconnect` | - | channel (the socket's path on connect) |
| `rusp.cable.subscribe` | - | channel |
| `rusp.cable.message` | duration | channel, action |
| `rusp.cable.broadcast` | - | stream |
| `rusp.mailer.deliver` | duration | subject |
| `rusp.cache.hit` / `rusp.cache.miss` | - | key |
| `rusp.render` | duration | template |
| `rusp.supervisor.exit` | uptime (ms), restarts | child, group, reason, action (`restart`, `held`, `exited`); emitted in the master |
| `rusp.supervisor.group_failed` | restarts, within (s), cooldown (s) | group, reason; emitted in the master |
| `rusp.supervisor.group_retry` | held | group, reason; emitted in the master |

App events are declared in `config/initializers/telemetry.rb` (`event "orders.placed"`)
or created by the first `attach` that names them.

## Metrics (`config/initializers/telemetry.rb`)

```ruby
Rusp.telemetry do
  enabled true                 # default: development only
  sample_rate 0.1              # share of traces kept (errors and slow ones always are)
  slow_ms 500                  # "slow" request threshold
  dashboard true               # compile the dashboard into release builds
  prometheus true              # GET /rusp/metrics
  console every: 10            # summary line on stderr (worker 0)
  otlp "http://127.0.0.1:4318", service: "shop", every: 10
  gems true                    # time per gem (default: when telemetry is compiled in)

  event "orders.placed"
  counter      "orders.count",   event: "orders.placed", tags: [:plan]
  sum          "orders.revenue", event: "orders.placed", measurement: :total, unit: "usd"
  last_value   "orders.last",    event: "orders.placed", measurement: :total
  summary      "orders.items",   event: "orders.placed", measurement: :items, tags: [:plan]
  distribution "http.latency",   event: "rusp.request.stop", measurement: :duration, unit: "ms", tags: [:route]
end
```

`rusp build` reads these lines (it does not run the file: Spinel has no
`eval`) and writes `tmp/rusp/telemetry.rb`: the settings, the event and metric
tables, and one generated `case` per event that updates its metrics, for
example

```ruby
def self.rusp_metric_dispatch(id, m, meta)
  case id
  when 1
    Telemetry.record_sample(5, "route=" + Telemetry.tag_value(meta, "route"), Telemetry.measurement(m, "duration"))
  when 32
    Telemetry.record_sample(0, "plan=" + Telemetry.tag_value(meta, "plan"), 1.0)
  ...
```

A line it cannot read, an unknown event or a bad tag fails the build with
`config/initializers/telemetry.rb:LINE: ...`.

Kinds: `counter` (count of events), `sum`, `last_value` (newest across all
processes), `summary` (count, sum, min, max, p50/p95/p99) and
`distribution` (the same, exported as a histogram). Every series keeps a
log-scale histogram with buckets √2 wide (96 buckets from 0.001 to ~2·10¹¹
in the metric's unit); percentiles are interpolated inside the bucket and
clamped to the observed min and max, so they are within one bucket (±19%)
of the exact value and usually much closer (for 1..100: p50 50.4, p95
95.3, p99 99.1). Tags: up to 4 per metric, values cut at 48 characters,
at most 256 series per process; past that, new series are dropped.

## Tracing

Every request, job and WebSocket message is traced; whether its trace is
*kept* is decided per trace:

* kept if a `sample_rate` coin says so (default 10%);
* always kept if it failed (5xx, an exception, a failed job) or took longer
  than `slow_ms`.

Every request is counted in the metrics whether or not its trace is kept.
(An incoming `traceparent`'s sampled flag does not force keeping: reading
it would mean handing every request's headers to C, see
[Overhead](#overhead).)

Spans: the request (root), the controller action, every SQL statement
(fingerprinted: literals and bound values become `?`), template renders,
cache fetches (hit or miss, with the key), mail deliveries, custom
`Telemetry.span` blocks; for jobs the `perform` and its SQL; for cable
messages the channel action. At most 32 spans per trace are recorded (more
are counted as dropped).

**W3C trace context.** An incoming `traceparent: 00-<trace id>-<span
id>-<flags>` is honoured: the trace takes its id and records the caller's
span as parent (read when the trace is kept, when a log line is written or
when the request id or `traceparent` is asked for); `Rusp::Telemetry.traceparent` gives the header to send
downstream. **Request ids:** the client's `X-Request-Id` (letters, digits,
`_ - . :`, up to 60 characters) or else the trace id; every log line
written while a request is being served carries it (`[id]` in text logs,
`"request_id"` in JSON logs), and so does `X-Request-Id` in responses when
request logging is on.

Each process keeps its newest 48 sampled traces and 32 error/slow ones.

## Time per gem

An app with gems (a Gemfile, [tooling.md](tooling.md#gems)) can see how
much of each request is spent in each gem's code, so a slowdown can be
traced to a gem:

* a span `gem NAME` in the request's trace (the Traces page's waterfall),
  for the outermost call into the gem (its calls into itself are not
  counted again);
* the summary metric `rusp.gem.duration` (milliseconds, tags `gem` and
  `route`): count, sum, p50/p95/p99 and max per gem and route on the
  dashboard's Metrics page (the app metrics table), and in
  `GET /rusp/metrics`:

  ```
  # TYPE rusp_gem_duration summary
  rusp_gem_duration{gem="rainbow",route="GET /posts/:id",quantile="0.5"} 0.012
  rusp_gem_duration_sum{gem="rainbow",route="GET /posts/:id"} 0.84
  rusp_gem_duration_count{gem="rainbow",route="GET /posts/:id"} 61
  ```

  (outside a request, in a job or a cable message, `route` is `-`).

Integrations count too: time in an integration's own classes is
reported as `gem="rusp_NAME"` (`rusp_s3`, `rusp_redis`, a first-party
gem's name), its reopenings of core classes and of `Rusp` left out.

How: `rusp build` generates `tmp/rusp/gem_telemetry.rb`. For every class
of a gem or integration that the manifest loads, a module of wrappers is prepended on
it, one per public method (instance methods of the gem's classes,
singleton methods of its classes and modules), each with the method's own
parameters and a bare `super`:

```ruby
module RuspGemTm8
  def red
    rusp_gem_t__ = Rusp::GemTelemetry.enter(2)
    begin
      super
    ensure
      Rusp::GemTelemetry.leave(2, rusp_gem_t__)
    end
  end
end
Rainbow::Presenter.prepend(RuspGemTm8)
```

Plain Ruby, generated at build time: nothing is looked up or defined at
run time (`lib/rusp/telemetry/gems.rb` has the two counters). Off, a
wrapper is one global read; on, the outermost call costs two clock reads,
a span and one metric observation (`rusp_tm_metric`, as for the app's
metrics). Not wrapped: instance methods of modules (mixins), methods Ruby
calls by itself (`to_s`, `==`, `each`, `initialize`, `new`, ...),
operators, setters, `module_function`s, and methods whose signature the
generator cannot copy safely (a default naming a constant, `...`, several
lines); time in those counts for the wrapped method that called them.

When: in builds with telemetry compiled in (development builds; `enabled
true`, `dashboard true` or `prometheus true`). `gems true` / `gems false`
in `config/initializers/telemetry.rb` (or `RUSP_GEM_TELEMETRY=1` / `0`) decides
explicitly. A release build without telemetry, or an app without gems or integrations,
has no wrappers: zero cost.

## The dashboard

`/dashboard` in an app that mounts it (`mount Rusp::Dashboard =>
"/dashboard"`, docs/modules.md: who may see it is said in the routes);
`/rusp/dashboard` in an older app (development, or configured access in
production, below).
Another path: `Rusp.dashboard path: "/dashboard"` in `config/app.rb` (in the
first `Rusp.dashboard` call), or `RUSP_DASHBOARD_PATH=/dashboard` at run time;
the pages, their links and the live socket (`<path>/cable`) move with it.
Pages, each updated once a second while open:

| Page | Shows |
|---|---|
| Home | Rusp and Spinel versions, uptime, environment, OS and load, binary size, the server's memory, every process (pid, state, uptime, RSS, private memory, CPU time and %, requests, 5xx, sockets, restarts, heartbeat), throughput and latency charts |
| Metrics | windows 5 min / 15 min / 1 h (1 s points) and 24 h (1 min points): requests/s, p50/p95/p99 latency, 4xx/5xx per second, SQL/s; per-route table sortable by count, errors, time, p50/p95/p99, max; the app's metrics |
| Requests | slow requests, failed requests, the most recent kept requests, each linked to its trace |
| Traces | filter by route/path/name, status (errors, 2xx..5xx), kind (request, job, cable), minimum duration; detail = waterfall with nested spans |
| Database | statement count and time, statements/s, fingerprints sortable by count/total/max/rows, SQLite file and WAL size, page size, page and free-page counts, journal mode, tables with row counts, migrations (up / pending) |
| WebSockets | open connections and subscriptions per worker, connects, messages, broadcasts, messages/s, streams with subscriber and broadcast counts |
| Cache | hits, misses, ratio, per-second chart, store |
| Logs | newest lines of every process, level and text filter, with request ids |
| Errors | exceptions grouped by class and first backtrace frame, with count, first/last seen, backtrace, link to the last failing trace |
| Jobs | see below |
| OS data | CPUs, load, memory total and available, swap, the disk the app runs from, and per process its memory (RSS and private), CPU time and open sockets (HTTP keep-alive connections, WebSockets, the listener) |
| Supervision | the supervision tree, nested groups indented: groups (strategy, restart intensity, running or failed, with the reason and the retry countdown) and every child (kind, state, pid, uptime, restarts, restart policy, shutdown timeout, heartbeat, last exit), dynamic children by id; the boot steps with their timing; replacements (crashes, stall kills, heartbeat restarts, error-budget and memory-cap retirements) with reason, time and the exit-to-accepting latency; the unique-task keys running now (runner, time, waiters); docs/fault-tolerance.md |

Pages are server-rendered (charts are inline SVG) and kept current by a
`Rusp::Live` view on the dashboard's own cable endpoint
(`/rusp/dashboard/cable`, or `<path>/cable` when mounted), pushed by the
server: while a page is open, the worker that holds its socket reads the
telemetry again once a second and sends the blocks of the page that
changed (a row, a card, a chart), nothing when nothing did; the browser
sends nothing. The assets are `lib/rusp/assets/tools.css` (the stylesheet
every tool shares), `dashboard.js` and `rusp.js`, embedded in the binary.
While the socket is refused or down (an `ApplicationConnection#connect`
that rejects anonymous sockets refuses it, for example) `dashboard.js`
fetches the page fragment every 2 seconds instead. The dashboard's own requests, scrapes and refreshes are
left out of the numbers it shows.

**Memory.** A process's RSS counts every page it has in memory, also the
pages it shares with the other processes: the workers are forked from the
master and share its pages until they write them, and every process maps
the same binary. Added up, the RSS counts those shared pages once per
process. So each process also shows its **private** memory, the resident
pages it alone holds (macOS: the private and copied pages of its regions,
as top(1)'s RPRVT; Linux: `Private_Clean` + `Private_Dirty` of
`/proc/<pid>/smaps_rollup`), sampled every 5 seconds; and the server's
memory (Home, OS data) is the sum of the private memory plus the largest
shared part of any one process, the shared pages counted once. Under
`rusp server` the master is the interpreter that loaded the app and the
worker its fork: most of the worker's RSS is the master's pages. The
Prometheus endpoint has `rusp_process_private_memory_bytes` beside
`rusp_process_resident_memory_bytes`.

## Jobs

* Runner: pid, heartbeat, jobs done and failed (all time), enqueued.
* Jobs/s chart (done, failed), and per queue: ready, scheduled, running,
  failed, done in the last hour, a per-minute throughput sparkline, paused
  or running, and actions.
* Jobs by state: ready, scheduled, running, failed, done (the newest 1,000
  finished jobs are kept while telemetry is on), filterable by queue.
* Job detail: class, queue, priority, attempts, arguments (secret-looking
  keys filtered), enqueue / run-at / start / failure / finish times, wait
  and run time, error and backtrace.
* Actions (POST, CSRF token, confirmation): retry, discard, retry all
  failed (all or one queue), discard all failed, pause / resume a queue (a
  paused queue keeps its jobs; the runner takes none until it is resumed).
* Recurring entries of `config/schedule.rb` with their next run, run count
  and last error.

`GET /rusp/jobs` (JSON: counts, queues, failed jobs, paused queues, the
schedule) and its `POST /rusp/jobs/:id/retry|discard` (JSON bodies only)
are the monitor's API. With the dashboard configured they are mounted with
it and answer only to who may see the dashboard; without it they keep
their old rule (development, or `RUSP_JOBS_DASHBOARD=1`).

The same primitives are in `Rusp::Jobs`: `pause_queue`, `resume_queue`,
`paused_queues`, `retry_all_failed(queue = "")`,
`discard_all_failed(queue = "")`, `list(state, queue, limit)`, `find(id)`,
`queue_stats`, `done_per_minute(queue)`.

## Exporters

**Prometheus** (`prometheus true` or `RUSP_PROMETHEUS=1`): `GET
/rusp/metrics`, text format 0.0.4. Per process: RSS, CPU seconds,
restarts, requests. Per route: `rusp_http_requests_total`,
`rusp_http_request_errors_total{status_class}`,
`rusp_http_request_duration_seconds` (histogram, buckets at powers of two
from 16 µs to 16.8 s). Totals: responses by status class, SQL statements
and time, render time, jobs (enqueued, ok, failed, retries), WebSocket
connections, subscriptions, messages, broadcasts, cache hits and misses,
mails, uptime, versions. App metrics: counter → counter, sum → counter,
last_value → gauge, summary → summary (0.5, 0.95, 0.99), distribution →
histogram (powers-of-two buckets over the observed range). With
`RUSP_METRICS_TOKEN` set, scrapes need `Authorization: Bearer <token>`.

**Console** (`console every: 10`): worker 0 logs one line every 10 s:
`telemetry: 1234.5 req/s, p50<=0.21ms p95<=0.80ms p99<=1.90ms (worst second), 5xx 0, 3.2 SQL/s`.

**OpenTelemetry** (`otlp "http://collector:4318", service: "shop",
every: 10`): OTLP over HTTP with JSON bodies (`/v1/traces`, `/v1/metrics`,
cumulative temporality), sent from the **job runner** (never from a
request worker) every `every` seconds: the traces kept since the last
export (spans with their parents, attributes `http.request.method`,
`url.path`, `http.route`, `http.response.status_code`, `db.query.text`,
`rusp.request_id`) and the metrics above. It uses `rusp/http_client`
(Rusp's own HTTP and TLS client), so only apps that configure `otlp` carry it (it is
the `otel` integration, `lib/rusp/integrations/otel`; `Rusp.telemetry_exporter :otlp,
endpoint: "...", service: "...", every: 10` in `config/application.rb` is the same); the
exporter needs the job runner, so an app with no database exports nothing
(`rusp doctor` says so).

**Sentry** (the `sentry` integration, `lib/rusp/integrations/sentry`:
`Rusp.error_reporter :sentry` in `config/application.rb`, `SENTRY_DSN` at run
time, or `dsn: "..."`; `every: 5` sets how often, default 5 s): the errors
telemetry groups -- everything `Rusp.log_error` sees (requests,
channels, the event loop) and failed jobs -- go to the DSN's envelope
endpoint (`POST /api/<project>/envelope/`, `X-Sentry-Auth: Sentry
sentry_version=7, sentry_client=rusp/<version>, sentry_key=<public
key>`), so Sentry, GlitchTip, Bugsink and self-hosted Sentry all work.
The **job runner** sends, never a request worker: every `every` seconds
it posts one event per error group that occurred since its last send,
with the exception's class, message and backtrace frames (oldest first),
the request's method and URL path (`RUSP_HOST` + the path; query values
that look secret replaced by `[FILTERED]`), `environment`
(`SENTRY_ENVIRONMENT`, else `RUSP_ENV`), `release` (`SENTRY_RELEASE`),
`server_name` (`SENTRY_SERVER_NAME`, else the host name), the trace id
and the number of occurrences since the previous event. No cookies,
headers, bodies or params are sent, and messages and backtraces went
through the secret filter (see Security) when they were recorded. A 429
or 503 makes it wait for `Retry-After` (or a minute); other refusals drop
the event. Turning it on turns telemetry on (unless `enabled false`), since its
errors are what gets reported. Limits: errors are grouped (class + first
backtrace line), so a burst of one error is one event with a count; a
restarted job runner sends each group it still holds once more; an app
without a database has no job runner and reports nothing. Like `otlp`, it
pulls in `rusp/http_client`, so only apps that name it carry it. `test/integrations_feature_test.rb` checks
the auth header and the envelope against a fake Sentry.

The OpenTelemetry and Prometheus exporters are tested in
`test/telemetry_feature_test.rb`: a fake collector parses the
`/v1/traces` and `/v1/metrics` JSON bodies (span parents, attributes,
histogram buckets) and the suite scrapes and parses `/rusp/metrics`.

## Security

* **Off in production unless configured.** A mounted dashboard is closed
  (404) in production until the routes open it (`authenticate :user, ->(u) {
  u.admin? } do ... end` or a `constraints` block around the mount line,
  docs/modules.md). An older app's `/rusp/dashboard`: release builds include
  it only with `dashboard true`; even then it answers 404 unless one of
  these is set (deprecated; `rusp check` says where it moves), and then
  requires it:
  * `Rusp.dashboard authorize: ->(c) { ... }` (or a block): called with
    the dashboard controller (`c.session`, `c.cookies`, `c.request`) on
    every request; false → 403. Several rules must all pass.
  * HTTP basic auth: `Rusp.dashboard username:, password:`, or
    `RUSP_DASHBOARD_USER` / `RUSP_DASHBOARD_PASSWORD`, or `dashboard:
    username:/password:` in the encrypted credentials.
  * `RUSP_DASHBOARD=0` turns it off everywhere, development included.
* Every change (job retry/discard, bulk actions, queue pause/resume) is a
  POST with the session's CSRF token, and the page asks for confirmation.
  The live socket only mounts what a page the user was allowed to open
  signed (HMAC, 12-hour lifetime).
* **Nothing secret is recorded.** No request headers are kept except
  `traceparent` and `X-Request-Id`; no cookies, no `Authorization`, no
  bodies, no params except the query string, in which the values of keys
  that look secret (`password`, `passwd`, `secret`, `token`,
  `authorization`, `api_key`, `apikey`, `cookie`, `session`, `credential`,
  `private_key`, `otp`, as whole words or suffixes: `csrf_token`,
  `password_confirmation`) are replaced by `[FILTERED]`. The same filter
  runs over log lines (the dashboard's and, while telemetry is on, stderr),
  exception messages and backtraces, custom span names, cache keys, job
  arguments shown in the dashboard, and the `query` field of JSON request
  logs. SQL is recorded only as fingerprints. `Rusp::Telemetry.filter_secrets(s)`
  is the filter, for your own logging.

## Overhead

Measured with `bench/telemetry_run.rb` (through `bench/lock.sh`) on
`examples/hello` built by `bin/rusp build examples/hello/app.rb`, 4
workers, the Go load generator on the same machine (Apple M2, 8 cores,
shared with other agents' work), 64 connections, 4 s cells, medians of 5
interleaved rounds. "master" is the same app built from master (commit
71acceb) without any telemetry code. CPU µs per request (all server
processes) is the steadier number on a shared machine; req/s swings with
the machine's load.

Merged code, before the macOS clock change (all variants):

| Variant | Pipelining | Path | req/s | CPU µs/req |
|---|--:|---|--:|--:|
| master (no telemetry code) | 1 | `/` | 100,131 | 14.41 |
| telemetry off | 1 | `/` | 100,345 | 15.34 |
| telemetry on (10% sampled) | 1 | `/` | 97,756 | 15.41 |
| telemetry on (100% sampled) | 1 | `/` | 102,635 | 15.16 |
| master (no telemetry code) | 1 | `/users/42` | 96,723 | 16.65 |
| telemetry off | 1 | `/users/42` | 93,623 | 17.78 |
| telemetry on (10% sampled) | 1 | `/users/42` | 98,750 | 16.91 |
| telemetry on (100% sampled) | 1 | `/users/42` | 99,327 | 17.18 |
| master (no telemetry code) | 16 | `/` | 1,295,620 | 1.75 |
| telemetry off | 16 | `/` | 940,045 | 1.63 |
| telemetry on (10% sampled) | 16 | `/` | 1,249,283 | 1.91 |
| telemetry on (100% sampled) | 16 | `/` | 1,096,102 | 2.09 |
| master (no telemetry code) | 16 | `/users/42` | 872,889 | 2.33 |
| telemetry off | 16 | `/users/42` | 919,032 | 2.50 |
| telemetry on (10% sampled) | 16 | `/users/42` | 902,370 | 2.90 |
| telemetry on (100% sampled) | 16 | `/users/42` | 661,517 | 2.99 |

Final code (monotonic clock from `mach_absolute_time` on macOS), pipelined:

| Variant | Pipelining | Path | req/s | CPU µs/req |
|---|--:|---|--:|--:|
| master (no telemetry code) | 16 | `/` | 1,298,645 | 1.69 |
| telemetry off | 16 | `/` | 1,307,106 | 1.55 |
| telemetry on (10% sampled) | 16 | `/` | 1,049,348 | 1.76 |
| master (no telemetry code) | 16 | `/users/42` | 915,159 | 2.61 |
| telemetry off | 16 | `/users/42` | 878,055 | 2.56 |
| telemetry on (10% sampled) | 16 | `/users/42` | 872,506 | 2.68 |

Reading them plainly:

* **Off:** the hot-path C is the same as master's but for one
  predicted branch per hook; measured off-vs-master differences go both
  ways (−8% to +7%), which is this machine's run-to-run noise, not a
  cost.
* **On, one request in flight per connection:** within that noise
  (≈ ±1 µs on 15–17 µs).
* **On, pipelined (the worst case: ~1.6–2.6 µs of total work per
  request):** about +0.1–0.2 µs per request with the final code, i.e.
  +5–14% over "off" (+3–4% over master's binary). The 3% target is met
  for ordinary (unpipelined) traffic and not for this synthetic
  pipelined case.
* Keeping every trace (100% sampling) costs a further ~0.1–0.2 µs.

In a production app on PostgreSQL (`bench/prod_run.rb`'s mix, one
worker, instructions counted per process), metrics cost about 6k
instructions a request: 448k against 442k. A statement seen before is
counted from a per-process cache of its text's hash. Before that cache,
fingerprinting every statement of every request cost 15k.

When off, each instrumentation point is a read of one global. When on, a
request costs three C calls into the shared region, all with integer
arguments only (begin: one monotonic clock read, a trace id from a
per-process xorshift generator; route: an index; end: one clock read,
per-second counters and latency histogram, route statistics). Only when a
trace is kept (sampled, failed, slow) are the request's header block,
method, path and query handed to C, for `traceparent`, `X-Request-Id`, the
recent-requests list and the trace ring. That split was measured to
matter: while the program had a Ruby `trap`, Spinel copied every mutable
String passed to a C function, and handing over the header block on every
request cost more than all the rest; it also keeps all text handling off
the per-request path now that signals are handled in C. Nothing on the per-request path allocates Ruby objects
unless a handler or app metric listens to the request events; text is
copied raw and made valid UTF-8 only when read back.

## How it works

* `lib/rusp/telemetry/native.rb`: the C half, in its own `ffi_source`
  block. One `mmap(MAP_SHARED | MAP_ANON)` region created when telemetry
  is enabled in the master, before the supervisor forks: a header, then one
  ~2 MB slot per worker, one for the job runner, one for the master (pages
  are touched only as they are used). A forked child takes over its slot
  (`Telemetry.forked`); a restarted worker gets its predecessor's slot
  back, so counters and time series continue (its restart count goes up).
* A slot is written only by its process: no locks, no atomics on the hot
  path. Multi-field records (traces, recent requests, logs, errors) carry a
  sequence number that is odd while being written; a reader copies a
  record and keeps it only if the number did not move.
* Per slot: counters; a per-second ring (one hour) and a per-minute ring
  (one day, folded from the seconds once a second) of request, error, SQL,
  job, cable, cache, mail and render counts with a latency histogram
  (factor-2 buckets from 16 µs); per-route stats with a √2-step histogram;
  SQL fingerprints; app metric series; two trace rings; recent requests;
  log lines; error groups; WebSocket streams.
* Readers (`TelemetryNative.rusp_tm_*` dumps) merge all slots in C and
  return text records; `lib/rusp/telemetry/report.rb` parses them for the
  dashboard and the exporters.

Instrumentation points added to framework files (each one line, guarded
by `$rusp_telemetry`): `App#call` (start, stop), `App#dispatch` (route),
`Controller#render_template` (render span), `Rusp.log_error` (errors),
`Logging.write` / `Logging.request_id` / `Logging.request` (log ring,
request ids, filtering), `Supervisor#spawn` (slot), `EventLoop#tick`
(process stats), `EventLoop#upgrade`, `#cable_subscribe_command` (confirm),
`#cable_perform` (message traces), `#cable_drop`, `#cable_disconnected`,
`#cable_subscribe`, `#cable_unsubscribe` (cable),
`Rusp.broadcast`, `MemoryCache#fetch`, `SqliteCache#fetch`,
`Mailer.deliver`, `Jobs.push`, `Jobs.work_one` and `JobsController#rusp_action`
(the dashboard's access rules). SQL: `DB.execute` is wrapped
(`telemetry_db.rb`), as `rusp/events` does, and the ORM's `DB.query` /
`DB.value` report through `DB.sql_done` once telemetry sets
`$rusp_sql_watched` (`EventBus#refresh` keeps it set; `rusp/events`
publishes only while something listens, `$rusp_sql_events`). Classes reopened (no edits to
their files): `Route` (`rusp_tm_id`), `Request` (`rusp_tm_headers`,
`rusp_tm_detail`: read `@raw`, `@head_off`, `@head_len`,
`@request_method`, `@path`, `@query_string`), `Channel` / `LiveChannel`
(`rusp_tm_quiet?`), `JobsController` (`rusp_dashboard_data`). The
framework's controllers (`Rusp::DashboardController`,
`Rusp::MetricsController`) carry hand-written `rusp_action_id` /
`rusp_action` dispatch and register in `Rusp::CONTROLLERS`.

## Limits

* Telemetry assumes Rusp's default single-threaded workers; it is not
  supported with `require "rusp/server/threads"` (several event loops in one
  process would share one slot).
* The shared region is per server generation: a SIGHUP reload (re-exec)
  starts from zero.
* Traces live in memory only (per process: 48 sampled + 32 error/slow);
  export them with OTLP to keep them.
* The OpenTelemetry exporter runs in the job runner, so it needs an app
  with a database; it sends JSON over HTTP (no gRPC, no protobuf).
* App metric values are kept for the process lifetime of the master (no
  reset), and their histograms are per series, not per time window; the
  dashboard's time-series charts cover the framework's counters.
* Prometheus histogram boundaries are exact powers of two; a value exactly
  on a boundary counts in the next bucket up.
* Presence now lives in each worker's memory, so the dashboard does not
  list presence (it showed the old SQLite table).
* SQL issued through `DB.execute`, `DB.query` and `DB.value` is timed;
  schema lookups (`DB.schema_query`) and statements run directly on a
  connection object are not.
