# Rusp tooling: tests, the CLI, and how Rusp itself is tested

Tests follow the Rails guide [Testing Rails Applications](https://guides.rubyonrails.org/testing.html)
with Minitest's assertions; the differences are in the sections below.

## Testing your app: `rusp test`

```ruby
# test/integration/notes_test.rb
class NotesTest < Rusp::IntegrationTest
  def test_create
    assert_difference(-> { Note.count }) do
      post "/notes", params: { note: { title: "Hello" } }
    end
    assert_redirected_to "/notes/#{Note.last.id}"
    follow_redirect!
    assert_select_text "Note was successfully created."
    assert_enqueued NoteCreatedJob
  end
end

# test/models/note_test.rb
class NoteTest < Rusp::TestCase
  def test_title_is_required
    refute Note.new.valid?
  end

  test "fixtures are loaded" do        # the declarative form works too
    assert_equal "Groceries", notes(:groceries).title
  end
end
```

```
$ rusp test                                   # every test/**/*_test.rb
$ rusp test test/models/note_test.rb          # one file
$ rusp test test/models/note_test.rb:12       # the test defined on line 12
$ rusp test -n test_create                    # names containing test_create
$ rusp test -n "/Notes.*create/" -v           # a regexp; one line per test
$ rusp test --seed 4242                       # the order of an earlier run
```

### Minitest test files, unchanged

An existing app's test/ runs as it is: Rusp's runner speaks Minitest.

* **Classes.** `Minitest::Test`, `ActiveSupport::TestCase`,
  `ActionDispatch::IntegrationTest`, `ActionController::TestCase`
  (requests by path or URL helper) and `ActionDispatch::SystemTestCase`
  are Rusp's test classes; a test_helper that reopens
  `ActiveSupport::TestCase` to add helpers works.
* **Tests and hooks.** `def test_x` and `test "does x" do`; `setup do`,
  `teardown do`, `setup :method` and `def setup` (parents' first, as
  Minitest runs them). `require "test_helper"`, `require
  "rails/test_help"`, `require_relative "../config/environment"` and
  `parallelize(...)` lines are dropped: the manifest loads the helper, and
  one process runs the tests.
* **Assertions.** The Minitest set (`assert`, `assert_equal`, `_nil`,
  `_includes`, `_match`, `_empty`, `_in_delta`, `_in_epsilon`, `_same`,
  `_kind_of`, `_instance_of`, `_operator`, `_predicate`, `_respond_to`,
  `_raises`, `_throws`, `_path_exists`, `flunk`, `skip`, `pass`, and each
  `refute_*`), the `assert_not_*` spellings, and the app-level ones:
  `assert_difference` / `assert_no_difference` (with a String, an Array of
  Strings or a lambda), `assert_changes` / `assert_no_changes` (`from:`,
  `to:`), `assert_response`, `assert_redirected_to`, `assert_select` /
  `assert_dom` (CSS tags, `#id`, `.class`, `[attr]`, `[attr="v"]`,
  descendant and `>` combinators; a text, a count, `count:`, `minimum:`,
  `maximum:`, `text:` or `false`), `assert_enqueued_jobs` /
  `assert_no_enqueued_jobs` (`only:`), `assert_emails`.
* **Fixtures and helpers.** `fixtures :all` (every set is loaded before
  each test), `posts(:one)`, and the `*_url` / `*_path` route helpers the
  tests call (`_url` on `www.example.com`; requests take either).
* **Running.** `FILE:LINE`, `-n NAME` or `-n /regexp/`, `-v`, and a random
  order per run (`Run options: --seed N`; `--seed N` repeats it).
  `parallelize` is accepted and runs the tests in one process.

Spinel has no `eval` and calls methods by name only at compile time, so
`rusp test` rewrites what names code by String or Symbol into the code
itself while copying the files (line numbers kept):
`assert_difference("Post.count")` becomes `assert_difference(-> {
Post.count })`, `assert_operator a, :>, b` the comparison, and the
generated suite calls each test method by name (no reflection). `gem
"minitest"` in the Gemfile's test group (`rusp new` writes it) is accepted
and provided by Rusp: the gem itself is not compiled (minitest 6's core
compiles with Spinel but for one line Spinel refuses; its spec and mock
files use run-time code generation).

`rusp test` writes `build/test_main.rb` (the app as `rusp build` loads it,
minus `Rusp.run`, plus `lib/rusp/testing/test_case.rb`, `test/test_helper.rb`, the
test files and a generated list of tests), compiles it to
`build/test_<app>` with Spinel (incrementally) and runs it. The exit status
is non-zero if any test fails or errors. Output is Minitest's:

```
Running 16 tests from 2 files, 1 fixture sets
.........F......

  1) Failure:
NotesFlowTest#test_create [test/integration/notes_test.rb:21]:
Expected response to be :redirect, but was 422.
       Body: ...
     (test defined at test/integration/notes_test.rb:17)

16 runs, 50 assertions, 1 failures, 0 errors, 0 skips
```

### How it works (and why)

* **In process.** Integration tests make no sockets: each request is
  written out as HTTP bytes, parsed by the real `Rusp::Parser`, dispatched
  with `Rusp::APP.call`, and the `Response` is serialized exactly as the
  server would put it on the wire and parsed back (`TestResponse`). So a
  test exercises the parser, routing, CSRF, sessions and serialization.
* **Cookies carry across requests** of one test (a jar of
  `Set-Cookie`s), so the signed session and the flash work across
  `post` / `follow_redirect!`. `reset!` forgets them (a new visitor).
* **CSRF is checked, not disabled.** Non-GET requests send the session's
  token in `X-CSRF-Token` (minting one into the session cookie if needed),
  so `protect_from_forgery` runs as in production. Pass `csrf: false` to
  test that forged requests are refused.
* **No reflection.** Spinel resolves `send` only for literal names and has
  no `instance_methods`, so `rusp test` reads the `def test_...` lines
  (and `test "..." do` lines, rewritten to `def test_...`) of each class
  and generates plain code that instantiates the class and calls each test
  method by name. A test method must be defined (by `def test_x` with no
  arguments) in the class that runs it: test methods inherited from a
  parent test class are not run for the subclass.
* **file:line.** A compiled program's backtrace names only the frame that
  raised (methods are inlined), so the copies of your test files that get
  compiled (`build/test/...`, same line numbers) have
  `$rusp_at = "file:line";` prefixed to each assertion and request line.
  Failures report that line; errors also show the raising frame.
* **A fresh database per run**, in memory (`RUSP_TEST_DATABASE=path` to use
  a file), with every migration applied and the job table created.
* **Isolation per test:** before each test every table is emptied (ids
  restart at 1) and the fixtures are inserted again. A transaction per test
  is not used because SQLite cannot nest `BEGIN`, and the
  app's own `transaction` blocks must keep working inside tests.
* Tests run in file order, one process, `RUSP_ENV=test` (log level
  `warn`), `RUSP_MAIL_DELIVERY=test`.

### The DSL

`Rusp::TestCase` (models, plain Ruby):

| | |
|---|---|
| `setup` / `teardown` | override per class |
| `assert x`, `refute x`, `flunk msg`, `skip msg` | |
| `assert_equal exp, act`, `refute_equal`, `assert_nil`, `refute_nil` | |
| `assert_includes coll, x`, `refute_includes`, `assert_empty`, `refute_empty` | |
| `assert_match /re/ or "text", str`, `refute_match`, `assert_in_delta` | |
| `e = assert_raises(Klass) { ... }`, `assert_nothing_raised { }` | |
| `assert_difference(-> { Note.count }, 1) { ... }`, `assert_no_difference(-> { ... }) { }` | a lambda, not a string: there is no eval |
| `notes(:label)` | fixture reader per `test/fixtures/notes.yml` |
| `assert_enqueued Job`, `assert_enqueued Job, count: 2, args: {"id" => 1}`, `assert_no_enqueued`, `enqueued_jobs` | the durable queue (`rusp_jobs`) |
| `perform_enqueued_jobs` | runs every waiting job (and the jobs they enqueue) now |
| `deliveries`, `assert_emails(n) { }`, `assert_no_emails { }` | `Rusp::DELIVERIES` (mail is captured, not sent) |
| `sequence("user")` | `"user-1"`, `"user-2"`, ... for unique data |

`Rusp::IntegrationTest < Rusp::TestCase` adds:

| | |
|---|---|
| `get/head path, params:, headers:` | params become the query string |
| `post/patch/put/delete path, params:, json:, headers:, csrf: true` | `params:` nests (`{ note: { title: "x" } }` -> `note[title]=x`); `json:` sends a JSON body |
| `response` (`status`, `body`, `headers`, `content_type`, `location`, `set_cookies`), `status`, `body` | |
| `follow_redirect!` | |
| `assert_response :success / :redirect / :missing / :error / :created / 422` | |
| `assert_redirected_to "/notes/1"` | compares paths |
| `assert_select_text "Saved"`, `refute_select_text` | the page's visible text (tags stripped, entities decoded) |
| `assert_body_includes "<h1>"` | raw body |
| `json_response`, `assert_json_content_type`, `assert_header name, value` | |
| `cookies`, `session`, `flash_notice`, `reset!` | the decoded signed session |

Helpers shared by all tests go in `test/test_helper.rb`, reopening
`Rusp::TestCase` (or `Rusp::IntegrationTest`).

### System tests (pages driven like a user, no browser)

```ruby
# test/system/notes_test.rb
class NotesSystemTest < Rusp::SystemTest
  def test_create_a_note
    visit "/notes"
    click_link "New note"
    fill_in "Title", with: "From the form"       # label text, name, id or placeholder
    fill_in "note[body]", with: "typed"
    check "Pinned"                               # uncheck, choose (radio), select "x", from: "Kind"
    click_button "Create Note"                   # or click_on (a link or a button)
    assert_current_path "/notes/#{Note.last.id}"
    assert_text "Note was successfully created."
    within("tbody") { click_link "Edit" }        # #id, .class, tag, [attr="v"] selectors
    assert_selector "h1", text: "Edit", count: 1
    assert_field "Title", with: "From the form"
  end
end
```

Capybara's `rack_test` driver, in Rusp: `Rusp::SystemTest` (an
`IntegrationTest`, so every request helper and assertion above works too)
reads the HTML of the current page, finds links, fields and buttons the way
a user would (by label, text, name, id, placeholder), and submits forms
with every field they carry: hidden fields (the form's own CSRF token and
`_method`), text inputs, textareas, selects, checked checkboxes and radio
buttons, and the clicked button's name. Redirects are followed, cookies
kept. JavaScript does not run (links with `data-turbo-method` /
`data-method` are sent with that verb, as Turbo would); test JS behaviour in
a real browser. Also: `click_on`, `uncheck`, `choose`, `select`,
`assert_no_text`, `assert_no_selector`, `assert_link "x", href:`,
`assert_button`, `current_path`, `current_url`, `page_html`.

### Fixtures

Fixtures work as in Rails (`test/fixtures/<table>.yml`, associations by
label, `notes(:groceries)`), with these differences: the YAML is the common
subset (`true`/`false` become 1/0), rows get ids 1, 2, ... in file order, and
`created_at`/`updated_at` are filled in when the table has them.

### Factories

```ruby
# test/factories.rb (or test/factories/*.rb)
Rusp.factory :user do
  email { |n| "user#{n}@example.com" }      # n counts builds of this factory: 1, 2, ...
  password "password123"
  admin false
end

Rusp.factory :admin, class: "User", parent: :user do
  admin true
end

Rusp.factory :post do
  title { "Hello" }
  user                                        # an association: create(:user) unless given
  association :editor, factory: :admin
end
```

```ruby
user = create(:user, email: "ada@example.com")   # saved (save!)
post = build(:post, user: user)                   # not saved
posts = create_list(:post, 3, title: "Same")
attrs = attributes_for(:user)                      # {"email" => "user3@example.com", ...}
```

FactoryBot's everyday DSL. Spinel has no `send`, so `rusp test` reads
the factories and generates a typed method per factory (`build_user`,
`create_user`, `create_user_list`, `attributes_for_user`), and rewrites
`build(:user, ...)`-style calls in the test files to them; each returns
its own model class. A value in braces is evaluated for every build (with
`n`), a bare value is a literal, a bare name or `association` builds the
associated record with its factory unless the test passes the record or
its `_id`. Keys a factory does not declare go through
`assign_attributes`. Fixtures and factories mix freely.

## The app's layout

`rusp new NAME` uses the conventional layout's names and places, so an
existing app's files have a place to go (docs/migrating.md), and writes
only what a fresh app uses: the build reads it, the app runs it, or a
developer needs it on day one. Folders are created when something is
first written into them (by a generator, or by Rusp itself: `log/`,
`tmp/`, `storage/`, `db/`), and files that would only restate a default
are left out; each one is read when the app writes it.

```
app/
  assets/stylesheets/application.css                  served at /assets/<name>, fingerprinted
  controllers/application_controller.rb  pages_controller.rb
  javascript/application.js  javascript/controllers/  import maps; Stimulus, vendored with Rusp
  models/application_record.rb                        the base class of the app's models
  views/layouts/application.html.erb  views/pages/home.html.erb
bin/rusp  bin/dev  bin/setup                         scripts; the compiled app is bin/<app>
config/application.rb  routes.rb  importmap.rb       settings and boot code, routes, the import map
config/credentials.yml.enc  master.key               (master.key is git-ignored)
public/400.html  404.html  422.html  500.html  icon.svg
test/controllers/pages_controller_test.rb
Gemfile                                             the database adapter gem: rusp_sqlite (--database: rusp_pg, rusp_mysql);
                                                    the development gems: rusp_linter, rusp_hot_reload, rusp_console, rusp_lsp
README.md  Dockerfile  .dockerignore  .gitignore  .github/workflows/ci.yml
```

Written when first needed: `app/jobs/application_job.rb` (`rusp generate
job`), `app/mailers/application_mailer.rb` and the mailer layouts (`rusp
generate mailer`), `app/channels/application_cable/*` (`rusp generate
channel`), `lib/tasks/NAME.rake` (`rusp generate task NAME`), `db/migrate`
and `db/schema.rb` (`rusp generate model`, `rusp db:migrate`). Read when
the app writes them: `config/environments/<env>.rb`,
`config/initializers/*.rb`, `config/locales/*.yml`, `config/telemetry.rb`,
`config/schedule.rb`, `config/database.yml`, `storage.yml`, `cable.yml`,
`cache.yml`, `queue.yml`, `db/seeds.rb`, `test/test_helper.rb`,
`test/application_system_test_case.rb`, `.env`.
test/fixtures/conventional_app_paths.txt records every path of the
conventional layout and what `rusp new` does with it.

* **bin/**: `bin/rusp` runs the rusp command the app was created with
  (`RUSP=/path/to/bin/rusp` picks another), `bin/dev` is `rusp server`,
  `bin/setup` checks the toolchain and migrates the database;
  `.github/workflows/ci.yml` runs `rusp gems:check` and `rusp test` on
  every push. `rusp build`
  writes the compiled app to `bin/<app>` (git-ignored); an app named
  `rusp`, `dev` or `setup` compiles to `build/<app>` instead, so it never
  replaces a script.
* **config/application.rb** replaces `config/app.rb` (an app that has
  `config/app.rb` keeps it; both are read). Its `Application` class body
  holds settings shared by every environment; `rusp build` moves those
  `config.*` lines into the boot prelude, ahead of the environment's file,
  so the precedence is environment variables > `config/environments/<env>.rb`
  > `config/application.rb` > defaults. The code after the class runs once
  Rusp has loaded, before the models and controllers (`Rusp.use`,
  `Rusp.health_check`, ...). `require` lines of an existing app's file
  (boot, the framework, `Bundler.require`) are commented out by the build,
  as are settings Rusp has no knob for: `rusp build` names each of them in
  one warning per file and leaves the rest of the line numbering intact.
* **config/environments/*.rb** are read in `Rusp.configure do |config|`
  form or in the `Rails.application.configure do` form an existing app has,
  with the same filtering; `30.days`-style durations in settings are folded
  to seconds at build time.
* **config/initializers/*.rb** are compiled in and run after
  `config/application.rb`, in file order; their
  `Rails.application.config.x` lines become `Rusp::Application.config.x`
  when Rusp has the knob, and are commented out (with the warning)
  otherwise. Settings read when Rusp loads (log level, hosts) belong in
  `config/application.rb` or an environment file.
* **The yml files**, read at build time:

  | File | Read as |
  |---|---|
  | `database.yml` | the database per environment (docs/data-layer.md) |
  | `storage.yml` | named services (`service: Disk` with `root:`, `S3` with `bucket:`, `region:`, keys, `endpoint:`, `GCS`, `AzureStorage`); `config.active_storage.service = :local` selects one and its settings become `RUSP_STORAGE_PATH`, `S3_BUCKET`, ... (an environment variable still wins); an S3/GCS/Azure service compiles that integration in |
  | `cable.yml` | per environment, `adapter: async` (in-process, the default), `redis` (`Rusp.cable_adapter :redis`, `url:`, `channel_prefix:`), `solid_cable` (`Rusp.cable_adapter :database`) |
  | `cache.yml` | per environment, `store: memory`, `sqlite` or `redis`; a `database:` entry means `sqlite`; `namespace:` |
  | `queue.yml` | per environment, the `queues:` of `workers:` (in order) as `RUSP_QUEUES`; `adapter: redis` or `database` |

  ERB in them: `<%= ENV["X"] %>` and `ENV.fetch("X", "default")` are read
  at run time, `Rails.root.join("x")` is the path `x`; other ERB is dropped.
* **app/assets/**: every file under `app/assets/<kind>/` is embedded at
  `/assets/<path under the kind>` with a fingerprinted name;
  `stylesheet_link_tag "application"` and `image_tag "logo.svg"` find them.
* **public/404.html, 422.html, 500.html** are the error pages outside
  development (a JSON client still gets JSON).
* **test/application_system_test_case.rb** is loaded after
  `test/test_helper.rb`; system tests subclass `ApplicationSystemTestCase`.
  `require "test_helper"` lines are dropped as before.

## Installing the CLI

`gem install rusp` installs the `rusp` command. The gem holds the
framework (`lib/`), the CLI and its app templates (`cli/`), the vendored
SQLite (`vendor/sqlite`) and `SPINEL_VERSION`; tests, examples, benchmarks
and these docs stay in the repository. `rusp.gemspec` takes its file list
from `git ls-files`, so nothing untracked or ignored is ever packaged.

The `rusp` command is itself a Spinel program (`cli/rusp.rb`). The gem's
executable, `exe/rusp`, is a small Ruby launcher:

1. It finds Spinel: `SPINEL`, else `spinel` on `PATH`. Without one it
   prints the install steps (clone https://github.com/matz/spinel, check
   out the revision in `SPINEL_VERSION`, `make deps && make`, then `export
   SPINEL=...`) and stops; `rusp doctor` prints the same report, with the C
   compiler check.
2. The first time, it compiles `cli/rusp.rb` with that Spinel (about a
   minute) into the per-user cache: `$RUSP_CACHE_DIR`, else
   `$XDG_CACHE_HOME/rusp/<version>`, else `~/.cache/rusp/<version>`. Each
   Spinel build gets its own compiled command (`cli-<key>/rusp`), so a
   rebuilt or different Spinel compiles it again.
3. It runs the compiled command with your arguments.

`rusp --version` is answered by the launcher, without Spinel. Nothing is
ever written inside the installed gem: apps and their builds stay in the
app's folder, and Rusp's compiled SQLite goes to `<cache>/sqlite`. Delete
the cache directory to start over.

The compiled command is built for the machine it runs on, by the same
Spinel that compiles your apps, which is why the gem is a single
platform-independent gem rather than prebuilt binaries per platform.

### From a clone (contributors)

```sh
git clone https://github.com/AdamMusa/rusp
cd rusp
SPINEL=/path/to/spinel cli/build.sh    # bin/rusp, using this checkout's lib/
SPINEL=/path/to/spinel test/run_all.sh
```

`cli/build.sh` writes `cli/config.rb` (the checkout's path, the Spinel,
`build/` for SQLite) and compiles `bin/rusp`; the gem passes the same
values to Spinel as `-D` definitions instead.

### Releasing the gem

```sh
ruby script/release_gem.rb 0.1.1           # bump, commit, build pkg/rusp-0.1.1.gem
ruby script/release_gem.rb 0.1.1 --test    # the same, then test/gem_install_feature_test.rb on that .gem
ruby script/release_gem.rb                 # build the current version as it is
```

The version is `Rusp::VERSION` in `lib/rusp.rb` (the gemspec and
`cli/build.sh` read it). The script needs a clean working tree, commits
the bump locally, builds the gem and prints the `gem push` and `git push`
commands; it never publishes. `test/gem_install_feature_test.rb` checks
the whole path without publishing: it builds the gem, installs it into a
scratch `GEM_HOME`, and with only that `bin/` and the system tools on
`PATH` runs `rusp new`, a scaffold and `rusp build`, starts the binary and
fetches `/` and `/posts`, then runs `rusp doctor` without Spinel (it skips
when Spinel is not installed).

## The CLI

`rusp help` lists everything; `rusp help COMMAND` or `rusp COMMAND
--help` explains one.

| Command | |
|---|---|
| `rusp new NAME [--api] [-d DB] [--skip-...]` | an app in the conventional layout, with only the files a fresh app uses ([The app's layout](#the-apps-layout)); `.env` and `config/master.key` are git-ignored. `-d`/`--database` picks the adapter; `--skip-git` (`-G`), `--skip-docker`, `--skip-ci`, `--skip-test` (`-T`), `--skip-javascript` (`-J`), `--skip-active-record` (`-O`) leave those files out; the other `--skip-*` options are accepted with a note (a fresh app has none of those files) |
| `rusp generate scaffold/model/controller/api/channel NAME ...` | tests in the conventional places: `test/models`, `test/fixtures`, `test/controllers` (scaffold, controller), `test/system` (scaffold), `test/channels`; a channel inherits `ApplicationCable::Channel` (`app/channels/application_cable/*` written when missing) |
| `rusp generate migration AddPinnedToNotes pinned:boolean` | `AddXToTable`, `RemoveXFromTable` (with a `# down:` line), `CreateTable`, or an empty migration |
| `rusp generate mailer Orders confirmation` / `job Restock` | with a test each; the mailer inherits `ApplicationMailer` and renders `app/views/orders_mailer/confirmation.{html,text}.erb`, the job inherits `ApplicationJob` (both base classes written when missing) |
| `rusp generate resource Product name:string` | model, migration, empty controller, `resources` route |
| `rusp generate policy Product` / `notification OrderShipped` / `listener SendReceipt order.placed` | app/policies (+ ApplicationPolicy, a test), app/notifications, app/listeners |
| `rusp generate middleware RequestStamp` | app/middleware, and `Rusp.use RequestStamp.new` appended to config/application.rb |
| `rusp generate component Card title tone` / `live Counter` | view component (class + template), live component (class + template) |
| `rusp generate serializer Product id name` / `validator Email` | app/resources (API resource), app/validators (EachValidator) |
| `rusp generate integration_test Checkout` / `system_test Signup` | test/integration, test/system |
| `rusp generate helper Formatting` / `mailbox Support` / `stimulus clipboard` / `script backfill` | app/helpers, app/mailboxes (`Rusp::Mailbox`), app/javascript/controllers, script/ (run with `rusp runner`) |
| `rusp generate scaffold_controller Post title:string` / `application_record` | scaffold without the model and the route; app/models/application_record.rb |
| fields | `name:type[:index\|:uniq]`, `name:index`; `references`/`belongs_to` (`{polymorphic}`), `digest` (`has_secure_password`), `token` (`has_secure_token`, unique index), `rich_text`, `attachment`/`attachments`; `{limit}`-style column options are left to the migration |
| generator options | `--skip-routes`, `--skip-migration` (`--no-migration`), `--skip-test` (`--no-test-framework`), `--skip-fixture`, `--skip-template-engine`, `--parent=Class` (no migration), `-f`/`--force`; existing files are otherwise never overwritten; `--pretend` prints one line and generates nothing |
| `rusp generate admin [Model]` / `rusp destroy admin Model` | admin panel resources in `app/admin` and `config/admin.rb` ([admin.md](admin.md)) |
| `rusp destroy KIND NAME` | removes what the generator wrote, and its route line |
| `rusp build` | release build: whole program, `bin/<app>` (generates the controllers' dispatch into `build/dispatch.rb`); a JavaScript frontend is built once and embedded ([views-and-frontend.md](views-and-frontend.md#javascript-frameworks)) |
| `rusp build APP.rb [-o OUT]` | a single-file app (`examples/hello`, `examples/blog`): its controllers' dispatch is generated beside OUT and loaded before its `Rusp.run` |
| `rusp export DIR [--base /PATH]` | builds the app and writes it out as a static site (pages, `public/` files, `404.html`) for GitHub Pages or any file server; fails on a broken internal link, see [deploy.md](deploy.md#static-export-github-pages) |
| `rusp server [-p PORT] [-b HOST] [-e ENV] [-d [-P FILE]]` | development build with Spinel's `--incremental` (to `build/<app>-dev`; `bin/<app>` is always a release build), then runs it, rebuilding on each change; with `gem "rusp_hot_reload"` (development group) it runs the app's Ruby on Fluxpinel instead and reloads on save; with a Vite frontend, also Vite's dev server ([views-and-frontend.md](views-and-frontend.md#development-rusp-server)) |
| `rusp test` | above |
| `rusp db:migrate`, `db:rollback [STEP=n]`, `db:seed`, `db:reset`, `db:status`, `db:version`, `db:prepare`, `db:setup`, `db:create`, `db:drop`, `db:schema:load`, `db:schema:dump`, `db:migrate:status`, `db:migrate:redo`, `db:migrate:up`/`down VERSION=x` | also `bin/<app> db:...` in production |
| `rusp db:migrate:reset`, `db:seed:replant` | drop, create and migrate on one build; `db:reset` |
| `rusp db:system:change --to=postgresql\|mysql\|sqlite3` | the Gemfile's adapter gem and config/database.yml |
| `rusp dbconsole [-e ENV] [--mode M] [--header]` (`db`) | the database's own shell: sqlite3, psql or mysql, for `RUSP_ENV` |
| `rusp routes [-g PATTERN] [-c CONTROLLER] [-E] [-u]`, `rusp unused_routes` | filtered, expanded, or the routes whose action has no method and no template |
| `rusp test:system`, `test:models`, `test:controllers`, ... | `rusp test` on one folder (`test:all`, `test:db`: every test) |
| `rusp about`, `notes [-a TAG...]`, `stats` | versions and the app's environment; FIXME/OPTIMIZE/TODO comments; lines of code per folder |
| `rusp secret`, `log:clear`, `tmp:clear` | a 128-character hex secret; truncate log/*.log; empty tmp/cache, sockets, screenshots, storage |
| `rusp middleware`, `initializers`, `time:zones [CC]`, `boot` | the app's `Rusp.use` lines; configuration files in load order; zone names; build and boot without serving |
| `rusp generate task NAME [action...]` | `lib/tasks/NAME.rake` (the folder too), a namespace with one task per action |
| `rusp runner [-e ENV] 'puts Note.count'` / `rusp runner script.rb args` / `rusp runner -` | compiles the app's code with the script (or standard input) and runs it once |
| `rusp tasks` (`-T`), `rusp task NAME` (or `rusp NAME`) | the tasks of `lib/tasks/*.rake`: list them, compile them with the app and run one ([migrating.md](migrating.md#tasks-libtasksrake)) |
| `rusp credentials:edit`, `credentials:show`, `credentials:fetch PATH`, `credentials:keys` | encrypted secrets, below (one file for every environment) |
| `rusp down [--retry N] [--secret S] [--message M] [--allow /prefix]`, `rusp up` | maintenance mode, see [deploy.md](deploy.md#maintenance-mode) |
| `rusp features`, `features:enable NAME [SCOPE]`, `features:disable`, `features:percentage NAME N`, `features:forget` | feature flags, see [app-services.md](app-services.md#feature-flags) |
| `rusp config [ENV]` | the environment's settings and where each value came from (`bin/<app> config` in production); see [Environments](#environments-and-configuration) |
| `rusp gems:check [--verbose] [--fast]` | resolves the Gemfile (vendor/gems, Rusp's gems/, the local RubyGems install), scans each gem and asks Spinel (a cached probe compile per gem; `--fast` skips it); exit 1 when one is refused or missing ([Gems](#gems)) |
| `rusp build --report` | the release build, then the code size Rusp, the app and each gem add ([Gems](#gems)) |
| `rusp doctor` | Spinel and its revision (the install steps when it is missing), `cc`, SQLite, the port, the app's key and tests, the admin panel's resources and access rule |
| `rusp console [ENV] [--sandbox]` | IRB with the app's models, on Fluxpinel (`gem "rusp_console"`), see below |
| `rusp lint [--fix] [--json] [PATH...]` | problems found before a compile (`gem "rusp_linter"`), see [Lint](#rusp-lint) |
| `rusp lsp [--build \| --check DIR [--time]]` | the language server editors start (development gem `rusp_lsp`), see [Editor support](#editor-support) |

### An existing app's commands

Every command of a Rusp app is a `rusp` command; the app has no other
entry point.

| An app's | Rusp |
|---|---|
| `bin/rails new`, `server` (`s`), `console` (`c`), `generate` (`g`), `destroy` (`d`) | `rusp new`, `rusp server` (`s`), `rusp console` (`c`), `rusp generate` (`g`), `rusp destroy` (`d`) |
| `bin/rails db:migrate`, `db:rollback`, `db:seed`, `db:prepare`, `db:reset`, `db:schema:load`, ... | the same names after `rusp` |
| `bin/rails dbconsole`, `routes`, `test`, `runner`, `credentials:edit`, `about`, `notes`, `stats`, ... | the same names after `rusp`, with their options |
| `bin/rails assets:precompile`, `restart`, `turbo:install`, ... | nothing to run: the command prints one line saying what to use instead (`rusp build` embeds the assets) |
| every other command | [rails-guides.md](rails-guides.md#the-rails-command-line) lists each, with its status |
| `bin/rake NAME` | `rusp NAME` or `rusp task NAME` (`rusp tasks` lists them) |
| `bin/rubocop`, `bin/brakeman` | `rusp lint` (`gem "rusp_linter"`) |
| | `rusp build`, `rusp gems:check`, `rusp doctor`: no counterpart |

### Rollbacks

Migrations are blocks with no `down`, and Spinel has no eval, so `rusp
build` derives the reverse of each migration from its source and compiles
it into the binary: `create_table` -> `DROP TABLE`, `add_column` -> `DROP
COLUMN`, `add_index` -> `DROP INDEX`, in reverse order. For anything else
(`remove_column`, `drop_table`, `execute`), write the reverse as comments;
without them a rollback stops with an error:

```ruby
Rusp.migration 20261222160000, "remove body from notes" do
  remove_column :notes, :body
  # down: ALTER TABLE "notes" ADD COLUMN "body" TEXT
end
```

### Seeds

`db/seeds.rb` is compiled into the binary as the body of a method (so it
cannot define classes) and runs with `db:seed` and after `db:reset`.

### Incremental builds

`rusp server`, `rusp test` and `rusp runner` pass `--incremental` to
Spinel: the generated C is cut into units and unchanged units come from
`~/.cache/spinel`. Measured on examples/notes' test binary (85 units): a
rebuild after editing one test hit the cache for all 85 units, and the C
step took 2.6 s instead of ~20 s. Spinel's front end (type inference and C
generation over the whole program) still runs in full, 25–60 s depending on
machine load, so a rebuild is not instant. `RUSP_INCREMENTAL=0` turns it
off; `rusp build` (release) never uses it, since units do not inline
across each other.

### `rusp console`

```
$ rusp console                  # development
$ rusp console production       # or -e production; DATABASE_URL / DATABASE_PATH as for the app
$ rusp console --sandbox        # every change rolled back on exit
Loading development environment (Rusp 0.1.0)
irb(main):001> Note.where(pinned: true).count
=> 3
irb(main):002> n = Note.create!(title: "From the console")
irb(main):003> n.update(body: "edited"); Note.last.body
=> "edited"
irb(main):004> app.get "/notes"          # a request through the app, in process
=> 200
irb(main):005> app.body.include?("From the console")
=> true
irb(main):006> reload!                   # after editing app code
```

A console that evaluates arbitrary code needs code evaluated at run time, which the
binary Spinel compiles cannot do. Three designs were weighed:

* a REPL over a compiled interpreter of a restricted expression language
  (every model method in a generated dispatch table): typed and fast, but
  a new language, not Ruby, and every block (`find_each { }`, `map { }`)
  would need special support;
* recompiling a `rusp runner` per line: real Ruby, a minute per line;
* the app's Ruby on Spinel's interpreter, Fluxpinel: real Ruby with
  eval, blocks and IRB, over the same Rusp code.

Rusp takes the third. `rusp console` writes the app's sources as
`rusp server` does (`rusp build --sources`: preprocessed models, views,
routes, the generated dispatch, well under a second), and starts
Fluxpinel on them with IRB (`fluxpinel -r build/console.rb --irb`).
Rusp's native calls (the vendored SQLite, compiled once as a shared
library, the crypto, the JSON escaper) run in the interpreter as their C,
so the console reads and writes the app's database through the same code
the binary uses, PostgreSQL and MySQL included. The interpreter is slower
than the binary, which does not matter at a prompt.

* `--sandbox` (`-s`): one transaction around the session (records' own
  transactions become savepoints), rolled back on exit.
* `app`: requests through the app in process (`app.get`, `app.post
  path, params: {...}`, `app.response`, `app.body`), as an integration
  test makes them.
* `reload!`: writes the sources again and restarts the console.
* It is the rusp_console gem's (`gem "rusp_console"` in the Gemfile's
  development group; `rusp new` writes it): its console.rb is the
  console's side. Without the gem, `rusp console` says to add it.
* Needs Fluxpinel, built once beside Spinel
  (`cd $SPINEL_DIR && make fluxpinel`), or `RUSP_INTERPRETER`; `rusp
  doctor` reports it. Without it, `rusp console` says so and points at
  `rusp runner`.
* On a server: run it from the app's source checkout with the
  production environment's variables (`RUSP_ENV=production`,
  `DATABASE_URL`). The release binary itself has no console.

## `rusp lint`

`rusp lint` (the rusp_linter gem) reads the app's files, line by line, in
well under a second for an app of a hundred files, and reports what a
compile would find slowly, or would build into a slow or unsafe binary:

```
$ rusp lint
app/models/report.rb:12: names/query-method: `group`: a method named like a query or collection method: ... rename it (warning)
app/controllers/notes_controller.rb:8: security/sql-interpolation: SQL built with #{...}: ... use placeholders
rusp lint: 1 error, 1 warning
```

It reads app/, config/, lib/ (Ruby and `.rake`), db/migrate, test/ and
the views; for commands, bin/, README.md, docs/ and
`.github/workflows`. `rusp lint PATH...` reads only those files or
folders. The exit status is 1 when there is an error (warnings alone
exit 0); `--json` prints `{"fixed": [...], "findings": [{file, line,
rule, severity, message}]}`. A line ending in `# rusp:disable RULE`
(several, comma-separated, or `all`; `<%# rusp:disable RULE %>` in a
view) is not checked for those rules. `--fix` applies only the
mechanical fixes marked below, then reports the rest.

| Rule | Severity | Finds | Why |
|---|---|---|---|
| `spinel/send` | error | `send`, `public_send`, `__send__` or `.method` with a computed name | Spinel compiles every call ahead of time |
| `spinel/define-method` | error | `define_method` with a computed name, or a block from a variable | the same |
| `spinel/eval` | error | `eval`, and `instance_eval` / `class_eval` / `module_eval` of a string | the binary has no Ruby parser |
| `spinel/method-missing` | error | `method_missing`, `respond_to_missing?` | calls are resolved at compile time |
| `spinel/ivar-reflection` | error | `instance_variable_get/set` with a computed name | the same |
| `spinel/class-new` | error | `Class.new(x)` with a superclass that is not a constant | the class hierarchy is fixed at compile time |
| `spinel/object-space` | error | `ObjectSpace` | not in Spinel's runtime |
| `spinel/const-get` | error | `const_get` with a computed name, `const_set`, `constantize` | constants are resolved at compile time |
| `spinel/fiber` | warning | `Fiber.new` | one makes Spinel copy every String argument of every C call, program-wide |
| `spinel/threads` | warning | `Thread.new`, `Mutex.new`, `Queue.new`, `Process.pid` | links Spinel's threaded runtime |
| `names/query-method` | warning | a public method or accessor named like a query or collection method (`group`, `sort`, `values`, `page`, `order`, ...) | untyped query-result calls of that name dispatch to it too; one Integer `group` broke `Model.where(...).group(...).count.values.sort` |
| `names/common` | warning | a method named `kind`, `label` or `pid` | Rusp's runtime calls these on many classes per request; one more widens each call's type switch |
| `security/sql-interpolation` | error | `where`, `order`, `find_by_sql`, `execute`, ... with a `"...#{}"` string | SQL injection |
| `security/html-safe` | error | `html_safe` or `raw` on params, cookies or request data | cross-site scripting |
| `security/open-redirect` | error | `redirect_to params[...]` with `allow_other_host:` | other hosts are refused without it |
| `security/mass-assignment` | error | `new`, `create`, `update`, ... with `params` or `params[:x]` unpermitted, `permit!` | a request can set any column |
| `rusp/rails-command` | warning | `bin/rails`, `bundle exec rails`, `rails db:migrate`, `rake ...` in bin/, docs, workflows | **--fix**: rewritten to `bin/rusp` / `rusp` |
| `rusp/migration-version` | warning | `Migration[x.y]` in db/migrate | Rusp ignores the tag; **--fix** drops it |
| `rusp/ignored-file` | warning | config.ru, config/puma.rb, config/boot.rb, config/environment.rb, bin/rails, bin/rake, Rakefile, ... | files Rusp does not read |

The rules live in gems/rusp_linter/rules.rb; test/framework_rules_feature_test.rb
reads Rusp's own lib/ with the same source reader and query names.

## Editor support

`rusp lsp` is Rusp's language server: editors start it and talk the
Language Server Protocol to it over stdin/stdout. It underlines mistakes
while you type (errors in red, warnings in yellow), completes the names
your app defines, jumps to definitions and shows Spinel's inferred types
on hover, in VS Code, Neovim, Zed, Helix or any editor with an LSP client.

```ruby
# Gemfile
group :development do
  gem "rusp_lsp"
end
```

What you see, described:

* **A misspelled column.** In `app/controllers/posts_controller.rb` you type
  `Post.where(titel: params[:q])`. Before you finish the line, `titel` is
  underlined in red; hovering it reads *Post has no column titel (posts:
  id, title, body, published, author_id, created_at, updated_at)*, and the
  light bulb offers *Change to title*.
* **A partial that isn't there.** In `app/views/posts/index.html.erb`,
  `<%= render "sidebar" %>` underlines `sidebar`: *missing partial
  posts/sidebar: app/views/posts/_sidebar.html.erb doesn't exist*, with
  the quick fix *Create app/views/posts/_sidebar.html.erb*.
* **An instance variable the action never sets.** `<% @postz.each do |post| %>`
  gets a yellow underline: *@postz is never set by PostsController#index
  (nor its callbacks or the methods they call): it is nil here*, and *Change
  to @posts*.
* **Spinel's verdict on save.** `"about".lenght` in a controller is
  underlined a few seconds after you save (the whole-program analysis runs
  in the background): *undefined method 'lenght' for an instance of String
  (NoMethodError)*, source `spinel`, at the method name.
* **Completion.** After `@post.` the list shows the posts table's columns
  with their types (`title  string (posts.title)`), the model's
  associations (`author  belongs_to Author`) and its methods; inside
  `render "` it lists the partials of the view's folder and every
  `dir/name`; in `config/routes.rb`, `to: "posts#` lists PostsController's
  actions.
* **Hover** on `posts_path` shows `GET /posts -> posts#index`; on `Post`,
  the table and its columns; on a local variable or a method after a save,
  Spinel's inferred type (`count: Integer`, `PostsController#summary: () -> String`).
* **Outline** (document symbols): classes, their methods, associations,
  validations, callbacks and scopes; in the routes file, every route
  (`GET /posts/:id  posts#show (post_path)`).

### Diagnostics

Rusp's own checks run on every keystroke, on the editor's unsaved text,
from an index of the app (below). They know what Spinel can't: which
templates, routes, columns and locale keys exist.

| Code | Severity | What |
|---|---|---|
| `rusp/missing-template` | error | `render :edit` / `render "posts/show"` in a controller naming a template app/views doesn't have (fix: create it) |
| `rusp/missing-partial` | error | `render "form"`, `render partial: "shared/nav"`, `render layout: "boxed"` in a template, helper or controller naming a partial that doesn't exist (fix: create it) |
| `rusp/missing-layout` | error | `layout "admin"` or `render layout: "admin"` in a controller with no app/views/layouts/admin.html.erb (fix: the closest layout, or create it) |
| `rusp/unknown-route-helper` | error | a `*_path` / `*_url` call that config/routes.rb doesn't define and no method of the app or Rusp is named (fix: the closest route helper) |
| `rusp/unrouted-action` | warning | a public controller method no route reaches (make it private if it isn't an action) |
| `rusp/missing-action`, `rusp/missing-controller` | warning | a route (on its line in config/routes.rb) going to an action the controller doesn't define (and has no template for), or to a controller that doesn't exist; a `resources` line lists every missing action and suggests `only:` / `except:` |
| `rusp/unknown-action` | warning | `only:` / `except:` of a `before_action` naming an action the controller doesn't have |
| `rusp/unknown-column` | error | `where(col:)`, `find_by`, `create`, `new`, `order(:col)`, `pluck`, `group`, ... on a model (from the model constant, or bare in the model's own file) and `validates :col` naming a column the schema (db/schema.rb, else the migrations) doesn't have, nor an attribute, association or method of the model (fix: the closest column) |
| `rusp/missing-model` | error | `has_many` / `has_one` / `belongs_to` / `has_and_belongs_to_many` whose model (inferred, or `class_name:`) doesn't exist (polymorphic ones aren't checked) |
| `rusp/missing-method` | error | `before_action` / `after_action` / `around_action` / `skip_*`, `rescue_from ... with:`, and model callbacks (`before_save :x`, `validate :x`, ...) naming a method that isn't defined |
| `rusp/missing-translation` | warning | `t("key")` / `t(".key")` (lazy keys resolved like the build: `posts.index.key`) with a key no config/locales file has (only when the app has locale files; a call with `default:` isn't checked) (fix: the closest key) |
| `rusp/unset-ivar` | warning | in a view, an instance variable that no action rendering it sets: the action named like the view, and actions that `render` it, with their `before_action`s and the methods they call (partials and layouts aren't checked) |
| `rusp/unknown-helper` | error | in a template, a call (`name(...)` or `name arg`) that no helper, controller method, route, Rusp helper or local variable is named |
| `spinel` | error / warning | Spinel's whole-program analysis, on save: undefined methods and constants, type errors, constructs it refuses, syntax errors, at the name in the file and line they come from (templates too) |
| `spinel/widened` | hint | a parameter or return Spinel widened to untyped (the boxed, slower path): shown faintly, not as a mistake |
| `rusp/build` | error | what `rusp build` itself stops on (an unclosed `<%`, a bad route) |
| `rusp check/...` | error / warning | from `rusp check --json`, when this rusp has it: gems Spinel can't compile (on their Gemfile line), config files |
| lint rules | as the rule | from `rusp lint --json` on the saved file, when the app's Gemfile has the `rusp_linter` gem: every rule of `rusp lint` (listed with the gem), not repeated here |

`rusp lsp --check DIR` prints every file's diagnostics (the same checks, no
editor needed) and exits 1 when there is an error; the example apps give
none.

### Completion, definition, hover, symbols

* **Completion**: model columns and associations (after `record.`, from
  the schema and the model files; `Model.` lists scopes and the query API),
  columns inside `where(` / `order(:` / `pluck(` / `validates :`, route
  helpers (with their verb, path and action), Rusp's view helpers and the
  app's helpers, the model and controller DSL (`validates`, `has_many`,
  `scope`, `before_action`, `layout`, `render`, `redirect_to`, ...),
  controller methods after `before_action :` and actions after `only: [:`,
  partial and template names inside `render "`, layout names, locale keys
  inside `t("`, `controller#action` after `to: "` in the routes file, and
  in a view the instance variables its action sets after `@`.
* **Go to definition**: models and other constants; controller methods
  (`before_action :set_post` goes to `def set_post`); helpers (the app's,
  then Rusp's own source); route helpers to their line in config/routes.rb;
  `to: "posts#show"` and `resources :posts` to the controller and action;
  `render :edit` / `render "form"` to the template or partial; a layout
  name to its file; `has_many :comments` to the Comment model; a column
  (`:title`, `post.title`) to the migration line that adds it; `t("key")`
  to its line in config/locales.
* **Hover**: a route helper's verb, path and action; a model's table and
  columns; a column's type; Spinel's inferred type (or method signature)
  at the cursor after a save; a Rusp method's signature.
* **Document symbols**: classes and modules, methods, associations,
  validations, scopes and callbacks; every route of config/routes.rb.

### How it works

* **Written in Ruby, compiled by Spinel.** The server is a Spinel program
  (gems/rusp_lsp/lsp.rb). `rusp lsp` compiles it into the per-user cache
  the first time (about 25 s of CPU; `rusp lsp --build` does it ahead of
  time) and runs that binary from then on: it starts in milliseconds and
  checks a file in a few milliseconds. Spinel suits it: the index is
  ordinary classes holding Strings, Arrays and Hashes of one type each,
  which Spinel types and compiles well; the only untyped data is the JSON
  of the protocol, read at the edge with Rusp's own JSON (`Rusp::JSON`,
  no gems) and turned into typed values at once. Fluxpinel was the other
  choice (an interpreter for long-lived dynamic structures), but it is an
  optional build and the server doesn't need eval or dynamic structures.
* **The index.** At startup the server reads the app: config/routes.rb
  (the routing DSL interpreted as Rusp's router draws it, with the helper
  names it gives each route), db/schema.rb or the migrations (as `rusp
  build` reads them), the classes of app/ and lib/ (methods, their
  visibility, the instance variables each sets and the names each calls,
  and class-body calls such as `has_many` and `before_action`), the
  templates, partials and layouts, config/locales, and the methods of Rusp
  itself. An open file is read from the editor's text, so completion and
  checks follow unsaved edits; a saved, created or deleted file updates
  its part of the index (VS Code sends the file events; other editors send
  saves).
* **Every keystroke**: the changed file's checks run against the index
  (`textDocument/didChange` with the whole text). On examples/campfire (15
  models, 34 controllers, 98 routes, 41 templates, 123 files) the slowest
  file takes under 10 ms of CPU (`rusp lsp --check examples/campfire
  --time`; test/lsp_feature_test.rb asserts under 50 ms), and indexing the
  whole app at startup about 100 ms. Half a second after an edit to a
  model, controller or the routes, every file is checked again (a column
  removed in a migration shows up in the controllers that use it).
* **On save, in the background**: Spinel's analysis of the whole program,
  as `rusp build` would compile it. The server copies the app into
  build/lsp/<app>/ (rsync; build/, tmp/, log/, storage/ and node_modules
  left out), runs `rusp build --sources` there and then
  `spinel build/main.rb --emit-types` (the analysis and its diagnostics,
  no C compiler, no binary), and maps what Spinel reports back to the app's
  files (the build's copies of models and controllers keep their lines;
  an error in a compiled template is placed at the name it quotes in the
  template). It never touches the build/ a running `rusp server` uses. The
  analysis starts 400 ms after the last save (`RUSP_LSP_DEBOUNCE_MS`); a
  save while it runs cancels it and starts over. A syntax error comes back
  within a second or two (Spinel stops at the parse); a whole-program
  analysis takes as long as the analysis step of `rusp build` does on the
  app (minutes on a database app, since the framework is analyzed with
  it). The editor stays responsive meanwhile: the server waits on the
  editor and the analysis together, and Rusp's own checks keep running. `RUSP_LSP_SPINEL=0` turns
  it off. Saved files also go through `rusp lint --json` when the app has
  rusp_linter, and a saved Gemfile through `rusp check --json` when this
  rusp has it.
* **One app per server**: the folder with config/routes.rb (or a one-file
  `app.rb`) at or above the workspace; opening a file of another app
  switches to it.
* **Development only**: the gem is a development tool. Nothing of it is
  compiled into an app; `rusp build` never reads gems/rusp_lsp.

### VS Code

editors/vscode is a minimal client (not published): it starts `rusp lsp`
for the workspace, sends file events, and highlights ERB with VS Code's own
HTML and Ruby grammars inside the tags. Build and install it locally (Node
needed; nothing is installed globally):

```sh
cd editors/vscode
npm install                      # vscode-languageclient, into ./node_modules
npx @vscode/vsce package         # -> rusp-0.1.0.vsix
code --install-extension rusp-0.1.0.vsix
```

Settings: `rusp.path` (the rusp command; default `rusp`, e.g.
`/path/to/rusp/bin/rusp` for a clone), `rusp.spinelAnalysis` (default on),
`rusp.debounceMs` (400), `rusp.trace.server` (`messages` logs the
protocol in the Output panel, "Rusp").

### Neovim (nvim-lspconfig)

```lua
local lspconfig = require("lspconfig")
local configs = require("lspconfig.configs")
if not configs.rusp then
  configs.rusp = {
    default_config = {
      cmd = { "rusp", "lsp" },
      filetypes = { "ruby", "eruby" },
      root_dir = lspconfig.util.root_pattern("config/routes.rb", "app.rb"),
      single_file_support = false,
    },
  }
end
lspconfig.rusp.setup({})
```

On Neovim 0.11 and later, without nvim-lspconfig:

```lua
vim.lsp.config("rusp", {
  cmd = { "rusp", "lsp" },
  filetypes = { "ruby", "eruby" },
  root_markers = { "config/routes.rb", "app.rb" },
})
vim.lsp.enable("rusp")
```

### Zed

Zed starts language servers that an extension declares, and lets the
settings replace the command of one it knows. Rusp apps are Ruby, so point
Zed's Ruby language server entry at `rusp lsp` (in `.zed/settings.json`
of the app, or the user settings):

```json
{
  "lsp": {
    "rusp": {
      "binary": { "path": "rusp", "arguments": ["lsp"] }
    }
  },
  "languages": {
    "Ruby": { "language_servers": ["rusp", "..."] },
    "ERB": { "language_servers": ["rusp", "..."] }
  }
}
```

The `rusp` entry needs a Zed extension that registers a language server
named `rusp` for Ruby and ERB (a few lines of extension.toml and Rust,
not shipped yet); until then, reuse the name of a Ruby server Zed already
knows, e.g. `"solargraph": { "binary": { "path": "rusp", "arguments":
["lsp"] } }` with `"language_servers": ["solargraph"]`.

### Helix

```toml
# .helix/languages.toml in the app (or ~/.config/helix/languages.toml)
[language-server.rusp]
command = "rusp"
args = ["lsp"]

[[language]]
name = "ruby"
language-servers = ["rusp"]
roots = ["config/routes.rb", "app.rb"]

[[language]]
name = "embedded-ruby"
language-servers = ["rusp"]
roots = ["config/routes.rb"]
```

### Settings

`RUSP_LSP_SPINEL=0` (no background Spinel analysis), `RUSP_LSP_DEBOUNCE_MS`
(default 400) and `RUSP_LSP_LOG` (a file the server appends its log to; it
always logs to stderr, which editors show as the server's output). See
[settings.md](settings.md#editor-support).

### Limits

* Classes and methods are found by indentation, as `rusp build` reads
  them: a `class` or `def` ends at the `end` in its column.
* Receivers aren't typed by the pure checks: `@post.titel` is Spinel's to
  report (on save); `Post.where(titel:)` and `validates :titel` are
  checked while you type.
* Positions are counted in characters; a line with characters outside the
  Basic Multilingual Plane (emoji) before the mistake is off by one per
  such character in editors that count UTF-16 units.

## Gems

**Rusp supports a gem only if Spinel can compile it into the binary.
Every other gem is refused. No fallback interpreter, no embedded CRuby,
no loading at run time, and no C-extension shims.** `rusp build` and
`rusp gems:check` refuse a gem that does not compile, naming the file,
line and construct, and Rusp's built-in alternative when there is one.

An app can have a Gemfile. `rusp build` resolves it from gems already on
the machine (or in the Rusp checkout) and compiles them into the binary
with the app. Many gems' jobs are built into Rusp (the table below), so
most apps need few or none.

```ruby
# Gemfile
source "https://rubygems.org"

gem "rainbow", "~> 3.1"
gem "word_wrap"
gem "rusp_hello"                 # a first-party gem: an integration (gems/rusp_hello)
gem "my_lib", path: "../my_lib"

group :development, :test do
  gem "some_test_helper", require: false
end
```

```ruby
# app code: the Gemfile's gems are already required (as Bundler.require
# does); a gem's other files, or a dependency, by name:
require "terminal-table"
puts Rainbow("ready").green
```

**Database adapters are gems.** `rusp_sqlite`, `rusp_pg` and
`rusp_mysql` are first-party gems (integrations with a gemspec, versioned
with Rusp): the Gemfile names the app's adapter and only the named ones
are compiled in ([data-layer.md](data-layer.md#postgresql-and-mysql)).
The database driver gems an existing app names (`sqlite3`, `pg`, `mysql2`,
`trilogy`) are C extensions written against CRuby's C API and are refused;
`rusp gems:check` also lists an adapter config/database.yml uses without
its gem, and `rusp gems:check --fix` adds the gem line or puts it in place
of the driver gem's.

**Gemfile subset.** `source` and `ruby` (ignored), `gem "name"`, with
version requirements (`"~> 1.2"`, `">= 1.0", "< 2"`; `=`, `!=`, `>`,
`>=`, `<`, `<=`, `~>`), `path:`, `require:` (`false`, or the file to
require), `group:` / `groups:`, `group :a, :b do ... end` and
`path "dir" do ... end` blocks. `git:`, `github:` and `gemspec` are not
supported (Rusp never fetches; vendor the gem instead). A Gemfile.lock
next to the Gemfile pins the versions it lists. For `rusp build APP.rb`
the Gemfile is the one beside APP.rb.

**Groups.** A release build (`rusp build`) compiles the default and
`:production` groups; `rusp server`, `rusp console` (and `rusp build
--dev`) add `:development`, `rusp test` adds `:test` (and
`:development`). Gems of other groups are not resolved, checked or
compiled into the binary: a release binary is byte for byte the same
with or without its development and test gems (test/gems_feature_test.rb
builds it both ways). `rusp gems:check` checks every group and marks
the gems outside the default one with their groups (`[development]`).

**Development gems.** `rusp new` writes

```ruby
group :development do
  gem "rusp_linter"      # rusp lint
  gem "rusp_hot_reload"  # rusp server reloads on save
  gem "rusp_console"     # rusp console
  gem "rusp_lsp"         # rusp lsp, the language server editors start
end
```

They are first-party gems, versioned with Rusp, used by the `rusp`
command and never compiled into the app. Without rusp_hot_reload,
`rusp server` recompiles on each change and says how to get reload on
save; without rusp_console or rusp_linter, `rusp console` and `rusp
lint` say to add them. Fluxpinel, which hot reload and the console run
the app on, comes with the Spinel toolchain. `rusp gems:check --fix`
(and the conversion of an existing app) puts them in place of the
development gems they replace: rubocop and its plugins, standard and
brakeman become rusp_linter, web-console rusp_console, listen and spring
rusp_hot_reload (`DEV_GEMS` in cli/gems.rb).

**Resolution.** Each gem is looked up, newest matching version first, in
this order:

1. `path:` (the directory given);
2. a first-party gem, `rusp_NAME`, is an integration and resolves as one
   (below);
3. the app's `vendor/gems/NAME-VERSION/` (or `vendor/gems/NAME/`, its
   version read from its gemspec): an app can pin or patch any gem;
4. the local RubyGems install (`gem env gempath`, or
   `RUSP_GEM_PATH=dir1:dir2`; `RUSP_GEM_PATH=` with nothing skips it):
   `DIR/specifications/NAME-VERSION.gemspec` and `DIR/gems/NAME-VERSION/`.

The gemspec is read with regular expressions, never evaluated: its
`require_paths`, `extensions` and runtime dependencies, which are
resolved the same way. Nothing is downloaded: a gem that is not there is
reported with the command that would install it
(`gem install NAME -v 'REQ'`), or vendor it under `vendor/gems/`. Gems
that are Spinel's own libraries (json, set, csv, date, logger, openssl,
uri, net-http, yaml, ffi, sqlite3, ... every directory of Spinel's
`packages/`) are not taken from RubyGems: `require` already resolves to
Spinel's version.

**First-party gems are integrations.** A feature packaged on its own
becomes a Rusp gem, `gems/rusp_NAME/` in the Rusp repository
(rusp_admin, rusp_s3, rusp_redis, ... as features move there; today
`gems/rusp_hello` is the example), and such a gem *is* an integration
directory ([integrations.md](integrations.md)): an `integration.rusp`
manifest and its files, plus a gemspec. There is one mechanism, not two:

* `gem "rusp_NAME"` resolves to the integration named NAME, looked up
  where integrations are: `RUSP_INTEGRATIONS_PATH`, the app's
  `vendor/gems/rusp_NAME/` (an integration directory: an app can pin or
  patch one), `lib/rusp/integrations/NAME/`, `gems/rusp_NAME/`. Its
  version is its gemspec's (an in-tree integration's is Rusp's own), and
  the Gemfile's requirement is checked against it. Nothing else is
  resolved: no `-I` root, no source scan, no probe (it is Rusp's own code,
  tested with Rusp; its own `test/` runs in the suite).
* It is loaded by `cli/integrations.rb`, exactly as any integration: its
  `needs` (core libraries), `depends` (other integrations) and `file`
  lines, with `require_relative`, after the core's services and before
  `config/application.rb`. A first-party gem's files may use Rusp's lib freely;
  they `require` nothing.
* **When it is compiled in:** an integration is used when the app's code
  matches one of its `use` lines (as before, for in-tree integrations and
  `gems/rusp_*` alike) **or** when the Gemfile names it, in a group the
  build compiles: naming it forces it on. So `gem "rusp_s3"` and
  `Rusp.storage_service :s3` both turn the S3 integration on, and moving
  S3 from `lib/rusp/integrations/s3` to `gems/rusp_s3` changes neither.
  A single-file app (`rusp build APP.rb`) has no `use` detection: its
  Gemfile's `rusp_*` lines are the only way in.
* `rusp gems:check` lists it as "the integration `hello` (gems/rusp_hello),
  loaded by its integration.rusp" and ends with the integrations the
  build compiles in; `rusp integrations` marks it
  `(Gemfile: gem "rusp_hello")`.

**How a gem reaches the binary.** Each resolved gem's require paths
(`lib/`) are passed to Spinel as `-I` feature roots (`docs/require.md`
in Spinel), so a `require "rainbow"` in the app resolves at compile time
and the gem's Ruby is compiled with the app, type-inferred like the app's
own code. The generated manifest (`build/main.rb`) requires the
Gemfile's gems (not their dependencies, not `require: false` ones, not
Spinel's own libraries) right after Rusp. The interpreter `rusp server`
runs gets `$LOAD_PATH` lines instead. Rusp's own `lib/` still requires
no package; only app code (and gems) do.

**The check.** Two passes, and Spinel's is the one that counts:

1. *The source scan* (fast, every build): each gem's entry file and the
   files it reaches by literal `require` / `require_relative` / `autoload`
   (a literal list's `%w[a b].each { |f| require "x/#{f}" }` included),
   plus the gem files the app requires by name, read line by line.
2. *Spinel's verdict*: `rusp gems:check` compiles a probe for each
   Gemfile gem: a one-route app that requires it, with the whole of
   Rusp's lib, as a real app is (a gem can make Spinel refuse a line
   elsewhere: in Rusp's lib or a Spinel package). It is `rusp build` in
   a child process with Spinel's `-c` (Spinel's analysis and C
   generation, which is where every refusal is; the C compiler's step is
   left to the real build), about ten seconds per gem. Spinel's refusal
   lines (`spinel: FILE:LINE: ...`) are put on the gem whose directory
   holds FILE; one in Rusp's lib or a Spinel package is put on the probed
   gem, saying where it is. Verdicts are cached in
   `~/.cache/rusp/gems/` (or `$XDG_CACHE_HOME/rusp/gems`,
   `RUSP_CACHE_DIR`), keyed by the gem, its dependencies' files, the
   Spinel revision and Rusp's lib, so a second check is instant.
   `--fast` skips this pass. A probe proves what requiring the gem
   reaches; a method only the app calls is compiled by the build.

`rusp build` runs the scan and reads the cached verdicts (it does not
probe: its own compile is Spinel's verdict on everything), and stops on a
refusal before compiling. When Spinel refuses the build itself, the
refusal lines in a gem's files are mapped back to the gem and printed as
the same report.

A gem is **refused** for:

| Refused | Why |
|---|---|
| a refusal of Spinel's (probe or build), any file:line it names | Spinel cannot compile it: the verdict that stands |
| a C extension (`ext/`, `extensions` in the gemspec, a `.so`/`.bundle` in lib/) | Spinel compiles Ruby, not CRuby's C API, and Rusp loads nothing at run time (Spinel's own packages carry a few C libraries, like sqlite3, through its own C-extension layer) |
| `require` / `require_relative` / `autoload` / `load` of a path computed at run time | run-time loading: the binary holds only the files it was compiled with (a literal, `File.expand_path("lit", __dir__)`, `File.join(__dir__, "lit")` and a literal list's loop variable are resolved at compile time and are fine) |
| `eval` of a String, `instance_eval("...")`, `class_eval(string_variable)` | the binary has no parser at run time |
| `binding` as an object (`ERB#result(binding)`, `binding.eval`) | locals are C stack slots, there is no scope table |
| `ObjectSpace.each_object` and the like (`define_finalizer` and `ObjectSpace::WeakMap` are fine) | no allocation registry |
| `TracePoint`, `set_trace_func`, `callcc` | need an interpreter loop |
| refinements (`using`) | scope-keyed dispatch |
| `include`/`prepend`/`extend` of an expression (`prepend(Module.new { })`), include on a class held in a variable, `Class.new(variable)` | the class graph is fixed at compile time |
| `require "objspace"` / `"ripper"` / `"coverage"` | CRuby C libraries Spinel does not have |
| a dependency that is refused | |

The scan also lists constructs **to check** (they compile, or not,
depending on how they are used; Spinel's verdict settles it):

| Check | What happens |
|---|---|
| `def method_missing` | dispatched where Spinel knows the receiver's class; a DSL whose calls reach it on receivers it cannot follow raises NoMethodError / NameError |
| `send` / `public_send` with a computed name | compiles; a name the program never spells raises NoMethodError |
| `define_method` with a computed name, or in a method body | compiled for a loop over a literal list or a constant table, or a class macro called with literals; refused otherwise |
| `class_eval` of an interpolated String or heredoc | compiled only when the interpolations are the loop variable of an enclosing `each` over a literal list |
| `File.read(... __dir__ ...)` | reads a data file beside the gem at run time: works only where the gem is installed |
| `obj.extend(Mod)` | compiled when Spinel traces the object to one `.new`, or in an `included` hook |

Block forms (`instance_eval { }`, `class_eval do ... end`),
`instance_variable_get`/`set` and `const_get` with computed names,
`method_missing` with a known receiver class and literal `autoload` (an
eager require) are not reported: Spinel compiles them.
`RUSP_GEMS_FORCE=1` lets a build go past the *scan's* refusals (it is a
heuristic over source lines and can be wrong); C extensions and Spinel's
refusals always stop it. `rusp gems:check --verbose` lists every finding
(otherwise six of each kind per gem).

**Built in instead.** A gem whose job Rusp does gets a note (pure Ruby)
or the alternative with its refusal (C extension):

| Gem | In Rusp |
|---|---|
| pg, mysql2, trilogy, sqlite3 | database adapters, built in (`config/database.yml`) |
| bcrypt | `has_secure_password` (Rusp's own bcrypt) |
| puma, falcon, unicorn, rack, rackup, nio4r | the server is bin/<app> (event loop, workers, TLS); middleware is `Rusp.use` |
| json, oj, multi_json | JSON is built in (`render json:`, `to_json`, `JSON.parse`) |
| redis, redis-client, hiredis | not needed: cache, rate limits, jobs and cable broadcasts use shared memory or the database |
| sidekiq, resque, good_job, delayed_job, solid_queue | Rusp jobs (queues, retries, cron, unique jobs, batches) |
| devise, warden, rodauth-rails, omniauth* | `rusp generate authentication`, `rusp generate oauth` |
| rotp, devise-two-factor, rqrcode, jwt | Rusp::TOTP, the QR code service, API tokens |
| pundit, cancancan, action_policy | `rusp generate policy` |
| image_processing, mini_magick, ruby-vips | image variants (vips/ImageMagick/sips) |
| aws-sdk-s3 | the S3 service |
| kaminari, pagy, will_paginate, pg_search, ransack, discard, paranoia | pagination, search, soft deletes |
| jbuilder, active_model_serializers, blueprinter | Rusp::Resource |
| rack-cors, rack-attack, lograge, dotenv | `Rusp.cors`, `rate_limit`, JSON logs, `.env` |
| factory_bot, capybara, rspec-rails, minitest | test/factories.rb, Rusp::SystemTest, `rusp test` |
| flipper, turbo-rails, importmap-rails, propshaft, view_component, i18n | feature flags, Turbo, import maps, assets, components, i18n |
| nokogiri | no DOM: Rusp::RichText.sanitize for HTML, Spinel's REXML for XML |
| rails, activerecord, actionpack, activesupport, ... | Rusp is the framework |

**What each gem adds: `rusp build --report`.** The release build, then
the code size Rusp, the app, Spinel's packages, the runtime, each
integration (`lib/rusp/integrations/NAME/` and `gems/rusp_NAME/`) and each
third-party gem add:

```
$ rusp build app.rb -o build/app --report     # shouty, rusp_hello, rainbow
size report for build/app: 2.87 MB (release binary)
  code by origin, from build/report/app-profile (Spinel --profile: the same program, not stripped) and its symbol map:
    C with no Ruby file: Spinel's runtime, glue, Rusp's C, SQLite    1.41 MB  60.2%
    Rusp (lib/)                                           871.4 KB  36.4%
    gem rainbow 3.1.1                                       41.9 KB  1.7%
    app                                                     31.9 KB  1.3%
    Spinel packages (io)                                     3.8 KB  0.1%
    integration hello (gem rusp_hello)                       896 B  0.0%
    gem tinydep 0.3.0                                         576 B  0.0%
    gem shouty 1.2.0                                            0 B  0.0%
    code total                                              2.34 MB
```

(shouty's two one-line methods were inlined into their callers.)

How: the release binary keeps no local symbols (Spinel strips them), so
`--report` makes a second, `--profile` build of the same program (the
same C at the same -O2, not stripped; it goes to `build/report/`) and
reads Spinel's symbol map (`<out>.symbols.json`: each C function and the
Ruby file and line it was compiled from). Each function's size is the
distance to the next symbol in `nm -n`, and it is counted for the gem or
integration whose directory holds its Ruby file (Rusp's lib, the app, Spinel's
packages likewise; C with no Ruby file is the runtime). This is code
only: data, strings and tables are not attributed, and a method Spinel
inlined into its caller counts for the caller (a gem's small methods can
show up as the app's). A build-with/without comparison would catch those
too but takes one full build per gem; the symbol map is exact for what it
counts and costs one extra build.

**Time per gem in telemetry.** With telemetry compiled in (a development
build, or `enabled`, `dashboard` or `prometheus true` in
config/telemetry.rb; `gems true|false` there, or
`RUSP_GEM_TELEMETRY=1|0`, decides explicitly), `rusp build` writes
`build/gem_telemetry.rb`: for each class of a gem or of an integration
the manifest loads, a module of wrappers prepended on it, timing its
public methods (bare `super`, the same parameters: plain Ruby, no
run-time metaprogramming); an integration counts as `rusp_NAME` (its
reopenings of core classes, and of `Rusp` itself, are left out).
The outermost call into a gem becomes a `gem NAME` span in the request's
trace and an observation of the summary metric `rusp.gem.duration`
(ms, tags `gem` and `route`), shown on the dashboard's Metrics page and
in `GET /rusp/metrics` (`rusp_gem_duration{gem="rainbow",route="GET /"}`).
A release build without telemetry, or an app without gems or
integrations, has no wrappers at all. See docs/telemetry-and-dashboard.md.

**Tried on this machine** (Spinel 76523c459; `rusp gems:check` with
its probe, then a single-file app using the gem, `rusp build app.rb -o
build/app`, `build/app routes`):

| Gem | Verdict | Why (file:line as reported) | Binary |
|---|---|---|---|
| rainbow 3.1.1 | supported | probe compiles; 2 `method_missing` to check | right: the same ANSI codes as CRuby |
| word_wrap 1.0.0 | supported | probe compiles | right |
| naturally 2.3.0 | supported | probe compiles | right |
| tty-cursor 0.7.1 | supported | probe compiles | right |
| terminal-table 3.0.2 (+ unicode-display_width 2.6.0) | supported | probe compiles; its `%w[...].each { require_relative "./terminal-table/#{f}" }` resolves at compile time | right |
| rusp_hello 0.1.0 (first-party) | supported | probe compiles | right |
| unicode-display_width 3.2.0 | refused | its dependency unicode-emoji 4.2.0: `autoload` of a computed path (emoji.rb:61, a generated file picked by `RbConfig`): run-time loading | (built with the earlier, warning-only check: LoadError at run time) |
| rotp 6.4.0 | refused by the build | the probe (requiring it) compiles; a build that calls `ROTP::TOTP#at` is refused in Spinel's own packages/digest/digest.rb:158 ("unsupported equality"), reported as outside the gem's files | (Rusp::TOTP is built in) |
| tomlrb 2.0.4 | refused | Spinel: internal error ("a call names the replaced version UploadedFile#size, which no call kept reachable") once it is compiled with Rusp | |
| dotenv 3.2.0 | refused | Spinel: dotenv/rails.rb:58 uses Pathname without `require "pathname"` (the file loads because `defined?(Rails)` cannot be folded) | (Rusp loads .env itself) |
| babosa 1.0.4 | refused | Spinel: Rusp's lib/rusp/controller/app.rb:261 (a `respond_to?`-kind reader after babosa's conditional defs), reported against babosa | |
| colored2 3.1.2 | refused | Spinel and the scan: include on a class held in a variable (colored2.rb:6) | |
| tilt 2.10.0 | refused | Spinel: `prepend` of an expression (tilt.rb:28); the scan also: computed require (mapping.rb:342), class_eval of a String variable, `Class.new(variable)` | |
| hashie 5.1.0 | refused | Spinel: define_method in a method body reading its locals (define_accessors.rb:19); the scan: 8 more | |
| mustermann 3.1.1 | refused | the scan: computed require (mustermann.rb:102: pattern types load at run time), `Class.new(superclass.parser)`; Spinel, once `mustermann/sinatra` is required: define_method in a method body (translator.rb:69) | |

So: small, plain gems (string formatting, terminal output, sorting)
compile and run; gems built on run-time loading, run-time class building
or heavy run-time metaprogramming do not. A gem can also be refused because of
what it does to the whole program (babosa, tomlrb), which only Spinel can
tell: hence the probe.

## Testing Rusp itself

`test/run_all.sh` (with `RUSP_TEST_PORT`, ports BASE..BASE+49) runs:

1. the black-box HTTP suites: `integration_test.rb` (examples/blog),
   `fullstack_test.rb` (notes), `api_cable_test.rb` (chat);
2. `rusp test` in examples/notes (its `test/` folder);
3. `test/unit_framework_test.rb`: Spinel-compiled unit tests of the
   framework in `test/unit/` -- the HTTP parser (pipelining, every split
   point, chunked bodies, trailers, limits, smuggling vectors), the router
   (static table, trie, globs, params, HEAD, `/up`), Params, Response
   serialization, WebSocket framing and the RFC 6455 accept key, hub
   records, inflections, escaping and HMAC vectors, credentials, logging,
   `.env`, and the test DSL. The driver generates the list of tests (as
   `rusp test` does), compiles, runs;
4. the feature suites `test/*_feature_test.rb`: `ops_feature_test.rb`
   (`/up`, JSON logs and request ids, log levels, `.env`, `--check`, SIGHUP
   reload with no failed request) and `cli_feature_test.rb` (a scratch app
   through new, generators, `rusp test` passing and failing, db tasks,
   runner, credentials, destroy, doctor);
5. `test/fuzz/fuzz.rb`: random and mutated HTTP requests (bit flips,
   inserted tokens such as `Transfer-Encoding: chunked` or huge
   Content-Lengths, truncation, splicing, pipelining, sent in random
   fragments) and WebSocket sessions (reserved opcodes, unmasked frames,
   fragments, huge or truncated lengths, oversized control frames, invalid
   UTF-8, random cable commands) against examples/chat. It fails if
   a worker restarts or logs a connection-level exception, if a connection
   neither answers nor closes in time, or if any response is not
   well-formed HTTP/1.1 (status line, header syntax, exact Content-Length
   framing) or WebSocket. `FUZZ_SEED` reproduces a run; failing inputs are
   saved in `tmp/fuzz/`.

`script/linux-test.sh` runs all of it on Linux (epoll) in a Colima VM; see
the script's header.

### Bugs these found (fixed)

* Parser: a request with no header fields crashed `Request#headers`
  (negative header-block length).
* Parser: `Content-Length : 5` (whitespace before the colon) was ignored
  instead of rejected -- a request-smuggling vector behind a lenient proxy.
* Parser: a Content-Length (or chunk size) of more digits than any limit overflowed and the
  connection was dropped unanswered (now 413); an empty method, or one
  with raw bytes (which then broke routing with an encoding error), was
  accepted (now 400: a method must be a token).
* Parser: chunk data not followed by CRLF was accepted (desync); a
  chunk-size line or trailer section that never ended grew the
  connection's buffer without bound (now 400 / 431).
* WebSockets: a 64-bit frame length with high bits set overflowed (now
  1009); invalid UTF-8 in a text frame raised in JSON generation (now 1007).
* Server: a binary response body pipelined next to non-ASCII UTF-8 text,
  or frames after a pipelined upgrade, raised `Encoding::CompatibilityError`
  and dropped the connection; request header names and values are now
  UTF-8 like the rest of the app's text (bytes that are not valid UTF-8
  stay binary, since String methods raise on invalid UTF-8).
* Server: an event loop restarted after a crash lost its broadcast-hub
  socket (closed, then a stale fd re-registered).

## Pinned Spinel

`SPINEL_VERSION` holds the Spinel commit Rusp is verified against (`rusp
--version` prints it).
`cli/build.sh` and every `rusp build` warn when the compiler in use is
another revision (`RUSP_SKIP_SPINEL_CHECK=1` silences it); `rusp doctor`
reports it.

## Encrypted credentials

`rusp credentials:edit` creates `config/master.key` (32 random bytes, hex;
git-ignored) on first use and opens the decrypted
`config/credentials.yml.enc` in `$VISUAL`/`$EDITOR`. The file is AES-256-GCM
(Rusp::Crypto, no OpenSSL): `base64(ciphertext)--base64(iv)--base64(tag)`,
the layout earlier OpenSSL-based Rusp versions
wrote, so existing files open unchanged (`test/unit/crypto_test.rb` opens
one OpenSSL wrote); a wrong key or a modified file is refused. `rusp
build` embeds the encrypted file in the binary; at run time the key comes
from `RUSP_MASTER_KEY` (or `config/master.key`, or the file named by
`RUSP_MASTER_KEY_FILE`). The plaintext is `key: value` lines with one level
of nesting:

```ruby
Rusp.credentials[:api_key]
Rusp.credentials.dig(:smtp, :password)
Rusp.credentials.fetch(:stripe_key)   # raises if missing
```

Only apps with credentials load `rusp/credentials`.

## Logging, health check, .env

* `RUSP_LOG_LEVEL=debug|info|warn|error` (default `info`, `warn` under
  test). `Rusp.logger.info("...")` from app code.
* `RUSP_LOG_FORMAT=json`: one JSON object per line
  (`time`, `level`, `pid`, `msg`; request lines add `request_id`, `method`,
  `path`, `query`, `status`, `duration_ms`, `user_agent`).
* Request logging is on in development and with `RUSP_LOG=1`. A logged
  request gets an id: the client's `X-Request-Id` if it is a short safe
  token (so a proxy's id carries through), else a new one; the response
  echoes it in `X-Request-Id`.
* `GET /up` answers `200 OK` once the app has booted, for load balancers
  and container health checks. `Rusp.health_check "/healthz", body: "ok"`
  in `config/application.rb` (or `health_check ...` inside `Rusp.routes`) changes
  it; `Rusp.health_check false` removes it; an app route for the same path
  wins.
* **Health probes** (readiness): `Rusp.health_check "/up", database: true`
  runs `SELECT 1` on every check, and `Rusp.health_probe(:name) { ... }`
  adds checks of your own (a block answering true or false; an exception
  counts as false and is logged):

  ```ruby
  Rusp.health_check "/up", database: true
  Rusp.health_probe(:cache) { Rusp.cache.write("health", 1); true }
  Rusp.health_probe(:disk) { File.writable?("storage") }
  ```

  All passing: 200 and the body. Any failing: 503 `FAILED`. A client that
  asks for JSON gets each probe's result and duration:
  `{"status":"ok","checks":{"database":{"status":"ok","ms":0},"cache":{...}}}`
  (never the error text). Apps that declare no probe compile none of this.
* `.env` in the working directory is loaded at boot when `RUSP_ENV` is
  `development` (never in production; a release binary with `RUSP_ENV`
  unset runs as production), without overriding variables already set,
  and before the environment's config file. `RUSP_DOTENV=0` disables it.

## Environments and configuration

An app writes `config/environments/development.rb`, `test.rb`,
`production.rb` or any other (`staging.rb`) when it has settings for that
environment (`rusp new` writes none: they would restate the defaults).
`rusp build` compiles all of them into the binary; at boot the one named by `RUSP_ENV` runs,
before Rusp itself loads:

| Build | `RUSP_ENV` unset means |
|---|---|
| `rusp build` (release, `bin/<app>`), `rusp build APP.rb` | `production` |
| `rusp server`, `rusp runner`, `rusp routes`, the `db:` tasks | `development` |
| `rusp test` | `test` |

The default is written into `RUSP_ENV` at boot, so everything that reads
it (the database file, `.env`, error pages, request logs) agrees.

```ruby
# config/environments/production.rb
Rusp.configure do |config|
  config.log_level = :info
  config.hosts = ["shop.example.com", ".shop.example.com"]
  config.force_ssl = true
  config.cache_store = :sqlite
  config.action_mailer.delivery_method = :smtp
  config.action_mailer.default_url_options = { host: "shop.example.com" }
end
```

```ruby
Rusp.env                 # "production"
Rusp.env.production?     # also development?, test?; is?(:staging) for others
Rusp.env.name == "production"
```

**Precedence:** environment variables override config files, which
override Rusp's defaults. In development `.env` counts as environment
variables (it is read first). Each setting is one of Rusp's existing
knobs, nearly all of them environment variables, and fills its variable
only when the environment has not set it: a server's `RUSP_LOG_LEVEL=debug`
beats `config.log_level = :info` without a rebuild. `bin/<app> config`
(`rusp config [ENV]` in development) prints every setting, its
variable, its value (secrets filtered) and where the value came from:

```
$ RUSP_LOG_LEVEL=debug bin/shop config
environment: production
log_level (RUSP_LOG_LEVEL) = debug  -- environment variable
hosts (RUSP_HOSTS) = shop.example.com,.shop.example.com  -- config/environments/production.rb
...
```

| Setting | Knob | |
|---|---|---|
| `log_level` | `RUSP_LOG_LEVEL` | `:debug`, `:info`, `:warn`, `:error` |
| `log_format` | `RUSP_LOG_FORMAT` | `:json` or `:text` |
| `log_requests` | `RUSP_LOG` | a line per request (on in development; `false` turns it off there) |
| `log_sql` | `RUSP_LOG_SQL` | |
| `show_exceptions` (`consider_all_requests_local`) | `RUSP_SHOW_EXCEPTIONS` | exception details in error pages (on in development) |
| `hosts = [...]`, `hosts << "x"` | `RUSP_HOSTS` | allowed Host headers; `.example.com` covers subdomains |
| `force_ssl` | `RUSP_FORCE_SSL` | HSTS, Secure cookies |
| `trust_proxy`, `proxy_hops` | `RUSP_TRUST_PROXY`, `RUSP_PROXY_HOPS` | |
| `cache_store` | `RUSP_CACHE_STORE` | `:memory` (per process) or `:sqlite` (shared) |
| `asset_host` | `RUSP_ASSET_HOST` | prefix of asset URLs in tags (CDN) |
| `public_file_server.headers = {...}` | (no variable) | headers added to every embedded file |
| `action_mailer.delivery_method` | `RUSP_MAIL_DELIVERY` | `:log`, `:smtp`, `:file`, `:test` |
| `action_mailer.smtp_settings = { address:, port:, user_name:, password:, tls: }` | `SMTP_HOST`, `SMTP_PORT`, `SMTP_USER`, `SMTP_PASSWORD`, `SMTP_TLS` | keep the password in the environment or credentials |
| `action_mailer.default_url_options = { host: }` | `RUSP_MAIL_HOST`, `RUSP_HOST` | |
| `action_mailer.show_previews` | `RUSP_MAIL_PREVIEWS` | |
| `active_storage.service`, `active_storage.root` | `RUSP_STORAGE_SERVICE`, `RUSP_STORAGE_PATH` | `:disk` or `:s3` (a config file naming `:s3` compiles the S3 service in) |
| `port`, `bind`, `workers`, `threads` | `PORT`, `HOST`, `RUSP_WORKERS`, `RUSP_THREADS` | |
| `time_zone` | `TZ` | |
| `database_path`, `database_url` | `DATABASE_PATH`, `DATABASE_URL` | (config/database.yml is also per environment) |
| `migrate_on_boot` | `RUSP_MIGRATE` | |
| `session_secure`, `session_expire_after` | `RUSP_SESSION_SECURE`, `RUSP_SESSION_EXPIRE_AFTER` | |
| `security_headers` | `RUSP_SECURITY_HEADERS` | |
| `jobs_inline` | `RUSP_JOBS_EAGER` | |
| `cable_origins = [...]` | `RUSP_CABLE_ORIGINS` | |
| `set("RUSP_ANY_KNOB", value)` | that variable | any other knob of docs/deploy.md |

Environment files hold settings; the rest of the app's setup (middleware,
health probes, `Rusp.inertia`, feature flags) stays in `config/application.rb`,
which runs after Rusp has loaded. Since the files run before Rusp
loads, they can call `Rusp.configure` and `Rusp.env` and nothing
else of Rusp's. A secret never goes in a config file: the binary
carries it (use the environment or encrypted credentials).
