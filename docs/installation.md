# Installation

Rusp 0.1.0.alpha4 is an alpha, for testing; please report what you find at
https://github.com/AdamMusa/rusp/issues.

1. Install Rusp (an alpha: `--pre` installs prereleases):

   ```sh
   gem install rusp --pre
   ```

   The gem is the `rusp` command and the framework, in Ruby (about 1 MB).
   What is compiled for your platform is downloaded the first time a
   command needs it, each piece checked against the checksums the gem
   carries.

2. Create a new application, where `myapp` is its name. `rusp new`
   downloads the app's database adapter, once: SQLite (2 MB) by default,
   or the `rusp_pg` / `rusp_mysql` gem with `--database postgresql` /
   `--database mysql`:

   ```sh
   rusp new myapp
   ```

3. Change into the application's directory and start the server. The first
   time, it downloads [Spinel](https://github.com/matz/spinel) (from Rusp's
   fork, github.com/AdamMusa/spinel), the compiler Rusp apps are built
   with, at the revision this Rusp is verified with, together with its
   interpreter for instant reloads (22-26 MB), into `~/.cache/rusp/spinel`:

   ```sh
   cd myapp
   rusp server
   ```

   (`rusp check --fix` downloads everything the app needs up front, for CI
   and offline use; `rusp check --fix --all` every piece.)

4. Open http://localhost:3000 and you'll see the welcome page.

5. When you're ready to deploy, build the executable, one file to copy to
   the server:

   ```sh
   rusp build    # writes bin/myapp
   ```

Rusp runs on macOS and Linux and needs Ruby (for the `rusp` command) and a
C compiler; when the compiler is missing, `rusp check --fix` prints the
command that installs it. `rusp check` verifies the setup, and in an app
that the app builds. Each app's `rusp.lock` pins the Spinel it is built
with ([Pinning Spinel](tooling.md#pinning-spinel)); installing Spinel by
hand is described in [Installing the CLI](tooling.md#installing-the-cli).

## Supported systems

Rusp downloads a prebuilt toolchain (Spinel, its interpreter Fluxpinel, and
SQLite for an app on SQLite) for:

- **Linux** on x86_64 and arm64 with glibc 2.28 or newer: Ubuntu 18.10+,
  Debian 10+, Fedora 29+, RHEL, AlmaLinux and Rocky 8+, Arch, openSUSE
  Leap 15.3+ and Tumbleweed, and the like. The binaries need nothing but
  glibc: libffi, OpenSSL and libcrypt are linked in.
- **macOS 12** (Monterey) or newer, on Apple silicon and Intel. The
  binaries use only the system's own libraries.

Every release is install-tested on Ubuntu, Fedora, Arch, Debian stable,
openSUSE Tumbleweed and AlmaLinux 8, and on both macOS architectures,
before it is published. When a downloaded program does not start anyway,
`rusp check` names the library that is missing and the package that
provides it on your distribution.

On openSUSE, RubyGems names a gem's command after the Ruby it was installed
with (`rusp.ruby4.0`); install with `gem install --no-format-executable rusp
--pre` to get `rusp`.

### Alpine and musl

The Linux toolchain is built for glibc, so on a musl system such as Alpine
Rusp builds Spinel from source instead and compiles SQLite from its source
(several minutes, once; the `rusp` command is Ruby, nothing to build). That needs git, make, a C compiler, libffi and
OpenSSL with their headers:

```sh
apk add ruby ruby-dev build-base git linux-headers libffi-dev openssl-dev
gem install rusp --pre
rusp check --fix
```
