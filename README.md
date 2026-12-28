<p align="center"><img src="site/public/icon.svg" width="96" alt="Rusp"></p>

<p align="center">
<a href="https://github.com/AdamMusa/rusp/actions/workflows/ci.yml"><img src="https://github.com/AdamMusa/rusp/actions/workflows/ci.yml/badge.svg" alt="Tests"></a>
<a href="https://rubygems.org/gems/rusp"><img src="https://img.shields.io/gem/dt/rusp" alt="Total Downloads"></a>
<a href="https://rubygems.org/gems/rusp"><img src="https://img.shields.io/gem/v/rusp" alt="Latest Version"></a>
<a href="https://github.com/AdamMusa/rusp/releases"><img src="https://img.shields.io/github/v/release/AdamMusa/rusp" alt="Latest Release"></a>
<a href="LICENSE"><img src="https://img.shields.io/github/license/AdamMusa/rusp" alt="License"></a>
<a href="https://github.com/sponsors/AdamMusa"><img src="https://img.shields.io/github/sponsors/AdamMusa?label=Sponsor&logo=GitHub" alt="Sponsor"></a>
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
- [Offline support](docs/offline.md): apps that keep working without the network and sync when it is back.
- [Background jobs, mail and scheduling](docs/app-services.md).
- [Authentication, authorization and secure defaults](docs/security.md).
- [An admin panel](docs/admin.md) and [a telemetry dashboard](docs/telemetry-and-dashboard.md).
- [Zero-downtime deploys of one file](docs/deploy.md), and [what running in production takes](docs/production.md).
- [Fault tolerance](docs/fault-tolerance.md): a supervision tree that replaces whatever crashes with a fresh process.

Every worker runs a non-blocking event loop, a supervisor replaces any worker
that crashes, and the server keeps answering while you deploy.

## Getting Started

Rusp 0.1.0.alpha4 is an alpha, for testing: please report what you find at
[GitHub issues](https://github.com/AdamMusa/rusp/issues).

You need macOS, Linux or Windows with WSL2 ([Windows](docs/installation.md#windows)),
Ruby (to install the gem) and a C compiler (`xcode-select --install` on
macOS, `build-essential` on Debian and Ubuntu, and in WSL2's Ubuntu).

```sh
gem install rusp --pre  # an alpha: --pre installs prereleases
rusp new myapp          # downloads the app's database adapter (SQLite by default), once
cd myapp
rusp server             # downloads Spinel the first time; or: rusp s -- http://localhost:3000, reloads on save
```

When you're ready to deploy:

```sh
rusp build              # writes bin/myapp: one executable, nothing else to install
```

Copy `bin/myapp` to a server and run it. `rusp check` tells you if anything in
your setup or your app needs attention.

## Rails developers, you're at home

Your app has `app/models`, `app/controllers`, `app/views` and `config/routes.rb`.
Models are ActiveRecord-style, with migrations, validations, associations and
scopes; controllers have filters and strong parameters; views are ERB with
partials and helpers. Every `rails` command has a `rusp` counterpart:
`rusp generate scaffold`, `rusp db:migrate`, `rusp console`, `rusp routes`.
So you already know most of Rusp.

What's new to learn is short: a few rules that let Spinel compile your app
(no runtime metaprogramming, gems that compile with Spinel), and what Rusp
adds on top, such as one-binary deploys, the supervision tree, live
components and presence. [Rusp and the Rails Guides](docs/rails-guides.md)
lists exactly what differs, guide by guide.

## Learning Rusp

Rusp follows Rails' conventions, so you learn the framework from the
[Rails Guides](https://guides.rubyonrails.org/). [Rusp and the Rails Guides](docs/rails-guides.md)
lists what differs, guide by guide, and what Rusp adds; everything else
works as the Rails Guides say. The [installation guide](docs/installation.md)
gets you to a running application, and the [guides](docs/) are the full
reference for Rusp's own APIs and settings.

## Sponsor

Rusp is free and open source, and it moves fast: native Windows, a full LSP,
Rusp Live, Spinel work upstream, and benchmarks against C, Rust, Go, Bun and
Elixir, all in a few weeks. Much of that work is done with AI coding tools
(Claude), and those cost real money every day.

If Rusp saves you time, or your company runs on it, please
[sponsor its development on GitHub](https://github.com/sponsors/AdamMusa).
Sponsorships pay for the AI tooling and compute that build Rusp, and keep it
free for everyone.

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
