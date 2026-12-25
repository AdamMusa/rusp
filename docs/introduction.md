# Introduction

## What is Rusp?

Rusp is a Ruby full-stack web framework built on top of
[Spinel](https://github.com/matz/spinel), the ahead-of-time Ruby compiler.
It is designed from the ground up for Spinel's compilation model: you write
your application in Ruby (models, controllers, views, background jobs and
real-time channels), and your code and the framework become a single native
executable.

Rusp is the Rails you already know: the same models, controllers, views,
routes, migrations, jobs, mailers and channels, written the way you write
them today. [Rusp and the Rails Guides](rails-guides.md) lists the few things
that are new.

## Concurrent from the ground up

- Every worker runs a non-blocking event loop (kqueue on macOS, epoll on
  Linux), one worker per CPU core, each serving thousands of connections at
  once.
- Long-lived connections (WebSockets, server-sent events, streamed
  responses and file downloads) never hold up other requests.
- Workers are started as load grows and stopped again when the server is
  idle.

## Fault tolerant

- A supervisor process watches every worker and job runner, and restarts
  any that crashes, with backoff. A crash only affects the requests that
  worker was serving.
- Deploys are zero-downtime: on `SIGHUP` the new build is checked before it
  takes over, the listening socket is never closed, and in-flight requests
  finish on the old workers.
- Shutdown is graceful, and WebSocket clients are told to reconnect to the
  new workers.

## Real time

- WebSocket channels with the Rails channel API (`subscribed`,
  `stream_from`, `transmit`, broadcasts) that speak the Action Cable wire
  protocol (the `actioncable-v1-json` subprotocol), so Action Cable
  clients connect unchanged. A broadcast reaches every subscriber, across
  workers and across servers through the database or Redis; the
  event-loop WebSocket server builds each broadcast frame once and corks
  writes ([views-and-frontend.md](views-and-frontend.md#websocket-channels)).
- Presence: track who is connected to a channel, with join and leave
  updates pushed to every subscriber.
- Live components that re-render on the server and update the page in
  place, plus Turbo Streams and server-sent events.

## Everything built in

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

## Status

Rusp is pre-release software under active development. Its APIs may still
change between versions.
