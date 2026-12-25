# Rusp

## About Rusp

Rusp is a full-stack web framework for Ruby, built on top of
[Spinel](https://github.com/matz/spinel), the ahead-of-time Ruby compiler.
Rusp is designed from the ground up for Spinel's compilation model: you
write your application in Ruby (models, controllers, views, background jobs
and real-time channels), and your code and the framework become a single
native executable.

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
- **Real time**: WebSocket channels over the actioncable-v1-json subprotocol, with
  broadcasting across workers.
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

Rusp needs macOS or Linux, a C compiler, and Spinel:

```sh
git clone https://github.com/matz/spinel
(cd spinel && make deps && make)

git clone https://github.com/AdamMusa/rusp
cd rusp
SPINEL=$PWD/../spinel/spinel cli/build.sh    # builds the rusp command into bin/rusp
```

Create and run an application:

```sh
rusp new blog
cd blog
rusp generate scaffold Post title:string body:text published:boolean
rusp server       # builds the app and serves it at http://localhost:3000
```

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
https://github.com/AdamMusa/rusp. Please run the test suite before sending a
change:

```sh
SPINEL=/path/to/spinel test/run_all.sh
```

## Security Vulnerabilities

If you find a security vulnerability in Rusp, please report it privately
rather than in a public issue. [docs/security.md](docs/security.md) describes
Rusp's security model.

## License

Rusp is open-source software licensed under the [MIT license](LICENSE).
