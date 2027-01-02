# Changelog

## 0.1.0.alpha6 (unreleased)

### The tools are gems

- Rusp's battery-included tools are first-party gems in `gems/`, versioned
  and released with rusp, like rusp_console, rusp_linter and rusp_lsp:
  `rusp_auth` (`rusp generate authentication` and `generate oauth`,
  Rusp::TOTP, Rusp::OAuth), `rusp_admin` (the admin
  panel, its build-time half, `rusp generate admin`), `rusp_dashboard`,
  `rusp_jobs` (the job monitor) and `rusp_mail` (the development
  mailbox). What Rails has in its core stays in Rusp's: the job API, sending
  and receiving mail, `has_secure_password`, API tokens, policies and the
  telemetry the dashboard reads; so do the permissions and groups the admin
  enforces (Rusp::Authorization), so no tool gem uses another's code and
  each can be swapped for another gem mounted at the same path.
- `rusp new` puts them in the Gemfile (rusp_mail in the development group),
  so a new app has the same tools as before; `--skip-auth`, `--skip-admin`,
  ... leave out the gem with the mount line.
- A tool is compiled in when config/routes.rb mounts it and the Gemfile names
  its gem. A mount line without its gem stops the build with the line to
  add, as a database.yml adapter without its gem does; `rusp check` and
  `rusp gems:check` report it, and `--fix` adds the gem. An app without a
  Gemfile is not asked. **Upgrading an app made before alpha6:** run
  `rusp gems:check --fix` (or add the gem lines of the tools your routes
  mount).
- **Authentication is one mount line.** `rusp new` writes
  `mount Rusp::Auth => "/"` instead of 22 routes, and a User model of two
  lines (`has_secure_password`, `auth`); the controllers, views and mailer
  are rusp_auth's. The routes keep their names (sign_in_path,
  new_password_path, ...) and `rusp routes` marks them `(mount Rusp::Auth)`.
  Customizing works like Devise: Devise's hooks (`after_sign_in_path_for`,
  `after_sign_up_path_for`, `after_sign_out_path_for`,
  `stored_location_for`) and helpers (`current_user`, `user_signed_in?`,
  `authenticate_user!`) in ApplicationController; `rusp generate
  auth:views` and `auth:controllers` (subclasses of
  `Rusp::Auth::SessionsController` ... calling `super`) write only the files
  asked for; `Rusp::Auth.setup` in config/initializers/auth.rb turns
  features off (or `only:` on the mount line); `mount Rusp::Auth =>
  "/users"` moves them. Removing the mount line and the gem compiles nothing
  of it in. Apps with the generated, explicit routes keep working, and
  `rusp generate authentication --full` still writes that form.
- No tool gem uses another's code: Rusp::Authorization (permissions and
  groups) is core beside the policies, so rusp_admin works with any
  authentication; a tool with its own login, a model macro, an engine's app
  files and a provider of current_user plug in through hooks the core
  offers, not by name.
- The dashboard navigates live like the other tools: its tabs and links
  are live patches over its socket (the address bar and the back button
  follow, the current tab too), its filters navigate as they are typed in
  and its job actions run in place, all plain HTML without JavaScript. A
  feature test walks from one page to another of each tool (admin, jobs,
  dashboard, mail) over the socket, with no page load.
- Settings sit where a Rails app keeps them: the admin's in
  `config/initializers/admin.rb` (was config/admin.rb), telemetry and the
  dashboard's in `config/initializers/telemetry.rb` (was config/telemetry.rb),
  the OAuth providers `rusp generate oauth` adds in
  `config/initializers/auth.rb` (was config/application.rb). The older files,
  and config/app.rb (config/application.rb is the name), are still read in
  this release, each with one warning naming where it goes. `rusp new` writes
  nothing in config/ that a Rails app would not have, but those initializers.
- The rusp gem carries the tools' gems, and script/release_gem.rb and the
  release workflow build and push them with every release.

### Development: memory and `db:` task time

- **`rusp server` holds a quarter of what it did under traffic.** On a fresh `rusp new` app with a scaffold and four migrations, the app's processes and the `rusp` command beside them hold about 74 MB when quiet and about 105 MB right after a few seconds of traffic (macOS footprint, shared pages counted once). In 0.1.0.alpha5 they held about 115 MB quiet and about 400 MB after the same traffic, which forked a worker per core next to a job runner that sat idle. Rails 8.1's development server (`bin/rails server`) on the same app holds about 100 MB quiet and about 105 MB after the same traffic. The changes:
  - **One web worker in development**, forked from the master that loaded the program (`RUSP_WORKERS` sets another count). Every worker holds its own copy of the interpreted program's heap, and one serves a page as fast as eight.
  - **A quiet development server is the master alone.** The worker stops after `RUSP_WORKER0_IDLE_S` (5 s) with no connection, as worker 0 of a larger default pool already did, and the next request forks it again (a few milliseconds). An open page's live-reload socket keeps it running.
  - **The job runner starts at the first enqueue**, unless the app has jobs, a schedule, an exporter or cache sweeps of its own. The telemetry's heartbeat no longer starts one by itself.
  - **The master holds about 48 MB instead of 70 MB.** Fluxpinel built each `<<~` heredoc of the framework's C one line at a time, about 400 MB of garbage at boot. The C is now in plain heredocs, and the interpreter collects as a compiled program does: a full collection every second cycle, the first at 2 MB.
  - **The `rusp` command beside the app** no longer loads Net::HTTP, RubyGems' tar reader or OpenSSL just to find the language server (the installer loads them only for a download). The live-reload push is one POST on a socket. That is 7 MB less for as long as the server runs.
- **The dashboard tells how much memory the server really uses.** Each process shows its private memory next to its RSS, and the server's total counts the pages the workers share with the master once (Home, OS data; Prometheus: `rusp_process_private_memory_bytes`). Before, the RSS of every process was added up. The master samples its own memory too.
- **`db:` tasks are faster.** On the same app, `db:migrate` of the 4 migrations into a new database takes about 0.55 s (0.65 s in 0.1.0.alpha5; Rails 8.1: 0.75 s). With nothing to migrate it takes 0.25-0.45 s (Rails: 0.7 s), and after a stylesheet edit 0.45 s (0.1.0.alpha5: about 4 s, because Fluxpinel compiled the asset blobs' C again); `db:rollback` 0.25 s (Rails: 0.75 s). The tasks' sources (`build/db_main.rb`) are written again only when something they come from changed (a digest in `build/db_main.stamp`). They hold the models, the migrations (Rusp's own included, such as the admin's audit table), the seeds and what those reach, without the web side, the tools, the import map or the development loop. Assets are read from their files on the interpreter instead of being embedded as C, and SQLite's check skips its checksum.
- **No command installs a gem behind your back.** Only `rusp check --fix` installs gems. A missing adapter gem stops a command with Bundler's advice (`bundle install`, or `rusp check --fix`) before anything is downloaded, and `db:` tasks resolve no gems. A new app's Gemfile names RubyGems as its source and Rusp's gems at their version, so `bundle install` resolves the prereleases.
- **Only `rusp check --fix` downloads or builds the toolchain.** `rusp new`, `generate`, `build`, `server`, `console`, `routes`, `test`, `runner`, `lsp` and every `db:` task, `db:create` included, no longer download Spinel, SQLite, the language server or an adapter gem, build Spinel, compile Rusp's C for Fluxpinel or compile SQLite (or its stand-in for PostgreSQL and MySQL apps) on first use. When a piece is missing they stop at once, before any work, with one line such as ``rusp: Spinel 49eda357 is not installed: run `rusp check --fix` `` (exit 1, no backtrace). `rusp check --fix` installs all of it: in an app, Spinel with Fluxpinel, SQLite or the adapter gem, the language server, and Rusp's C compiled for Fluxpinel (it runs `rusp routes` once, so the first `rusp server` or `db:create` compiles nothing); outside an app, Spinel and the language server. `rusp build` still compiles the app. A clone of Rusp still compiles its vendored pieces on first use.
- **`rusp new` is quieter and downloads nothing.** It no longer downloads SQLite, lists the authentication routes (`sign_up`, `sign_in`, `sign_out` and the rest: `rusp routes` shows them) or writes `bin/setup`. Its next steps are `cd demo`, `rusp check --fix`, `rusp server`.
- **No build/ folder in the app.** The generated sources, stamps and the development binary move from `build/` to `tmp/rusp/` (git-ignored with `tmp/`, as in Rails), so `rusp build`'s one visible output is `bin/<app>`. A new app's `.gitignore` and `.dockerignore` drop their `build/` line. An app made by an older Rusp keeps working: every command ignores its `build/`, and `rusp check --fix` removes it with a one-line note. The language server's copy of the app moves to `tmp/rusp/lsp/` too. A single-file app (`rusp build app.rb`) still builds into `build/` beside it.

### Production server: supervision, memory, start-up, concurrency

These changes target the rows of `bench/SCOREBOARD.md` where another runtime led Rusp on 0.1.0.alpha5. The numbers below were measured on a heavily loaded machine: they compare builds, not runtimes, and the scoreboard is measured again before the release.

- **A killed master no longer drops requests.** When the lean master is SIGKILLed (or killed by the OOM killer), the first worker to notice starts its successor on the same socket. In the restart test, failed requests went from 6,491 to 0-1, with a 7-35 ms gap. A drain answers the requests that are parked, instead of dropping them, and a solo hand-over keeps serving its keep-alive connections.
- **Solo serves database apps too.** A release build of a SQLite app serves in one process until it needs more: its setup (pending migrations, the job tables) runs before its socket opens, and it checkpoints its SQLite WAL on quiet ticks. An app whose only jobs are the framework's stays solo until its first enqueue. On the CRUD benchmark app: idle 4.27 -> 3.08 MB, and 50.4 -> 37.2 M instructions before the first answer. The solo watchdog gives back the pages the system's libraries wrote before it ran (macOS arm64: 1,152 KB -> 272 KB; `RUSP_WATCHDOG_SHED=0` keeps them). macOS builds bind each import to the library that exports it, so hello runs 15.3 M instructions before its first constructor instead of 23.4 M.
- **Workers are forked as load needs them.** On-demand workers are forked when the elastic controller's probes ask for them, not all at once at 16 connections or at the first saturation. Solo hands over when its loop is saturated or starved of a core for two ticks in a row, or at 512 connections (`RUSP_WORKER_SPREAD`). A light load on a crowded machine no longer counts as starved.
- **Less memory under load.** The collector's room is 512 KB past what survived the last collection (it was 2 MB). It doubles, up to 2 MB, while collections take more than `RUSP_GC_SHARE` (15) permille of the loop's CPU, and halves once they take under a quarter of that.
- **WebSockets at scale.** A burst of upgrades also reaches the WebSocket workers that are not running yet, instead of piling onto the running ones.
- **Cheaper coroutines.** A switch keeps its handler frames and roots on the parking coroutine's own stack and hands the stack straight to the next ready coroutine, and a parked unit holds a 96-byte record. Finished coroutines' stack-copy buffers are reused by size, up to 1 MB in all. `Rusp::TaskChannel` keeps its first waiter in an Integer and reuses a drained buffer from its start. A cancel raises one shared object, `Rusp::CANCEL`, a sentinel like Go's `context.Canceled`.
- **Preemption, with a Spinel that counts polls.** A request on a coroutine that computes past `RUSP_PREEMPT_MS` (1 ms) without a pause is parked at the back of its worker's queue, so the worker serves its other connections meanwhile, as the BEAM time-shares a spinning process. It is never parked inside a database transaction. It needs Spinel's counted polls (`--poll-hook`, matz/spinel#21088), which `rusp build` passes when the Spinel has them. **The Spinel this release pins (49eda357b122) does not have them, so preemption is off until the pin moves.**

### Performance

- **The elastic controller judges a probe after the connections it moved settle.** A probe (one more or one fewer active worker) was judged 400 ms after its step, on a rate window that still held the stall of its own move, and an undone probe's dip cleared the back-off, so at the start of a load the active workers could swing 8 -> 1 -> 8 within two seconds, passing every connection there and back. A probe is now judged after 600 ms, and a new load is only believed 1 s after a change and for 3 ticks in a row (`test/unit/elastic_control_test.rb`).
- **A light load on a crowded machine no longer starts every worker.** The controller counted a loop that waited for a core as saturated whatever its own load, so on a machine busy with other processes a loop serving a few requests a second (busy 5%, waiting for a core after every wake-up) stepped the server to every worker, each one waiting the same. Waiting for a core now counts only when the loop's load and that wait together fill the wall clock (`Elastic::SATURATED`).
- **docs/performance-http.md** says what the HTTP rows are made of: counters per request against C, p50 at 64 clients, 10,000 connections on few loops.

### Database latency

- **A SQLite write that meets another worker's lock waits for it first.** A parked write's first attempt did not wait at all: every write that met another worker's lock, held for tens of microseconds, unwound its request and ran it again a millisecond or more later, behind writers that had not waited. The first attempt now waits up to 100 ms in SQLite's busy handler, which takes the lock as it frees; only a lock held longer (another program's transaction) sets the request aside as before. `RUSP_PARK_WRITE_WAIT_MS` changes the wait (`0`: the old behaviour).
- **A save holding its saved parents is one statement.** A model whose saves write one row already ran each INSERT or UPDATE as its own transaction, but not when the record held a `belongs_to` parent (loaded by the presence validation or assigned), as every create and update of an article with its author does: those ran in BEGIN IMMEDIATE ... COMMIT, with the write lock held across the read-back and the Ruby between. Now only a new parent, which is saved with it, takes a transaction. `Rusp::DB.transaction_count` counts the transactions a process has begun.
- **A large answer of a parked request keeps the answers pipelined behind it in order.** A body of 8 KB or more written apart from its head was dropped when the next pipelined request on that connection began.
- **Busy connections are spread across workers.** Under pipelined load a connection always has a request parked on the database or waiting behind one, so the elastic balancer never found it idle, and connections accepted by one worker stayed on it while the others idled. A connection over its worker's share is now handed on between two of its requests, with the bytes it has pipelined, to the active worker holding the fewest.

### The data layer

- **A relation answers the Array methods Rails gives it.** `Post.all[0]` raised NoMethodError; a relation now answers what ActiveRecord::Delegation hands to its records (`[]`, `slice`, `join`, `+`, `-`, `&`, `|`, `intersect?`, `sample`, `shuffle`, `reverse`, `rotate`, `compact`, `index`, `rindex`, `split`, `in_groups`, `in_groups_of`, `to_sentence`, `to_fs`, `to_xml`, `as_json`) and Enumerable's methods with a block, loading the records with one query and reusing them. Without a block `count`, `sum(:col)`, `first(n)`, `select(:col)` and `find(id)` stay SQL, and `include?` on a relation not loaded is one `EXISTS` query. A column name on a relation (`Post.all.title`) is still a NoMethodError, word for word Rails 8.1's: `undefined method 'title' for an instance of ActiveRecord::Relation`. A relation's `inspect` is Rails' (`#<ActiveRecord::Relation [#<Post id: 1, ...>, ...]>`, an association's `#<ActiveRecord::Associations::CollectionProxy [...]>`): ten records at most and `...`, read with one `LIMIT 11` query that leaves the relation not loaded (it loaded every row).
- **Side by side with Rails 8.1.** One script of everyday ActiveRecord usage (finders, chaining, scopes, calculations, Enumerable, inspect, writes, associations, errors) runs unchanged in a Rails 8.1 app and in Rusp, compiled and under `rusp db:seed`; `test/rails_parity_test.rb` compares every case's result and SQL statements with Rails' output, and docs/data-layer.md has the table. What it found and fixed:
  - `Post.preload(:author)` raised ArgumentError (the framework's own preload helper had the same name).
  - `post.comments` is one relation per record, as in Rails: once loaded, `post.comments.size`, `each` and `[]` run no query (each call built a new relation, and `size` ran a COUNT).
  - An `update` that leaves a `belongs_to` key alone no longer loads the parent to check it exists (Rails 7.1's default): one query less per update.
  - Errors, relations and their messages have Rails' class names: `ActiveRecord::RecordNotFound`, `RecordInvalid`, `RecordNotSaved`, `StatementInvalid`, `RecordNotUnique`, `ActiveModel::UnknownAttributeError`, `ActiveRecord::Relation`... (`e.class.name`, error pages, logs, the console). The `Rusp::` names are the same classes, so `rescue Rusp::RecordNotFound` still works.
  - `find_by!`, `first!`, `take!`, `sole` say what they looked for, as Rails does: `Couldn't find Post with [WHERE "posts"."title" = ?]`.
  - `Post.select(:title).first.attributes` has `"id" => nil`, and a record's `inspect` shows times as Rails does (`"2026-12-29 22:41:32.368044000 +0000"`) and cuts a String past 50 characters with `...`.
  - `preload` and `eager_load` are Rails' own, no longer aliases of `includes`: `preload` always runs one query per association, `eager_load` one LEFT OUTER JOIN query with Rails' `t0_r0` column names, a has_many included (its rows fold into one record each; with `limit` the records' ids are read first, so the limit counts records). `includes` joins an included table when a `where` or `references(:table)` names it, as Rails decides; a plain belongs_to still comes in the records' own query when nothing reads differently with it joined.
  - `average` answers a BigDecimal (`0.925e1`), grouped too, as Rails does (Spinel's bigdecimal is compiled in only when the app calls `average`).
  - An unknown column or a syntax error raises `StatementInvalid` with Rails' message: `SQLite3::SQLException: no such column: posts.nope:`, the statement with its values and a caret under where SQLite stopped; a constraint says `SQLite3::ConstraintException: NOT NULL constraint failed: posts.created_at` (the class stays `NotNullViolation`, `RecordNotUnique`...). The statement is in the log and the `sql.active_record` events.
  - The SQL is Rails' text: `SELECT "posts".*`, `WHERE "posts"."id" = ?` in `find`, `update`, `destroy` and `touch`, `BETWEEN` for a closed range, `!=` for `where.not`, `= ?` for a one-value array, `(a = 1 OR b = 2)` for `or`, `COUNT(*)` without an alias and `subquery_for_count` with a limit, pluck and grouped calculations without `__p0` aliases (columns that share a name stay apart), booleans as `TRUE`/`FALSE`, an INSERT of every column `RETURNING "id"` (and the columns the database fills in). On SQLite the log and the events show the values written in, as Rails' SQLite driver logs them, and BEGIN/COMMIT/ROLLBACK and savepoints (`active_record_1`) are in them too.
  - A `save` or `destroy` inside a transaction joins it (no savepoint of its own), and `touch` runs in one with its parents' touches, as in Rails. A preloaded has_many adds no `ORDER BY "id"` (Rails adds none: write the order in the association's scope).
- **The migration DSL has Rails' defaults** (breaking). `t.references :author` is a nullable `author_id` with no foreign key unless `null: false` / `foreign_key: true` say so (it was NOT NULL with an ON DELETE CASCADE foreign key); a foreign key has no ON DELETE action unless `on_delete:` names one (`foreign_key: { on_delete: :cascade }`), so deleting a parent that has children raises `InvalidForeignKey` as in Rails; `t.timestamps` are `NOT NULL`; `create_join_table` adds no foreign keys. `rusp generate` and `rusp auth` write `t.references :author, null: false, foreign_key: true` as Rails' generators do, and the examples' migrations spell out what they relied on. An app whose migrations used the old defaults gets the new schema on its next `db:migrate` of a fresh database: add the options to keep the old one.
- **`ActiveSupport::Notifications` in an app's own code.** `subscribe` / `instrument` / `unsubscribe`, and the framework's events (`sql.active_record`, `process_action.action_controller`, ...) with Symbol-keyed payloads, compiled in when the app names `ActiveSupport::Notifications` (it was only there for gems that require active_support).
- **Side by side with Rails 8.1: 140 cases, 120 the same.** The parity script grew transactions, more queries and writes, schema defaults, notifications and times; every case but the 20 about times matches Rails 8.1 (a datetime still reads as a String in Rusp, and `Time.zone` is not there yet).

### Gems from RubyGems, unmodified

- **`gem "bcrypt"` works with no C-extension build.** Rusp provides bcrypt-ruby 3.1's API (`BCrypt::Password.create` / `.new`, `==`, `is_password?`, `cost`, `salt`, `version`, `checksum`; `BCrypt::Engine.hash_secret`, `generate_salt`, `valid_salt?`, `cost`; `BCrypt::Errors`) over its own bcrypt, so a gem that depends on bcrypt builds without a C compiler. Hashes go both ways: bcrypt-ruby 3.1.22 reads every hash Rusp makes, and Rusp reads bcrypt-ruby's (2a and 2b, costs 4 to 12, secrets over 72 bytes, the empty secret). One difference: `BCrypt::Password` holds the hash instead of being a `String` subclass, so `is_a?(String)` is false (it answers `to_s`, `==` and the String methods gems call on it).
- **inertia_rails from RubyGems:** a `path:` gem that points at an installed gem's folder reads its gemspec from the installation, so its dependencies are followed. Single-file apps (`rusp build app.rb`) load the Rack middleware their gems register, as full apps do.
- **More of the Rails API gems are written against is lowered at build time**, so the gem's code compiles as written:
  - `mattr_accessor` / `mattr_reader` / `mattr_writer` / `cattr_*` (with `default:`, `instance_reader: false`, `instance_writer: false`) and `thread_mattr_accessor`;
  - a routing macro a gem adds (`devise_for :users`): its routes become literal route calls with route helpers, from the model's module list and the call's options;
  - a gem that is a Rails engine adds its `app/` folder (controllers, helpers, mailers, views) to the app's;
  - middleware registered with a block (`config.app_middleware.use Warden::Manager do |config| ... end`) gets the block;
  - a bare `ActionController::Metal` controller runs as a Rack endpoint (`Klass.action(:name)`);
  - `Mod.send(:autoload, ...)`, `send("_#{kind}")` where every caller passes a literal, a string `class_eval` of a method's parameter, `CONST.keys` of a Hash literal, a superclass named by a module setting (`class X < Mod.parent_controller.constantize`), `require "x" if defined?(Const)`, `instance_variable_get/set` by a computed name, `source_location`, and `compare_by_identity` on class or symbol keys;
  - provided: `Rails.autoloaders`, `ActionController::Base.helpers`, `ERB::Util.json_escape`, a database-less `while_preventing_writes`, the Inflector's `pluralize` / `singularize`; each is loaded only when a gem uses it.
- **Fixed:** an engine's `app/` files are required by their own path (they were joined onto the app's folder and failed to load); a gem's `require` of a provided feature whose name has a digit (`active_support/i18n`) finds Rusp's API; `form_for(resource, url: path(x)) do |f|` with nested calls in its parentheses compiles.

### Live views: Phoenix LiveView parity

- **Change tracking.** A render after an event now evaluates only the parts of a live template that depend on what the event changed, as Phoenix LiveView does with assigns, with no API to call: `rusp build` works out which instance variables each slot, branch and loop reads (through template locals, the view's own methods and block helpers) and which each handler may change (what it mentions, through the methods it calls, widened to variables that may hold the same objects); the generated dispatch marks those bits and the render skips the rest. Strings, arrays and records count, not only numbers. On `bench/live_run.rb`'s new dashboard view (a counter beside 1,000 rows), a click on the counter now costs 79k instructions, what a counter alone does, against 2.41 million when every slot ran (30x). Live components track their own variables. Parts whose inputs cannot be told (globals, constants, impure helpers) are evaluated as before, and every evaluated part is still compared by its hash. `RUSP_LIVE_TRACKING=0` at build time turns it off.
- **Every Phoenix.LiveView.JS command**: `toggle_attribute`, `ignore_attributes`, `focus_first`, `push_focus`, `pop_focus`, `exec`, `concat` are new; `show`/`hide`/`toggle` take `display:`, `blocking:` and (toggle) `transition_in:`/`transition_out:`; `add_class`/`remove_class`/`toggle_class` take transitions; `dispatch` takes `bubbles:` and `blocking:`; `push` takes `loading:` and `page_loading:`; every command takes `inner:`/`closest:` targets (Phoenix's `{:inner, sel}`/`{:closest, sel}`). Commands are patch-aware: classes, attributes, visibility and running transitions they set stay on elements across the server's patches.
- **Server to client**: `exec_js(Rusp::JS..., to:)` runs commands in the browser after the render; `reply(map)` answers a hook's `pushEvent` (its callback or promise gets it); `connect_params` reads what the page's `Rusp.connectParams` sent with the join; `Params#used_input?`.
- **Bindings**: `rusp-window-focus`/`-blur`, `rusp-mounted`, `rusp-remove` (the element stays until its transition ends), `rusp-connected`/`-disconnected`, `rusp-viewport-top`/`-bottom` (infinite scroll), `rusp-page-loading` with `rusp:page-loading-start`/`-stop` on window (also around joins, live patches and navigation), `rusp-patch-focused`, `rusp-trigger-action`, `rusp-drop-target`, `rusp-no-unused-field`; `rusp-update="ignore"` keeps the element's attributes too (merging `data-*`); `rusp:show-start`/`-end` and `rusp:hide-start`/`-end` events.
- **Forms and loading states**: during a submit the form's inputs are read-only and its buttons disabled (`rusp-disable-with` on any of them; an empty value only disables); the submit button's name and value are sent; a change sends `_unused_<name>` for untouched fields and puts `rusp-change-loading` on the input too; a form reset sends a change; a number field without a number sends nothing; an empty `rusp-debounce`/`rusp-throttle` means 300 ms, a submit or another field's change cancels waiting events, `rusp-throttle` works on clicks, and on `rusp-keydown` only a held key is throttled. Clicks send the element's `value` attribute.
- **JS interop**: hooks get `beforeUpdate`, `pushEvent`/`pushEventTo` promises, `handleEvent` refs and `removeHandleEvent`, `upload`/`uploadTo`, `this.js()` and `this.liveSocket`; `window.Rusp` gets `execJS`, `js()`, `connect`, `disconnect`, `isConnected`, `enableDebug`/`disableDebug`, `connectParams`, `metadata` and `dom.onBeforeElUpdated`. docs/views-and-frontend.md has the full parity table with Phoenix LiveView 1.2, gaps included (live flash, `phx-track-static`, colocated hooks, the binding prefix, direct-to-cloud uploaders, profiling).
- **Rows kept by their values.** In a loop that runs, a body of `<%= %>` slots and `<% %>` statements alone keeps each row's Integer, String and nil values from the last render, and a row whose values are unchanged is not rendered at all: an event that changes one row of 1,000 renders that row (it rendered all 1,000 and compared their hashes). A String changed in place counts as changed.
- A plain class beside a live view in `app/live` (an `Item` with no superclass in `items_live.rb`) is no longer compiled as a live class.

### Serving in production

- **TLS costs less.** OpenSSL reads and writes through a BIO of Rusp's: one socket read per readiness (a record's header and body were two reads, plus one that found nothing) and every record of a response in one write, its head in the body's first record. On the production benchmark (TLS, JSON logs, metrics, PostgreSQL) a request takes 474-489k instructions, was 615-617k.
- **A TLS connection is never shared with another worker.** The other worker had no session for it, read its records as plain bytes, answered a bad request and closed it: on a crowded machine, where connections are shared by default, 1,090 requests of the production benchmark failed this way.
- **JSON request logs are formatted in C in every release build of an app with a database**, so `RUSP_LOG_FORMAT=json` at run time gets them without building for it (the Ruby lines cost about 100k instructions more per request).
- **Supervision.** A lean master killed without a word (SIGKILL, the OOM killer) is succeeded on the same listening socket by the first worker to notice, while the workers drain: 6,491 failed requests and a 3.2 s gap on `bench/sup_run.rb` become 0-1 and 7-35 ms. A drain answers the requests parked when it began (they were closed unanswered), and a solo hand-over keeps answering the old generation's keep-alive connections, with `Connection: close`.
- **No job runner for telemetry alone.** An app with the job queue but no jobs (and no schedule or cache sweeps) no longer starts a runner process at boot when telemetry is on: the workers report their own stats.

### Converting Rails apps

- **`config.x`, the app's own settings, works.** `config.x.payments.currency = "EUR"` in `config/application.rb`, an environment file or an initializer is kept (the build and `rusp convert` dropped it as a setting Rusp has no knob for) and reads back anywhere as `Rails.application.config.x.payments.currency`, `Rails.configuration.x...` or `Rusp::Application.config.x...`; a name with another after it reads nested settings made on first use, an unset one nil, `currency!` raises `KeyError`. The build writes a reader and a writer for each name the app uses after `config.x` (no method_missing).
- **`ActiveSupport::OrderedOptions.new` in the app's own code or tests** (`github = ActiveSupport::OrderedOptions.new; github.GITHUB_CLIENT_ID = "..."`) loads the provided settings class with a reader and a writer for each name the app uses on it, upper-case names included; it was only there when a gem on the provided API brought it.
- **Tailwind CSS is built in, as tailwindcss-rails lays it out.** `rusp build` runs the Tailwind CLI into `app/assets/builds/tailwind.css` (from `app/assets/tailwind/application.css`, or Tailwind 3's `app/assets/stylesheets/application.tailwind.css` with `config/tailwind.config.js`) when the source or a view, helper, script or component changed, and embeds it where `stylesheet_link_tag "tailwind"` looks; `rusp server` runs the CLI's watcher beside the app. The CLI comes from `TAILWINDCSS_INSTALL_DIR`, the app's `node_modules`, an installed `tailwindcss-ruby` gem of the same major version, or the PATH; without one, a stylesheet built before is served. 16 of the 30 Rails apps of the conversion corpus use Tailwind: their pages were unstyled after `rusp convert`.
- **`request.headers["Authorization"]` answers, in any spelling.** Rusp keeps a request's headers under their lower-case names, so the Rails spelling (`"Authorization"`, `"Stripe-Signature"`, `"HTTP_X_API_KEY"`, `"CONTENT_TYPE"`) read nil: API tokens, webhook signatures and `Accept` checks failed in converted apps (35 such reads in the corpus). `rusp build` writes a literal name as Rusp's key and passes any other through `Rusp::Request.header_key`.
- **Integration tests take `as: :json` and `xhr: true`**, as the scaffolds of `rails new --api` write them (`get articles_url, as: :json`): the path gets `.json`, `Accept` is `application/json` and a POST/PATCH/PUT/DELETE sends its params as a JSON body; `xhr: true` sends `X-Requested-With: XMLHttpRequest`. They were unknown keywords.
- **`ActiveModel::Type::Boolean.new.cast`** (and `ActiveRecord::Type::Boolean`) casts as Rails does: `"0"`, `"f"`, `"false"`, `"off"` in either case, `false` and `0` are false, `""` and `nil` nil, the rest true (67 calls in the corpus, most on params).
- **A model with turbo-rails' `broadcasts_to` loads.** Its expansion put the commit callbacks as blocks after a method definition on one line, where the build does not turn blocks into methods, so the class raised `after_commit with a block needs rusp build` as it loaded (every `db:` task, `rusp test`, the server). It is now `after_commit :name` with the broadcast chosen by what the commit did (created, updated, destroyed), as turbo-rails does.
- **`db:migrate` and the other db tasks run in an app with a Rails-style controller concern** (`extend ActiveSupport::Concern`, as `bin/rails generate authentication` writes `Authentication`): they load the controllers' concerns but not the gems, so `ActiveSupport::Concern` was undefined.
- **Every helper of `app/helpers` is in every view**, as Rails includes them (`helper :all`): the build mixes each module into ApplicationController, so an app's helper also wins over a built-in one of the same name. Views could call none of them (`undefined method 'home_products' for HomeController`).
- **Helpers that take a block work as ActionView's.** `capture(&block)`, `content_tag(:div, class: "x") { ... }`, `link_to(url, **opts) { ... }`, `tag.section(...) { ... }`, `safe_join` and `<% x = capture do %>` in a template; a template calls the app's own block helpers (`<%= card "Recent" do %>...<% end %>`) as Rails does and writes their answer (they got the page's buffer as their first argument). `content_tag` takes any attributes (it took only `class:`), and the tag builder has every HTML and SVG element (`tag.svg`, `tag.path`, `tag.fieldset`, `tag.dialog`...).
- **Form objects: a plain class with `ActiveModel::Model`, `API`, `Validations` or `Attributes`** becomes a model without a table at build time: validations, errors, `valid?(:context)`, callbacks, attribute assignment and `model_name` as Rails' (it was `uninitialized constant ActiveModel::Model`; 11 corpus apps have such classes). A class with its own `initialize` needs no `super`. Also: a non-column attribute called `name` validated as the String `"name"` (the generated dispatch's parameter shadowed it).
- **`form_for`** (`form_for(@post)`, `form_for(resource, as: :user, url: ..., html: { method: :put })`, `form_for(:search, url: ...)`), with Rails' ids and classes (`new_post`, `edit_post_1`); `form_for(...) do |f|` written with parentheses around arguments that have their own compiled to invalid Ruby. `f.button` (with or without a block), `f.check_box` with options and its checked/unchecked values, `value:`/`id:`/`name:` and `data:`/`aria:` hashes on fields, `f.object`, `datetime_local_field`, `phone_field`; a form object's `attr_accessor` values fill its fields.
- **ActiveSupport's time conveniences**, loaded when the app uses them: `Time.current`, `Time.zone` (`now`, `today`, `parse`, `at`, `local`), `Date.current`, `5.minutes.ago`, `2.days.from_now`, `1.month.ago`, `beginning_of_day/week/month/year` and the `end_of_` forms (`Time.current` alone is in 910 lines of the corpus).
- **`String#html_safe`** answers a safe string, not escaped in a page (it was undefined, or the String itself under the provided API: 193 calls in 6 apps); **`{...}.to_json`** on Hashes, Arrays and the other core values; **`ERB::Util.url_encode`** (templates' Ruby is now read for the standard libraries they use, not their HTML's quotes); **`image_path`, `image_url`, `asset_url`, `font_path`, `javascript_path`, `stylesheet_path`** (they were taken for route helpers).
- **A Hash or an Array in the session comes back as one** (with String keys), as Rails' JSON session does; it came back as its `to_s` and `.each` on it crashed Fluxpinel. **`params.fetch(:contact, {})`** answers the nested params when the request has `contact[...]` (it answered the default), and a Hash default as params, so `.permit` works on it.
- **A partial under `app/views/layouts/`** (`render "layouts/site_header"`) is a partial, not a layout.
- **`assert_select` takes Rails' `?` values** (`assert_select "a[href=?]", post_path(@post)`) and the attribute operators `*=`, `^=`, `$=`, `~=`, `|=`; attribute names match in any case (`svg[viewBox=?]`).
- **Avo admins carry over.** `app/avo/resources/*.rb` are read as the admin panel's resources (fields as columns, form and show page, `has_many` fields as associated lists, `self.title`), and `mount_avo` / `mount Avo::Engine, at:` mount the panel at that path: the Avo files no longer stop the build (`uninitialized constant Avo`; 11 corpus apps have an Avo admin).
- **A partial whose name is not a Ruby name** (`_404.html.erb`) compiled to invalid Ruby (its local variable was named `404`).
- **Integrations can bring app code and model DSLs** (integration.rusp): `app DIR` adds a folder laid out like app/ (controllers, views, mailers) when the Gemfile turns the integration on, the app's own files winning; `model_macro NAME attrs ? conditions` gives the models that call a DSL its virtual attributes and the condition methods its validations name; `test_file` is loaded only by `rusp test`. The integrations now load after the framework's libraries (a provided `current_user` wins over the default hooks).
- **Namespaces as Rails' loader makes them**: a compact `class Api::V1::ChatsController` or `module Admin::PostsHelper` with no `module Api` anywhere raised `uninitialized constant Api`; the build defines the namespaces the folders imply. Controllers load after the controllers they inherit from (`admin/posts_controller.rb` after `admin/base_controller.rb`, a base controller that sorts later).
- **Association extensions** (`has_many :memberships do def grant_to(users) ... proxy_association.owner ... end end`, as Campfire and Fizzy write them) compile: the block's methods become the association's relation methods, picked by the association (`room.memberships.grant_to(users)`); they stopped the build. A concern that includes another one defined compactly (`include SessionLookup` in `Authentication`, with `module Authentication::SessionLookup` in authentication/session_lookup.rb) loads in the right order.
- **The migrations Rails generates for Action Text and Active Storage run**: `Rails.configuration` (Rails.application.config) and its `generators.options[orm][:primary_key_type]`.
- **Jobs take Active Job's arguments.** `perform_later(user, "note", notify: true)` reaches `perform(user, note, notify: false)` with the record found again by its class and id (`{"_aj_globalid" => "gid://rusp/User/1"}`), as Active Job does; Rusp's own `perform_later("user_id" => 1)` still hands `perform` that Hash. Jobs used to take one Hash, so a converted app's jobs got their records as Hashes of attributes. (Symbols inside the arguments come back as Strings.)
- **Tests: `assert_enqueued_with(job:, args:)` (247 calls in the corpus), `assert_performed_with`, `travel_to` / `travel` / `freeze_time` / `travel_back`** (Time.now frozen until the end of the test, 257 calls), and the modules tests include (`ActiveJob::TestHelper`, `ActionMailer::TestHelper`, `ActionCable::TestHelper`, `ActiveSupport::Testing::TimeHelpers`); a `teardown do` block before a `private` section ran as a private method and raised.
- **ActiveSupport's conveniences, loaded when used**: `to_sentence` (682 calls in 15 apps), `index_by`, `index_with`, `many?`, `excluding`, `second`, `symbolize_keys`, `stringify_keys`, `deep_merge`, `to_query`, `humanize`, `titleize`, `parameterize`, `pluralize`, `camelize`, `demodulize`, `truncate_words`, `in?`, `presence_in`, and `2.megabytes`; `delegate :x, to: :y` (prefix:, allow_nil:, private:) in any class, not only models; `x.try(:name)` with a literal name (a receiver without the method raises instead of answering nil); `Rails.application.key_generator` (the same keys Rails derives from secret_key_base) and `secret_key_base`.
- **`rate_limit ..., only: :show`** (a Symbol) crashed the app at boot; plain classes of app/models load after the classes they inherit from (`GithubClient < ProviderClient`).
- **`enum :status, %w[draft ready].index_by(&:itself)`** (and `.index_with(&:itself)`, `.to_h { |s| [s, s] }`) stores the Strings, as Rails does; the build made it an Integer enum, so `draft?` compared the column with 0.
- **`rusp test` on PostgreSQL and MySQL.** The test database was SQLite-only (`sqlite_master`, `PRAGMA foreign_keys`): config/database.yml's test database (only one whose name says it is for tests) is emptied and built from db/schema.rb as Rails builds it (then the migrations after it), tables are truncated between tests, foreign keys are off while fixtures load and PostgreSQL's id sequences move past the fixtures' ids. Migrations take `enable_extension` / `disable_extension` (a PostgreSQL schema's first line).
- **A database Rails made keeps its schema version.** `schema_migrations.version` is text there, so `db:migrate` sorted Rusp's own `7000100` after `20251124131658` and wrote `define(version: 7000100)` into db/schema.rb.
- **`helper_method :current_user`, `helper SomeHelper` and `add_flash_types :success` compile** in any controller or controller concern (the Rails authentication generator's `Authentication` concern calls `helper_method` in its `included` block): Spinel refused the call, because only the Rails-compatibility layer defined them. They do nothing: a view renders with its controller as its context, and every module of app/helpers is in every view.
- **An app's own `session_path` (and any route helper an integration also defines) is generated.** The build counted the helpers of every integration under gems/ as already defined, used or not, so an app whose route helper an unused integration also defined (`session_path`, say) had none of its own: NameError in a compiled app. Only the integrations the app uses count now.
- **`form.submit` writes Rails' `<input type="submit" name="commit" value="Create Post">`** (it wrote a `<button>`, so `assert_select "input[type=submit]"` and `input[type=submit]` styles missed it), and **`submit_tag`** is there (43 calls in the corpus, undefined before).
- **A resource without `index` or `show` has its path helper**, as Rails names a path by its first route: `resource :session, only: %i[new create]` (the Rails authentication generator's routes) gives `session_path` (the POST's), `resources :votes, only: [:create]` `votes_path`, `only: [:update, :destroy]` the member's name. The helper was undefined.
- **`rusp convert` turns a Devise app into Rusp's own authentication** (9 of the corpus's 30 apps use Devise): the `devise` call becomes Rusp's User model, a migration renames `encrypted_password` to `password_digest` (both bcrypt: existing passwords sign in), `devise_for :users` becomes Rusp's sign-in, sign-up and password routes at Devise's paths and under Devise's route names, `authenticate_user!` / `user_signed_in?` become `require_authentication` / `authenticated?`, Devise's test helpers become `SignInHelpers` (`sign_in user`), and Devise's messages, `config.responder` statuses and sign-up keys are kept; what Rusp's authentication lacks (lockable, timeoutable, omniauth, custom Devise controllers) is listed in CONVERSION.md. Integration tests get `set_signed_cookie(name, value)`.
- **`rusp convert` writes no stand-in for a gem**: a gem whose job a Rusp tool does is dropped for the tool (Sidekiq, GoodJob and Resque for Rusp jobs, mission_control-jobs for the job monitor, Avo, ActiveAdmin, Administrate and RailsAdmin for the admin panel, letter_opener for the dev mailbox, tailwindcss-rails: Tailwind is built in), its engine's route mounts the tool at the same path and `delivery_method = :letter_opener` becomes `:inbox`; a gem with no Rusp equivalent is dropped from the Gemfile (it was commented out) and CONVERSION.md lists it with the places the app used it, as a manual step. Tailwind's built stylesheet (app/assets/builds/tailwind.css) comes along; controllers an admin gem generated (`Avo::PostsController < Avo::ResourcesController`) are left out.
- **`rusp convert`, found on more apps:** a `require` of a gem that left the Gemfile is commented out (the app's calls stay listed); a Devise app keeps Devise's redirect hooks (`after_sign_in_path_for` and the others, `stored_location_for`), so its own override still decides where sign-in and sign-up go; `Devise::Test::IntegrationHelpers` included in a test class is converted too; an app's own sessions, registrations or passwords controller is left as it is (and listed); the admin resource `rusp new` writes gives way to the app's Avo resource for the same model, and an app/admin resource now wins over an Avo one whose model its class name implies (the build stopped at "a second resource").
- **A heredoc in an output tag compiles** (`<%= markdown(<<~MD, css_class: "docs") %>` ... `MD`): the wrapper's closing parentheses went on the terminator's line, where Ruby no longer sees the terminator ("unterminated heredoc" stopped the build). **`x&.try(:name)`** became `x&&.name`. `rusp convert` also comments out a `require` of a gem the old bundle brought along that Rusp does not compile (nokogiri, which came with Rails), and lists it.
- **A converted Devise app keeps its own sign-in, sign-up and forgot-password pages** (8 of the corpus's apps customize them): `app/views/devise/...` replaces Rusp's page with Devise's names mapped (`resource`, `resource_name`, `session_path(resource_name)`, `devise_mapping.x?`, `minimum_password_length`), and a failed sign-in puts Devise's message in `flash[:alert]` for the app's layout. **Plain classes load after the classes their body reads** (`GENERATORS = { ruby: RubyGenerator }` before ruby_generator.rb was loaded raised NameError), as Rails' autoloader finds them.
- **`rusp convert` turns Pagy's calls into Rusp's pagination** (`pagy(scope, limit:)` -> `scope.page(params[:page]).per(n)`, `pagy_nav` -> `paginate`, `@pagy.pages` and the others -> `total_pages`...), the page size from the app's `Pagy::DEFAULT`; what has no counterpart (`pagy_url_for`, a call over several lines) is listed. Files of app folders such as app/services load after the classes their body reads, as models already did.
- **Rails' SMTP settings are read whole**: `domain:` is the EHLO name (`SMTP_DOMAIN`), `tls:`/`ssl: true` TLS from the start (it was taken as STARTTLS), `enable_starttls`, `enable_starttls_auto: false`; `authentication:` (Rusp authenticates with AUTH PLAIN), `openssl_verify_mode` and the timeouts are accepted (certificates are still checked); they raised "unknown smtp setting" at boot. **`config.root`** in a setting (`"#{config.root}/tmp/cache"`), **`ActionMailer::Base.logger`** (and `= nil`), **`ActionMailer::Base.delivery_method =` / `.smtp_settings =`** in an initializer, and an Avo resource's `belongs_to` field whose column the table lacks (left out; the build stopped) also work.
- **`pin_all_from` of any folder of the app** (Stimulus controllers beside view components: `pin_all_from "app/components", under: "controllers", to: ""`): its files are served under `/assets/<to>/`; the build refused any folder but app/javascript and vendor/javascript.
- **`STATUSES.each { |s| define_method(:"#{s}?") { status == s } }` compiles** when the list is a literal constant of the same file (`%w[...]`, `%i[...]`, `["a", :b]`, `{ create: :post }` with two block names, the `do ... end` form with method parameters, `define_singleton_method`, a Hash constant over several lines whose keys the loop uses): the build writes one def per element, the element written in. 6 corpus apps define predicates this way; the build refused them as runtime metaprogramming.
- **`rusp convert`: an app with no users gets no sign-in** (`rusp new --skip-auth`: no users table, sign-in pages or the tests of them that failed in it); the `rails/health#show` route points at Rusp's health check under its own name (`rails_health_check_path` in tests); an initializer of a dropped gem is found by the gem's usual constant too (`RubyLLM` for ruby_llm, `Widget` for widget_rails).
- **A plain class under a model's name loads after the models** (`class CourseGeneration::Material` in app/models/course_generation/ beside the CourseGeneration model): plain classes of app/models loaded first, before the namespace existed.
- **Custom Turbo stream actions, as turbo-rails apps add them**: `turbo_stream_action_tag(:name, target:, template:, **attributes)` (in a view, a helper or on `turbo_stream`), and `Turbo::Streams::TagBuilder.prepend(Actions)` makes the module's actions `turbo_stream.name(...)` (the build includes it in Rusp's stream builder). `Turbo::Streams` was undefined.
- **`Rails.root.join(...).exist?` / `.read`** (and `file?`, `directory?`, `readlines`, `binread`, `size`: 42 such calls in the corpus) work: the build writes them `File.exist?(Rails.root.join(...))`, the path being a String in Rusp.
- **`rusp convert` keeps a data file of config/ the app's code reads** (`Rails.root.join("config/plans.json")`); it was left out as a file Rusp does not read.
- **`rusp convert` turns ViewComponent's components into Rusp's** (`< ViewComponent::Base` -> `< Rusp::Component`, `helpers.x` -> `x`, `<%= content %>` -> `<%= yield %>`; slots and `with_collection_parameter` listed): 3 corpus apps use ViewComponent.
- **A model loads after the models its body reads** (`validates :client_id, format: { with: VideoImport::UUID }`); `rusp convert` moves an admin engine's mount out of an `authenticate` block (Rusp's admin panel checks its own sign-in, and the build refused it inside one).
- **Fixtures: `author: one` for a `belongs_to :author`** with no authors.yml gets the id Rails gives that label (it went in as a column named `author`).
- **Routes:** `get "users/show"` (what `rails generate controller` writes) is `users#show`, named `users_show`; a route to a controller the app does not have answers 404 as in Rails instead of stopping the boot; route helpers take a trailing Hash as Rails' do (named segments, `format:`, `anchor:`, the rest as the query string: `edit_password_url(reset_password_token: t)` dropped the token).
- **Tests:** `flash[:notice]` in integration tests, `ActionMailer::Base.deliveries`, `ActionCable::Channel::TestCase`, `ActionMailer::TestCase`, `ActiveJob::TestCase`, `ActionView::TestCase`; `validates :x, length: { within: 6..128 }` was ignored (only `in:` was read); `request.fullpath`, `controller_name` and `controller_path`.
- **`rusp server`'s checks and the editor no longer flag words of a string inside an interpolation** (`class: "field#{" resize-y" if wide}"` reported `undefined method y`): the interpolation is read as code with its own strings blanked.

## 0.1.0.alpha5.1 (2026-12-29)

A hotfix for 0.1.0.alpha5: one fix, nothing else. It is a separate release instead of part of the next alpha because it restores a protection that 0.1.0.alpha5 lost, and apps in production should not wait for the next feature release to get it back.

### Fixed

- **A request body that trickles in is cut off again.** Up to 0.1.0.alpha4, once `RUSP_HEADER_TOTAL_MS` (30 s) has passed, a request whose body arrives slower than `RUSP_BODY_MIN_RATE` (1024 bytes a second on average) is closed, so a client sending a byte every few seconds cannot hold a connection, and its worker's slot, for as long as it likes. In 0.1.0.alpha5 that check was dropped from the server's sweep when the lean master's start-up work was merged, leaving only the idle timeout, which each new byte resets. It is back, and the security suite's slow-client tests cover it again.

### Install or upgrade

```sh
gem install rusp --pre   # 0.1.0.alpha5.1
```

In an app on 0.1.0.alpha5, run `rusp upgrade` once the gem is installed, then rebuild and redeploy (`rusp build`). Same Spinel as 0.1.0.alpha5 (49eda357b122).

## 0.1.0.alpha5 (2026-12-29)

Rusp 0.1.0.alpha5 makes the editor's underlines instant and the language server prebuilt, fixes `rusp console` and the commands around it, pushes live reload instead of polling, and turns the built-in tools into live views. It is still an **alpha, for testing**: please report what you find at https://github.com/AdamMusa/rusp/issues.

### The editor: language server and linter

- **Underlines as you type, at once.** The language server checks the edited file the moment a keystroke arrives (about 5 ms on a Campfire-sized app; it was up to half a second when a keystroke met the re-check of every file that followed an edit) and re-checks only the other files the edit can change, in the background, one file at a time while the editor is quiet. The first diagnostics come about 0.2 s after the server starts (it was over a second), and the server is prebuilt for every platform: `rusp lsp` downloads it, sha256-checked, instead of compiling it with Spinel for half a minute on the first start (`rusp check --fix` and bin/setup install it ahead). The VS Code extension shows a progress notification while the server starts and asks for a trusted folder.
- **Quick fixes that create what is missing.** The light bulb on a warning creates the missing view (one per bare `format.html` / `format.turbo_stream` in a `respond_to`), partial, layout or controller (with every action its routes name) with what `rusp generate` writes, and opens it; an action no route reaches gets *Add route* (into the `resources ... only:` or as a `get` line) and *Make it private*; a misspelled constant gets *Replace with Post*. Editors whose edits can't create files get the same fixes as a command the server carries out.
- **The VS Code extension 0.1.1** declares that it needs a trusted folder (it runs the app's `bin/rusp lsp`), so in Restricted Mode VS Code says it is off instead of the editor silently showing nothing; a slow start shows a progress notification, and a failed one offers the Output panel.

### `rusp console` and the commands around it

- **`rusp console` starts on a fresh app with Homebrew's Ruby 4.** In 0.1.0.alpha4 it crashed: IRB's type completor loaded `rbs` from the machine's Ruby, which requires `digest/sha2`, and Spinel's digest package collided with Rusp's `Digest` ("SHA256 is not a class"). Rusp's `Digest` now has CRuby's API (`Digest::SHA1`, `SHA256`, `SHA384`, `SHA512` and `MD5` are classes, with `new`, `update`/`<<`, `digest`, `hexdigest`, `file`, `Digest::SHA2`, `Digest.hexencode`) and owns `require "digest"` (and `digest/sha1`, `digest/sha2`, `digest/md5`, `base64`, `securerandom`), so a real gem that requires them gets Rusp's. The console no longer sees the gems of the machine's Ruby, and uses IRB's regexp completor unless the Gemfile names `repl_type_completor`.
- **App commands work from any folder inside the app** (`app/models`, `test/`...): `rusp server`, `console`, `db:migrate`, `generate`, `test` and the rest find the folder holding `config/routes.rb` (or a one-file `app.rb`), as Rails does, and path arguments follow. Outside any app, one line says what was looked for and suggests `rusp new`.
- **`rusp generate` checks the name first.** `rusp g scaffold title:string body:text` (no name) made `class Title:string` files; a name that is a field, has `=`, is a Ruby keyword or a class Ruby or Rusp already has is now refused and nothing is written (Rails 8.1 also refuses it). A second scaffold whose migration name is taken stops, as Rails does (`--force` replaces it, `--skip` keeps it).
- **`create_table` fails when the table exists**, as in Rails: it was `CREATE TABLE IF NOT EXISTS`, so a duplicate migration silently did nothing. `if_not_exists: true` keeps the old behaviour (also for `create_join_table`).
- **`db:*` tasks and `rusp console` don't resolve gems.** They take the Gemfile's last resolution (re-resolved only when the Gemfile, `rusp.lock` or a gemspec changes) and print no gems line; the db tasks build only the models, migrations and seeds (a no-op `db:migrate` takes about 0.6 s, was 1.5-2.5 s). The development tools' gems (`rusp_linter`, `rusp_lsp`, `rusp_console`) are never on the app's load path.
- **Errors read like Rails'.** An app error that stops a command (`db:*`, `runner`, `routes`, `test`, `console`) prints the message, the app's file and line (not the generated file in build/), the code around it and a hint, instead of a raw backtrace; `--trace` or `RUSP_TRACE=1` shows the full one.

### Development

- **Live reload is pushed, and updates only what changed.** A development page no longer asks `/rusp/dev/live` every 150 ms (385 requests and 173 KB a minute on an idle page); it opens one WebSocket and the server pushes each change once, when it happens: an idle page sends no request, and its socket hears one heartbeat every 30 s. A hidden tab holds no connection and catches up when shown; after a server restart the page connects again and reloads once if nothing it knows of changed. A stylesheet edit swaps the stylesheet in place; a template, partial, layout or Ruby edit refreshes the page with Turbo 8's morphing, keeping the scroll position, the focus, an open `<details>` and what the user typed (a full reload without Turbo); a Stimulus controller edit registers that controller again; a live view's template or method edit renders the view again on the server, with its state, and sends only what changed over its own socket, which the page's client shares. Measured from save to screen in a headless Chromium on a busy machine: a stylesheet 0.15-0.2 s, a Stimulus controller 0.15-0.2 s (was a page reload, 2.2 s), a template 0.4-0.55 s (was 0.63 s, losing the typed text and the focus), a method edit 0.4-0.6 s, a live view's template 0.25-0.3 s (519 bytes over its socket), a whole reload 1.7-3.5 s. Where no WebSocket gets through, the client waits on a request the server holds until something changes (30 s at most). Scripts under app/javascript are served from disk under `rusp server`, like stylesheets, and both keep plain URLs there. Development only: a release build has none of it.

### The built-in tools are live, and look the part

- **The admin panel, the job monitor, the mail inbox and the dashboard are live views** (Rusp::Live): they change in place, without page loads or polling. In the admin, lists, search (as you type), filters, sorting and pagination change without reloads, the new and edit forms check each field as it is typed (nothing is saved until you submit), saves and deletes run in place, and a record created, changed or deleted anywhere reaches every open admin page (a broadcast from committed writes). The job monitor follows jobs as they are enqueued, run, fail and finish (the job runner broadcasts), with retry, discard, pause and resume in place. A mail delivered in development appears in the open inbox at once; its HTML/text/source tabs open in place. The dashboard is pushed by the server, once a second and only what changed; the browser no longer sends a tick every second.
- **Access is unchanged, by construction**: a tool's live view renders its pages by running them through the app in process with the socket's cookies (`Rusp::ToolLive`), so the same routes, constraints, before_actions, CSRF checks and the admin's login, groups and permissions decide every render and every action. A refused render sends the browser to load the page, which gets the login page, the 403 or the 404 as before.
- **Small updates**: an update is a diff of the page's blocks (rows, list items, cards), so a changed row costs that row; see docs/modules.md#live-tools for the bytes and server instructions per event against the old pages.
- **One modern look for all four tools**: one stylesheet (`/rusp-tools.css`, replacing `/rusp-admin.css` and `/rusp/dashboard.css`) and one script (`/rusp-tools.js`, replacing `/rusp-admin.js`); a sidebar with an icon for each section, resource and mounted tool, a header with search and the signed-in admin, cards with counts, row actions as icons, badges for job states and mail parts, empty states, toasts for flashes; light and dark following the system; responsive down to a phone. The icons are drawn for Rusp, one cached SVG sprite (`/rusp-tools.svg`; no icon font, no CDN).
- **/dashboard and /jobs open without a sign-in in development and test** (to a browser on this machine, like /mail), and stay closed elsewhere: in production, with nothing opting them in, they answer 404 with a page saying how to open them, so they are never public by accident. Before, both needed a signed-in admin in every environment.
- **Empty pages that help**: an empty inbox says "Your inbox is empty" over an illustration in the accent colour, with a **Send a test email** button (a sample message through the app's mail setup, which appears at once) and the line that sends one of the app's own mailers, to copy (`NotifierMailer.hello(to).deliver_later`); the job monitor with no jobs shows one of the app's jobs enqueued, and with nothing failed says so; the dashboard waits for the app's first request with a link to open it; an admin resource with no records offers its first one and `Post.create!(title: "Hello")`. Each links its docs.

### Settings where Rails keeps them

- **The health check is Rails' line in `config/routes.rb`**: `get "up" => "rusp/health#show", as: :rusp_health_check`, with probes next to it (`health_probe :database`, `health_probe(:cache) { ... }`) or in a health controller of the app's own (`class HealthController < Rusp::HealthController; health_probe(:disk) { ... }; end`).
- **Who may use a tool is said in the routes**, as Rails apps do for Mission Control and Sidekiq's web UI: `authenticate :user, ->(u) { u.admin? } do mount Rusp::Dashboard => "/dashboard"; mount Rusp::Jobs => "/jobs" end` (a signed-in user the lambda accepts; signed out, to `/sign_in` and back; refused, 404), or a `constraints` block around the mount line, which alone decides. Either applies in every environment. `rusp new` writes the block, commented, above the mount lines.
- **The admin's access is a controller of the app**: `rusp new` and `rusp generate admin` write `app/controllers/admin/application_controller.rb` (`class Admin::ApplicationController < Rusp::Admin::Controller`) with `before_action :authenticate_admin` and the login's `sign_in_admin`, `sign_out_admin` and `authorize_admin` as plain methods over the app's authentication (`start_new_session_for`, `terminate_session`, `current_user`). The panel's pages run under it, so its filters apply. `config/admin.rb` keeps the panel's settings (the brand, the dashboard's widgets).
- **`config/application.rb` is the module and its Application class** with a few commented `config.*` lines; code that sets things up (feature flags, services) goes in `config/initializers/*.rb`.
- **Older apps keep working.** `Rusp.health_check`, `Rusp.health_probe` and `Rusp.dashboard` in `config/application.rb`, `Rusp::Dashboard.authenticate :admin` (and `Jobs`, `Mailbox`) and the `Rusp::Admin.sign_in_with` / `sign_out_with` / `authorize` hooks of `config/admin.rb` still work, deprecated: `rusp check` reports each with where it moves, and `rusp check --fix` moves those it can (the health check and one-line probes into the routes, `authenticate :admin` into an `authenticate` block, the hooks `rusp new` wrote into the admin's controller, deleting a `config/admin.rb` or initializer it empties). docs/modules.md#settings-in-their-older-places.

### Smaller and quicker to start

- **Solo mode.** A release build of an app with no database and no WebSockets now serves from the process it was started in, its own supervisor until load needs more workers (16 connections, or a saturated loop), when the master and workers take over (`RUSP_SOLO=0` turns it off). A small watchdog process restarts it if it is killed (served again in about 10 ms under load); it is skipped under systemd or as PID 1, where the service manager restarts it. Against a Rust (axum) hello: CPU to the first answer 5.6 ms against 7.2 ms, binary 2.64 MB against 2.71 MB, idle RSS level.
- **A release build compiles in only the parts the app uses**: parked requests (coroutines), live views, turbo streams, redirect routes and the multi-line request log are left out when no file of the program names them (`RUSP_COROUTINES`, `RUSP_LIVE`, `RUSP_TURBO`, `RUSP_REDIRECTS`, `RUSP_REQUEST_LOG` set to `1` force them in; docs/settings.md). Development and test builds keep them all.
- A rolling restart's drain closes idle keep-alive connections and answers a request still on its way with `Connection: close`.

### Fixed

- **Security: a wrong password could sign in to /admin in a compiled app.** Spinel compiles a block whose last expression is an `if` (or `unless`) with no `else` so that, when no branch runs, the block answers whatever a block called during its body last answered, not nil; the admin's `sign_in_with` hook that `rusp new` wrote ended that way, and a value left by a block run inside `User.find_by` made a wrong password look like a user. The login is now `sign_in_admin`, a method of the app's controller (methods are compiled right) that answers nil by explicit returns; a login that answers a user without starting a session is refused; no block of Rusp's or of the code it generates depends on that nil; `rusp check` flags a `sign_in_with` block ending that way, and `--fix` moves it. A compiled test signs in with wrong passwords and unknown users. Reported to Spinel with a standalone reproduction.
- **`rusp convert`: the admin's login works in the converted app.** The app's own `ApplicationController`, copied over the one `rusp new` writes, now keeps including the `Authentication` that the conversion gives the app (unless the app signs users in its own way), and a converted app with the admin builds again.
- **A `Rusp.spawn` block (or a `Rusp::Task`) that sleeps now wakes on time with no request in flight.** In a compiled app the event loop ran coroutine timers only while some request was parked, so `Rusp.sleep_ms` in a spawned loop slept until the next parked request; the loop's pass now runs due coroutine timers, and its wait ends at the next one.

### Notes

- Apps that mount none of these tools build the same binary as before: the live tools' code (`lib/rusp/view/tool_live.rb`, `tool_ui.rb`, `live_blocks.rb`) is compiled in only with a tool.

### Known issues

- A gem's `require "json"` still loads Spinel's json package over Rusp's `JSON`, so JSON that gem generates loses Rusp's HTML escaping (unchanged from 0.1.0.alpha4).
- At this Spinel, `rusp build` of a full `rusp new` app (authentication, the admin, a scaffold) spends most of its time in Spinel's type analysis: about 8 minutes on a GitHub runner, 10-14 minutes on a busy laptop. `rusp server`, `console`, `test` and the `db:` tasks run on the interpreter and are not affected.

### Install or upgrade

```sh
gem install rusp --pre   # 0.1.0.alpha5
rusp new myapp           # downloads the app's database adapter
cd myapp && rusp server  # downloads Spinel the first time
```

In an app made with 0.1.0.alpha4, run `rusp upgrade` once the 0.1.0.alpha5 gem is installed, then `rusp check --fix`, which moves the health check, tool access and admin hooks to their new places (the old ones keep working, deprecated). This release uses the same Spinel as 0.1.0.alpha4 (49eda357b122, from Rusp's fork).

## 0.1.0.alpha4 (2026-12-29)

Rusp 0.1.0.alpha4 makes the `rusp` command plain Ruby, downloads only what a command needs, the first time it needs it, and runs on Windows itself, without WSL2. It is still an **alpha, for testing**: please report what you find at https://github.com/AdamMusa/rusp/issues.

### The `rusp` command is Ruby

- **Nothing to compile or download for the command itself.** `gem install rusp` now installs the `rusp` command's Ruby and the framework (about 1.1 MB), and the command runs on your Ruby, in the launcher's own process. Before, `rusp check --fix` downloaded the framework (3.6 MB) and a compiled `rusp` command for your platform (about 3 MB), and a platform without one compiled it with Spinel. The command was compiled because it began as a Spinel program like the apps it builds; nothing in it needs Spinel (its few native calls now use Ruby's standard library), and under Ruby it starts as fast: `rusp --version` answers without loading the CLI. Its output is unchanged, line for line, colours included.
- **Every command says how long it took**, as its last line on standard error (`done in 1.8s`, `failed after 3.2s`, from the moment the command started); `rusp server` and `rusp console` say `ready in 412ms` once the app answers or the prompt is up. Piped and `--json` output are unchanged.

### Downloads: only what a command needs, when it needs it

- **`rusp new demo --database postgresql` (or `mysql`) installs that adapter and nothing else**: the `rusp_pg` or `rusp_mysql` gem, from RubyGems, the first time. It no longer downloads SQLite, and an app whose databases are all PostgreSQL or MySQL now links a small stand-in for SQLite (compiled in a second) instead of SQLite itself. `rusp new demo` (SQLite, the default) downloads the prebuilt SQLite (2 MB) and nothing else.
- **Spinel and Fluxpinel (22-26 MB) are downloaded by the first command that compiles or runs the app** (`rusp server`, `build`, `console`, `test`, `routes`, `db:migrate`...), not by `rusp new`, `generate` or `--version`. An existing app gets the adapters its Gemfile and `config/database.yml` name, on its first build.
- **Each download is one line saying what it is, its size and why** (`Downloading Spinel 5ce2007b398a with Fluxpinel (24.6 MB): rusp server needs it (once per Spinel revision)`), then its progress bar and the line saying it was verified. In 0.1.0.alpha3 the setup prompt listed every piece before one total ("Spinel compiler, framework, rusp command, SQLite: 34.5 MB"), which read as if SQLite alone were 34.5 MB, and it downloaded SQLite for apps that never use it. Checksums are still checked against the gem's toolchain.json.
- `rusp check --fix` still installs everything the app in the current directory needs, up front (outside an app: Spinel), and **`rusp check --fix --all`** every piece and adapter gem, for CI images and offline use. `RUSP_NO_DOWNLOAD=1` refuses every download.
- `rusp_linter` and `rusp_console`, which every new app's Gemfile names, are now published to RubyGems with the other gems (they ship inside the `rusp` gem too).

### Windows, natively

- **`gem install rusp --pre` on a Windows Ruby** (RubyInstaller with its Devkit, or MSYS2's UCRT64 Ruby) now installs a working `rusp`: `rusp new`, `generate`, `db:migrate`, `console`, `server` and `build` run in PowerShell or an MSYS2 shell, and the built app is `bin\myapp.exe`. Before, a Windows Ruby was told to use WSL2, which still works as it did.
- **A prebuilt `windows-x86_64` toolchain**: Spinel with Fluxpinel, and SQLite, built with MinGW-w64 gcc against the UCRT and checked to load only Windows' own DLLs. A built app links statically and needs no MinGW DLL beside it.
- **`rusp server` on Fluxpinel**, as on macOS and Linux, except that a change restarts the interpreter (Windows has no `SIGHUP` to send it); Rusp's SQLite DLL is found through `PATH`.
- **Serving**: one process, its event loops on threads (`RUSP_THREADS`), under a supervisor that restarts it when it crashes with the POSIX supervisor's backoff and restart limits, and turns Ctrl-C, Ctrl-Break and closing the console into a graceful stop. Worker processes, elastic workers and zero-downtime reload are not on Windows yet.
- **Rusp's C carries integers as `intptr_t`**, not `long`: under Windows' LLP64 model `long` is 32 bits, which cut pointers, clocks and byte counts. On macOS and Linux `intptr_t` is `long`: the same machine code.
- Release CI runs the install test on Windows too (`gem install`, `rusp check --fix`, `new`, scaffold, `db:migrate`, `rusp server`, `build`, serve). See docs/windows.md for where Windows stands and its design.

### Added

- **Mistakes underlined while you type, like a compiler's.** `rusp lsp` now reports what Ruby only raises when a request reaches the line: an undefined method on a model or another class of the app (`Blog.ne`: *undefined method 'ne' for class Blog (a model); did you mean 'new'?*, with the quick fix), on a record the action loaded (`@blog.titel`, in the controller and its views), an undefined constant close to one that exists (`Blgo`), and the wrong number of arguments to a method the app defines. Edits are checked once per burst of keystrokes, and diagnostics carry the document version and UTF-16 columns as editors expect.
- **Red, yellow and faded, as compilers mean them.** Errors are what will fail; warnings are missing pages (an action without a view, which also gets a *Create app/views/...* fix with the generator's text; a route to a missing action, with an *Add PostsController#action* fix; a missing template, partial, layout or route helper), deprecated APIs that still work and what Rusp does another way; unused private methods are faded hints. Deprecations are struck through (`before_filter`, `update_attributes`, `render text:`, keyword `enum`...) with the replacement as the quick fix.
- **A complete language server.** Besides diagnostics, completion, definition, hover and symbols: references and rename (methods, constants, columns across views, instance variables across a controller and its views, locals), workspace symbols, signature help, folding and selection ranges, document links (`render "form"` to the partial, `to: "posts#show"` to the controller), code lenses (an action's routes, *Run test*), inlay hints with Spinel's types, semantic tokens, the call hierarchy, formatting, type definition, incremental sync, progress for Spinel's analysis and configuration from the editor. Emacs setup in docs/tooling.md.
- **Method edits without a restart.** An edit inside a controller's, helper's, model's, job's or mailer's methods (the usual fix, like `Blog.ne` to `Blog.new`) is patched into the running workers; anything else in Ruby reloads the whole app.
- **Templates and stylesheets without a restart.** `rusp server` loads an edited template into the running app and puts the page rendered again in place (0.2 s from save to screen), and serves stylesheets from disk so an edit swaps them (0.26 s).
- **`rusp lint` runs the language server's checks too** in an app (`rusp/undefined-method`, `rusp/undefined-constant`, `rusp/wrong-arity`, unknown columns, routes, helpers, templates), so the terminal and CI see what the editor underlines.
- **`rusp server` checks the app at boot and after each change** and prints the errors (file:line, the message, the suggestion) at once, without waiting for a request.
- **The development error page and live reload.** An HTML request that raises in development gets an error page with the file, the line and the code around it, the suggestion and the backtrace, instead of a text dump; while a change doesn't build or doesn't boot, pages show that error and the previous version keeps serving. Pages reload by themselves after each change (keeping their scroll position), swap stylesheets without a reload when only CSS changed, and show or clear errors without a refresh. Development only: a release build has none of it (`RUSP_LIVE_RELOAD=0` turns it off).
- **Request logs in Rails' shape.** A logged request now reads as it does in a Rails development log: `Started GET "/posts" for 127.0.0.1 at ...`, `Processing by PostsController#index as HTML`, the parameters (filtered), each SQL statement with its name (`Post Load`, `Post Count`, `CACHE Post Load` for the query cache), its time, its bound values and the action, template or partial it ran from, `Rendered posts/_post.html.erb`, `Rendered collection of ... [3 times]`, `Rendered posts/index.html.erb within layouts/application` and `Rendered layout ...` with their duration and GC time, `Redirected to ...`, and `Completed 200 OK in 7ms (Views: 3.4ms | ActiveRecord: 0.6ms (1 query, 0 cached) | GC: 0.5ms)`, with a failed request's error after its Completed line. Jobs (`Enqueued`, `Performing`, `Performed ... in 3.21ms`), mail (`Delivered mail`), fragment caching (`Read fragment`, `Write fragment`) and Action Cable have their lines too. Development shows everything (its log level is now `debug`); production with `RUSP_LOG=1` writes the info lines (Started, Processing, Parameters, Redirected to, Completed), each with the time, the process and the request id. A request's lines, the app's own among them, go out in one write when it ends. SQL lines are colored on a terminal (`NO_COLOR` and `config.colorize_logging = false` turn that off). JSON logs (`RUSP_LOG_FORMAT=json`) are unchanged. See docs/tooling.md, "Request logs".
- **`config.filter_parameters`.** `config.filter_parameters += [:passw, :token]` (Rails' `filter_parameter_logging.rb` initializer included, which `rusp convert` now keeps) sets the names whose values are logged as `[FILTERED]`, in parameters and in the values bound to columns in SQL lines; Rails' list is the default.
- **Rails' instrumentation events.** `process_action.action_controller`, `start_processing.action_controller`, `redirect_to.action_controller`, `sql.active_record`, `render_template.action_view`, `render_partial.action_view`, `render_collection.action_view`, `enqueue.active_job`, `perform.active_job` and `deliver.action_mailer` are published while something subscribes, with Rails' payload keys, through `Rusp.subscribe` and, for gems such as lograge, `ActiveSupport::Notifications.subscribe`.

### Live views

`Rusp::Live` now works the way Phoenix LiveView does, in Ruby and Rails style ([views-and-frontend.md](docs/views-and-frontend.md#live-views-rusplive)):

- **Static/dynamic diffs.** `rusp build` splits each live template into its static parts and dynamic slots. The statics travel once per socket; an update carries only the slots whose output changed (`{"0":"11"}` for a counter), by index. Branches (`if`/`unless`/`case`) are trees of their own; loops send their body's statics once and then only the items that changed, moved, or are new. The server keeps a 64-bit hash per slot, not the rendered HTML. The browser keeps a copy of the template, merges each diff into it and morphs the DOM.
- **Live pages and navigation.** `live "/products", ProductsLive` in the routes serves a page holding the view. `live_redirect` and `push_navigate` mount another live route over the same WebSocket; `live_patch` and `push_patch` change the URL and call `handle_params`, as do the back and forward buttons. `self.page_title =` sets the document's title.
- **Streams and temporary assigns.** `stream`, `stream_insert` (with `at:` and `limit:`), `stream_delete` and `reset: true` send collection changes without the server keeping the collection; `temporary_assign :name, value` resets an assign after each render.
- **Live components and uploads.** `live_component TodoComponent, id: ..., todo: t` keeps a component's state across renders (`update_assigns` receives the assigns). Events aimed at it (`rusp-target="<%= myself %>"`) re-render only that component. `allow_upload`, `live_file_input` and `consume_uploads` send files over the WebSocket in chunks, with progress, and hand them over as `Rusp::UploadedFile` (for Active Storage's `attach`).
- **Forms and events.** `rusp-change` on a form sends `_target`; `rusp-feedback-for` hides errors until a field is used; `rusp-debounce` (also `"blur"`), `rusp-throttle`, `rusp-disable-with`, loading classes, `rusp-blur`, `rusp-focus`, `rusp-keydown`/`rusp-keyup` (with `rusp-key`), window key events and `rusp-click-away`.
- **`handle_info` on the server.** A `Rusp::Live.broadcast` (or a presence change) is parsed once per worker and runs each subscribed view's `handle_info` there, at the end of the event loop's pass; only the diff goes to the browser, pushed as `[{"0":"11"}]`, and nothing when it changed nothing. The browser no longer receives the broadcast and hands it back: about 71 bytes down and none up per view, against 150 and 36 before. `send_info(message)` hands a message to the view's own `handle_info` the same way, for results from `Rusp.spawn`.
- **Unchanged scalars are not rendered.** A slot that reads only instance variables holding Integers, Floats, Symbols, true, false or nil is skipped when they equal their values at the last render.
- **JS commands and hooks.** `Rusp::JS.show/hide/toggle/add_class/transition/push/...` run in the browser without a round trip. Client hooks (`rusp-hook`, `window.RuspHooks`) get `mounted`, `updated`, `destroyed`, `disconnected` and `reconnected`, with `pushEvent` and `handleEvent`. `track_presence` and `presence_list` work in live views.
- **Reconnects and development.** After a reconnect each view joins again with its URL, and forms with `rusp-change` resend what the user typed. In development an exception in a live view is shown over the page. `Rusp.enableLatencySim(ms)` delays live messages in the browser.
- **Smaller and faster than Phoenix LiveView.** Live views use a short cable identifier, a short message form (`[n, data]`: 28 bytes for a click) and a compact reply (67 bytes for a counter's update, 93 from LiveView). `bench/live_run.rb` compares the two on a counter, 1,000 rows (as a loop and as a stream) and a form: Rusp sends fewer bytes each way, mounts with fewer bytes, and takes a third to a half of LiveView's instructions per event.

Apps written for the previous `Rusp::Live` keep working without changes: the same classes, handlers and attributes. Only the wire protocol between `rusp.js` and the server changed, and a client that puts the token in the subscription identifier still mounts.

### Fixed

- **An app pinned to an older Rusp whose toolchain does not start here** (a Linux toolchain from before 0.1.0.alpha3 needs libcrypt.so.1, libffi and OpenSSL as shared libraries) now stops with one message saying so, and `rusp check --fix` moves it to this version, as `rusp upgrade` does.
- `rusp server` says why the app stopped (its exit status; when Fluxpinel itself cannot start, the missing library and the package that provides it) and that it starts again on the next save.
- `rusp console` says in one line when IRB does not load on Fluxpinel. Spinel is pinned at 49eda357b122 (799b7fce2d35 and its Windows port), whose Fluxpinel finds its IRB libraries in the tree it was unpacked in; `cli/spinel_install.sh` fetches only the commit it builds.
- **`/admin`, `/dashboard` and `/jobs` on a new app's first run.** In 0.1.0.alpha3 they answered a bare "Not Found": the dashboard lived at `/rusp/dashboard`, the job monitor had no page and the admin panel needed `rusp generate admin` first. A new app's `config/routes.rb` now mounts all three (`mount Rusp::Admin => "/admin"`, and so on). Signed out, each sends you to the admin's login page, which says how to make the first admin (`bin/rusp admin:create you@example.com`); with no data yet each shows an empty state that says what to do next ("No jobs yet. Enqueue one with `bin/rusp generate job Cleanup`, then `CleanupJob.perform_later`"). In production they stay behind the admin login.
- **Error pages.** A new app's `public/400.html`, `404.html`, `422.html` and `500.html` are plain, centered pages: the status beside a short title ("404 | Page not found", "500 | Something went wrong"), one line of explanation and a link home, in light and dark, each a self-contained file (no external assets). `rusp check --fix`, which `rusp upgrade` runs, adds the pages an app lacks and replaces those still as an older `rusp new` wrote them; a page you edited is kept.
- **Development's error pages.** In development a browser no longer gets a bare "Not Found" or a text backtrace. An unknown path shows the 404 page with the request and the app's routes (at `/admin`, `/dashboard`, `/jobs` or `/mail`, also the line that mounts that tool); an exception shows the 500 page with the exception and its backtrace, to this machine only. API clients still get JSON and other clients plain text.
- **The VS Code extension starts the server from the Dock or Finder.** It runs the app's own `bin/rusp lsp`, which works without the shell's PATH, and says why when the server can't start instead of showing nothing.

### Changed

- **New apps load Turbo, as Rails 8 apps do.** `rusp new` pins `"@hotwired/turbo-rails"` (Rusp's vendored Turbo 8) in `config/importmap.rb` and imports it in `app/javascript/application.js`. Links and forms then load the next page without a full reload, a slow page shows Turbo's progress bar, and resting the pointer on a link fetches its page ahead of the click (Turbo's hover prefetch; `data-turbo-prefetch="false"` or `<meta name="turbo-prefetch" content="false">` turns it off). `rusp new --skip-hotwire` leaves Turbo and Stimulus out. `rusp upgrade` to this version adds the pin and the import to an app that loads the import map and names Turbo nowhere; an app that chose otherwise is left as it is. See docs/views-and-frontend.md#turbo.
- `link_to` takes `data:` (`data: { turbo_method: :delete, turbo_confirm: "Sure?" }`) and writes `method: :delete` as `data-turbo-method`; `button_to` takes `form:`, `form_class:` and the button's own attributes. Before, a `data:` Hash given to `link_to` was written as one attribute.
- Turbo Stream answers the Rails way: `format.turbo_stream` in `respond_to` (the action's `.turbo_stream.erb`, or a block) and `render turbo_stream: turbo_stream.replace(...)`. A Turbo form submission's Accept header now reads as `:turbo_stream` (`request.format`), so it gets the stream when an action offers one.
- `request.prefetch?` tells a page fetched ahead of a click (`X-Sec-Purpose: prefetch` from Turbo, `Sec-Purpose` from a browser), for GET actions with side effects.
- The new app's layout marks its stylesheet `"data-turbo-track": "reload"`, so a deploy that changes it reloads open pages fully.
- **The welcome page** groups its links like a framework's start page: the scaffold command, then Documentation (the Rails Guides, Rusp's guides, what is different, deploying), the built-in tools the routes mount, and Rusp's source code and changelog.

### Performance

- With request logs off (production's default), every instrumentation point is one global read: hello, the CRUD API and the room page run the same number of instructions per request as before (hello 51.5k either way; docs/production.md). With `RUSP_LOG=1`, a request's info lines cost less than the single line they replace (hello 119k instructions a request against 124k): one write per request, timestamps formatted once a second.

### Install or upgrade

```sh
gem install rusp --pre   # 0.1.0.alpha4
rusp new myapp           # downloads the app's database adapter
cd myapp && rusp server  # downloads Spinel the first time
```

In an app made with 0.1.0.alpha3, run `rusp upgrade` once the 0.1.0.alpha4 gem is installed: it moves `rusp.lock` and the Gemfile and runs `rusp check --fix`. (0.1.0.alpha3's own `rusp upgrade` cannot install 0.1.0.alpha4, which has no framework or command asset to download: install the gem first.) An app not moved yet keeps running on 0.1.0.alpha3.

## 0.1.0.alpha3 (2026-12-27)

Rusp 0.1.0.alpha3 makes the prebuilt toolchain start on any mainstream Linux and on older Macs, runs every development command on Spinel's interpreter (only `rusp build` compiles), and gives the `rusp` command one output style with download progress and retries. It is still an **alpha, for testing**: please report what you find at https://github.com/AdamMusa/rusp/issues.

### Fixed

- **`rusp s` on Fedora, Arch, openSUSE and other distributions.** In 0.1.0.alpha2 the development server stopped at once with `fluxpinel: error while loading shared libraries: libcrypt.so.1: cannot open shared object file`, then printed "server stopped; it starts again after the next change" on every save. The prebuilt Fluxpinel, Spinel's interpreter that `rusp s` runs the app on, was built on Ubuntu 24.04 and loaded Ubuntu's libcrypt, libffi and OpenSSL. It now links them in, and needs nothing but glibc.
- **Linux systems older than Ubuntu 24.04.** Every Linux binary of 0.1.0.alpha2 needed glibc 2.38, so Debian 12, Ubuntu 22.04, RHEL 9 and older could not run them. The Linux toolchain is now built against glibc 2.28: Debian 10, Ubuntu 18.10, RHEL 8, Fedora 29, openSUSE Leap 15.3 and anything newer.
- **macOS 12 to 14, and Macs without Homebrew's OpenSSL.** The macOS binaries needed macOS 15, and Fluxpinel loaded OpenSSL from Homebrew. They now run on macOS 12 (Monterey) and later with only the system's libraries.
- **A program that does not start says why.** When a downloaded program cannot load, `rusp check --fix`, `rusp check` and `rusp s` name the missing library (or the glibc or macOS version it needs) and the package that provides it on your distribution: `sudo dnf install libxcrypt-compat`, `sudo apt install libffi8` and so on. `rusp s` stops with that message instead of looping. `rusp check` now runs each installed program once to check that it starts.
- On Alpine and other musl systems, `rusp check --fix` builds Spinel and the `rusp` command from source instead of downloading glibc binaries ([Alpine and musl](docs/installation.md#alpine-and-musl)).

### Development: only `rusp build` compiles

- **Every development command runs the app on Fluxpinel**, Spinel's interpreter: `rusp server`, `console`, `test`, `runner`, `routes`, the generators and every `db:` task write the app's Ruby (about a second) and run it, a few seconds each. In 0.1.0.alpha2 `rusp db:migrate` and its kin compiled the whole app first, which took over half an hour on a fresh scaffold app. `rusp build` (and `rusp export`) is the one command that compiles. Without Fluxpinel the other commands say how to install it instead of compiling.
- **`rusp s` no longer crashes its workers** with "unsupported a IO::Buffer as an FFI pointer": under the interpreter every worker died at startup and was restarted forever. JSON rendering and streamed template loops no longer stop the app under the interpreter either, and interpreted workers are not recycled every few seconds.
- `rusp check` runs in seconds: it checks the toolchain, `rusp.lock`, the gems, the config files and the build's own steps; `rusp check --deep` adds Spinel's analysis of the whole program and the gem probes. It never deletes or replaces a built binary.
- `rusp build` compiles in stages, one line per phase with its time; what Spinel and the C compiler print goes to `log/build.log` (`rusp build --verbose` shows it too), and a refused construct is shown as a compiler error with the file, line, a caret and the fix.
- `db/schema.rb` is written after migrations in development, and `rusp db:migrate` says when nothing was pending.

### The `rusp` command's output and setup

- **One style for every command**: a right-aligned status column coloured per word (`create`, `identical`, `skip`, `conflict`...), checklists with the fix under each problem in `rusp check` and `rusp doctor`, a Next steps frame after `rusp new`, elapsed times and sizes. Colour only on a terminal, never with `NO_COLOR` or `RUSP_NO_COLOR`; ASCII marks outside a UTF-8 locale.
- **Setting Rusp up says what it does.** A command run before the setup says what Rusp needs and how big it is, and on a terminal asks "Download now? [Y/n]". Each download shows its progress (size, bar, percentage, speed) and then that it was verified; a dropped connection, a timeout or a server error is retried, and Spinel is never built from source without saying so.
- `rusp upgrade 0.1.0.alpha3` adds `gem "rusp_linter"` and `gem "rusp_console"` to the app's development group when its Gemfile lacks them, and moving back to an earlier version takes them out.

### How the release is checked

Before anything is published, CI checks every program and shared library of the toolchain: on Linux it may load only glibc's own libraries and nothing newer than glibc 2.28, and on macOS only `/usr/lib` and `/System`, built for macOS 12. The Linux toolchain is then install-tested on Fedora, Arch, Debian stable, openSUSE Tumbleweed and AlmaLinux 8 with only Ruby and a C compiler added, besides Ubuntu and both macOS architectures. Each runs the whole Getting Started: `rusp check --fix`, `rusp new`, a scaffold, `rusp db:migrate`, `rusp s` serving a page and then a view edited while it runs, `rusp build`, and the built app serving.

### Install or upgrade

```sh
gem install rusp --pre   # 0.1.0.alpha3
rusp check --fix         # downloads and verifies the new toolchain, once
```

In an app made with an earlier alpha, run `rusp upgrade 0.1.0.alpha3`, which moves its `rusp.lock` and Gemfile to this release.

This release uses Spinel 5ce2007b398a from Rusp's fork, github.com/AdamMusa/spinel, where that revision is tagged `rusp-v0.1.0.alpha3`.

## 0.1.0.alpha2 (2026-12-27)

Rusp 0.1.0.alpha2 makes `rusp s` work after a prebuilt install. It is still an **alpha, for testing**: please report what you find at https://github.com/AdamMusa/rusp/issues. What Rusp is, the platforms, what is in the gems and the known limitations are as in 0.1.0.alpha1 (https://github.com/AdamMusa/rusp/blob/main/CHANGELOG.md).

### Fixed

- **`rusp s` after `gem install rusp --pre` and `rusp check --fix`.** In 0.1.0.alpha1 the development server stopped at once on every platform with `cannot load such file -- io/buffer (LoadError)`. `rusp s` runs the app on Fluxpinel, Spinel's interpreter, and the prebuilt Fluxpinel looked for Spinel's libraries and its C compiler settings in the directories of the machine that built the release. It now finds them beside itself, where `rusp check --fix` unpacks them, so `rusp s` serves the app, reloads on save and compiles the app's C fragments with the compiler on your machine. `rusp build` was not affected.
- **The release is checked the way you use it.** Before anything is published, CI installs the gem on each of the four platforms and runs the whole Getting Started: `rusp check --fix`, `rusp new`, a scaffold, `rusp s` serving `/` and `/posts` and then a view edited while it runs, `rusp build`, and the built app serving.
- On a Ruby for Windows itself (RubyInstaller, MSYS2, Cygwin), `rusp` says that Rusp runs on Windows under WSL2, and how to set that up.
- Building Spinel from source (on a platform with no prebuilt toolchain) with a Ruby older than 3.3 installs the `prism` gem that Spinel's build needs.

### Install or upgrade

```sh
gem install rusp --pre   # 0.1.0.alpha2
rusp check --fix         # downloads and verifies the new toolchain, once
```

In an app made with 0.1.0.alpha1, run `rusp upgrade 0.1.0.alpha2`, which moves its `rusp.lock` and Gemfile to this release.

This release uses Spinel 9ec7349189ae from Rusp's fork, github.com/AdamMusa/spinel, where that revision is tagged `rusp-v0.1.0.alpha2`.

## 0.1.0.alpha1 (2026-12-26)

Rusp 0.1.0.alpha1 is the first public release of Rusp. It is an **alpha, for testing**: things will break, and APIs may still change before 0.1.0. Please report what you find at https://github.com/AdamMusa/rusp/issues. Include `rusp check --json` output and the steps that led to the problem.

Rusp is a Ruby full-stack framework with the conventions of Rails. [Spinel](https://github.com/AdamMusa/spinel), an ahead-of-time Ruby compiler, compiles each app into one native executable. The server, database, assets, jobs and WebSockets are all inside that executable, and nothing else needs to be installed to run it.

### Install

You need macOS, Linux or Windows with WSL2, Ruby 3.1 or newer (only to install the gem) and a C compiler: `xcode-select --install` on macOS, or `build-essential` on Debian and Ubuntu (WSL2's included).

```sh
gem install rusp --pre   # an alpha: --pre installs prereleases
rusp check --fix         # downloads and verifies Spinel, its interpreter and Rusp's toolchain, once
rusp new myapp
cd myapp
rusp s                   # http://localhost:3000, reloads on save
rusp build               # bin/myapp: one executable to copy to a server
```

`rusp check` reports anything in your setup or your app that needs attention, each item with its fix. `rusp check --fix` repairs the setup and can be run any time.

### Platforms

Prebuilt toolchains (the Spinel compiler with its Fluxpinel interpreter, the `rusp` command, and SQLite) are provided for:

- macOS on Apple silicon (darwin-arm64)
- macOS on Intel (darwin-x86_64)
- Linux x86_64
- Linux arm64

On those platforms `rusp check --fix` downloads the toolchain and compiles nothing. Every download is checked against the sha256 recorded in the gem before it is unpacked. On any other platform `rusp check --fix` builds the toolchain from source, which takes several minutes. On Windows, Rusp runs under WSL2 with the Linux x86_64 toolchain, which CI checks there (`gem install`, `rusp check --fix`, `rusp new`, a scaffold, `rusp server`, `rusp build` and the built app serving); see `docs/installation.md#windows`. Windows itself, without WSL2, is not supported yet.

### What's in the gem

- `rusp`: the launcher. The gem is small (about 20 KB) and contains no framework code: the framework, the compiler and the native `rusp` command are downloaded, verified and kept under `~/.cache/rusp`.
- `rusp_sqlite`, `rusp_pg`, `rusp_mysql`: the database adapters. `rusp new` adds the one for your database to the Gemfile.
- `rusp_lsp`: the language server for editors (`rusp lsp`). Add it to your Gemfile's development group.

Every app's `rusp.lock` pins the Spinel revision it is built with. This release uses Spinel 76523c459a8b from Rusp's fork, github.com/AdamMusa/spinel, where that revision is tagged `rusp-v0.1.0.alpha1`.

### Known limitations

- **Gems:** an app can use a gem only if Spinel can compile it into the binary. C extensions and gems that load code at run time are refused. `rusp gems:check` says which gems work and why the others don't. Rusp's own gems (the adapters above) take the place of `sqlite3`, `pg`, `mysql2` and `trilogy`.
- **Run-time code:** code evaluated or loaded at run time, such as `eval`, `instance_eval` with a string, or `require` of a computed path, does not compile. `rusp check` lists each case by file and line, with a suggested fix.
- **Build time:** `rusp build` compiles the whole program, which takes minutes, more on a busy machine. In development, `rusp s` runs on the interpreter and reloads instantly.
- **Upgrades:** an upgrade to the next version is `gem install rusp -v VERSION --pre`, then `rusp upgrade VERSION` in each app.
- **Moving a Rails app:** `rusp convert` copies a Rails app and rewrites what it can. Anything left for a person to do is listed in the new app's `CONVERSION.md`.
- **Docs:** the guides describe only how Rusp differs from the Rails Guides. They live in `docs/` in this repository, starting with `docs/installation.md` and `docs/rails-guides.md`.

### Reporting issues

https://github.com/AdamMusa/rusp/issues. Please include your platform, `rusp --version`, `rusp check --json`, and the smallest app or steps that show the problem.
