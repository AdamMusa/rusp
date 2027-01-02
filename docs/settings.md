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
| `SECRET_KEY_BASE` (or `RUSP_SECRET`) | a random secret in `tmp/` in development | the key everything signed or encrypted derives from. Required outside development and test: without it (or `secret_key_base` in the credentials) the server refuses to start, exit status 78 |
| `SECRET_KEY_BASE_DUMMY` | | `1`: no secret needed outside development and test; a random one is made per boot (sessions and signed cookies do not survive a restart: for CI, tests and benchmarks) |
| `SECRET_KEY_BASE_FALLBACKS` | | old secrets, comma-separated, still accepted (key rotation) |
| `RUSP_MASTER_KEY` (or `RAILS_MASTER_KEY`), `RUSP_MASTER_KEY_FILE` | `config/credentials/<env>.key` for `config/credentials/<env>.yml.enc`, else `config/master.key` | the credentials key (32 hex characters; it wins over any key file), or the file holding it ([tooling.md](tooling.md#encrypted-credentials)) |
| `RUSP_REQUIRE_MASTER_KEY` | | `1` (`config.require_master_key = true`): the app does not boot without the credentials key |
| `RUSP_DOTENV` | `1` | `0`: do not load `.env` in development |
| `RUSP_HOST` | `localhost` | host for `*_url` helpers outside a request (mail, broadcasts) |
| `RUSP_DEV_NETWORKS` | | in development, the detailed exception pages, `/rusp/dashboard`, `/rusp/jobs`, the mailer previews and the mail inbox answer only clients on this machine (loopback, not through a proxy); this adds others by address prefix (`192.168.1.,10.0.0.`), `*` for any. Other clients see what production shows |
| `RUSP_KEEP_TZ` | | `1`: leave the `TZ` variable alone (otherwise a zone name is turned into its POSIX rule at startup, so time conversion reads no zone file) |

## Server

| Variable | Default | |
|---|---|---|
| `PORT`, `HOST` | `3000`, `127.0.0.1` | where to listen; a port another program already listens on (on that address, or the wildcard `0.0.0.0` beside loopback either way round) stops the server at boot with "another server is already listening there" |
| `RUSP_PORTS` | | extra listening ports or a range (`9000-9015`) |
| `RUSP_WORKERS` | one per core; `1` in development (`RUSP_ENV=development`, `rusp server`) | worker processes; `0` serves in one process with no supervisor |
| `RUSP_MIN_WORKERS` | `1` (`-1` with `RUSP_WORKERS` set) | on-demand workers: this many kept running when idle; under load the rest are forked as the elastic controller's probes ask for them (a load one worker carries forks none, a heavy or starved one every worker in one step); `-1` forks every worker at boot ([performance-http.md](performance-http.md#the-default-worker-pool)) |
| `RUSP_WORKER0_IDLE_S` | `5` (`0` with `RUSP_MIN_WORKERS` set) | worker 0 of the default pool (also development's one worker) stops after this long quiet too: a quiet server is the master alone, and the next connection forks worker 0 ([performance-memory.md](performance-memory.md)) |
| `RUSP_WORKER_IDLE_S` | `5` | an extra worker idle this long is stopped |
| `RUSP_THREADS` | `1` | event loops per worker (`0`: one per core) |
| `RUSP_ELASTIC` | on (off when the server terminates TLS: a TLS connection cannot move between workers) | `0`: start all workers at boot instead of as load grows; every worker accepts |
| `RUSP_ELASTIC_ACTIVE` | `0` | workers pinned active regardless of load |
| `RUSP_ELASTIC_LOG` | | `1`: log every worker start and stop |
| `RUSP_SHARED_CONNECTIONS` | while short of cores | while a worker waits for a core (the kernel's runnable time, 5% of a tick or more), active workers hold duplicates of each other's idle keep-alive connections and serve the waiting requests of a worker that has lost its core; the same for 5 s after one of a worker's passes took 10 ms or more (a long request), with that worker treated as in `eager` meanwhile; `1`: always; `0`: never; `eager`: always, and a worker that has been inside one pass for 1 ms counts as held up even while it makes progress (a worker on a slower core or in a long request, on a quiet machine too), off by default until it is measured there ([performance-http.md](performance-http.md), Parts 8 and 9) |
| `RUSP_WORKER_HTTP` | `2048` | HTTP connections a worker holds before it stops accepting and the next worker takes new ones (the hard cap of the elastic controller) |
| `RUSP_WORKER_SPREAD` | `512` | connections per active worker past which more workers take part in accepting, so a burst spreads as it arrives |
| `RUSP_WORKER_SOCKETS` | `16384` | sockets the first accepting worker takes before the next one shares the load |
| `RUSP_WS_WORKERS` | `4` | WebSockets spread evenly over the first this-many workers at the upgrade (they all accept while sockets are open; a socket another worker accepted is passed to the one holding the fewest); `1` keeps every socket on the worker that accepted it ([performance-websockets.md](performance-websockets.md)) |
| `RUSP_RECYCLE_MB`, `RUSP_RECYCLE_IDLE_S` | `4`, `10` | an idle worker grown this many MB past its footprint after its first requests is replaced by a fresh fork; `0` = off |
| `RUSP_WORKER_MAX_MB` | `0` (none) | a worker whose footprint passes this finishes its in-flight requests and is replaced ([fault-tolerance.md](fault-tolerance.md)) |
| `RUSP_WORKER_STALL_MS` | `10000` | a worker whose loop has not ticked for this long is killed and replaced (`0` = off) |
| `RUSP_WORKER_ERROR_BUDGET`, `RUSP_WORKER_ERROR_WINDOW_S` | `50`, `10` | exceptions that may escape a connection's handling or the event loop within the window before the worker is retired and replaced (`0` = off); a request's own failure, answered 500, does not count |
| `RUSP_MAX_RESTARTS`, `RUSP_MAX_RESTARTS_WITHIN_S`, `RUSP_GROUP_COOLDOWN_S` | `5`, `10`, `10` | restart intensity per supervision group, and how long a failed group's children stay down |
| `RUSP_LOOP_RESTART` | off | `1`: restart a crashed event loop inside its worker instead of replacing the worker |
| `RUSP_LEAN_MASTER` | on for a release build with the fixed supervision tree and telemetry off | `0`: the master runs the program like a worker, as in development builds, instead of staying a C process that never runs it ([performance-memory.md](performance-memory.md), section 15); it is also the Ruby master with `RUSP_WORKERS=0`, `RUSP_THREADS` other than `1`, `RUSP_TEXT_RELEASE=1`, telemetry, or more than 64 workers |
| `RUSP_SOLO` | on for a lean-master release build of an app with no WebSockets (a database app too: its setup -- pending migrations, the job tables -- runs in the process before its socket opens, and it checkpoints its SQLite WAL itself on quiet ticks; an app whose job runner starts lazily -- the framework's own jobs, such as mail delivery, nothing queued -- stays solo until its first enqueue, which hands over to the master with the runner; one with job classes of its own, runner hooks or jobs already queued runs under the master from the start) | `0`: the master and worker 0 from the start. On, the program serves in the process it was started in (one process, ~1.3 MB less idle, no fork before the first response) and is its own supervisor until the master's work begins: more load than one worker serves (its loop saturated, or starved of a core, for two ticks in a row, or 512 connections: `RUSP_WORKER_SPREAD`), a SIGHUP, a quiet spell of `RUSP_WORKER0_IDLE_S` (the master alone), or a crash (a fatal signal, a loop that has not turned for `RUSP_WORKER_STALL_MS`), each by running the program again in the same process on the same socket, so the pid a process manager watches stays the server's. What no handler catches (a SIGKILL, the OOM killer) a watchdog handles: a process forked at the first quiet moment after the first answers (or a quarter second into a busy start) and exec'd at once, whose constructor only waits, in C, before the runtime starts (on macOS arm64 it first gives back every page the system's libraries wrote before it ran, ~0.3 MB of footprint instead of a bare process's ~1.1 MB; `RUSP_WATCHDOG_SHED=0` keeps them, for tools that read a process's images); if the server dies without a word it runs the program again, solo, in its own process on the same socket (the requests in flight on the dead process are lost, as with a worker's crash). `RUSP_SOLO_WATCHDOG`: `0` none, `1` always; by default none under systemd (`INVOCATION_ID` set) or as a container's PID 1, whose runtime restarts it. The same setting decides what happens when the lean master itself is killed that way (any app, solo or not): its workers drain, and the first of them to notice runs the program again on the same socket, so the server answers again in about a second, with no process kept waiting for it. `RUSP_LM_FROM`, `RUSP_LM_WATCHDOG` and `RUSP_LM_WATCHDOG_RUN` (the watchdog's own image) are set for the next program, which reads and removes them ([performance-memory.md](performance-memory.md), section 17) |
| `RUSP_SUPERVISOR_FILE` | `tmp/supervisor.txt` | the state file `bin/<app> supervisor` reads (`""`: none) |
| `RUSP_GC_BUSY_KB` | `0` | the collector's floor while a loop is answering requests ([performance-memory.md](performance-memory.md)) |
| `RUSP_GC_PCT`, `RUSP_GC_HEADROOM_KB`, `RUSP_GC_SHARE` | `25`, `512`, `15` | the collector's next trigger: what survived a collection plus this percent of it, at least the room more: `RUSP_GC_HEADROOM_KB`, doubled (up to four times it) while the collections' own CPU time is more than `RUSP_GC_SHARE` permille of the loop's and halved again once it is under a quarter of that (`0`: a fixed room), so a heap that allocates fast for little work (each cycle walks every global) gets its room back; and the event loop's floor once it starts (the boot's is `SPINEL_GC_THRESHOLD_KB`, 2 MB, unless the operator names one: then that one stays; `RUSP_GC_FLOOR_OURS`, set by the program for what it runs again by exec, marks the 2 MB as Rusp's); `RUSP_GC_PCT=0` = the runtime's own rule (twice the survivors) ([performance-memory.md](performance-memory.md), round 4 and section 18) |
| `RUSP_TEXT_RELEASE` | off, but for a solo process (`RUSP_SOLO`): once, at its first quiet moment after the boot | `1`: each process maps the binary's text segment again over itself (macOS), dropping text pages it touched once from its resident set; lowers RSS only (footprint unchanged); remaps the running program's own code, so opt-in beyond solo, whose one thread runs only the event loop by then ([performance-memory.md](performance-memory.md), round 4 and section 17); `0`: not in a solo process either |
| `RUSP_MAX_CONNECTIONS` | `100000` | open connections per event loop |
| `RUSP_MAX_BODY_BYTES` | 8 MiB | request body (413 beyond) |
| `RUSP_MAX_HEADER_BYTES`, `RUSP_MAX_HEADER_FIELDS` | 32 KiB, `100` | request headers (431 beyond) |
| `RUSP_HEADER_TIMEOUT_MS`, `RUSP_HEADER_TOTAL_MS` | `10000`, `30000` | time to send a request's headers (per read, in all) |
| `RUSP_BODY_MIN_RATE` | `1024` | once `RUSP_HEADER_TOTAL_MS` has passed, the average rate (bytes per second since the request began) below which an unfinished request body is cut off; `0` turns it off |
| `RUSP_KEEPALIVE_TIMEOUT_MS` | `15000` | idle keep-alive connections are closed after this |
| `RUSP_WS_IDLE_TIMEOUT_MS` | `60000` | a WebSocket silent for half of this is pinged, and closed when all of it passes (`0` = off) |
| `RUSP_WRITE_TIMEOUT_MS` | `30000` | a client that reads nothing for this long is dropped |
| `RUSP_SHUTDOWN_GRACE_MS` | `10000` | time in-flight requests get on shutdown or reload |
| `RUSP_DRAIN_DELAY_MS` | `0` | on SIGTERM, keep serving this long first, with the health check answering 503 `DRAINING` and every response closing its connection, so a load balancer or Kubernetes takes the instance out of rotation before it stops listening (`5000` behind one; [deploy.md](deploy.md#load-balancers-and-kubernetes)) |
| `RUSP_MAX_PARAMS`, `RUSP_MAX_JSON_KEYS` | `1000`, `10000` | parameters and JSON keys per request |
| `RUSP_MAX_MULTIPART_PARTS`, `RUSP_UPLOAD_MEMORY_BYTES` | `128`, 1 MiB | multipart parts; uploads larger than this go to a temp file |
| `RUSP_PAGE_CACHE_MB` | `16` | memory for cached pages per worker |
| `RUSP_MIGRATE` | `1` | `0`: do not run pending migrations at boot |
| `SPINEL_GC_FULL_INTERVAL` | `2` | full collection every Nth cycle ([deploy.md](deploy.md#production-settings)) |

## Logging and telemetry

| Variable | Default | |
|---|---|---|
| `RUSP_LOG` | on in development | `1`: log every request, in Rails' shape ([tooling.md](tooling.md#request-logs)) |
| `RUSP_LOG_LEVEL` | `debug` in development, `info` (`warn` under test) | `debug`, `info`, `warn`, `error` (SQL and template lines are debug lines) |
| `RUSP_LOG_FORMAT` | text | `json`: one JSON object per line (request lines formatted in C and written ten times a second in a release build of an app with a database, and in any build that asked for JSON logs: `config.log_format = :json`, or `RUSP_LOG_FORMAT=json rusp build`) |
| `RUSP_LOG_SQL` | on in development | `1`/`0`: log every SQL statement (in the request's log lines, with its source). A migration's statements only with `1`: its `-- create_table(...)` lines say what it ran |
| `RUSP_LOG_COLOR` | on when the log is a terminal | `0`: SQL lines never in color; `1`: in color even when the log is not a terminal (`NO_COLOR` wins) |
| `RUSP_FILTER_PARAMETERS` | Rails' list (`passw,email,secret,token,_key,crypt,salt,certificate,otp,ssn,cvv,cvc`) | comma-separated: parameters and bound columns whose name contains one are logged as `[FILTERED]` (`config.filter_parameters`) ([tooling.md](tooling.md#request-logs)) |
| `RUSP_TELEMETRY` | as `config/initializers/telemetry.rb` says | `1`/`0` forces telemetry on or off |
| `RUSP_TELEMETRY_SAMPLE`, `RUSP_TELEMETRY_SLOW_MS` | | trace sample rate (0 to 1); requests slower than this are always traced |
| `RUSP_TELEMETRY_CONSOLE` | | print a telemetry summary every N seconds (0 = off) |
| `RUSP_OTLP_ENDPOINT` | | OTLP collector URL (`""` = off) |
| `RUSP_PROMETHEUS`, `RUSP_METRICS_TOKEN` | | `1`: serve `/rusp/metrics`; the bearer token it requires |
| `RUSP_DASHBOARD`, `RUSP_DASHBOARD_USER`, `RUSP_DASHBOARD_PASSWORD` | on in development | the dashboard at `/rusp/dashboard` and its HTTP Basic login; `0` also turns off a mounted dashboard (`config.dashboard.enabled = false`) |
| `RUSP_DASHBOARD_PATH` | `/rusp/dashboard`, or the mount line's path | where the dashboard is mounted (also `Rusp.dashboard path:`, `config.dashboard.path`); its pages, links and live socket follow it |
| `RUSP_DASHBOARD_PUBLIC` | | `1`: the mounted dashboard is open to everyone (`config.dashboard.public = true`; warned about at boot and by `rusp check` in production) ([modules.md](modules.md)) |
| `RUSP_JOBS_DASHBOARD`, `RUSP_JOBS_PASSWORD` | | the job monitor's JSON API (`/rusp/jobs`) outside development, and its password |
| `RUSP_WELCOME` | on in development | `0`: no welcome page at `/` while `config/routes.rb` has no root route (development builds only; release builds never have it, [tooling.md](tooling.md#the-apps-layout)) |

[telemetry-and-dashboard.md](telemetry-and-dashboard.md)

## The mounted tools

`mount ... => "/path"` lines in `config/routes.rb` ([modules.md](modules.md)); each
has a `config.<tool>.*` setting that writes the variable.

| Variable | Default | |
|---|---|---|
| `RUSP_ADMIN_PATH` | the mount line's path | where the admin answers (`config.admin.path`) |
| `RUSP_ADMIN` | on | `0`: the admin draws no routes (`config.admin.enabled = false`) |
| `RUSP_ADMIN_CREATE_PASSWORD` | | the password `rusp admin:create EMAIL` (`bin/<app> admin:create`) gives the new admin |
| `RUSP_JOBS_PATH` | the mount line's path | where the job monitor answers (`config.jobs.path`) |
| `RUSP_JOBS_MONITOR` | on | `0`: the job monitor draws no routes (`config.jobs.enabled = false`) |
| `RUSP_JOBS_PUBLIC` | | `1`: the job monitor is open to everyone (`config.jobs.public = true`; warned about at boot and by `rusp check` in production) |
| `RUSP_MAIL_INBOX_PATH` | the mount line's path | where the development inbox answers (`config.mailbox.path`) |
| `RUSP_MAIL_INBOX` | on in development | `0`: the inbox answers 404 and draws no routes (`config.mailbox.enabled = false`) |
| `RUSP_MAIL_INBOX_DIR` | `tmp/mail_inbox` | the folder the inbox keeps its messages in |

[modules.md](modules.md)

## Security

| Variable | Default | |
|---|---|---|
| `RUSP_HOSTS` | any | allowed Host headers (`example.com,.example.com`) |
| `RUSP_REQUIRE_HOST` | on | an HTTP/1.1 request without a `Host` field is answered 400 (RFC 9112), as is any request with two; `0` accepts a missing one (old clients, hand-written health probes) |
| `RUSP_FORCE_SSL` | | `1` (TLS terminated in front of the app): HSTS header and secure session cookies; WebSocket origins must be `https://` |
| `RUSP_TLS_CERT`, `RUSP_TLS_KEY` | | the server terminates TLS itself with this certificate chain and key (PEM; one file may hold both); needs a build with TLS (`RUSP_TLS=1` below, or `config.tls_certificate`, which also sets it): a binary built without it has none of the TLS code and refuses to start when either variable is set (exit status 78) rather than serve plain HTTP ([deploy.md](deploy.md#tls-in-the-binary)) |
| `RUSP_TLS_LIB` | `libssl.so.3`, `libssl.so.1.1`, Homebrew's `openssl@3` | the OpenSSL library the server loads for TLS. Only a server started with `RUSP_TLS_CERT` loads one; when none can be loaded the boot stops (exit status 78) with what was tried and the package to install (`libssl3` on Debian, Ubuntu and Alpine, `openssl-libs` on Fedora and RHEL, `brew install openssl@3` on macOS) |
| `RUSP_SESSION_SECURE`, `RUSP_SESSION_EXPIRE_AFTER` | | secure session cookie; sliding expiry in seconds |
| `RUSP_SECURITY_HEADERS` | on | `0`: no default security headers |
| `RUSP_CSRF_STRATEGY` | `token` | default CSRF strategy: `token`, `header_only`, `header_or_legacy_token` |
| `RUSP_TRUST_PROXY`, `RUSP_PROXY_HOPS` | , `1` | use `X-Forwarded-For`/`-Proto` from a proxy you control |
| `RUSP_TLD_LENGTH` | `1` | labels in the top-level domain, for `request.subdomain` |
| `RUSP_BCRYPT_COST` | `12` (`4` under `rusp test`) | bcrypt cost of new password digests |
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
| `RUSP_PARK_WRITE_WAIT_MS` | `100` | how long a parked SQLite write's first attempt waits in SQLite's busy handler for another worker's lock before its request is set aside and run again (later attempts wait 2-5 ms); `0`: set aside at once |
| `RUSP_PARK` | on when the app's own code waits in a request (`sleep` in a controller, `Rusp.sleep_ms`, `Rusp.spawn`, `Rusp::Task`, `Rusp::TaskChannel`, Live/SSE streams: `rusp build` says "parking: on"), else off | every request runs on a C coroutine, so such a wait parks it and its worker serves its other connections meanwhile; `0`/`1` decide at run time (a release build of an app with no database and no park point has no coroutines: `RUSP_COROUTINES`). On an app that never waits, a coroutine per request costs a hello request about a fifth more instructions, hence the default |
| `RUSP_CO` | on | `0`: parked requests, Live streams and `Rusp::Task` run on Enumerator stacks instead of C coroutines ([performance-data.md](performance-data.md#c-coroutines)) |
| `RUSP_CO_STACK_KB` | `256` | with `RUSP_CO_COMPACT=0`, or for a coroutine started inside another: the size of its own stack (virtual: a parked coroutine costs the pages it touched; at least 128 KB, of which the last 64 KB is the runtime's margin); a recursion past it raises SystemStackError in that request only |
| `RUSP_CPU_THREADS` | half the cores (1 to 4) | threads of the CPU pool that hashes passwords (bcrypt) for requests running on a coroutine, which park meanwhile instead of holding up their worker |
| `RUSP_CPU_OFFLOAD` | on | `0`: password hashing runs on the event loop even in a request that could park |
| `RUSP_CO_COMPACT` | on | coroutines resumed by the loop share one 1 MB run stack, and a parked one keeps a copy of only the bytes it used (memory per parked request or task: its depth, not a page of stack); `0`: a stack of its own for each |
| `RUSP_CO_FRAMES` | | `n`: print the frames of the first n compact parks to stderr, with their sizes (for tuning what a parked coroutine keeps) |
| `RUSP_CO_RUN_STACKS` | `64` | (compact) how many 1 MB run stacks may be mapped: up to this many parked coroutines keep their frames in place and switch without a copy; past it, the one the clock hand finds is copied out. Each stack in use keeps about 80 KB resident once requests have run on it; 1024 suits rings of hundreds of hot coroutines |
| `RUSP_CO_POOL` | `64` | finished coroutines that keep their stack (private stacks) or the buffer of their stack copy (compact parking) for the next spawn; past this only a coroutine's 96-byte record stays |
| `RUSP_PREEMPT_MS` | `1` | a request running on a coroutine (`RUSP_PARK`) that has computed this long without a pause is parked at the back of its worker's queue, so the worker serves its other connections and resumes it (as the BEAM time-shares a process that spins); decimals allowed; `0`: a request runs to its end. Needs a build with Spinel's counted polls (`RUSP_PREEMPT`); never inside a database transaction |
| `RUSP_PREEMPT_EVERY` | adapts | (preemption) Spinel's poll budget while a request runs: the loop passes between two looks at the clock (a scalar-only `while` loop counts one per 1,024 passes). Unset, it adapts so the looks come every 1/64 to 1/16 of the slice |
| `RUSP_PG_PIPELINE`, `RUSP_MYSQL_PIPELINE` | `32`, `8` | statements pipelined per round trip |
| `RUSP_DB_NOTICES` | | `1`: print the server's notices |
| `RUSP_DB_CHECKPOINT_MS` | `200` | SQLite WAL checkpoint interval in the master (`0`: left to each worker's COMMIT) |
| `RUSP_CHECKPOINTER` | in the master | `process`: run the WAL checkpointer in a child process of its own |
| `RUSP_WRITE_QUEUE` | | `1`: SQLite writers queue in arrival order |
| `RUSP_QUERY_CACHE` | `1` | `0`: no query cache in controller actions (identical model SELECTs of one action are otherwise read once; any write empties it) |
| `RUSP_WRITE_BATCH`, `RUSP_WRITE_BATCH_MAX` | , `64` | `1`: group commit of a loop's transactions; most per batch |
| `RUSP_MIGRATION_LOCK_TIMEOUT_MS` | `5000` | PostgreSQL/MySQL: how long a migration's DDL waits for a table lock before giving up (`lock_timeout`, MySQL `lock_wait_timeout` in whole seconds); `0` = the server's own setting ([deploy.md](deploy.md#migrations-beside-live-traffic)) |
| `RUSP_MIGRATION_LOCK_RETRIES` | `3` | PostgreSQL: a migration that timed out is rolled back and retried this many times, after 1, 2, 4 ... s |
| `RUSP_MIGRATION_LOCK_WAIT_S` | `600` | how long a server waits for another one that is migrating the same database (the migration lock) before its boot fails |

[data-layer.md](data-layer.md)

## Jobs, mail, storage, cache

| Variable | Default | |
|---|---|---|
| `RUSP_QUEUES` | every queue | queues the job runner takes, in order (`critical,default,*`) |
| `RUSP_JOBS_EAGER` | | `1`: start the job runner at boot |
| `RUSP_JOBS_ADAPTER` | `database` | `redis`: the Redis job queue |
| `RUSP_JOBS_REDIS_URL`, `RUSP_JOBS_NAMESPACE` | | Redis for jobs |
| `RUSP_SCHEDULE_TZ` | `UTC` | time zone of `config/schedule.rb` |
| `RUSP_MAIL_DELIVERY` | `log` (`inbox` in a development build that mounts `Rusp::Mailbox`) | `smtp`, `log`, `file`, `test`, `inbox`, or a provider |
| `SMTP_HOST`, `SMTP_PORT`, `SMTP_USER`, `SMTP_PASSWORD`, `SMTP_TLS`, `SMTP_DOMAIN` | , , , , `auto`, `rusp` | SMTP delivery ([deploy.md](deploy.md#production-settings)); `SMTP_DOMAIN` is the name the client gives in EHLO (`smtp_settings` `domain:`) |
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
| `RUSP_CABLE_PING_MS` | `3000` | ping interval (`0` = off); under `rusp server` `30000` unless the app has Turbo's or Action Cable's own consumer (`turbo_stream_from`, `createConsumer`), so an idle page's live-reload socket hears one heartbeat every 30 s |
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
| `SPINEL` | the Spinel compiler to use; wins over the pinned one in `~/.cache/rusp/spinel` for every stage (the revision check, the analysis, the compile, and the Fluxpinel beside it that the development commands run), says so in one line (`spinel  PATH (overrides rusp.lock's REV)`), and is checked against `rusp.lock` ([tooling.md](tooling.md#pinning-spinel)) |
| `RUSP_SPINEL_UNLOCKED` | `1`: build with a Spinel that is not the one `rusp.lock` pins (a warning; the lock is unchanged) |
| `RUSP_INCREMENTAL` | `0`: no incremental compile in `rusp build --dev` |
| `RUSP_BUILD_JOBS` | `1` | `rusp build` (a release build) compiles the C as one unit: the smallest binary (hello 50 KB, page and CRUD 233 KB smaller than split), 1.1-3x the compile time; `N`: in N parts in parallel, `0`: split when the C is 4 MB or more. `rusp server`, development and test builds always compile in parallel, so the edit-reload loop is not slowed |
| `RUSP_TASKS_BINARY` | unset: `1` for an app with `Rusp::DB.readonly = true`, else `0` | `1`: a database app's release build is two binaries, the server without migrations and `bin/<app>-tasks` with them and the `db:` commands ([deploy.md](deploy.md)) |
| `RUSP_SKIP_SPINEL_CHECK` | `1`: no warning when Spinel is not the pinned revision |
| `RUSP_GEMS_PROBE_TIMEOUT` | how long one gem's Spinel probe may run, in seconds (`rusp gems:check`, the first `rusp build` with the gem, `rusp convert`; default `1800`, `0`: no limit): a gem Spinel has not finished with by then is commented out (in `rusp convert`) or refused, as "did not finish", and probed again next time |
| `RUSP_DB_ADAPTERS` | compile these database clients in (`postgresql,mysql2`) |
| `RUSP_TLS` | `1`: compile TLS termination into the server (it loads the system's OpenSSL when started with `RUSP_TLS_CERT`) |
| `RUSP_LOG_FORMAT` | `json`: compile the C formatter of JSON request logs in (as `config.log_format = :json` does; a release build of an app with a database always has it); without it `RUSP_LOG_FORMAT=json` at run time makes the same lines in Ruby |
| `RUSP_FTS5`, `RUSP_JOBS`, `RUSP_MAILER`, `RUSP_WEBSOCKETS` | `1`: compile full-text search, the job queue, the mailer or WebSockets in even when the app does not seem to use them |
| `RUSP_RELATION_RECORDS` | | `1`: compile a relation's Array methods (`posts[0]`, `posts.join`, `posts + others`, ...) in even when no code seems to call one on a relation; `0`: leave them out (docs/data-layer.md) |
| `RUSP_TEMPLATES`, `RUSP_SESSIONS`, `RUSP_UPLOADS` | `1`: compile templates, cookies/session/flash/CSRF tokens or multipart uploads in even when detection finds no use of them (`rusp build --report` lists what it left out). Left out, a call raises `Rusp::Error` naming the setting, and a multipart request is a 400 |
| `RUSP_COROUTINES`, `RUSP_LIVE`, `RUSP_TURBO`, `RUSP_REDIRECTS` | `1`: compile parked requests, live views, turbo streams or redirect routes into a release build even when no file of the program names them. Left out by default: parked requests for an app with no database and no park point (`RUSP_PARK=1` at run time is then ignored, with a warning), live views without `app/live`, `app/components` or a `Live` class, turbo streams without `turbo_stream`, `Turbo`, broadcasts or a `.turbo_stream` template, redirect routes without a `redirect(...)` route; hello is ~200 KB smaller with these and `RUSP_REQUEST_LOG` |
| `RUSP_PREEMPT` | `0`: build without Spinel's counted polls (`--poll-hook`), which `rusp build` asks for when the Spinel has them and the app runs requests on coroutines (`RUSP_PREEMPT_MS`) |
| `RUSP_REQUEST_LOG` | `1`: compile the multi-line request log (Started / Processing / Completed, SQL and template lines, the instrumentation events) into a release build; it is in when `RUSP_LOG=1` at build time, when `config.log_requests = true` is set for production (or in `config/application.rb`, an initializer), or when the program subscribes to events (`Rusp.subscribe`, `ActiveSupport::Notifications`). Left out, `RUSP_LOG=1` at run time logs one line per request, as the JSON format does |
| `RUSP_OFFLINE` | `1`: compile the offline layer in ([offline.md](offline.md)) without `app/views/pwa` or a `Rusp.offline` call |
| `RUSP_EXPORT_ALL` | `1`: export every symbol of the binary (macOS) |
| `RUSP_DIRECT_BIND` | on (macOS release builds) | `0` (at `rusp build`): bind every import of the binary to libSystem, as compilers do by default. On, each import is bound to the system library that exports it (libsystem_c, libsystem_kernel, ...), from the SDK's own list, which spares dyld a search through the ~40 libraries libSystem re-exports for every import before the program's first line (hello: ~8 M instructions of a ~25 M start). A binary is bound to the libraries of the macOS it was built for: a later macOS that moved one of its functions to another system library would refuse to start it ("Symbol not found"); rebuild it, or build with `RUSP_DIRECT_BIND=0` |
| `RUSP_CACHE_DIR` | the per-version cache of the `rusp` gem: SQLite (default `~/.cache/rusp/<version>`; before 0.1.0.alpha4 also the framework and the compiled command; [tooling.md](tooling.md#installing-the-cli)) |
| `RUSP_INTEGRATIONS_PATH` | more directories to find integrations in |
| `RUSP_VITE_PORT` | `rusp server`: the port of the frontend's Vite dev server (default: `config/vite.json`'s development `port` when the app has one, else 5173) |
| `RUSP_INTERPRETER` | the Fluxpinel interpreter the development commands run the app on (`rusp server`, `console`, `test`, `runner`, `routes`, the db: tasks) |
| `RUSP_LIVE_RELOAD` | `rusp server` sets it to `1`: development pages get the live-reload client, which hears each change over one WebSocket, pushed, and asks nothing while idle (stylesheets swapped, templates and Ruby morphed in with Turbo, Stimulus controllers registered again, live views rendered again with their state, errors shown and cleared without a refresh; [tooling.md](tooling.md#the-development-loop-in-the-browser)). `0` before `rusp server` turns it off. A release build has none of it |
| `RUSP_LIVE_TRACKING` | `0`: live views without change tracking: every slot outside loops is evaluated on every render and compared by its hash, as before change tracking ([views-and-frontend.md](views-and-frontend.md#change-tracking)) |
| `RUSP_HOT_VIEWS` | `0`: `rusp server` reloads the whole app after a template, stylesheet, script, image, font or method edit too, instead of loading the views and the edited methods in place and serving stylesheets, scripts, images and the rest of `app/assets/` and `public/` from disk |
| `RUSP_ISEQ_CACHE` | `0`: the `rusp` command compiles its own Ruby (cli/, lib/) on every run instead of reading it back from `<cache>/iseq/`, where the first run keeps it (about 60 ms less per command) |
| `RUSP_PRELOAD` | on from a terminal, off in CI | the app's preloader, which runs warm development commands in about a millisecond ([tooling.md](tooling.md#the-preloader-warm-commands-in-a-millisecond)): `0` runs every command without it and starts none; `1` starts it without a terminal too, and in CI |
| `RUSP_PRELOAD_IDLE` | `1800` | seconds without a command after which the preloader stops (`rusp stop` stops it at once) |
| `RUSP_PRELOAD_DEBUG` | | `1` (set when the preloader starts): what it does -- kept answers, forks, the waiting `rusp server` app -- in `tmp/rusp_preload/log` |
| `RUSP_DEV_CHECK` | `0`: `rusp server` doesn't run the language server's checks (undefined methods and constants, wrong arity...) once the app serves and on each change. While they find an error, every request gets their error page |
| `RUSP_MAINTENANCE_FILE` | where `rusp down` writes the maintenance file |
| `RUSP_TEST_DATABASE` | `rusp test`: a database file instead of memory |
| `RUSP_NEW_CREDENTIALS` | `rusp new`: a directory whose `master.key` and `credentials.yml.enc` the new app gets instead of fresh ones, so apps generated alike are the same files (Rusp's own test suites set it: their builds then come from the test build cache, [tooling.md](tooling.md#tiers-and-the-build-cache)) |

## Terminal output

The `rusp` command colours its output (the status column of the
generators, `rusp check`'s checklist, errors) only when it writes to a
terminal; a file, a pipe and `--json` output carry no escape codes. Its
marks and frames (✓ ✗ ╭─╮) need a UTF-8 locale (`LC_ALL`, `LC_CTYPE` or
`LANG`); under any other locale the same output is plain ASCII.

| Variable | |
|---|---|
| `NO_COLOR` | set (to anything but an empty value): no colour ([no-color.org](https://no-color.org)) |
| `RUSP_NO_COLOR` | the same, for `rusp` alone |
| `RUSP_TRACE` | `1` (or `--trace` on the command): an app error that stops a command (`rusp db:migrate`, `runner`, `routes`, `test`, `console`) shows Ruby's full backtrace, through the generated files in tmp/rusp/, instead of the message, the app file and line, the code around it and a hint |

## Installing and upgrading

Read by `rusp check --fix`, the one command that downloads or builds the
toolchain (Spinel, SQLite, the adapter gems, the language server, Rusp's C
for Fluxpinel), by `rusp upgrade`, `rusp spinel:install` and the gem's
launcher ([tooling.md](tooling.md#installing-the-cli)):

| Variable | Default | |
|---|---|---|
| `RUSP_TOOLCHAIN_URL` | the GitHub release of the version | where the assets are downloaded from instead (an https mirror, or `file:///dir`); `{version}` in it is the version; the checksums still come from the gem |
| `RUSP_SPINEL_REPO` | the pinned repository (`SPINEL_VERSION`, `rusp.lock`) | where Spinel is cloned from when it is built from source (a mirror, a local checkout); the pin still names the repository recorded |
| `RUSP_DOWNLOAD_RATE` | | the most bytes a second a download takes (a shared link) |
| `RUSP_SPINEL_CACHE` | `~/.cache/rusp/spinel` | where Spinel builds live, one directory per revision |
| `XDG_CACHE_HOME` | `~/.cache` | the base of both caches |
| `RUSP_NO_DOWNLOAD` | | `1`: `rusp check --fix` downloads nothing either, and stops saying what is missing (install from a directory instead: `rusp check --fix --from DIR`); every other command downloads nothing anyway |
| `RUSP_TOOLCHAIN_FIX` | | set to `1` by `rusp check --fix` for the `rusp routes` and scratch-app `rusp db:version` it runs to compile Rusp's C for Fluxpinel (those commands may then compile it); not meant to be set by hand |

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
RubyGems' paths, `File::PATH_SEPARATOR`-separated), `RUSP_NESTED` (a
`rusp` command run by another, which says the time instead),
`RUSP_STARTED_AT` (when the command started, for `rusp console`'s
"ready in"), `RUSP_PRELOADED`, `RUSP_PRELOAD_EXE`, `RUSP_PRELOAD_FALLBACK`
and `RUSP_PRELOAD_SERVER` (a command run by the app's preloader, the
launcher its client falls back on, a command the client handed back, a
preloader started by `rusp server`), `RUSP_HOLD` (the app the preloader
starts ahead of the next `rusp server`, waiting before it opens its
socket), `RUSP_MIGRATE_DRY` and `RUSP_MIGRATE_NEXT` (the preloader's
db:migrate that applies nothing and answers only when nothing is
pending; where a db:migrate that applied migrations writes what the next
one will say), `RUSP_CONSOLE_ARGV`
(`rusp console`'s arguments, for `reload!`), `RUSP_CONSOLE_ENV` (the
GEM_HOME, GEM_PATH and IRB_COMPLETOR `rusp console` replaced for its
Fluxpinel, which `reload!` puts back), `RUSP_CLI_REPORT` (`1`: the app
Fluxpinel runs reports an error that stops it as `rusp` does,
lib/rusp/support/cli_report.rb), `RUSP_SQLITE_DIR` (where
`rusp` compiled SQLite), `SPINEL_WORKERS` (the runtime's thread count).
`RUSP_TEST_PORT`, `RUSP_TEST_DEBUG`, `RUSP_TEST_ENGINE`, `RUSP_TEST_WORK`, `RUSP_TEST_SUITE`, `RUSP_TEST_OPT`, `RUSP_TEST_BUILD_CACHE`, `RUSP_TEST_BUILD_WRAP`, `RUSP_TEST_CACHED_ONLY` (script/test, [tooling.md](tooling.md#tiers-and-the-build-cache)), `RUSP_LSP_TEST_SPINEL`, `RUSP_LSP_TEST_CMD` and `RUSP_FOOTPRINT_KEEP` (keep the dev-footprint test's app) are read by Rusp's own test suites.
`RUSP_RELEASE_WORK` (the work directory of `script/release_build.sh`,
default `tmp/release`: the pinned Spinel and the static libraries Fluxpinel
links) and `RUSP_RELEASE_UNCHECKED` (`1`: the release scripts skip the
check that the fork tags the pin, for an offline dry run) are read by the
release scripts.
`RUSP_DEV_CHECK_LOG` (set by `rusp server`): the file a reload's boot check
writes its output to, which the development error page shows.
`RUSP_TAILWIND_WATCHING` (set by `rusp server` while the Tailwind CLI's watcher
runs: its builds leave `app/assets/builds/tailwind.css` to the watcher),
`RUSP_GEMS_PROBE` and `RUSP_GEMS_PROBE_DIRS` (`rusp gems:check` probing a gem
with Spinel), `RUSP_TZ_FROM_SYSTEM` (the time zone came from the system, not
`TZ`), and `RUSP_VITE_MANIFEST`, `RUSP_VITE_ORIGIN`, `RUSP_VITE_OUT_DIR`,
`RUSP_VITE_ROOT`, `RUSP_VITE_USER_CONFIG` (what `rusp` hands the Vite build) are
also Rusp's own. `RUSP_ASSET_EXTRAS`, `RUSP_ERROR_PAGES` and `RUSP_SPA` are
constants `rusp build` compiles in (`-D`) from what the app uses, not variables.
