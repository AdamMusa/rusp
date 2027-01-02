# Installation

Rusp 0.1.0.alpha5.1 is an alpha, for testing; please report what you find at
https://github.com/AdamMusa/rusp/issues.

1. Install Rusp (an alpha: `--pre` installs prereleases):

   ```sh
   gem install rusp --pre
   ```

   The gem is the `rusp` command and the framework, in Ruby (about 1 MB).
   What is compiled for your platform is installed by `rusp check --fix`,
   and by no other command, each piece checked against the checksums the
   gem carries.

2. Install the toolchain, once, from any directory:

   ```sh
   rusp check --fix
   ```

   It downloads [Spinel](https://github.com/matz/spinel) (from Rusp's
   fork, github.com/AdamMusa/spinel), the compiler Rusp apps are built
   with, at the revision this Rusp is verified with, together with its
   interpreter for instant reloads (22-26 MB), into `~/.cache/rusp/spinel`;
   SQLite (2 MB), the default database; and the editor's language server.
   It compiles Rusp's C for the interpreter too (a minute or more, once per
   version).

3. Create a new application, where `myapp` is its name, and start the
   server. `rusp new` only writes the app: it downloads and builds nothing,
   and neither does `rusp server` once the toolchain is installed.

   ```sh
   rusp new myapp
   cd myapp
   rusp server
   ```

   An app on PostgreSQL or MySQL (`rusp new myapp --database postgresql`)
   also needs its adapter gem, `rusp_pg` or `rusp_mysql`: run `rusp check
   --fix` in the app once. Every command but `rusp check --fix` --
   `rusp server`, `rusp db:create`, `rusp build` and the rest -- downloads
   and builds nothing: when a piece is missing it stops with one line
   saying what, and to run `rusp check --fix`. (`rusp check --fix --all`
   installs every piece and adapter gem, for CI images and offline use.)

4. Open http://localhost:3000 and you'll see the welcome page.

5. When you're ready to deploy, build the executable, one file to copy to
   the server:

   ```sh
   rusp build    # writes bin/myapp
   ```

Rusp runs on macOS, Linux and Windows under WSL2 ([Windows](#windows)), and
needs Ruby (for the `rusp` command) and a
C compiler; when the compiler is missing, `rusp check --fix` prints the
command that installs it. `rusp check` verifies the setup, and in an app
that the app builds. Each app's `rusp.lock` pins the Spinel it is built
with ([Pinning Spinel](tooling.md#pinning-spinel)); installing Spinel by
hand is described in [Installing the CLI](tooling.md#installing-the-cli).

## Windows

Rusp runs on Windows under
[WSL2](https://learn.microsoft.com/windows/wsl/install), the Windows
Subsystem for Linux, with the Linux toolchain: inside WSL2 everything above
works as it does on Linux, and CI checks it there on every push to main
(`gem install`, `rusp check --fix`, `rusp new`, a scaffold, `rusp build`
and the built app serving, in `.github/workflows/windows.yml`). Since
0.1.0.alpha4 Rusp also runs on Windows itself, with a Windows Ruby
(RubyInstaller with its Devkit, or MSYS2's UCRT64 Ruby) and the
`windows-x86_64` toolchain: [Windows](windows.md) says what works there
and what does not yet.

1. Install WSL2 with Ubuntu, once, in PowerShell (then restart if asked and
   open "Ubuntu" from the Start menu, which asks for a user name and
   password):

   ```powershell
   wsl --install -d Ubuntu-24.04
   ```

2. In Ubuntu, install Ruby and a C compiler, then Rusp. `--user-install`
   puts the gem in your home directory, so `gem install` needs no `sudo`;
   the second line puts its `rusp` command on your PATH:

   ```sh
   sudo apt update && sudo apt install -y ruby build-essential
   echo 'export PATH="$(ruby -e "puts Gem.user_dir")/bin:$PATH"' >> ~/.bashrc && . ~/.bashrc
   gem install --user-install rusp --pre
   rusp check --fix
   ```

   (A Ruby from rbenv, mise or asdf works as well, without `--user-install`.)

3. Then `rusp new`, `rusp server` and `rusp build` as above. The browser
   on Windows opens the app at http://localhost:3000: WSL2 forwards
   `localhost` to it.

Keep your apps in the Linux filesystem (`~/code/myapp`, which Windows sees
as `\\wsl$\Ubuntu-24.04\home\<you>\code\myapp`) rather than on a Windows
drive under `/mnt/c`. An app on `/mnt/c` works (CI builds and serves one
there, with its sources saved with CRLF line ends), and a build takes about
as long (162 s against 158 s in CI: the compile dominates), but those files
reach Linux through a network file system (9P), so whatever touches many
files is slower there: git, `rusp server` checking your sources for
changes, an editor indexing them. Edit the app from Windows with VS Code's
WSL extension (`code .` in its directory) or any editor that opens
`\\wsl$` paths. Sources saved with Windows line ends (CRLF) build as they
are.

`rusp build` writes a Linux executable: run it under WSL2, or copy it to a
Linux server. A Windows `.exe` needs the native port.
## Supported systems

`rusp check --fix` downloads a prebuilt toolchain (Spinel, its interpreter
Fluxpinel, and SQLite for an app on SQLite) for:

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
