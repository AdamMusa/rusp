# Rusp

## What is Rusp?

Rusp is a Ruby full-stack web framework built on top of
[Spinel](https://github.com/matz/spinel), the ahead-of-time Ruby compiler.
It includes everything needed to create database-backed web applications:
routing, models and migrations, controllers, views, background jobs, mail,
WebSocket channels with presence, authentication and an admin panel.

You write your application in Ruby, organized the way you already know:
models in `app/models`, controllers in `app/controllers`, views in
`app/views`, routes in `config/routes.rb`. Rusp compiles your code and the
framework into a single native executable. Deploying means copying that one
file to a server, with no Ruby, gems or system libraries needed there.

Every worker runs a non-blocking event loop, a supervisor replaces any worker
that crashes, and deploys reload without dropping a request.

## Getting Started

Coming from Rails? [Coming from Rails](docs/coming-from-rails.md) lists the few things that are new.

1. Install [Spinel](https://github.com/matz/spinel) at the revision Rusp is
   verified with, and point Rusp to it:

   ```sh
   git clone https://github.com/matz/spinel ~/spinel
   (cd ~/spinel && git checkout 76523c459a8b && make deps && make)
   export SPINEL=~/spinel/spinel
   ```

2. Install Rusp:

   ```sh
   gem install rusp
   ```

3. Create a new application, where `myapp` is its name:

   ```sh
   rusp new myapp
   ```

4. Change into the application's directory and start the server:

   ```sh
   cd myapp
   rusp server
   ```

5. Open http://localhost:3000 and you'll see the welcome page.

6. When you're ready to deploy, `rusp build` writes the executable to
   `bin/myapp`.

Rusp runs on macOS and Linux, and needs a C compiler. `rusp doctor` checks
your setup.

## Documentation

The [guides](docs/) cover routing, models, views, jobs, real time, security,
testing and deployment.

## Contributing

Bug reports and pull requests are welcome on
[GitHub](https://github.com/AdamMusa/rusp). To work on Rusp itself:

```sh
git clone https://github.com/AdamMusa/rusp
cd rusp
cli/build.sh
test/run_all.sh
```

See [docs/tooling.md](docs/tooling.md) for how the tests and the gem are
built.

## Security Vulnerabilities

Please report security vulnerabilities privately rather than in a public
issue. See [docs/security.md](docs/security.md).

## License

Rusp is released under the [MIT License](LICENSE).
