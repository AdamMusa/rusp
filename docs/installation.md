# Installation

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
