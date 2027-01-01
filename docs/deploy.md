# Deploying a Rusp app

A Rusp app is one executable (`bin/<app>`) plus a SQLite database file.
Deploying is copying the binary to a Linux server and running it under a
supervisor. TLS is terminated by a reverse proxy, or by the binary itself
(see [TLS in the binary](#tls-in-the-binary)). A JavaScript frontend (React,
Vue, Svelte through Vite) is inside the binary too: the server needs no
Node, no `node_modules` and no `dist/` (docs/views-and-frontend.md#javascript-frameworks).

(Built with `RUSP_TASKS_BINARY=1`, a database app is two binaries:
`bin/<app>`, the server, about 410 KB smaller, and `bin/<app>-tasks`,
which holds the migrations and the `db:` commands. The server runs the
tasks binary at boot when migrations are pending, and `bin/<app> db:...`
execs it. Ship both. This is for size-critical deployments; the default
is the one binary, except for an app whose config sets
`Rusp::DB.readonly = true`: it never migrates when it serves, so its
build makes both unless `RUSP_TASKS_BINARY=0`, and the server alone is
enough to serve.)

## Production settings

A release binary runs as `production` when `RUSP_ENV` is unset (set it
anyway, or to another environment such as `staging`). The environment's
file, `config/environments/production.rb`, is compiled into the binary
and runs at boot:

```ruby
Rusp.configure do |config|
  config.hosts = ["shop.example.com"]
  config.force_ssl = true
  config.action_mailer.delivery_method = :smtp
end
```

Every setting there is one of the environment variables below, filled
only when the server's environment does not set it: **environment
variables override the config file, which overrides the defaults**. So
the file holds the app's production defaults, the server's environment
(systemd's `Environment=`, `docker run -e`) changes one without a
rebuild, and `bin/<app> config` shows what is in effect and where each
value came from (docs/tooling.md#environments-and-configuration).
Secrets stay out of config files (the binary carries them).

What changes in production:

| | development | production |
|---|---|---|
| request logs | every request, Rails' development log: SQL with its source, templates and partials, times ([tooling.md](tooling.md#request-logs)) | off; `RUSP_LOG=1` turns on the info lines (Started, Processing, Parameters, Completed; one write per request) |
| error pages | for a browser, Rusp's error page with the details (the routes for a 404, the exception and backtrace for a 500); otherwise the text | `public/404.html`, `500.html`... (details in the log); `Internal Server Error` without them |
| `.env` | loaded | ignored |
| `SECRET_KEY_BASE` | a random secret kept in `tmp/development_secret.txt` | **required** (or `credentials[:secret_key_base]`): without it the server refuses to start (exit status 78), since a secret made at boot would break sessions and CSRF tokens at every restart; `SECRET_KEY_BASE_DUMMY=1` allows that for CI and benchmarks; see docs/security.md |
| database | `db/development.sqlite3` | `db/production.sqlite3` (or `DATABASE_PATH`) |

Environment (all optional except the secret):

| Variable | Default | |
|---|---|---|
| `PORT`, `HOST` | `3000`, `127.0.0.1` | keep `127.0.0.1` behind a proxy on the same host; `0.0.0.0` in a container |
| `RUSP_WORKERS` | one per core | worker processes; `0` = no supervisor (no reload, no restarts) |
| `SECRET_KEY_BASE` | | 64+ random hex chars (`openssl rand -hex 64`), or `Rusp.credentials[:secret_key_base]` copied into the environment |
| `RUSP_MASTER_KEY` (or `RAILS_MASTER_KEY`) | | the credentials key, if the app has `config/credentials.yml.enc` (or the environment's own `config/credentials/<env>.yml.enc`) |
| `DATABASE_PATH` | `db/<env>.sqlite3` | |
| `RUSP_LOG`, `RUSP_LOG_FORMAT=json`, `RUSP_LOG_LEVEL` | | JSON lines suit journald / Loki / CloudWatch; `RUSP_LOG=0` turns request logs off in development too |
| `RUSP_SHOW_EXCEPTIONS=1` | | exception details in error pages outside development (`0` hides them in development) |
| `RUSP_HOSTS`, `RUSP_FORCE_SSL=1` | | allowed Host headers (comma-separated, `.example.com` for subdomains); HSTS and Secure cookies |
| `RUSP_CACHE_STORE=sqlite` | `memory` | the cache shared by every worker |
| `RUSP_ASSET_HOST` | | prefix of asset URLs in tags (a CDN) |
| `RUSP_INERTIA_VERSION` | the frontend build's digest | Inertia's asset version, for Rusp's deprecated inertia_rails stand-in (the gem itself reads `config.version`) |
| `RUSP_TRUST_PROXY=1`, `RUSP_PROXY_HOPS` | 1 | use the `X-Forwarded-For` entry your proxy appended (the last, or the hops-th from the end) for `request.remote_ip` (rate limits) -- only behind a proxy you control |
| `RUSP_MIGRATE=0` | | do not run pending migrations at boot (run `bin/app db:migrate` yourself) |
| `RUSP_MAIL_DELIVERY=smtp`, `SMTP_HOST`, `SMTP_PORT`, `SMTP_USER`, `SMTP_PASSWORD`, `SMTP_TLS` | `log`; `SMTP_TLS=auto` | `SMTP_TLS`: `auto` (STARTTLS when offered), `starttls` (required), `tls` (implicit, port 465), `off`; TLS 1.3, or TLS 1.2 (ECDHE + AES-GCM) for servers without 1.3; the server's certificate is verified against the CA bundle (`SSL_CERT_FILE`) |
| limits: `RUSP_MAX_BODY_BYTES`, `RUSP_MAX_HEADER_BYTES`, `RUSP_MAX_CONNECTIONS`, `RUSP_HEADER_TIMEOUT_MS`, `RUSP_KEEPALIVE_TIMEOUT_MS`, `RUSP_WRITE_TIMEOUT_MS`, `RUSP_SHUTDOWN_GRACE_MS` | | |
| `RUSP_RECYCLE_MB`, `RUSP_RECYCLE_IDLE_S` | `4`, `10` | a worker idle that long with no connection, grown that much past its footprint after its first requests, is replaced by a fresh fork (hands a burst's memory back to the OS); `RUSP_RECYCLE_MB=0` = off (docs/performance-memory.md) |
| `RUSP_MAX_RESTARTS`, `RUSP_MAX_RESTARTS_WITHIN_S`, `RUSP_GROUP_COOLDOWN_S` | `5`, `10`, `10` | restart intensity per supervision group and the cool-down of a failed group (docs/fault-tolerance.md) |
| `RUSP_SUPERVISOR_FILE` | `tmp/supervisor.txt` | the state `bin/<app> supervisor` reads (`""`: none) |
| `SPINEL_GC_FULL_INTERVAL` | `2` | full collection every Nth cycle; set `8` for Spinel's adaptive cadence if a worker keeps a large heap (docs/performance-memory.md) |

Pending migrations run once before the workers fork, as the supervision
tree's first boot step (in a short-lived child of the master), and the
listening socket opens only after every boot step: a failing migration
stops the startup before anything is served (docs/fault-tolerance.md).
`bin/app db:rollback`, `db:seed`, `db:status` work on the server too.

## Building for Linux

Spinel produces a native binary for the machine it runs on, so build on (or
for) Linux: on the server itself (install Spinel at the revision in
Rusp's `SPINEL_VERSION`, which `rusp --version` prints, then `gem install
rusp`), in CI, or with the Dockerfile `rusp new`
writes (its first stage builds Spinel and Rusp, the second holds only the
binary). From macOS, `script/linux-test.sh` shows the whole Linux setup in
a Colima VM. SQLite is compiled into the binary (vendor/sqlite), and the
binary needs nothing else at run time: no OpenSSL (Rusp carries its own
AES-GCM, digests and TLS client). Apps that make HTTPS calls
(`rusp/http_client`) or send mail over STARTTLS read the system CA bundle
(`ca-certificates` on Debian/Ubuntu; `SSL_CERT_FILE` names another file).

## systemd

`/etc/systemd/system/shop.service`:

```ini
[Unit]
Description=shop (Rusp)
After=network.target

[Service]
User=shop
WorkingDirectory=/srv/shop
ExecStart=/srv/shop/shop
# Zero-downtime reload: see below.
ExecReload=/bin/kill -HUP $MAINPID
KillSignal=SIGTERM
# SIGTERM to the master alone: it stops its children in order (workers
# first, then the job runner, your services, the system group), and kills
# any that outlive their shutdown timeout (docs/fault-tolerance.md).
KillMode=mixed
TimeoutStopSec=30
Restart=always
RestartSec=1
# A boot refused for its configuration (a setting that does not parse, a
# TLS certificate or OpenSSL that cannot be loaded) exits 78: not restarted
RestartPreventExitStatus=78
Environment=RUSP_ENV=production PORT=3000 HOST=127.0.0.1
Environment=DATABASE_PATH=/srv/shop/db/production.sqlite3
Environment=RUSP_LOG=1 RUSP_LOG_FORMAT=json
EnvironmentFile=/srv/shop/env          # SECRET_KEY_BASE=..., RUSP_MASTER_KEY=... (mode 600)
NoNewPrivileges=true
ProtectSystem=strict
ReadWritePaths=/srv/shop/db /srv/shop/tmp
PrivateTmp=true
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
```

```sh
systemctl daemon-reload && systemctl enable --now shop
journalctl -u shop -f        # the JSON request log
```

## Zero-downtime deploys (SIGHUP)

```sh
scp bin/shop server:/srv/shop/shop.new
ssh server 'mv /srv/shop/shop.new /srv/shop/shop && systemctl reload shop'
```

`mv` replaces the file atomically (the running program keeps its old
inode). On SIGHUP the master:

1. runs `<binary> --check` (boots the new build -- routes, controllers,
   callbacks -- without listening); if it fails the reload is abandoned and
   the running version keeps serving;
2. re-executes the new binary in place: same PID (so systemd keeps
   tracking it), and the listening socket is inherited
   (`RUSP_LISTEN_FD`), never closed;
3. the new program runs pending migrations, forks its workers on that
   socket, then sends SIGTERM to the previous workers and job runner, which
   stop accepting, finish their in-flight requests and exit (within
   `RUSP_SHUTDOWN_GRACE_MS`). WebSocket clients get the subprotocol's
   `reconnect` hint and reconnect to the new workers.

Connections are accepted throughout: `test/ops_feature_test.rb` reloads
under load and checks that no request fails. Migrations must be compatible
with the old code for the few seconds both run (add columns before using
them; drop them a release later).

SIGTERM/SIGINT stop gracefully, in the supervision tree's reverse order.
A crashed worker, job runner or app child is restarted by the master
according to its restart policy and its group's strategy, with backoff and
a restart intensity: a group that keeps crashing is marked failed (logged,
`/up` answers 503) and retried after a cool-down. `bin/shop supervisor`
prints the tree. See docs/fault-tolerance.md.

## Load balancers and Kubernetes

A load balancer finds out that an instance is going away from its health
check, so its traffic keeps arriving for a few seconds after SIGTERM. In
Kubernetes the endpoint removal also races the signal. Set
`RUSP_DRAIN_DELAY_MS=5000`. On SIGTERM the server then keeps accepting
and serving for 5 s while `/up` answers **503 `DRAINING`** and every
response carries `Connection: close`, so clients reconnect elsewhere.
After that comes the usual drain: stop accepting, finish in-flight
requests within `RUSP_SHUTDOWN_GRACE_MS`, exit. Give the platform's stop
timeout room for both (`terminationGracePeriodSeconds`, `docker stop -t`,
systemd's `TimeoutStopSec`): delay + grace + a few seconds.

```yaml
# Kubernetes container spec
env:
  - { name: RUSP_DRAIN_DELAY_MS, value: "5000" }
  - { name: HOST, value: "0.0.0.0" }
readinessProbe: { httpGet: { path: /up, port: 3000 }, periodSeconds: 2, failureThreshold: 1 }
livenessProbe:  { httpGet: { path: /up, port: 3000 }, periodSeconds: 10, failureThreshold: 3 }
terminationGracePeriodSeconds: 20
```

(The liveness probe tolerates the drain: three failures at 10 s
intervals take longer than the delay.) Behind a proxy on the same host
with SIGHUP reloads (systemd above, Kamal's proxy), the listening socket
is never closed, so no delay is needed.

## Migrations beside live traffic

Every server runs pending migrations when it boots, so on PostgreSQL or
MySQL a fleet that deploys at once would migrate several times over. A
migration takes the **migration lock** (a PostgreSQL advisory lock, or
MySQL `GET_LOCK`, per database) and reads the applied versions only once
it holds it. The other servers wait (at most `RUSP_MIGRATION_LOCK_WAIT_S`,
600 s) and then find nothing left to do.

While a migration runs, its DDL waits at most
`RUSP_MIGRATION_LOCK_TIMEOUT_MS` (5 s) for a table lock. An `ALTER TABLE`
queued behind a long transaction makes every later query on that table
queue behind it, so an unbounded wait takes the site down. On PostgreSQL
the migration is rolled back whole (DDL is transactional there) and tried
again `RUSP_MIGRATION_LOCK_RETRIES` times (3), after 1, 2 and 4 s. If it
still cannot get the lock, the migration fails, the new release does not
boot, and the running one keeps serving. MySQL commits DDL statement by
statement, so a MySQL migration is not retried.

What the lock cannot make safe is up to the migration itself:

* add columns as nullable (or with a constant default) and backfill them
  in batches from a job, not in the migration;
* add a column before the code that uses it ships, and remove it a
  release after the code stops using it (both releases serve during a
  reload);
* PostgreSQL: rewriting a large table (changing a column's type) holds
  its lock for the whole rewrite. Do it as a new column and a backfill.

An index on a large table is built without blocking writes when the
migration runs outside a transaction:

```ruby
class AddIndexOnOrdersEmail < ActiveRecord::Migration
  disable_ddl_transaction!

  def change
    add_index :orders, :email, algorithm: :concurrently          # PostgreSQL: CREATE INDEX CONCURRENTLY
    # add_index :orders, :email, algorithm: :inplace, lock: :none  # MySQL: ALGORITHM=INPLACE LOCK=NONE
  end
end
```

`algorithm: :concurrently` inside a transaction (without
`disable_ddl_transaction!`) stops the migration with a message saying
so, as Rails does, before PostgreSQL would refuse it. SQLite ignores both
options. A migration without its transaction commits statement by
statement and is not retried after a lock timeout. If a concurrent build
fails, PostgreSQL leaves an invalid index behind: drop it
(`remove_index ..., algorithm: :concurrently`) and migrate again.

## Maintenance mode

```sh
bin/shop down --retry 60 --secret let-me-in --message "Back at 10:00" --allow /webhooks
bin/shop up
```

(`rusp down` / `rusp up` do the same from the app's directory in
development.) `down` writes `tmp/maintenance.json` in the server's working
directory (`RUSP_MAINTENANCE_FILE` names another path); every worker
checks for it once a second from its event loop's housekeeping tick, so
requests pay nothing for the feature. While the file exists:

* every request gets **503** with `Retry-After` (from `--retry`) and
  `Cache-Control: no-store`: `public/503.html` when the app has one, a
  small built-in page otherwise (showing `--message`), or
  `{"error": message, "status": 503}` for JSON clients;
* the health check (`/up`) keeps answering, so a load balancer does not
  pull the instance;
* paths under an `--allow` prefix pass (webhooks, a status page);
* visiting `/<secret>` sets an HttpOnly bypass cookie (an HMAC of the
  secret, 12 hours) and redirects to `/`: you can check the site before
  bringing it back.

The state is the file, not worker memory: a worker that is forked later
(a restart, or an idle worker recycled by the supervisor) picks it up within
a second too.

Use it around a migration that the old code cannot run against: `down`,
deploy and migrate, `up`. Background jobs keep running.

## Docker

`rusp new` writes a two-stage `Dockerfile`:

```sh
docker build -t shop --build-context rusp=/path/to/rusp .
docker run -d -p 3000:3000 -v shop-data:/data -e SECRET_KEY_BASE=$(openssl rand -hex 64) shop
```

The runtime image is `debian:bookworm-slim` with `libssl3` and the binary
(SQLite is compiled in), running as an unprivileged user with the database on the
`/data` volume and `HEALTHCHECK` on `/up`. `docker stop` sends SIGTERM:
in-flight requests finish.

## TLS in the binary

A server that faces clients with no proxy in front can terminate TLS
itself:

```sh
RUSP_TLS=1 rusp build          # or config.tls_certificate in config/environments/production.rb
                               # (a binary built without it refuses RUSP_TLS_CERT: exit 78)
RUSP_TLS_CERT=/etc/letsencrypt/live/shop.example.com/fullchain.pem \
RUSP_TLS_KEY=/etc/letsencrypt/live/shop.example.com/privkey.pem \
PORT=443 HOST=0.0.0.0 RUSP_FORCE_SSL=1 bin/shop
```

TLS 1.2 and 1.3, ALPN `http/1.1`, no renegotiation and no compression.
The records go through the system's OpenSSL (`libssl3` on Debian and
Ubuntu, Homebrew's `openssl@3` on macOS), which the server loads with
`dlopen` when it starts with a certificate. The binary itself links no
library, and the cryptography is the one the system patches
(`RUSP_TLS_LIB` names another library). A server without
`RUSP_TLS_CERT` never loads it, so release binaries still need nothing
outside the base system. With `RUSP_TLS_CERT` set and no libssl/libcrypto
3.x or 1.1.1 to load, the boot stops with exit status 78 and a message
that names what was tried and the package to install (`libssl3`,
`openssl-libs`, or Homebrew's `openssl@3`); the systemd unit above does
not restart on 78, and a reload keeps the running version. The master loads the
certificate once, before it forks; each worker's event loop accepts,
reads and writes through OpenSSL in C. `request.ssl?` is true.

Renewal: certbot (or any ACME client) renews the files, and a deploy
hook reloads the server (`systemctl reload shop`, i.e. SIGHUP). The
reload's `--check` loads the new certificate first, so a broken one
leaves the running server as it is. Binding port 443 as a non-root user
needs `AmbientCapabilities=CAP_NET_BIND_SERVICE` in the systemd unit.

What a proxy still adds: ACME without a cron job, HTTP/2 and 3, and
compression of dynamic responses. The production benchmark
(docs/production.md) measures both setups.

## TLS with Caddy

`/etc/caddy/Caddyfile`:

```
shop.example.com {
	encode zstd gzip
	reverse_proxy 127.0.0.1:3000 {
		health_uri /up
		health_interval 10s
		header_up X-Request-Id {http.request.uuid}
	}
}
```

Caddy obtains and renews the certificate, terminates TLS and HTTP/2/3, and
proxies HTTP/1.1 (with WebSocket upgrades) to Rusp. Run the app with
`HOST=127.0.0.1` and `RUSP_TRUST_PROXY=1` so `request.remote_ip` is the
client's address, and set `RUSP_LOG=1`: the `X-Request-Id` Caddy sends is
the id in Rusp's log line and in the response.

nginx works the same way (`proxy_pass`, plus `proxy_set_header Upgrade
$http_upgrade; proxy_set_header Connection "upgrade";` for WebSockets).

## Health and backups

* `GET /up` is 200 once the app booted: the `get "up" => "rusp/health#show"`
  line of `config/routes.rb`, with database and custom probes next to it
  (`health_probe :database`, `health_probe(:name) { ... }`, 503 when one
  fails; docs/modules.md#health-check). It is 503 too,
  with the reason, while a supervision group is failed (a crash loop past
  its restart intensity, docs/fault-tolerance.md).
* SQLite runs in WAL mode. Back up with `sqlite3 production.sqlite3
  ".backup '/backups/shop-$(date +%F).sqlite3'"` (safe while serving), or
  stream it with Litestream.

## Static export (GitHub Pages)

An app whose pages do not depend on the visitor (a documentation site, a
blog, a landing page) can also be published as plain files:

```sh
rusp export ../out                  # writes the site to ../out
rusp export ../out --base /myrepo   # for a site served under a path (https://user.github.io/myrepo/)
```

`rusp export DIR` builds the app (`bin/<app>`, with the exporter compiled
in) and runs `bin/<app> export DIR`, which boots the app and requests, in
process (no socket, as integration tests do), every GET route without a
`:param` or `*glob` segment, every file of `public/` (under its plain and
fingerprinted names), and the paths an `export_paths` block returns for
dynamic routes:

```ruby
# config/routes.rb
Rusp.export_paths { Article.all.map { |a| "/articles/#{a.slug}" } }
```

Every HTML page and stylesheet it gets is scanned for links (`href`,
`src`, `url(...)`) to paths of the same site, which are exported in turn,
so a page that is only linked to is written too. What is written:

| Response for | File |
|---|---|
| `/` | `DIR/index.html` |
| `/guides/routing` (no extension) | `DIR/guides/routing/index.html`, served at `/guides/routing/` |
| `/search.json`, `/site-1f2e3d4c5b6a7980.css` | the same name under `DIR` |
| a redirect | a small HTML page that forwards to the target |
| an unknown path, when the app answers it with an HTML 404 | `DIR/404.html` (static hosts serve it for missing files) |
| | `DIR/.nojekyll`, so GitHub Pages serves every file as it is |

`--base /PATH` prefixes root-relative URLs in the HTML (`href`, `src`,
`action`) and in the CSS (`url(...)`); JavaScript and JSON are written as
they are, so scripts that build URLs should take the site's root from
their own URL (`document.currentScript.src`). A link to a path of the site
that answers 404 or an error is a broken link: the exporter lists each one
with the page that links it and exits with status 1, so an export is also
a link check. Routes of Rusp itself (the health check, `rusp/*`
controllers) and other verbs are not exported, and nothing the visitor
sends (cookies, query strings, forms) reaches a static page.

To publish the export on GitHub Pages, push the directory's contents to
the branch Pages serves (for example `gh-pages`), or upload it with the
`actions/upload-pages-artifact` and `actions/deploy-pages` workflow actions;
choose the source under the repository's Settings, Pages. The site in
`site/` (Rusp's own documentation) is built this way: see
`test/site_feature_test.rb`.
