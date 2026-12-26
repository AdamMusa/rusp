<p align="center"><img src="site/public/favicon.svg" width="96" alt="Rusp"></p>

<p align="center">
<a href="https://rubygems.org/gems/rusp"><img src="https://img.shields.io/gem/dt/rusp" alt="Total Downloads"></a>
<a href="https://rubygems.org/gems/rusp"><img src="https://img.shields.io/gem/v/rusp" alt="Latest Version"></a>
<a href="https://github.com/AdamMusa/rusp/releases"><img src="https://img.shields.io/github/v/release/AdamMusa/rusp" alt="Latest Release"></a>
<a href="LICENSE"><img src="https://img.shields.io/github/license/AdamMusa/rusp" alt="License"></a>
</p>

## About Rusp

Rusp is a Ruby full-stack web framework built on top of
[Spinel](https://github.com/matz/spinel). You write your application in the
Ruby you already know, organized the way you already know, and Rusp turns it
into a single native executable you can copy to any server. Rusp takes care
of the work most web applications share, such as:

- [Simple, fast routing](docs/http-and-files.md#routing).
- [Models, migrations and queries](docs/data-layer.md) on SQLite, PostgreSQL or MySQL.
- [Views, components and live updates](docs/views-and-frontend.md).
- [WebSocket channels and presence](docs/views-and-frontend.md#websocket-channels).
- [Background jobs, mail and scheduling](docs/app-services.md).
- [Authentication, authorization and secure defaults](docs/security.md).
- [An admin panel](docs/admin.md) and [a telemetry dashboard](docs/telemetry-and-dashboard.md).
- [Zero-downtime deploys of one file](docs/deploy.md).
- [Fault tolerance](docs/fault-tolerance.md): a supervision tree that replaces whatever crashes with a fresh process.

Every worker runs a non-blocking event loop, a supervisor replaces any worker
that crashes, and the server keeps answering while you deploy.

## Learning Rusp

Rusp follows Rails' conventions, so you learn the framework from the
[Rails Guides](https://guides.rubyonrails.org/). [Rusp and the Rails Guides](docs/rails-guides.md)
lists what differs, guide by guide, and what Rusp adds; everything else
works as the Rails Guides say. The [installation guide](docs/installation.md)
gets you to a running application, and the [guides](docs/) are the full
reference for Rusp's own APIs and settings.

## Contributing

Thank you for considering contributing to Rusp! Bug reports and pull requests
are welcome on [GitHub](https://github.com/AdamMusa/rusp).
[docs/tooling.md](docs/tooling.md) explains how to build the `rusp` command
from a clone and run the test suite.

## Security Vulnerabilities

If you discover a security vulnerability in Rusp, please report it privately
through GitHub rather than in a public issue. All security vulnerabilities
will be promptly addressed. [docs/security.md](docs/security.md) describes
Rusp's security model.

## License

Rusp is open-source software licensed under the [MIT license](LICENSE).
