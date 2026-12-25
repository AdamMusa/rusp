<p align="center"><img src="site/public/favicon.svg" width="96" alt="Rusp"></p>

<p align="center">
<a href="https://rubygems.org/gems/rusp"><img src="https://img.shields.io/gem/v/rusp" alt="Gem Version"></a>
<a href="LICENSE"><img src="https://img.shields.io/github/license/AdamMusa/rusp" alt="License"></a>
</p>

## About Rusp

Rusp is a Ruby full-stack web framework built on top of
[Spinel](https://github.com/matz/spinel). You write your application in the
Ruby you already know, organized the way you already know, and Rusp turns it
into a single native executable you can copy to any server. Rusp takes care
of the work most web applications share, such as:

- [Simple, fast routing](docs/routing.md).
- [Models, migrations and queries](docs/data-layer.md) on SQLite, PostgreSQL or MySQL.
- [Views, components and live updates](docs/views-and-frontend.md).
- [WebSocket channels and presence](docs/introduction.md#real-time).
- [Background jobs, mail and scheduling](docs/app-services.md).
- [Authentication, authorization and secure defaults](docs/security.md).
- [An admin panel](docs/admin.md) and [a telemetry dashboard](docs/telemetry-and-dashboard.md).
- [Zero-downtime deploys of one file](docs/deploy.md).
- [Fault tolerance](docs/fault-tolerance.md): a supervision tree that replaces whatever crashes with a fresh process.

Every worker runs a non-blocking event loop, a supervisor replaces any worker
that crashes, and the server keeps answering while you deploy.

## Learning Rusp

The [installation guide](docs/installation.md) gets you from `gem install rusp`
to a running application in a few minutes. The [guides](docs/) then cover
every part of the framework, from routing to deployment.

Coming from Rails? [Coming from Rails](docs/coming-from-rails.md) lists the few things that are new.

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
