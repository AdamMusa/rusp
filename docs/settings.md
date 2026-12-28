# Settings

Every environment variable Rusp reads, with its default. Which defaults are
the fast choice, and the measurements behind them:
[performance-defaults.md](performance-defaults.md). The app binary
reads them when it starts (the build-time ones are read by `rusp build`).
Settings in code are `Rusp.*` calls in `config/app.rb`, documented with
their feature (for instance `Rusp.json_time_format = :db`,
[data-layer.md](data-layer.md#json)). `test/docs_feature_test.rb` fails when lib/ or cli/ read a
`RUSP_*` variable that no page of docs/ mentions.

## Environment and secrets

| Variable | Default | |
|---|---|---|
| `RUSP_ENV` | `production` for a release binary; `development` under `rusp server` | `development`, `test`, `production` or any `config/environments/<name>.rb`: request logs and exception pages in development, `.env` only there ([deploy.md](deploy.md#production-settings)) |
| `SECRET_KEY_BASE` (or `RUSP_SECRET`) | a random secret in `tmp/` in development | the key everything signed or encrypted derives from; required in production |
| `SECRET_KEY_BASE_FALLBACKS` | | old secrets, comma-separated, still accepted (key rotation) |
| `RUSP_MASTER_KEY` (or `RAILS_MASTER_KEY`), `RUSP_MASTER_KEY_FILE` | `config/credentials/<env>.key` for `config/credentials/<env>.yml.enc`, else `config/master.key` | the credentials key (32 hex characters; it wins over any key file), or the file holding it ([tooling.md](tooling.md#encrypted-credentials)) |
| `RUSP_REQUIRE_MASTER_KEY` | | `1` (`config.require_master_key = true`): the app does not boot without the credentials key |
| `RUSP_DOTENV` | `1` | `0`: do not load `.env` in development |
| `RUSP_HOST` | `localhost` | host for `*_url` helpers outside a request (mail, broadcasts) |
| `RUSP_KEEP_TZ` | | `1`: leave the `TZ` variable alone (otherwise a zone name is turned into its POSIX rule at startup, so time conversion reads no zone file) |

## Server

| Variable | Default | |
|---|---|---|
| `PORT`, `HOST` | `3000`, `127.0.0.1` | where to listen; a port another program already listens on (on that address, or the wildcard `0.0.0.0` beside loopback either way round) stops the server at boot with "another server is already listening there" |
| `RUSP_PORTS` | | extra listening ports or a range (`9000-9015`) |
| `RUSP_WORKERS` | one per core | worker processes; `0` serves in one process with no supervisor |
| `RUSP_MIN_WORKERS` | `1` (`-1` with `RUSP_WORKERS` set) | on-demand workers: this many kept running when idle, the rest forked at once when the running ones are saturated; `-1` forks every worker at boot ([performance-http.md](performance-http.md#the-default-worker-pool)) |
| `RUSP_WORKER0_IDLE_S` | `5` (`0` with `RUSP_MIN_WORKERS` set) | worker 0 of the default pool stops after this long quiet too: a quiet server is the master alone, and the next connection forks worker 0 ([performance-memory.md](performance-memory.md)) |
| `RUSP_WORKER_IDLE_S` | `5` | an extra worker idle this long is stopped |
| `RUSP_THREADS` | `1` | event loops per worker (`0`: one per core) |
| `RUSP_ELASTIC` | on | `0`: start all workers at boot instead of as load grows |
| `RUSP_ELASTIC_ACTIVE` | `0` | workers pinned active regardless of load |
| `RUSP_ELASTIC_LOG` | | `1`: log every worker start and stop |
| `RUSP_SHARED_CONNECTIONS` | while short of cores | while a worker waits for a core (the kernel's runnable time, 5% of a tick or more), active workers hold duplicates of each other's idle keep-alive connections and serve the waiting requests of a worker that has lost its core; the same for 5 s after one of a worker's passes took 10 ms or more (a long request), with that worker treated as in `eager` meanwhile; `1`: always; `0`: never; `eager`: always, and a worker that has been inside one pass for 1 ms counts as held up even while it makes progress (a worker on a slower core or in a long request, on a quiet machine too), off by default until it is measured there ([performance-http.md](performance-http.md), Parts 8 and 9) |
| `RUSP_WORKER_HTTP` | `2048` | HTTP connections a worker holds before it stops accepting and the next worker takes new ones (the hard cap of the elastic controller) |
| `RUSP_WORKER_SPREAD` | `512` | connections per active worker past which more workers take part in accepting, so a burst spreads as it arrives |
| `RUSP_WORKER_SOCKETS` | `16384` | sockets the first accepting worker takes before the next one shares the load |
| `RUSP_WS_WORKERS` | `4` | WebSockets spread evenly over the first this-many workers at the upgrade (they all accept while sockets are open; a socket another worker accepted is passed to the one holding the fewest); `1` keeps every socket on the worker that accepted it ([performance-websockets.md](performance-websockets.md)) |
| `RUSP_RECYCLE_MB`, `RUSP_RECYCLE_IDLE_S` | `4`, `10` | an idle worker grown this many MB past its start is replaced by a fresh fork; `0` = off |
| `RUSP_WORKER_MAX_MB` | `0` (none) | a worker whose footprint passes this finishes its in-flight requests and is replaced ([fault-tolerance.md](fault-tolerance.md)) |
| `RUSP_WORKER_STALL_MS` | `10000` | a worker whose loop has not ticked for this long is killed and replaced (`0` = off) |
| `RUSP_WORKER_ERROR_BUDGET`, `RUSP_WORKER_ERROR_WINDOW_S` | `50`, `10` | exceptions that may escape a connection's handling or the event loop within the window before the worker is retired and replaced (`0` = off); a request's own failure, answered 500, does not count |
| `RUSP_MAX_RESTARTS`, `RUSP_MAX_RESTARTS_WITHIN_S`, `RUSP_GROUP_COOLDOWN_S` | `5`, `10`, `10` | restart intensity per supervision group, and how long a failed group's children stay down |
| `RUSP_LOOP_RESTART` | off | `1`: restart a crashed event loop inside its worker instead of replacing the worker |
| `RUSP_LEAN_MASTER` | on for a release build with the fixed supervision tree and no database | `0`: the master runs the program like a worker, as in development builds, instead of staying a C process that never runs it ([performance-memory.md](performance-memory.md), section 15); it is also the Ruby master with `RUSP_WORKERS=0`, `RUSP_THREADS` other than `1`, `RUSP_TEXT_RELEASE=1`, telemetry, or more than 64 workers |
| `RUSP_SUPERVISOR_FILE` | `tmp/supervisor.txt` | the state file `bin/<app> supervisor` reads (`""`: none) |
| `RUSP_GC_BUSY_KB` | `0` | the collector's floor while a loop is answering requests ([performance-memory.md](performance-memory.md)) |
| `RUSP_GC_PCT`, `RUSP_GC_HEADROOM_KB` | `25`, `2048` | the collector's next trigger: what survived a collection plus this percent of it, at least this many KB more; `RUSP_GC_PCT=0` = the runtime's own rule (twice the survivors) ([performance-memory.md](performance-memory.md), round 4) |
| `RUSP_TEXT_RELEASE` | off | `1`: each process maps the binary's text segment again over itself (macOS), dropping text pages it touched once from its resident set; lowers RSS only (footprint unchanged); remaps the running program's own code, so opt-in ([performance-memory.md](performance-memory.md), round 4) |
| `RUSP_MAX_CONNECTIONS` | `100000` | open connections per event loop |
| `RUSP_MAX_BODY_BYTES` | 8 MiB | request body (413 beyond) |
| `RUSP_MAX_HEADER_BYTES`, `RUSP_MAX_HEADER_FIELDS` | 32 KiB, `100` | request headers (431 beyond) |
| `RUSP_HEADER_TIMEOUT_MS`, `RUSP_HEADER_TOTAL_MS` | `10000`, `30000` | time to send a request's headers (per read, in all) |
| `RUSP_BODY_MIN_RATE` | `1024` | once `RUSP_HEADER_TOTAL_MS` has passed, the average rate (bytes per second since the request began) below which an unfinished request body is cut off; `0` turns it off |
| `RUSP_KEEPALIVE_TIMEOUT_MS` | `15000` | idle keep-alive connections are closed after this |
| `RUSP_WS_IDLE_TIMEOUT_MS` | `60000` | a WebSocket silent for half of this is pinged, and closed when all of it passes (`0` = off) |
| `RUSP_WRITE_TIMEOUT_MS` | `30000` | a client that reads nothing for this long is dropped |
| `RUSP_SHUTDOWN_GRACE_MS` | `10000` | time in-flight requests get on shutdown or reload |
| `RUSP_MAX_PARAMS`, `RUSP_MAX_JSON_KEYS` | `1000`, `10000` | parameters and JSON keys per request |
| `RUSP_MAX_MULTIPART_PARTS`, `RUSP_UPLOAD_MEMORY_BYTES` | `128`, 1 MiB | multipart parts; uploads larger than this go to a temp file |
| `RUSP_PAGE_CACHE_MB` | `16` | memory for cached pages per worker |
| `RUSP_MIGRATE` | `1` | `0`: do not run pending migrations at boot |
| `SPINEL_GC_FULL_INTERVAL` | `2` | full collection every Nth cycle ([deploy.md](deploy.md#production-settings)) |

## Logging and telemetry

| Variable | Default | |
|---|---|---|
| `RUSP_LOG` | on in development | `1`: log every request |
| `RUSP_LOG_LEVEL` | `info` (`warn` under test) | `debug`, `info`, `warn`, `error` |
| `RUSP_LOG_FORMAT` | text | `json`: one JSON object per line |
| `RUSP_LOG_SQL` | on in development | `1`/`0`: log every SQL statement |
| `RUSP_TELEMETRY` | as `config/telemetry.rb` says | `1`/`0` forces telemetry on or off |
| `RUSP_TELEMETRY_SAMPLE`, `RUSP_TELEMETRY_SLOW_MS` | | trace sample rate (0 to 1); requests slower than this are always traced |
| `RUSP_TELEMETRY_CONSOLE` | | print a telemetry summary every N seconds (0 = off) |
| `RUSP_OTLP_ENDPOINT` | | OTLP collector URL (`""` = off) |
| `RUSP_PROMETHEUS`, `RUSP_METRICS_TOKEN` | | `1`: serve `/rusp/metrics`; the bearer token it requires |
| `RUSP_DASHBOARD`, `RUSP_DASHBOARD_USER`, `RUSP_DASHBOARD_PASSWORD` | on in development | the dashboard at `/rusp/dashboard` and its HTTP Basic login |
| `RUSP_DASHBOARD_PATH` | `/rusp/dashboard` | where the dashboard is mounted (also `Rusp.dashboard path:`); its pages, links and live socket follow it |
| `RUSP_JOBS_DASHBOARD`, `RUSP_JOBS_PASSWORD` | | the job monitor outside development, and its password |

[telemetry-and-dashboard.md](telemetry-and-dashboard.md)

## Security

| Variable | Default | |
|---|---|---|
| `RUSP_HOSTS` | any | allowed Host headers (`example.com,.example.com`) |
| `RUSP_FORCE_SSL` | | `1` (TLS terminated in front of the app): HSTS header and secure session cookies; WebSocket origins must be `https://` |
| `RUSP_SESSION_SECURE`, `RUSP_SESSION_EXPIRE_AFTER` | | secure session cookie; sliding expiry in seconds |
| `RUSP_SECURITY_HEADERS` | on | `0`: no default security headers |
| `RUSP_CSRF_STRATEGY` | `token` | default CSRF strategy: `token`, `header_only`, `header_or_legacy_token` |
| `RUSP_TRUST_PROXY`, `RUSP_PROXY_HOPS` | , `1` | use `X-Forwarded-For`/`-Proto` from a proxy you control |
| `RUSP_TLD_LENGTH` | `1` | labels in the top-level domain, for `request.subdomain` |
| `RUSP_BCRYPT_COST` | `12` | bcrypt cost of new password digests |
| `RUSP_CABLE_ORIGINS` | the app's own scheme and host | other WebSocket origins allowed (`*`: any); the scheme is https with `RUSP_FORCE_SSL=1` or an `X-Forwarded-Proto: https` |
| `RUSP_CABLE_MAX_SUBSCRIPTIONS` | `100` | subscriptions per WebSocket connection |
| `RUSP_HTTP_PUBLIC_ONLY`, `RUSP_HTTP_MAX_BODY` | , 64 MiB | outbound `Rusp::HTTP`: refuse private addresses; largest response body |
| `RUSP_WEBHOOK_ALLOW_PRIVATE` | | `1`: outgoing webhooks may target private addresses |
| `RUSP_TLS12_REQUIRE_EMS` | | `1`: refuse TLS 1.2 servers without the extended master secret |
| `RUSP_IMAGE_MAX_MB` | `512` | memory budget for decoding images (variants) |

[security.md](security.md)

## Database

| Variable | Default | |
|---|---|---|
| `DATABASE_URL`, `DATABASE_PATH`, `<NAME>_DATABASE_URL` | `db/<env>.sqlite3` | the database (an entry of config/database.yml by name) |
| `DATABASE_READONLY` | | `1`: open the database read-only |
| `RUSP_APP_NAME` | `rusp` | PostgreSQL `application_name` |
| `RUSP_DB_POOL` | `3` on this machine, `1` remote | connections per worker for PostgreSQL and MySQL: while queries block, a worker's model loads outside a transaction take them in turn (each backend runs a share of the worker's queries; writes, transactions, counts and raw SQL stay on the first, and once raw SQL changes its session -- `SET`, `RESET`, a temporary table, `LISTEN`, `set_config()` -- every read stays there; [performance-http.md](performance-http.md), Part 10); while they park, a parked read goes to the one with the fewest queries in flight (default 1 then) |
| `RUSP_DB_WORKERS_PER_CORE` | 1 (database on this machine); up to 3, elastic (remote) | workers per core for a PostgreSQL or MySQL app. Unset: one per core when the database is on this machine (a Unix socket, localhost, a loopback address or one of its interfaces), as more only compete with its backends for the cores; with a remote database up to three per core, which the elastic controller starts at one per core and grows a core's worth at a time only while each step raises the rate by 10% without a worse p99. Set: that many per core, fixed. The boot log says which (`database on this machine: 8 workers, queries block`, `remote database: elastic 8-24 workers, queries parked and pipelined`) ([performance-http.md](performance-http.md), Part 9) |
| `RUSP_DB_LOCAL` | from the address | `1`/`0`: the database is (is not) on this machine, when its address says otherwise (a local proxy or pooler in front of a remote database) |
| `RUSP_DB_PARK`, `RUSP_PARK_WRITES` | where the database is; on | `RUSP_DB_PARK=1`/`0`: park requests waiting on a server database (PostgreSQL, MySQL) and pipeline their queries, or block the loop. Unset: queries block when the database is on this machine (`RUSP_DB_LOCAL`) and park when it is remote; the boot log says which; `RUSP_PARK_WRITES`: retry a SQLite write that meets another worker's lock parked ([performance-http.md](performance-http.md), Part 9) |
| `RUSP_PG_PIPELINE`, `RUSP_MYSQL_PIPELINE` | `32`, `8` | statements pipelined per round trip |
| `RUSP_DB_NOTICES` | | `1`: print the server's notices |
| `RUSP_DB_CHECKPOINT_MS` | `200` | SQLite WAL checkpoint interval in the master (`0`: left to each worker's COMMIT) |
| `RUSP_CHECKPOINTER` | in the master | `process`: run the WAL checkpointer in a child process of its own |
| `RUSP_WRITE_QUEUE` | | `1`: SQLite writers queue in arrival order |
| `RUSP_QUERY_CACHE` | `1` | `0`: no query cache in controller actions (identical model SELECTs of one action are otherwise read once; any write empties it) |
| `RUSP_WRITE_BATCH`, `RUSP_WRITE_BATCH_MAX` | , `64` | `1`: group commit of a loop's transactions; most per batch |

[data-layer.md](data-layer.md)

## Jobs, mail, storage, cache

| Variable | Default | |
|---|---|---|
| `RUSP_QUEUES` | every queue | queues the job runner takes, in order (`critical,default,*`) |
| `RUSP_JOBS_EAGER` | | `1`: start the job runner at boot |
| `RUSP_JOBS_ADAPTER` | `database` | `redis`: the Redis job queue |
| `RUSP_JOBS_REDIS_URL`, `RUSP_JOBS_NAMESPACE` | | Redis for jobs |
| `RUSP_SCHEDULE_TZ` | `UTC` | time zone of `config/schedule.rb` |
| `RUSP_MAIL_DELIVERY` | `log` | `smtp`, `log`, `file`, `test`, or a provider |
| `SMTP_HOST`, `SMTP_PORT`, `SMTP_USER`, `SMTP_PASSWORD`, `SMTP_TLS` | , , , , `auto` | SMTP delivery ([deploy.md](deploy.md#production-settings)) |
| `RUSP_MAIL_HOST` | `RUSP_HOST` | host of URLs in mail |
| `RUSP_MAIL_PREVIEWS` | on in development | `1`: serve `/rusp/mailers` |
| `RUSP_MAILBOX_PASSWORD` | | password of the inbound mail relay ingress |
| `RUSP_STORAGE_SERVICE` | `disk` | the default storage service (among those compiled in) |
| `RUSP_STORAGE_PATH`, `RUSP_STORAGE_URL_TTL` | `storage`, `300` | disk storage directory; signed URL lifetime in seconds |
| `RUSP_STORAGE_PRIMARY`, `RUSP_STORAGE_MIRRORS` | | the mirror service's primary and mirrors |
| `RUSP_CACHE_MB` | `32` | the memory store's budget per worker (least recently used entries go first) ([caching.md](caching.md)) |
| `RUSP_CACHE_PATH` | the database's path with `_cache` before the extension | the SQLite store's own file (`Rusp.cache_store = :sqlite`) |
| `RUSP_CACHE_REDIS_URL`, `RUSP_CACHE_NAMESPACE` | | Redis for `Rusp.cache` |
| `RUSP_RATE_LIMIT_REDIS_URL`, `RUSP_RATE_LIMIT_REDIS_TIMEOUT`, `RUSP_RATE_LIMIT_NAMESPACE` | , `0.25` | Redis for rate limits |
| `RUSP_REDIS_MAX_BULK` | 64 MiB | largest Redis reply accepted |
| `RUSP_IDEMPOTENCY_TTL` | `86400` | seconds the response of an `Idempotency-Key` request is kept (`Rusp.offline ttl:`) ([offline.md](offline.md#idempotency-keys)) |
| `RUSP_IDEMPOTENCY_SLOTS`, `RUSP_IDEMPOTENCY_BYTES` | `4096`, `8192` | entries of the key table, shared by every worker, and response bytes kept per entry (a longer response keeps its status and headers) |

[app-services.md](app-services.md), [http-and-files.md](http-and-files.md), [offline.md](offline.md)

## WebSockets

| Variable | Default | |
|---|---|---|
| `RUSP_CABLE_PING_MS` | `3000` | ping interval (`0` = off) |
| `RUSP_CABLE_PING_BUDGET_MS` | `10` | most of a 100 ms tick a loop spends sending pings; what is left goes in the next ticks (the interval stretches under overload instead of starving handshakes) |
| `RUSP_FANOUT_BURST` | `512` | sockets a loop writes a broadcast frame to per pass; the rest go 1 ms later (`0` = no limit). Simultaneous bursts to tens of thousands of sockets overran loopback's input queue (docs/performance-scale.md) |
| `RUSP_IO_STATS` | unset | `1`: each loop logs once a second its shared writes, EAGAIN, ENOBUFS and retries (profiling) |
| `RUSP_WS_BACKLOG_KB` | `4096` | bytes waiting on a loop's WebSockets past which a request that broadcasts is held until they drain (nothing is dropped) |
| `RUSP_CABLE_REDIS_URL`, `RUSP_CABLE_REDIS_CONNECT_TIMEOUT` | , `0.25` | Redis for broadcasts across servers |
| `RUSP_CABLE_ORIGIN` | per server | origin tag of a server's broadcasts in the database adapter |

## Build time

Read by `rusp build`, not by the app:

| Variable | |
|---|---|
| `SPINEL` | the Spinel compiler to use; wins over the pinned one in `~/.cache/rusp/spinel`, and is checked against `rusp.lock` ([tooling.md](tooling.md#pinning-spinel)) |
| `RUSP_SPINEL_UNLOCKED` | `1`: build with a Spinel that is not the one `rusp.lock` pins (a warning; the lock is unchanged) |
| `RUSP_INCREMENTAL` | `0`: no incremental compile in `rusp server`, `rusp test`, `rusp runner` |
| `RUSP_BUILD_JOBS` | `1` | `rusp build` (a release build) compiles the C as one unit: the smallest binary (hello 50 KB, page and CRUD 233 KB smaller than split), 1.1-3x the compile time; `N`: in N parts in parallel, `0`: split when the C is 4 MB or more. `rusp server`, development and test builds always compile in parallel, so the edit-reload loop is not slowed |
| `RUSP_TASKS_BINARY` | unset: `1` for an app with `Rusp::DB.readonly = true`, else `0` | `1`: a database app's release build is two binaries, the server without migrations and `bin/<app>-tasks` with them and the `db:` commands ([deploy.md](deploy.md)) |
| `RUSP_SKIP_SPINEL_CHECK` | `1`: no warning when Spinel is not the pinned revision |
| `RUSP_DB_ADAPTERS` | compile these database clients in (`postgresql,mysql2`) |
| `RUSP_FTS5`, `RUSP_JOBS`, `RUSP_MAILER`, `RUSP_WEBSOCKETS` | `1`: compile full-text search, the job queue, the mailer or WebSockets in even when the app does not seem to use them |
| `RUSP_TEMPLATES`, `RUSP_SESSIONS`, `RUSP_UPLOADS` | `1`: compile templates, cookies/session/flash/CSRF tokens or multipart uploads in even when detection finds no use of them (`rusp build --report` lists what it left out). Left out, a call raises `Rusp::Error` naming the setting, and a multipart request is a 400 |
| `RUSP_OFFLINE` | `1`: compile the offline layer in ([offline.md](offline.md)) without `app/views/pwa` or a `Rusp.offline` call |
| `RUSP_EXPORT_ALL` | `1`: export every symbol of the binary (macOS) |
| `RUSP_CACHE_DIR` | the per-version cache of the `rusp` gem: the framework, the command, SQLite (default `~/.cache/rusp/<version>`; [tooling.md](tooling.md#installing-the-cli)) |
| `RUSP_INTEGRATIONS_PATH` | more directories to find integrations in |
| `RUSP_INTERPRETER` | the Fluxpinel interpreter for `rusp console` and `rusp server` |
| `RUSP_MAINTENANCE_FILE` | where `rusp down` writes the maintenance file |
| `RUSP_TEST_DATABASE` | `rusp test`: a database file instead of memory |

## Installing and upgrading

Read by `rusp check --fix`, `rusp upgrade`, `rusp spinel:install` and the
gem's launcher ([tooling.md](tooling.md#installing-the-cli)):

| Variable | Default | |
|---|---|---|
| `RUSP_TOOLCHAIN_URL` | the GitHub release of the version | where the assets are downloaded from instead (an https mirror, or `file:///dir`); `{version}` in it is the version; the checksums still come from the gem |
| `RUSP_SPINEL_REPO` | the pinned repository (`SPINEL_VERSION`, `rusp.lock`) | where Spinel is cloned from when it is built from source (a mirror, a local checkout); the pin still names the repository recorded |
| `RUSP_SPINEL_CACHE` | `~/.cache/rusp/spinel` | where Spinel builds live, one directory per revision |
| `XDG_CACHE_HOME` | `~/.cache` | the base of both caches |

## Editor support

Read by `rusp lsp`, the language server ([tooling.md](tooling.md#editor-support)):

| Variable | Default | |
|---|---|---|
| `RUSP_LSP_SPINEL` | on | `0`: no background Spinel analysis on save (Rusp's own checks still run on every keystroke) |
| `RUSP_LSP_DEBOUNCE_MS` | `400` | how long after the last save the background analysis starts |
| `RUSP_LSP_LOG` | | a file the server appends its log to (it always logs to stderr) |

## Set by Rusp itself

Variables Rusp passes between its own processes; do not set them:
`RUSP_LISTEN_FD` and `RUSP_EXTRA_LISTEN_FDS` (listening sockets inherited
across a reload), `RUSP_OLD_PIDS` (the workers a reload replaces),
`RUSP_JOBS_RUNNER` (marks the job runner), `RUSP_HOME`,
`RUSP_DEFAULT_SPINEL`, `RUSP_RUNTIME_CACHE`, `RUSP_CLI`, `RUSP_LAUNCHER` and
`RUSP_GEM_PATH` (what the gem's launcher tells the `rusp` command: the
framework, the Spinel to use, the cache, its own path, the launcher's and
RubyGems' paths), `RUSP_CONSOLE_ARGV`
(`rusp console`'s arguments, for `reload!`), `RUSP_SQLITE_DIR` (where
`rusp` compiled SQLite), `SPINEL_WORKERS` (the runtime's thread count).
`RUSP_TEST_PORT`, `RUSP_TEST_DEBUG`, `RUSP_LSP_TEST_SPINEL` and `RUSP_LSP_TEST_CMD` are read by Rusp's own test suites.
`RUSP_GEMS_PROBE` and `RUSP_GEMS_PROBE_DIRS` (`rusp gems:check` probing a gem
with Spinel), `RUSP_TZ_FROM_SYSTEM` (the time zone came from the system, not
`TZ`), and `RUSP_VITE_MANIFEST`, `RUSP_VITE_ORIGIN`, `RUSP_VITE_OUT_DIR`,
`RUSP_VITE_ROOT`, `RUSP_VITE_USER_CONFIG` (what `rusp` hands the Vite build) are
also Rusp's own. `RUSP_ASSET_EXTRAS`, `RUSP_ERROR_PAGES` and `RUSP_SPA` are
constants `rusp build` compiles in (`-D`) from what the app uses, not variables.
