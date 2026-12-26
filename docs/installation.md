# Installation

Rusp 0.1.0.alpha1 is an alpha, for testing; please report what you find at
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

Rusp runs on macOS, Linux and Windows under WSL2 ([Windows](#windows)), and
needs Ruby (for the `rusp` command) and a
C compiler; when the compiler is missing, `rusp check --fix` prints the
command that installs it. `rusp check` verifies the setup, and in an app
that the app builds. Each app's `rusp.lock` pins the Spinel it is built
with ([Pinning Spinel](tooling.md#pinning-spinel)); installing Spinel by
hand is described in [Installing the CLI](tooling.md#installing-the-cli).

## Windows

Rusp 0.1.0.alpha1 runs on Windows under
[WSL2](https://learn.microsoft.com/windows/wsl/install), the Windows
Subsystem for Linux, with the Linux toolchain: inside WSL2 everything above
works as it does on Linux, and CI checks it there on every push to main
(`gem install`, `rusp check --fix`, `rusp new`, a scaffold, `rusp build`
and the built app serving, in `.github/workflows/windows.yml`). Running on
Windows itself, without WSL2, is not supported yet; the `rusp` command says
so when it is started by a Windows Ruby (RubyInstaller, MSYS2), and
[Native Windows](windows-native.md) is the plan for it.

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
