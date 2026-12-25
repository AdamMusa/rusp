# Rusp

## About Rusp

Rusp is a Ruby full-stack web framework built on top of
[Spinel](https://github.com/matz/spinel), the ahead-of-time Ruby compiler.
It is designed from the ground up for Spinel's compilation model: you write
your application in Ruby (models, controllers, views, background jobs and
real-time channels), and your code and the framework become a single native
executable.

### Concurrent from the ground up

- Every worker runs a non-blocking event loop (kqueue on macOS, epoll on
  Linux), one worker per CPU core, each serving thousands of connections at
  once.
- Long-lived connections (WebSockets, server-sent events, streamed
  responses and file downloads) never hold up other requests.
- Workers are started as load grows and stopped again when the server is
  idle.

### Fault tolerant

- A supervisor process watches every worker and job runner, and restarts
  any that crashes, with backoff. A crash only affects the requests that
  worker was serving.
- Deploys are zero-downtime: on `SIGHUP` the new build is checked before it
  takes over, the listening socket is never closed, and in-flight requests
  finish on the old workers.
- Shutdown is graceful, and WebSocket clients are told to reconnect to the
  new workers.

### Real time

- Rusp's own WebSocket channels: clients subscribe to a channel, the
  channel streams from named streams, receives messages and transmits
  replies, and a broadcast reaches every subscriber, across workers and
  across servers through the database or Redis.
- Presence: track who is connected to a channel, with join and leave
  updates pushed to every subscriber.
- Live components that re-render on the server and update the page in
  place, plus Turbo Streams and server-sent events.

Rusp includes everything needed to build a database-backed web application:

- **Routing**: resources, nested routes, namespaces, constraints and named
  route helpers.
- **Models**: an ORM with migrations, validations, callbacks,
  associations, scopes, transactions and full-text search, on SQLite,
  PostgreSQL or MySQL, including multiple databases.
- **Controllers**: filters, strong parameters, sessions, cookies, flash,
  streaming responses and file downloads.
- **Views**: ERB templates, layouts, partials, components, form helpers,
  i18n, Turbo Streams and Frames, and live components.
- **Real time**: WebSocket channels, presence, live components and
  server-sent events.
- **Jobs and mail**: background jobs, batches, chains and scheduling;
  sending mail over SMTP and receiving inbound mail.
- **Security and accounts**: an authentication generator (passwords,
  magic links, two-factor, OAuth, API tokens), authorization policies,
  CSRF protection, secure headers, rate limiting and encrypted credentials.
- **Operations**: an admin panel, a telemetry dashboard, health checks,
  structured logging and file storage on disk or S3-compatible services.

Deploying a Rusp application means copying one file to the server. No Ruby
installation, gems or system libraries are needed there.

## Getting Started

Coming from Rails? [Coming from Rails](docs/coming-from-rails.md) lists the few things that are new.

Rusp needs macOS or Linux, Ruby (to install the `rusp` command), a C
compiler, and Spinel. Install Spinel at the revision Rusp is verified with
(`rusp --version` prints it), and point Rusp to it:

```sh
git clone https://github.com/matz/spinel ~/spinel
(cd ~/spinel && git checkout 76523c459a8b && make deps && make)
export SPINEL=~/spinel/spinel    # add this line to your shell profile
```

Install Rusp, then create and run an application:

```sh
gem install rusp
rusp new blog
cd blog
rusp generate scaffold Post title:string body:text published:boolean
rusp server       # builds the app and serves it at http://localhost:3000
```

The first `rusp` command compiles the `rusp` command itself with Spinel
(about a minute, once) and caches it in `~/.cache/rusp/<version>`. Your
applications and their builds stay in their own folders. `rusp doctor`
checks Spinel, the C compiler and the app.

Build the release executable to deploy:

```sh
rusp build        # writes bin/blog
```

To create a JSON API backend for a JavaScript or mobile frontend:

```sh
rusp new chat --api
```

## Documentation

- [Routing](docs/routing.md)
- [Models and databases](docs/data-layer.md)
- [Views and frontend](docs/views-and-frontend.md)
- [HTTP, files and security](docs/http-and-files.md)
- [APIs](docs/api.md)
- [Jobs, mail and other services](docs/app-services.md)
- [Admin panel](docs/admin.md)
- [Telemetry and dashboard](docs/telemetry-and-dashboard.md)
- [Security](docs/security.md)
- [Tooling, tests and the CLI](docs/tooling.md)
- [Deployment](docs/deploy.md)
- [Feature overview](docs/feature-matrix.md)
- [Benchmarks](docs/benchmarks.md)

## Status

Rusp is pre-release software under active development. Its APIs may still
change between versions.

## Contributing

Bug reports and pull requests are welcome on GitHub at
https://github.com/AdamMusa/rusp. To work on Rusp itself, build the `rusp`
command from a clone (with Spinel installed as above) and run the test
suite before sending a change:

```sh
git clone https://github.com/AdamMusa/rusp
cd rusp
SPINEL=~/spinel/spinel cli/build.sh      # builds this checkout's rusp command into bin/rusp
SPINEL=~/spinel/spinel test/run_all.sh
```

`bin/rusp` uses the framework in the clone, so put the clone's `bin/` first
on your `PATH` (or call it by path) to try a change in an app.
[docs/tooling.md](docs/tooling.md) describes the tests and how the gem is
built and released.

## Security Vulnerabilities

If you find a security vulnerability in Rusp, please report it privately
rather than in a public issue. [docs/security.md](docs/security.md) describes
Rusp's security model.

## License

Rusp is open-source software licensed under the [MIT license](LICENSE).
