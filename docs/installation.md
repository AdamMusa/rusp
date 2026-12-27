# Installation

Rusp 0.1.0.alpha3 is an alpha, for testing; please report what you find at
https://github.com/AdamMusa/rusp/issues.

1. Install Rusp (an alpha: `--pre` installs prereleases):

   ```sh
   gem install rusp --pre
   ```

2. Set up its toolchain. `rusp check --fix` clones and builds
   [Spinel](https://github.com/matz/spinel) (from Rusp's fork,
   github.com/AdamMusa/spinel), the compiler Rusp apps are
   built with, at the revision this Rusp is verified with, together with
   its interpreter for instant reloads, into `~/.cache/rusp/spinel`, and
   compiles Rusp's SQLite. It takes several minutes, once; run it again
   any time, it only does what is missing:

   ```sh
   rusp check --fix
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

6. When you're ready to deploy, build the executable, one file to copy to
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
