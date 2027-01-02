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

`rusp test` writes `tmp/rusp/test_main.rb` (the app as `rusp build` loads it,
minus `Rusp.run`, plus `lib/rusp/testing/test_case.rb`, `test/test_helper.rb`, the
test files and a generated list of tests) and runs it on Spinel's
interpreter, Fluxpinel: nothing is compiled, so a run starts in seconds
([Development commands](#development-commands-fluxpinel-nothing-compiled)).
What needs the native binary is tested against `rusp build`'s
`bin/<app>`, as the black-box suites of Rusp itself do. The exit status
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
  `set_signed_cookie(name, value)` puts in the jar a cookie the app reads
  with `cookies.signed` (a session token, to sign a user in without the form).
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
* **file:line.** The copies of your test files that run (`tmp/rusp/test/...`,
  same line numbers) have `$rusp_at = "file:line";` prefixed to each
  assertion and request line (a compiled program's backtrace would name
  only the frame that raised).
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
  controllers/application_controller.rb                the base class of the app's controllers
  javascript/application.js  javascript/controllers/  import maps; Stimulus, vendored with Rusp
  models/application_record.rb                        the base class of the app's models
  views/layouts/application.html.erb                  the layout of every page
bin/rusp  bin/dev                                   scripts; the compiled app is bin/<app>
config/application.rb  routes.rb  importmap.rb       settings and boot code, routes, the import map
config/credentials.yml.enc  master.key               encrypted secrets (master.key is git-ignored)
public/400.html  404.html  422.html  500.html  icon.svg
Gemfile                                             the database adapter gem: rusp_sqlite (--database: rusp_pg, rusp_mysql);
                                                    the tools: rusp_auth, rusp_admin, rusp_dashboard, rusp_jobs (docs/modules.md);
                                                    the development gems: rusp_linter, rusp_console, rusp_lsp, rusp_mail
rusp.lock                                           the Spinel the app is built with (and its gems' versions)
README.md  Dockerfile  .dockerignore  .gitignore  .github/workflows/ci.yml
```

Written when first needed: `app/jobs/application_job.rb` (`rusp generate
job`), `app/mailers/application_mailer.rb` and the mailer layouts (`rusp
generate mailer`), `app/channels/application_cable/*` (`rusp generate
channel`), `lib/tasks/NAME.rake` (`rusp generate task NAME`), `db/migrate`
and `db/schema.rb` (`rusp generate model`, `rusp db:migrate`). Read when
the app writes them: `config/environments/<env>.rb`,
`config/initializers/*.rb`, `config/locales/*.yml`, `config/initializers/telemetry.rb`,
`config/schedule.rb`, `config/database.yml`, `storage.yml`, `cable.yml`,
`cache.yml`, `queue.yml`, `db/seeds.rb`, `test/test_helper.rb`,
`test/application_system_test_case.rb`, `.env`.
test/fixtures/conventional_app_paths.txt records every path of the
conventional layout and what `rusp new` does with it.

* **The welcome page.** A new app's `config/routes.rb` has no root route,
  so `rusp server` shows Rusp's welcome page at `/`: the versions in use
  (Rusp, the Spinel of `rusp.lock`, Ruby), the environment, port and
  database, the scaffold command, then the documentation (the Rails
  Guides, Rusp's guides, what is different, deploying), the built-in
  tools the routes mount (admin, dashboard, jobs, mail), and Rusp's
  source code and changelog. It disappears as
  soon as `/` has a route (`root "posts#index"`, or a `get "/"`). It lives
  in `lib/rusp/support/welcome.rb`, which only development builds load
  (`rusp server`, `rusp build --dev`), and only in the development
  environment (`RUSP_WELCOME=0` turns it off there too); a release build
  (`rusp build`) does not contain it, so `/` without a root answers 404 in
  production.
* **bin/**: `bin/rusp` runs the rusp command the app was created with
  (`RUSP=/path/to/bin/rusp` picks another), `bin/dev` is `rusp server`;
  there is no `bin/setup`: `rusp check --fix` installs the toolchain (the
  next step `rusp new` prints: `cd myapp`, `rusp check --fix`, `rusp
  server`), and `rusp db:migrate` prepares the database;
  `.github/workflows/ci.yml` installs Rusp, runs `rusp check --fix` (the
  toolchain of `rusp.lock`, then the build check: gems, config, code) and
  `rusp test` on every push. `rusp build`
  writes the compiled app to `bin/<app>` (git-ignored); an app named
  `rusp`, `dev` or `setup` compiles to `tmp/rusp/<app>` instead, so it never
  replaces a script.
* **No build/ folder.** What the commands generate on the way (the app's
  Ruby as the build writes it: `tmp/rusp/main.rb`, `db_main.rb`,
  `views.rb`, the rewritten models and migrations, the stamps, the
  development binary `tmp/rusp/<app>-dev`) lives in `tmp/rusp/`,
  git-ignored with `tmp/` as in Rails; `rusp build`'s one visible output
  is `bin/<app>`. An app made by an older Rusp keeps its `build/` folder
  until `rusp check --fix` removes it (every other command ignores it).
* **config/application.rb** replaces `config/app.rb` (an app that has
  `config/app.rb` keeps it; both are read). Its `Application` class body
  holds settings shared by every environment; `rusp build` moves those
  `config.*` lines into the boot prelude, ahead of the environment's file,
  so the precedence is environment variables > `config/environments/<env>.rb`
  > `config/application.rb` > defaults. The code after the class runs once
  Rusp has loaded, before the models and controllers (`Rusp.use`, ...;
  a new app keeps such code in `config/initializers/*.rb`, as Rails does). `require` lines of an existing app's file
  (boot, the framework, `Bundler.require`) are commented out by the build,
  as are settings Rusp has no knob for: `rusp build` names each of them in
  one warning per file and leaves the rest of the line numbering intact.
* **config/environments/*.rb** are read in `Rusp.configure do |config|`
  form or in the `Rails.application.configure do` form an existing app has,
  with the same filtering; `30.days`-style durations in settings are folded
  to seconds at build time.
* **`config.x`**, the app's own settings, is kept in every config file:
  `config.x.payments.currency = "EUR"` is read back anywhere as
  `Rails.application.config.x.payments.currency` (or
  `Rusp::Application.config.x`, `Rails.configuration.x`). A name with
  another after it (`payments`) reads nested settings made on first use;
  an unset name reads nil, and `config.x.payments.currency!` raises
  `KeyError` when it is unset. `rusp build` writes the reader and writer
  of each name the app uses after `config.x`
  (`lib/rusp/support/custom_settings.rb`).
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
* **More code folders.** `rusp build` reads config/application.rb's own
  path settings, so a copied file works as written (loops over a directory
  listing are expanded with the folders there are when the app is built):

  | Setting | Compiled as |
  |---|---|
  | `config.paths["app"] << File.join(pack, "app")` (also `paths["app/models"] << "x/app/models"`) | a folder laid out like app/: its models, controllers and concerns, jobs, mailers, helpers, channels, views and assets compiled exactly like app/'s |
  | `config.paths["config/routes.rb"] << ...` | more routes, loaded after config/routes.rb |
  | `config.paths["db/migrate"] << ...` | more migrations, in version order with db/migrate's |
  | `config.autoload_paths << ...`, `eager_load_paths +=`, `config.paths.add "x", eager_load: true` | a folder of plain Ruby, loaded after the models |
  | `config.autoload_lib(ignore: %w[assets tasks])` (what `rails new` writes since 7.1) | lib/'s Ruby files but those in the folders it ignores, loaded after the models, as Rails eager-loads them; a lib/ file the app also `require`s is compiled once |

  `packs/*/app` needs no setting, and `Rusp.app_folders "components/*/app"`
  (literal globs; nothing at run time) is Rusp's own spelling of the first
  row. For each such folder the build also takes the `config/routes.rb`,
  `db/migrate/` and `test/` beside it (packs/blog/test runs with `rusp test`).
  Any folder of app/ (or of another app folder) Rusp does not compile by
  kind, such as app/services/, is plain Ruby loaded after the models.
  Without `autoload_lib`, lib/ keeps its own handling: `require "x"` finds
  lib/x.rb.
* **Implicit rendering** goes through `default_render`, which a controller
  or a concern it includes may define (`super` renders the action's
  template, else 204); `view_assigns` answers the instance variables the
  action set, by name, and `view_context` is the controller (views are its
  methods).
* **public/400.html, 404.html, 422.html, 500.html** are the error pages
  outside development (a JSON client still gets JSON): plain, centered
  pages with the status, a short title ("Page not found", "Something went
  wrong", "The change you wanted was rejected") and one line, in light and
  dark, each one self-contained file (inline CSS, nothing to fetch). They
  are the app's own files: edit them freely. `rusp check --fix` (which
  `rusp upgrade` runs) adds any the app lacks and replaces one still as an
  older `rusp new` wrote it; a page the app changed is left alone.
* **Development's error pages.** While the app shows errors (development,
  `config.show_exceptions`), a browser gets Rusp's error page with the
  details: for a 404 the request and the app's routes (and, at `/admin`,
  `/dashboard`, `/jobs` or `/mail`, the line that mounts that tool), for a
  500 the exception and its backtrace (to this machine only; other clients
  get `public/500.html`). API clients still get JSON and other clients the
  plain text. Development builds only (`lib/rusp/support/dev_errors.rb`).
* **test/application_system_test_case.rb** is loaded after
  `test/test_helper.rb`; system tests subclass `ApplicationSystemTestCase`.
  `require "test_helper"` lines are dropped as before.

## Installing the CLI

`gem install rusp` installs the `rusp` command and the framework, in Ruby:
the gem holds the launcher (`exe/rusp`), the CLI's sources (`cli/`), the
framework (`lib/`), the first-party gems a new app's Gemfile names
(`rusp_sqlite`, `rusp_linter`, `rusp_console`, `rusp_lsp`, and the tools:
`rusp_auth`, `rusp_admin`, `rusp_dashboard`, `rusp_jobs`, `rusp_mail`), the installer
(`installer/rusp_installer.rb`, a downloader and verifier) and
`installer/toolchain.json`, about 1.1 MB. The command is plain Ruby, run
by your own Ruby (3.1 or newer); only the apps it builds are compiled.

What is compiled for a platform, or large, is a release asset of the GitHub
release `v<version>` of AdamMusa/rusp, downloaded by `rusp check --fix`,
and by no other command. The flow on a new machine:

```sh
gem install rusp --pre   # the command and the framework, in Ruby
rusp check --fix         # once, from any directory: the whole development toolchain
rusp new demo            # writes the app; downloads nothing
cd demo
rusp server              # downloads and compiles nothing
```

| Asset | What | Downloaded by | Installed in |
|---|---|---|---|
| `spinel-<rev>-<platform>.tar.gz` | Spinel, Fluxpinel and the runtime they compile with (`lib/`, `include/`, `builtins/`, `packages/`), with Spinel's MIT license | `rusp check --fix` (in an app or outside one) | `~/.cache/rusp/spinel/<rev>/` |
| `sqlite-<key>-<platform>.tar.gz` | the vendored SQLite compiled exactly as `vendor/sqlite/build.sh` does: the archive with FTS5, the one without, and the shared library `rusp server` loads, with the script's stamps | `rusp check --fix` outside an app (for the apps `rusp new` makes), or in an app whose `config/database.yml` names a SQLite database (the default) | `~/.cache/rusp/<version>/sqlite/` |
| `sqlite-<key>-source.tar.gz` | `vendor/sqlite/sqlite3.c` and `sqlite3.h`, which the gem leaves out | `rusp check --fix`, only where no prebuilt SQLite fits (another platform, musl) | the gem's `vendor/sqlite/` |
| `rusp-lsp-<version>-<platform>.tar.gz` | `rusp-lsp`, the language server (gems/rusp_lsp) compiled by that Spinel | `rusp check --fix` in an app whose Gemfile has `rusp_lsp` (a new app's does), or outside an app | `~/.cache/rusp/<version>/lsp/` |

`rusp check --fix` also compiles what the development commands would
otherwise compile on their first run: Rusp's C for Fluxpinel
(`FLUXPINEL_CACHE`, a minute or more, once per Rusp and Spinel version:
it loads each program the development commands run: the app's, with
`rusp routes` in the app or, outside one, in a new app made for it in a
temporary directory, and the `db:` tasks', with `rusp db:version` in that
scratch app on an empty database of its own, removed after; outside an app
it runs in the background while the language server downloads and the
toolchain is checked, and its done line says its CPU time) and, for an app
whose databases are all PostgreSQL or MySQL, Rusp's stand-in for SQLite
(`vendor/sqlite/stub.c`, compiled in a second: the SQLite binding's calls
resolve, and opening a SQLite database fails with a message saying why).

**Only `rusp check --fix` installs.** Every other command -- `rusp new`,
`generate`, `build`, `server`, `console`, `routes`, `test`, `runner`,
`lsp` and every `db:` task, `db:create` included -- downloads nothing,
builds no Spinel, compiles no SQLite and no C for Fluxpinel. When a piece
is missing it stops at once, before any work, with one line and exit
status 1:

```
rusp: Spinel 49eda357 is not installed: run `rusp check --fix`
rusp: SQLite is not installed: run `rusp check --fix`
rusp: Rusp's C for Fluxpinel (compiled once per Rusp and Spinel version) is not installed: run `rusp check --fix`
```

`rusp build` still compiles the app (its job), with the toolchain `rusp
check --fix` installed. `rusp new` writes the app and prints what to run
next: `cd demo`, `rusp server` (which, on a machine without the toolchain
yet, stops with one line naming `rusp check --fix`). The gem's install
message says to run `rusp check --fix` first.

Gems are never installed by a `rusp` command but `rusp check --fix`: the
Gemfile's gems come from `bundle install`, as in Rails (a new app's
Gemfile names RubyGems as its source and Rusp's own gems at its version).
`rusp_pg` or `rusp_mysql` is the adapter of an app whose database is
PostgreSQL or MySQL: `rusp check --fix` installs it (17 KB, 24 KB); a
command that needs a missing adapter gem stops with Bundler's words
("Could not find gem 'rusp_pg (= VERSION)' in locally installed gems ...
Run `bundle install` ... or `rusp check --fix`") and installs nothing.

| `rusp new demo ...` | Downloads at `rusp new` | After a global `rusp check --fix` |
|---|---|---|
| (`--database sqlite3`, the default) | nothing | nothing more: Spinel with Fluxpinel (22-26 MB), SQLite (2 MB), Rusp's C for Fluxpinel and the language server are there |
| `--database postgresql` | nothing | `rusp check --fix` in the app: the `rusp_pg` gem and Rusp's SQLite stand-in |
| `--database mysql` | nothing | `rusp check --fix` in the app: the `rusp_mysql` gem and Rusp's SQLite stand-in |

Each download is one line saying what it is, its size and why, then its
progress and the line saying it was verified:

```
Downloading Spinel 5ce2007b398a with Fluxpinel (24.6 MB): rusp check --fix needs it (once per Spinel revision)
  ✓ Spinel 5ce2007b398a with Fluxpinel: downloaded, sha256 verified, installed in ~/.cache/rusp/spinel/5ce2007b... (24.6 MB in 3.2s)
```

**Everything up front.** `rusp check --fix` installs what the app in the
current directory needs (Spinel, SQLite or the adapter gem its database
names, the language server, Rusp's C for Fluxpinel), then runs the checks;
outside an app, everything a new SQLite app needs (Spinel with Fluxpinel,
SQLite, Rusp's C for Fluxpinel, the language server). `rusp check --fix --all`
installs every piece and adapter gem, for CI images and offline use.
`RUSP_NO_DOWNLOAD=1` makes `rusp check --fix` refuse every download too (it
stops and says what is missing).

Platforms: `darwin-arm64`, `darwin-x86_64`, `linux-x86_64`,
`linux-arm64`. The Spinel revision is the app's `rusp.lock` (outside an
app, the release's).

**How a download is verified.** `toolchain.json` lists each asset's URL,
size and sha256, and it comes with the gem: what RubyGems installed is the
only source of the checksums, so a download is accepted only if it matches
a sha256 the gem already had, never one fetched next to the file.
Downloads are `https://` only (redirects too; a mirror on the machine
itself, `http://127.0.0.1` or `localhost`, may be plain HTTP). An archive is unpacked into
a scratch directory beside its destination, refusing an absolute path, an
entry with `..` that leaves the directory, or a link that points outside,
and then renamed into place: an interrupted install leaves nothing behind,
and a second `--fix` finds what is there and skips it. A size or checksum
that does not match is refused and named.

**What a download shows.** Each asset has its progress line: on a terminal
one line redrawn with the name, size, a bar, the percentage and the speed.
Then the asset's line says it was verified and installed, with its size
and time. A dropped connection, a timeout, a failed TLS handshake or a 5xx
answer is tried again, three attempts per asset, resuming from the bytes
already received (GitHub's release assets take Range requests), and says
`retrying (2/3)...`. A failure says what failed and what to do, in one
line. (`RUSP_DOWNLOAD_RATE` caps the speed, in bytes a second.)

The SQLite asset's key is a hash of `vendor/sqlite` (the source and
`build.sh`, whose flags decide the library). The gem ships `build.sh` but
not the amalgamation, so it uses the prebuilt libraries of its own release
as they are; a clone, which has the source, still compares `build.sh`'s
stamp (compiler, flags, source checksum) before using a library. With it,
the first `rusp server` and `rusp build` compile no SQLite.

**When there is no asset, or it is refused.** No `spinel` for the
platform or revision: `rusp check --fix` clones and builds Spinel from
source with Fluxpinel (`cli/spinel_install.sh`, about ten minutes, once;
on a terminal it asks first), each
stage on its own line with its time (the clone with git's progress, the
runtime, Spinel, Fluxpinel), the build tools checked first (git, make, a C
compiler, and on Linux pkg-config and libffi; a missing one is named with
the command that installs it: apt, dnf, pacman, apk or brew). A Spinel
download that still fails after its retries is never followed by a build
unasked: on a terminal it offers `[r]etry download / [b]uild Spinel from
source / [q]uit`; elsewhere it prints both commands, `rusp check --fix`
and `rusp check --fix --build-spinel`, and stops. No SQLite asset for the
platform: `rusp check --fix` downloads the SQLite source and compiles it
once. `SPINEL`, when
set, wins: nothing is installed for Spinel.

**Mirrors and offline installs.** `RUSP_TOOLCHAIN_URL` replaces the base of
every asset URL (an https mirror, or `file:///dir` for tests); `rusp
check --fix --from DIR` installs from a directory of downloaded assets. The
checksums still come from the gem.

**From a checkout.** `exe/rusp` run from a git clone (beside
`rusp.gemspec`) uses the clone's own `lib/` and `cli/` and its
`installer/toolchain.json`, which lists no assets: it downloads nothing,
and `rusp check --fix` there builds Spinel from source when none is found.
A clone (the framework's own development) still compiles its vendored
pieces when a command first needs them: the SQLite libraries into
`build/sqlite`, Rusp's C for Fluxpinel, the language server.

The command runs in the launcher's own process (`load cli/rusp.rb`), with
`RUSP_HOME` (the framework: the gem's directory), `RUSP_DEFAULT_SPINEL`,
`RUSP_RUNTIME_CACHE` and `RUSP_CLI` (the launcher, which it runs again
with the same Ruby when it needs to) set (`cli/portable_config.rb`); a new
app's `bin/rusp` calls the launcher. An app whose `rusp.lock` names
another installed version runs on it: that version's gem, or, before
0.1.0.alpha4, its framework and compiled command in `~/.cache/rusp/<version>/`.

**Every command says how long it took**, as its last line on standard
error (piped and `--json` output are unchanged): `done in 1.8s`, `failed
after 3.2s`, from the moment the launcher started. `rusp server` and
`rusp console` say `ready in 412ms` once the app answers (the server) or
the console's prompt comes up instead. A command another `rusp` runs (the
server's rebuilds, `rusp check`'s build) says nothing (`RUSP_NESTED`).

**Installing Spinel by hand** (the manual route; `rusp check --fix` does
the same into `~/.cache/rusp/spinel`):

```sh
git clone https://github.com/AdamMusa/spinel ~/spinel
(cd ~/spinel && git checkout 49eda357b122 && make deps && make && make fluxpinel)
export SPINEL=~/spinel/spinel    # SPINEL always wins over the cache
```

Nothing is written inside the installed gem but the SQLite source, on a
machine with no prebuilt SQLite: apps and their builds stay in the app's
folder, and Rusp's SQLite goes to `<cache>/sqlite`. Delete the cache
directory to start over.

### `rusp upgrade`

`rusp upgrade [VERSION] [--dry-run]` (also `rusp update`) moves an app to
another Rusp version, the newest by default, with the Spinel that version
is released with:

1. It finds that version's `toolchain.json` and checks it can be trusted
   (below). From 0.1.0.alpha4 on, a version's command and framework are its
   gem, which `rusp upgrade` does not install: without it, it stops and
   says to run `gem install rusp -v VERSION` (or `bundle install` once the
   Gemfile's rusp lines name it), then `rusp upgrade VERSION` again. Going back before 0.1.0.alpha4, it
   downloads and verifies that version's framework, its compiled command
   and its Spinel into `~/.cache/rusp/<version>/` and
   `~/.cache/rusp/spinel/<rev>/`, as that version did.
2. In the app it moves `rusp.lock` (`spinel` and `rusp`) and the Gemfile's
   `gem "rusp"` and `gem "rusp_*"` lines to that version. Moving to
   0.1.0.alpha3 or later, it adds `gem "rusp_linter"` and
   `gem "rusp_console"` to the development group when the Gemfile lacks
   them (`rusp lint` and `rusp console` need the line; both ship with the
   framework), and moving back before that version takes them out.
   Moving to 0.1.0.alpha4 or later, an app that loads the import map in a
   layout and names Turbo nowhere (not in `config/importmap.rb`,
   `app/javascript/application.js` or a layout) gets Turbo as new apps have
   it: the `"@hotwired/turbo-rails"` pin and its import
   ([views-and-frontend.md](views-and-frontend.md#turbo)). An app that
   mentions Turbo anywhere there (its own pin, `turbo_include_tag`, the
   comment `rusp new --skip-hotwire` writes) is left as it is. Apart from
   those two files it never touches the app's code.
3. It shows the CHANGELOG entries between the two versions, breaking
   changes first, and runs `rusp check --fix` on the new version, which
   downloads what the app needs (Spinel, SQLite or the adapter gem; it
   changes no app code), listing what it finds.

**From 0.1.0.alpha3 to 0.1.0.alpha4**: `gem install rusp --pre` (the
`rusp` command is then 0.1.0.alpha4's), then `rusp upgrade` in each app.
(0.1.0.alpha3's own `rusp upgrade` cannot install 0.1.0.alpha4, which has
no framework or command asset: it says to install the gem.) An app not
moved yet keeps running on 0.1.0.alpha3, whose files stay in
`~/.cache/rusp/0.1.0.alpha3/`.

An app pinned to a version before 0.1.0.alpha4 whose toolchain does not
start on this machine (its compiled command or Fluxpinel misses a shared
library) stops with one message saying so; `rusp check --fix` there moves
it to the gem's version, as `rusp upgrade` does, and goes on.

An app locked to a Spinel this gem has no prebuilt build of (made with an
older Rusp that is not installed here) is not built from source unasked:
`rusp check --fix` moves it to the gem's version as `rusp upgrade` does,
another command asks on a terminal (`[m]ove the app / [b]uild Spinel from
source / [q]uit`) and elsewhere says which command to run.

The version in use in an app is the one its `rusp.lock` names, when that
version is installed; elsewhere, the gem's. Older versions stay installed,
so `rusp upgrade 0.1.0.alpha3` back is immediate. `--dry-run` shows the
downloads (with sizes), the edits as a diff and the CHANGELOG entry, and
changes nothing. A gem `rusp "X"` line is Rusp itself to
`rusp gems:check`: it must name the version in use.

**How trust is carried forward.** A version's `toolchain.json` (and with it
every checksum of its assets) is trusted when it arrived inside that
version's gem (`gem install rusp -v X`: RubyGems is the anchor, as for the
first install); when this machine verified and kept it before
(`~/.cache/rusp/<version>/toolchain.json`, written at install); or when it
is fetched from the release as `toolchain-<version>.json` with a detached
Ed25519 signature (`.sig`) made by a key listed under `signing_keys` in the
toolchain.json in use. Each verified toolchain lists the keys trusted for
the next step, so a key can be rotated by a release signed with the old
one that lists the new. Anything else is refused, with the `gem install`
command to use instead. `latest.json` of the latest release only names the
newest version; what it names is verified like any other.
`script/release_toolchain.rb --sign KEY.pem` signs a release.

### From a clone (contributors)

```sh
git clone https://github.com/AdamMusa/rusp
cd rusp
SPINEL=/path/to/spinel cli/build.sh    # bin/rusp, using this checkout's lib/
SPINEL=/path/to/spinel test/run_all.sh
```

`cli/build.sh` writes `cli/config.rb` (the checkout's path, the Spinel,
`build/` for SQLite) and `bin/rusp`, a Ruby script that loads
`cli/rusp.rb`; nothing is compiled for the command. The launcher reads
the same settings from the environment instead.

### Releasing

A release is built by CI from a tag, `.github/workflows/release.yml`:

1. **Bump and tag.** `ruby script/release_gem.rb 0.1.1` sets `Rusp::VERSION`
   in `lib/rusp.rb`, dates the CHANGELOG entry and commits both; then
   `git tag -a v0.1.1 -m "Rusp 0.1.1"` and push the tag (`git push origin
   master v0.1.1`).
2. **Assets, on four runners** (macOS arm64 and x86_64, Linux x86_64 and
   arm64): `script/release_build.sh` fetches Spinel at the pin
   (`SPINEL_VERSION`: revision, then repository), builds it and Fluxpinel
   with libffi, OpenSSL and libxcrypt linked in as static archives
   (`script/release_static_deps.sh`, pinned and checksummed sources), and
   runs `script/release_toolchain.rb` for its prebuilt Spinel and SQLite. Linux builds run in the manylinux_2_28
   container (`script/release_linux.sh`: glibc 2.28), macOS builds target
   macOS 12. `script/release_audit.rb` then fails the job if any program or
   shared library needs more than glibc's own libraries and GLIBC_2.28, or
   on macOS anything outside `/usr/lib` and `/System` or a newer macOS.
3. **The gems.** One job builds the SQLite source asset
   (`release_toolchain.rb --sqlite-source`), merges the four
   platforms' toolchain.json files into one with the release URLs
   (`script/merge_toolchain.rb`; signed for `rusp upgrade` when the
   `RUSP_RELEASE_SIGNING_KEY` secret holds an Ed25519 key) and builds the
   gems with it inside: `script/release_gem.rb --toolchain pkg/toolchain.json`
   (the rusp gem, about 1.1 MB, and the `rusp_*` gems of `gems/`).
4. **Install tests, on the four runners** and, for the linux-x86_64 assets,
   in containers of Fedora, Arch, Debian stable, openSUSE Tumbleweed and
   AlmaLinux 8 with only Ruby and a C compiler added
   (`script/install_test_distro.sh`): `script/install_test.sh` installs
   the gem in a clean HOME, checks that `rusp --version` and `rusp new`
   with each database download nothing, then runs `rusp new demo`, a
   scaffold, `rusp db:migrate` (which must stop and say to run `rusp
   check --fix`), `rusp check --fix` (Spinel, SQLite), `rusp db:migrate`,
   `rusp server` (a page fetched, a view edited and the edit served),
   `rusp build` (which must compile no SQLite), and fetches `/up` and
   `/posts` from the binary (`/` is a 404 there: no root route, and the
   welcome page is development-only); then rebuilds the demo with a
   controller using Thread, Mutex and Queue (Spinel's threaded runtime)
   and fetches it alone and 16 times at once, and builds the PostgreSQL
   app, which must link no SQLite.
5. **A draft release** with every asset, gem and toolchain file is created
   only when all nine install tests pass. Then, by hand: check the draft,
   `gem push pkg/rusp-0.1.1.gem` (and each `rusp_*` gem) with your own
   RubyGems OTP, and publish the draft. The gem pushed is the one CI built:
   its toolchain.json names the release's files and their sha256.

The same on one machine, as a dry run (this platform's assets only):

```sh
ruby script/release_toolchain.rb --spinel ~/spinel --out pkg --toolchain pkg/toolchain.json
ruby script/release_gem.rb --toolchain pkg/toolchain.json
sh script/install_test.sh pkg/rusp-0.1.1.gem pkg
```

`release_gem.rb` needs a clean working tree and a CHANGELOG entry for the
version, refuses a toolchain.json that is not this version's or lacks a
Spinel, SQLite or the SQLite source, and prints the `gem push`
commands; nothing here publishes. `.github/workflows/ci.yml` runs the
source rules, the unit tests and a fast subset of the feature tests on
every push. `test/gem_install_feature_test.rb` checks the whole path
offline: every asset for this machine built into a scratch directory, the
gem with that toolchain.json installed in a scratch `GEM_HOME` and HOME
with no Spinel and `RUSP_TOOLCHAIN_URL=file://...`: `rusp new` with each
database downloading only its pieces, then a scaffold, `rusp build`
(downloading Spinel), the binary serving `/` and `/posts`, and
`rusp server`; a tampered asset is refused, and the gem must stay under
its size limit.

## The CLI

`rusp help` lists everything; `rusp help COMMAND` or `rusp COMMAND
--help` explains one. Output follows one style: a status column
(`create`, `identical`, `skip`, `route`...), checklists with the fix under
each problem, errors in red with a hint; colour only on a terminal
([settings.md](settings.md#terminal-output)).

| Command | |
|---|---|
| `rusp new NAME [--api] [-d DB] [--skip-...]` | an app in the conventional layout, with only the files a fresh app uses ([The app's layout](#the-apps-layout)); `.env` and `config/master.key` are git-ignored. `-d`/`--database` picks the adapter; `--skip-git` (`-G`), `--skip-docker`, `--skip-ci`, `--skip-test` (`-T`), `--skip-javascript` (`-J`), `--skip-hotwire` (no Turbo or Stimulus), `--skip-active-record` (`-O`) leave those files out; the other `--skip-*` options are accepted with a note (a fresh app has none of those files) |
| `rusp convert APP NEW_APP [--force] [--no-check] [--verbose]` (or `rusp migrate-from-rails`) | an existing app in the conventional layout (a Rails app) as a Rusp app in `NEW_APP`: starts from `rusp new`, copies the app's code, rewrites settings files, migrations, requires and script commands, keeps the gems Spinel compiles, runs `rusp build`, and writes `CONVERSION.md` (what was copied, rewritten, left out, and what needs a human, file:line); one line per step with its time (`--verbose`: every file); `APP` is only read ([migrating.md](migrating.md#rusp-convert)) |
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
| `rusp generate admin [Model]` / `rusp destroy admin Model` | admin panel resources in `app/admin` and `config/initializers/admin.rb` ([admin.md](admin.md)) |
| `rusp destroy KIND NAME` | removes what the generator wrote, and its route line |
| `rusp build` | release build: whole program, `bin/<app>` (generates the controllers' dispatch into `tmp/rusp/dispatch.rb`); a JavaScript frontend is built once and embedded ([views-and-frontend.md](views-and-frontend.md#javascript-frameworks)) |
| `rusp build APP.rb [-o OUT]` | a single-file app (`examples/hello`, `examples/blog`): its controllers' dispatch is generated beside OUT and loaded before its `Rusp.run` |
| `rusp export DIR [--base /PATH]` | builds the app and writes it out as a static site (pages, `public/` files, `404.html`) for GitHub Pages or any file server; fails on a broken internal link, see [deploy.md](deploy.md#static-export-github-pages) |
| `rusp server [-p PORT] [-b HOST] [-e ENV] [-d [-P FILE]]` | runs the app on Fluxpinel, reloading on save (nothing compiled; `bin/<app>` comes only from `rusp build`); with a Vite frontend, also Vite's dev server ([views-and-frontend.md](views-and-frontend.md#development-rusp-server)) |
| `rusp test` | above |
| `rusp db:migrate`, `db:rollback [STEP=n]`, `db:seed`, `db:reset`, `db:status`, `db:version`, `db:prepare`, `db:setup`, `db:create`, `db:drop`, `db:schema:load`, `db:schema:dump`, `db:migrate:status`, `db:migrate:redo`, `db:migrate:up`/`down VERSION=x` | also `bin/<app> db:...` in production |
| `rusp db:migrate:reset`, `db:seed:replant` | drop, create and migrate in a row; `db:reset` |
| `rusp db:system:change --to=postgresql\|mysql\|sqlite3` | the Gemfile's adapter gem and config/database.yml |
| `rusp dbconsole [-e ENV] [--mode M] [--header]` (`db`) | the database's own shell: sqlite3, psql or mysql, for `RUSP_ENV` |
| `rusp routes [-g PATTERN] [-c CONTROLLER] [-E] [-u]`, `rusp unused_routes` | filtered, expanded, or the routes whose action has no method and no template |
| `rusp test:system`, `test:models`, `test:controllers`, ... | `rusp test` on one folder (`test:all`, `test:db`: every test) |
| `rusp about`, `notes [-a TAG...]`, `stats` | versions and the app's environment; FIXME/OPTIMIZE/TODO comments; lines of code per folder |
| `rusp secret`, `log:clear`, `tmp:clear` | a 128-character hex secret; truncate log/*.log; empty tmp/cache, sockets, screenshots, storage |
| `rusp middleware`, `initializers`, `time:zones [CC]`, `boot` | the app's `Rusp.use` lines; configuration files in load order; zone names; build and boot without serving |
| `rusp generate task NAME [action...]` | `lib/tasks/NAME.rake` (the folder too), a namespace with one task per action |
| `rusp runner [-e ENV] 'puts Note.count'` / `rusp runner script.rb args` / `rusp runner -` | runs the script (or standard input) once with the app's code loaded, on Fluxpinel |
| `rusp tasks` (`-T`), `rusp task NAME` (or `rusp NAME`) | the tasks of `lib/tasks/*.rake`: list them, run one with the app, as `rusp runner` does ([migrating.md](migrating.md#tasks-libtasksrake)) |
| `rusp credentials:edit [-e ENV]`, `credentials:show`, `credentials:fetch PATH`, `credentials:keys`, `credentials:diff --enroll` | encrypted secrets, below (per environment with `-e`) |
| `rusp down [--retry N] [--secret S] [--message M] [--allow /prefix]`, `rusp up` | maintenance mode, see [deploy.md](deploy.md#maintenance-mode) |
| `rusp features`, `features:enable NAME [SCOPE]`, `features:disable`, `features:percentage NAME N`, `features:forget` | feature flags, see [app-services.md](app-services.md#feature-flags) |
| `rusp config [ENV]` | the environment's settings and where each value came from (`bin/<app> config` in production); see [Environments](#environments-and-configuration) |
| `rusp gems:check [--verbose] [--fast]` | resolves the Gemfile (vendor/gems, Rusp's gems/, the local RubyGems install), scans each gem and asks Spinel (a cached probe compile per gem; `--fast` skips it); exit 1 when one is refused or missing ([Gems](#gems)) |
| `rusp build [--verbose]` | the release build, `bin/<app>`: each phase of the compile on a line with its time (analyzing the app, generating C, compiling C, linking), then the binary, its size and the total time. What Spinel and the C compiler print goes to `log/build.log` (`--verbose`: to the terminal too); Spinel's warnings about the app's own files are listed after the build, and a construct Spinel refuses is shown at its line with a caret and the fix |
| `rusp build --report` | the release build, then the code size Rusp, the app and each gem add ([Gems](#gems)) |
| `rusp upgrade [VERSION] [--dry-run]` (`rusp update`) | move the app to another Rusp version with its Spinel and command; back again is a rollback ([rusp upgrade](#rusp-upgrade)) |
| `rusp check [--fix] [--json]` | the toolchain and, in an app, does it build? Every problem with its fix, no binary; `--fix` sets up Spinel, Fluxpinel, SQLite and `rusp.lock` ([rusp check](#rusp-check)) |
| `rusp spinel:install [REV]`, `rusp spinel:update [REV]` | build the locked Spinel; move the lock ([Pinning Spinel](#pinning-spinel)) |
| `rusp doctor` | the same as `rusp check` (with `--fix`, `--json`) |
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

`rusp generate migration` (and `model`, `scaffold`) write Rails' class
form, and `db:rollback` runs `change` backwards as Active Record does:
`create_table` -> `DROP TABLE`, `add_column` -> `DROP COLUMN`,
`add_index` -> `DROP INDEX`, `remove_column` with its type -> `ADD
COLUMN`, in reverse order. For anything else (`execute`, `drop_table`
without its block) write `def up` and `def down`, or `up { }` / `down
{ }` blocks inside `change`; without them a rollback stops with an error:

```ruby
class RemoveBodyFromNotes < ActiveRecord::Migration[8.1]
  def change
    remove_column :notes, :body, :text
  end
end
```

Rusp's block form, `Rusp.migration 20261222160000, "remove body from
notes" do ... end`, runs the same way, so existing apps' migrations keep
working.

### Seeds

`db/seeds.rb` is compiled into the binary as the body of a method (so it
cannot define classes) and runs with `db:seed` and after `db:reset`.

### Development commands: Fluxpinel, nothing compiled

Only `rusp build` (and `rusp export`, which builds) compile the app. The
development commands -- `rusp server`, `console`, `test`, `runner`,
`routes`, `config`, `boot`, the generators, `rusp task NAME` and every
`db:` task, `db:create` included -- write the app's
Ruby as `rusp build --sources` does (preprocessed models, views, routes,
the generated dispatch: about a second) and run it on Spinel's
interpreter, Fluxpinel, which `rusp check --fix` installs with Spinel.
Rusp's native code (the vendored SQLite, built once as a shared library,
the crypto, the escapers) runs as its C, compiled once into Fluxpinel's
cache by `rusp check --fix` (`FLUXPINEL_CACHE`; by default one directory
per Fluxpinel binary and Rusp version under the Rusp cache, so another
interpreter never loads objects built for a different one); a command
that finds it missing says to run `rusp check --fix`. So a command starts in seconds, as in Rails:

| on a fresh `rusp new` app with a scaffold | compiled (before) | Fluxpinel |
|---|---|---|
| `rusp db:migrate` | 36 min (the whole app compiled, 8.7 MB) | 0.3 s (0.6 s after an edit) |
| `rusp db:rollback` | the same compile | 0.3 s |
| `rusp routes` | 93 min (the same compile) | 0.6 s |
| `rusp runner 'puts Post.count'` | 76 min (a program of its own) | 1.3 s |
| `rusp console` (to the first result) | (always Fluxpinel) | 1.9 s |
| `rusp test` (10 tests) | 34 min (a program of its own) | 1.7 s |

The first command after installing Rusp also compiles the framework's C
fragments into Fluxpinel's cache, once: 18 s for `db:migrate` there, and
21 s more for the first `runner` or `test` (the mailer's and the job
queue's C). (Both columns measured while the machine ran other builds.)

The db: tasks run `tmp/rusp/db_main.rb`: the models, their migrations
(Rusp's own included, such as the admin's audit table), the seeds and
what they reach (the mailers, the job queue), without the web side
(controllers, routes, the dispatch), the tools' screens, the import map
or the development loop. It is written again only when something it is
written from changed (the app's files, the settings, Rusp itself:
`tmp/rusp/db_main.stamp` holds a digest of them), so a db: task after
another starts the interpreter at once; and the app's assets are read
from their files on the interpreter rather than embedded as C, so editing
a stylesheet gives Fluxpinel nothing to compile again (that recompile
was 4-5 s of every db: task, and of the next `rusp server` start, after
an asset changed).

`rusp server` runs one web worker in development (`RUSP_WORKERS` sets
another count), forked from the master that loaded the program, and
starts the job runner at the first enqueue unless the app has jobs or a
schedule of its own. The worker stops after `RUSP_WORKER0_IDLE_S` (5 s)
without a connection (an open page's live-reload socket is one), and the
next request forks it again. On a fresh `rusp new` app with a scaffold the master
holds about 48 MB (the parsed program: Rusp's framework is most of it)
and the worker 10-30 MB of its own (what it has run and allocated), next
to the `rusp server` command itself (about 25 MB of Ruby): about 74 MB
quiet and 105 MB right after a burst of requests, against about 100 MB
and 105 MB for Rails 8.1's `bin/rails server` on the same app (macOS
footprint, shared pages counted once). The dashboard shows each process's private memory beside its RSS
([docs/telemetry-and-dashboard.md](telemetry-and-dashboard.md#the-dashboard)).

Spinel only writes warnings about the app's own files (app/, config/,
db/, lib/, test/); those about Rusp's lib/, the code `rusp build`
generates, the gems and Spinel's packages are shown with `--verbose`.

Without Fluxpinel these commands stop and say how to install it (`rusp
check --fix`); they never compile the app instead. `rusp build --dev`
still writes a development binary on request (`tmp/rusp/<app>-dev`, with
Spinel's `--incremental`: unchanged C units come from a cache kept per
Spinel binary under the Rusp cache, or `SPINEL_CACHE_DIR`;
`RUSP_INCREMENTAL=0` turns that off). The gem probes' cached verdicts are
keyed by the Spinel binary too: another Spinel probes and builds again.

### The preloader: warm commands in a millisecond

The first development command run in an app from a terminal (a
generator, `routes`, a db: task, `server`, `runner`...) starts the app's
preloader once it is done: a background process holding the `rusp`
command's Ruby already loaded (`tmp/rusp_preload/`, the user's alone).
From then on `rusp` in that app -- `exe/rusp`'s first lines are sh --
hands the command to it through a small C client compiled once per Rusp
version into the cache (`tmp/rusp_preload/client`): the command line, the
folder, the environment and the terminal itself (its standard input,
output and error). No Ruby starts. The preloader runs the command in a
fork it made ahead of time, exactly as the launcher would; Ctrl-C reaches
the command, and its exit status is the client's.

Some commands need no fork at all. The client hashes every file the app
is made of (path, size, modification time: a fraction of a millisecond)
and sends the stamp along, with one of the app's SQLite databases. The
preloader keeps `rusp routes`' table and what `rusp db:migrate` says when
nothing is pending, and answers them again for the same app, databases
and settings: worked out in the background after each command, or kept
from the command itself (a db:migrate that applied migrations writes what
the next one will say). Any change to the app, its databases or the
settings, and the command runs again.

`rusp server` starts on an app loaded ahead of time. After a server has
run in the app, the preloader writes its sources (as `rusp server` does)
and starts the app on Fluxpinel waiting just before it opens its socket,
its database already set up when that applies no migration
(`Rusp.hold`). The next `rusp server` gives it the port and host and
copies its output: the first page is served a few milliseconds after the
command. The waiting app is let go as soon as the app's files, its
databases or the settings differ from those it loaded (checked on the
command and every two seconds), and another one is made; a change while
the server runs reloads it as it always did. A plain `rusp server` while
that server runs says where the app is served instead of starting a second
one on the next port (`rusp server -p PORT` starts another).

Rusp's own files are in the stamp too (`tmp/rusp_preload/watch`: the
launcher, the app's `rusp.lock` and Fluxpinel; in a clone every file of
`cli/`, `lib/` and `gems/`, as an installed gem's never change): after an
upgrade or an edit to Rusp, the command runs through the launcher and
that preloader stops. It stops after `RUSP_PRELOAD_IDLE` seconds without a command (30
minutes), with `rusp stop`, or when `tmp/rusp_preload/sock` is removed.
`RUSP_PRELOAD=0` runs every command without it; with `CI` set it is off
unless `RUSP_PRELOAD=1`, which also starts it without a terminal.
RubyGems' `rusp` wrapper is Ruby, so through it a warm command still
starts Ruby (about 40 ms) before the client; `exe/rusp` of a clone, the
app's `bin/rusp` and the client itself do not. Windows runs every command
without it.

### The development loop in the browser

`rusp server` watches app/, config/, db/, lib/, public/ and
vendor/javascript/ (files of any kind, folders added after it started
too); a saved change writes the sources again and reloads the app
(above). It starts on the sources the previous `rusp server` wrote when
nothing they come from changed (tmp/rusp/dev_sources.stamp: the app's files,
Rusp's, the settings; any other build removes it), and writes them in a
fork of itself otherwise. It says `ready in` once the app answers HTTP.
Around that:

* **Checks at boot and on every change.** The language server's checks
  (rusp_lsp: undefined methods and constants, a method called with no
  receiver that the class doesn't have, wrong arity, unknown columns,
  missing views, routes to missing actions, deprecated APIs, a credential
  the credentials don't have) run over every file the app needs: its Ruby
  (app/, lib/, config/**/*.rb, the migrations, db/seeds.rb, test/) and
  templates (jbuilder too); its YAML under config/ (what would not load, a
  misspelt database.yml setting); its scripts and stylesheets (a bracket,
  string or comment left open; an image or font a stylesheet loads that is
  not there); the import map's pins; and the images and Stimulus
  controllers its templates use. Only files like the Gemfile, README,
  Dockerfile and .gitignore are left out. They run once the app serves and
  after each save (a save under test/ is checked and reloads nothing), in
  the background, as `rusp lsp` does in the editor and `rusp lint` does
  (one checker); their errors and warnings are printed at once:

  ```
         error  app/controllers/blogs_controller.rb:12  undefined method 'ne' for class Blog (a model); did you mean 'new'?
          warn  app/controllers/blogs_controller.rb:20  BlogsController#report has no view: app/views/blogs/report.html.erb doesn't exist, ...
         check  1 error, 1 warning, found before any request reaches them (every request gets the error page until it is fixed)
  ```

  While they hold an error, the app runs no action, as a compile error
  stops an app elsewhere: every request gets a 500 with the errors (each
  one's file and line, its message and suggestion, the code around it;
  text for a request that is not for a page), and the log says
  `blocked  GET /posts: 1 check error, see above` instead of the
  request's lines. Stylesheets, images, scripts and the live-reload
  client still load, and saving the fix takes the page away. Warnings
  block nothing.

  They use the server's binary when `rusp lsp` has installed it for this
  version (about 0.1 s on a scaffolded app), else its sources on Ruby
  (about a second). `RUSP_DEV_CHECK=0` turns them off.
* **The error page.** In development, an HTML request that raises gets
  the error page: the exception and its message, the app's file and line
  with the code around it, the suggestion the checks made for that line,
  and the backtrace with the app's frames marked (other clients, and JSON
  or `curl` requests, get what they got before: the text, or production's
  page). While the sources don't build (an unclosed `<%`, a bad route) or
  the new code doesn't boot on a reload, the previous version keeps
  serving and every page request gets that error instead, until a save
  fixes it. A broken file never stops `rusp server`.
* **Live reload, pushed.** Every HTML page gets a small script
  (`/rusp/dev/live.js`, with the response's CSP nonce when the policy uses
  one). It opens one WebSocket (`/rusp/dev/socket`, the cable protocol)
  and then waits: `rusp server` tells the app when something happened (a
  file saved, a reload started or done, an error that appeared or went
  away, what the checks found), and the app pushes that to every open
  page, once per save. Nothing else travels: an idle page sends no
  request, and its socket carries one heartbeat every 30 s (every 3 s
  when the app also has Turbo's or Action Cable's own consumer, which
  calls a socket stale after 6 s; `RUSP_CABLE_PING_MS` sets it). A hidden
  tab closes its socket and catches up when it shows again. When the
  server restarts, the page connects again (25 ms, 100 ms, 400 ms... up to
  5 s apart) and, if the app runs a new program with no edit behind it,
  reloads once; a small badge says when the server is away. On a page
  with live views (Rusp::Live) the client rides the live views' socket
  instead of opening its own. Where no WebSocket gets through (a proxy),
  it waits on `/rusp/dev/live?since=<sig>`, which the server holds until
  the status changes or 30 s went by: never a request on a timer. What a
  change does to the page:

  | change | the page |
  |---|---|
  | a stylesheet (app/assets) | each stylesheet loaded again beside the old one, which is switched off once the new one applies: no reload, nothing lost |
  | a template, partial or layout; a method body; any other Ruby (after the reload) | Turbo 8's page refresh with morphing (`Turbo.session.refresh`, as hotwire-spark refreshes a Rails page): the scroll position, the focus, an open `<details>`, and the text typed in fields (or a box ticked) the user changed are kept; a full reload on a page without Turbo, or when the page's tracked assets changed |
  | an image, font, icon or any other file under app/assets or public/, edited or new | fetched again by every element that points at it (`<img>` and `srcset`, `<source>`, `poster`, icon links, SVG `<image>` and `<use>`, inline `url()`), cache-busted, and the stylesheets loaded again for their `url()`s and `@font-face`: no reload, no restart. A deleted or renamed file rebuilds the assets (the whole reload) |
  | a Stimulus controller (app/javascript/controllers) | its module imported again and registered again under its identifier (`window.Stimulus`, which a new app sets); a full reload for any other script, and after a reload that changed a script, the import map (config/importmap.rb) or vendor/javascript |
  | a live view's template or method (app/live) | the view renders again on the server with its state and sends only what changed over its socket (statics included): no request for the page, the count it holds and a value typed and not sent survive. A view that no longer renders loads its page again |
  | an error (the sources don't build, the new code doesn't boot, the checks found one) | the error page at once; the next good build (or clean check) takes it away, without a reload by hand |

  The files served from disk keep their plain URLs in the pages under
  `rusp server` (`/assets/application.css`, `/assets/logo.png`), so their
  edits change nothing Turbo tracks; a fingerprinted URL serves the file
  as it is too. What the checks found shows in a
  panel at the bottom of the page (×  hides it). None of this writes a
  request log line. `RUSP_LIVE_RELOAD=0` turns it off. Only `rusp
  server`'s sources load it (lib/rusp/server/dev_loop.rb and
  dev_reload.rb): a compiled build, release or `--dev`, has none of it.
* **No restart for method edits.** An edit inside the methods of a
  controller, helper, model, job, mailer or live view (the file's other
  lines unchanged, no method removed: the usual fix, like `Blog.ne` to
  `Blog.new`) is checked with `ruby -c` and written to
  tmp/rusp/dev_patch.rb, each method in its class; each worker loads it
  before its next request (a worker forked later too) and before its live
  views render again, and the page refreshes. Anything else in a Ruby file
  (a new callback, an association, a new file, config/, the routes)
  reloads the whole app, and that reload starts from the files as they
  are.
* **No restart for templates, stylesheets and scripts.** A template edit
  writes tmp/rusp/views.rb (and tmp/rusp/live.rb, the live views' templates)
  alone, in a fork of `rusp server` (`rusp build --views`, about 50 ms),
  and the running workers load them before their next request. A
  stylesheet under app/assets and a script under app/javascript or
  vendor/javascript are served from the disk in development, so their
  edits rebuild nothing. Measured from the save to the change on screen,
  in a headless Chromium on a scaffolded app, on a busy machine
  (test/browser/live_push.mjs): a stylesheet 0.15-0.2 s, a Stimulus
  controller 0.15-0.2 s, a template 0.4-0.55 s (the page's 3 KB fetched
  again), a method edit 0.4-0.6 s, a live view's template 0.25-0.3 s (519
  bytes over its socket, no request), any other Ruby change 1.7-3.5 s
  (writing the sources about 1 s, the new code's boot check, the new
  workers, the page). Before the push, the same page asked
  `/rusp/dev/live` 385 times a minute (173 KB) while idle, and a template
  edit took 0.63 s with the typed text, the focus and an open `<details>`
  lost. `RUSP_HOT_VIEWS=0` reloads the whole app for
  every change (templates, stylesheets, scripts and methods too).

The state is in tmp/rusp_dev/ (`build.txt`, `boot.txt`, `check.txt`,
`change.txt`, `changed.txt`), written by `rusp server` and by the reload's
boot check; `rusp server` posts `/rusp/dev/notify` to the app when it
changes.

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
Fluxpinel on them with IRB (`fluxpinel -r tmp/rusp/console.rb --irb`).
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

## `rusp check`

`rusp check` answers "is everything here, and does this app build?"
without writing a binary, and lists every problem with its fix instead of
stopping at the first. It takes seconds: Spinel's analysis of the whole
program, which `rusp build` runs anyway and which can take most of an
hour on a big app, runs only with `rusp check --deep`. `rusp check --fix`
first sets up everything it can.
The whole setup of a machine is:

```sh
gem install rusp --pre   # (a prerelease while Rusp is an alpha)
rusp check --fix
rusp build        # in an app
```

Each step shows what it is doing while it runs: on a terminal a spinner
with the step and its elapsed time ("Checking the build steps (routes,
controllers, migrations, environments, views)  3.2s"), replaced by its
result line; a download shows its progress bar. Piped or `--json`, only the
results are printed.

**`rusp check --fix`**, the only command that downloads or builds the
toolchain, does, idempotently, and says what it did:

* installs Spinel at the pinned revision (the app's `rusp.lock`; outside
  an app, `SPINEL_VERSION`) into `~/.cache/rusp/spinel/<rev>/` with
  Fluxpinel, so `rusp server` reloads instantly: the release's prebuilt
  one, or cloned and built with `make deps && make` and `make fluxpinel`.
  Rusp finds it there afterwards; nothing needs `SPINEL` (an explicit
  `SPINEL` still wins, and is checked);
* installs SQLite (or, for an app on PostgreSQL or MySQL, its adapter gem
  and Rusp's SQLite stand-in) and the language server;
* writes `rusp.lock`, or brings its gem lines in line with the Gemfile;
* compiles Rusp's C for Fluxpinel (once per Rusp and Spinel version), so
  `rusp server`, `console` and the `db:` tasks compile nothing;
* then runs every check below.

It never runs sudo or installs system packages: without a C compiler it
prints the command (`xcode-select --install` on macOS, `sudo apt install
build-essential` or `sudo dnf install gcc make` on Linux) and stops. It
never edits app code, and a gem Spinel cannot compile is reported with
its alternative, never removed. Run it again whenever you like; a second
run only reports. (`rusp spinel:install` and `rusp spinel:update` are the
underlying commands, [Pinning Spinel](#pinning-spinel).) With the gem, it
works on a machine with no Spinel at all: the launcher builds Spinel
first, then compiles the `rusp` command with it.

```
$ rusp check --deep
rusp check  shop
  ✓ spinel     76523c459 (/home/me/.cache/rusp/spinel/76523c45.../spinel), the revision of rusp.lock
  ✓ fluxpinel  /home/me/.cache/rusp/spinel/76523c45.../bin/fluxpinel
  ✓ cc         Apple clang version 21.0.0
  ✓ sqlite     /home/me/.cache/rusp/0.1.0/sqlite
  ✓ lock       rusp.lock pins Spinel 76523c459a8b and matches the Gemfile
  ✗ gems       2 problems
  ✓ config     database.yml, storage.yml, cable.yml, cache.yml, queue.yml
  ✗ code       1 problem

Problems
  ✗ gems       vendor/gems/fastparse-1.2.0: fastparse 1.2.0 is a C extension: it has an ext/ directory (C sources); Spinel compiles Ruby, not C extensions
    fix: remove it from the Gemfile (Rusp compiles only gems Spinel can compile into the binary)
  ✗ gems       vendor/gems/plugger-0.2.0/lib/plugger.rb:3: plugger 0.2.0: eval of a String (an AOT binary has no parser at run time)
    fix: remove it from the Gemfile (Rusp compiles only gems Spinel can compile into the binary)
  ✗ code       app/models/greeter.rb:3: Module#define_method (with a non-literal name is not supported; use a literal Symbol or String (see docs/limitations.md))
    fix: write the method out, or name it with a literal: Spinel compiles the methods it can see ahead of time

✗ 3 problems: `rusp build` stops on them. (--json for tools)
```

Outside an app, `rusp check` checks the toolchain only. In an app it also
lists, for information, the port, the credentials key, the tests, the admin
panel's resources and access rule, telemetry and the dashboard. `rusp
doctor` is the same command.

The checks, in this order; each runs even when an earlier one failed:

1. **spinel**: Spinel runs and is the revision `rusp.lock` pins
   ([Pinning Spinel](#pinning-spinel)), or outside an app the one of
   `SPINEL_VERSION`. Without a usable Spinel, the gems are only scanned
   and the code step is skipped.
2. **fluxpinel**, **cc**, **sqlite**: Spinel's interpreter is built (rusp
   server's reloads, rusp console), a C compiler runs, the vendored SQLite
   is compiled (the static archive and the shared library).
3. **lock** (in an app): `rusp.lock` exists, and when there is no
   Gemfile.lock it pins every gem the Gemfile resolves to and none it no
   longer needs.
4. **gems**: every Gemfile gem (all groups) is resolved, pure Ruby, and
   compiled by Spinel: the source scan of `rusp gems:check`, and with
   `--deep` its cached probe ([Gems](#gems)). A C extension is an error naming the gem
   and the reason; a refusal names the gem, its file and line and the
   construct, with Rusp's built-in alternative when there is one.
5. **config**: `config/database.yml`, `storage.yml`, `cable.yml`,
   `cache.yml` and `queue.yml`: YAML syntax, unknown keys (with the
   closest known one: `adaptor` -> did you mean `adapter`?), adapters and
   storage services Rusp does not have; the credentials: a key to decrypt
   them, that it decrypts them, that the result is YAML.
6. **code**: the build's own steps as `rusp build` runs them (views,
   assets, locales, models and migrations, `config/environments`, routes
   and the controller and action table, credentials), then, with `--deep`,
   Spinel's front end over the whole program: `spinel -c` writes the C and stops before
   the C compiler and the linker (Spinel has no analysis-only mode; its
   `--emit-types` also generates the code). Each refusal is
   `file:line: construct (why)`, in the app's own file (a model's line
   refers to its `tmp/rusp/` copy when the build rewrote it). A refused gem
   is left out of this step, so the app's own code is still checked.

Warnings do not fail the check: a public method of an app class (not a
model) named like a query-result method (`sort`, `values`, `group`,
`count`...), which Spinel's dispatch for those calls on query results
would reach, as the framework rules forbid in `lib/`; and gem constructs
Spinel may not follow.

`rusp check` exits 0 when there is no problem and 1 otherwise. `rusp check
--json` prints one JSON document instead: `ok`, `fixed` (what `--fix`
did), `spinel` (`locked`, `active`, `path`), `steps`, and `problems` and
`warnings`, each with
`category`, `file`, `line`, `gem`, `message` and `fix`. When `rusp build`
fails in Spinel, it prints the same `file:line: construct (why)` lines and
fixes after Spinel's output.

**In CI.** The lock makes the build reproducible; check first, then test:

```sh
gem install rusp --pre   # (a prerelease while Rusp is an alpha)
rusp check --fix         # Spinel at rusp.lock's revision (cache ~/.cache/rusp/spinel: keep it between runs), SQLite; then every check, exit 1 on any problem
rusp test
rusp build               # bin/<app>
```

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

In an app (config/routes.rb or a one-file app.rb) it also runs the
language server's checks (rusp_lsp's index and checks, plain Ruby the
linter loads from the gem beside it), named by their code:
`rusp/undefined-method` (`Blog.ne`: *did you mean 'new'?*),
`rusp/undefined-constant`, `rusp/wrong-arity`, `rusp/unknown-column`,
`rusp/unknown-route-helper`, `rusp/missing-template` and the others of
[Editor support](#diagnostics), with their severity; `# rusp:disable
CODE` works for them too.

It reads app/, config/, lib/ (Ruby and `.rake`), db/migrate, test/ and
the views; for commands, bin/, README.md, docs/ and
`.github/workflows`. `rusp lint PATH...` reads only those files or
folders; `--format` first writes them in the omakase style (the editor's
Format Document, [Editor support](#completion-definition-hover-symbols)). The exit status is 1 when there is an error (warnings alone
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
  the quick fix *Create partial app/views/posts/_sidebar.html.erb*, which
  creates it and opens it.
* **An instance variable the action never sets.** `<% @postz.each do |post| %>`
  gets a yellow underline: *@postz is never set by PostsController#index
  (nor its callbacks or the methods they call): it is nil here*, and *Change
  to @posts*.
* **A misspelled method.** In a controller you type `@post = Post.ne`.
  `ne` is underlined in red at once: *undefined method 'ne' for class Post
  (a model); did you mean 'new'?*, and the light bulb offers *Change to
  new*. The same for `@post.titel` after `@post = Post.find(params[:id])`
  (in the controller or its views), `Pots.count` (*uninitialized constant
  Pots; did you mean Post?*) and `Post.recent(1, 2)` against `def
  self.recent(limit = 5)` (*wrong number of arguments ... (given 2,
  expected 0..1)*): what Ruby raises only when a request reaches the line.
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

The severity says what will happen: an **error** (red) fails when a
request reaches the line or when the app is built (an undefined method or
constant, the wrong number of arguments, an unknown column, a removed API
Rusp doesn't have); a **warning** (yellow) is a missing page (a view, a
partial, a layout, a route's action or controller, a route helper), a
deprecated API that still works, a likely mistake, or something Rusp does
another way; a **hint** is faded unused code. Deprecations carry
DiagnosticTag.Deprecated (editors strike them through) and unused code
DiagnosticTag.Unnecessary.

| Code | Severity | What |
|---|---|---|
| `rusp/missing-template` | warning | `render :edit` / `render "posts/show"` in a controller naming a template app/views doesn't have (fix: create it) |
| `rusp/missing-partial` | warning | `render "form"`, `render partial: "shared/nav"`, `render layout: "boxed"` in a template, helper or controller naming a partial that doesn't exist (fix: create it) |
| `rusp/missing-layout` | warning | `layout "admin"` or `render layout: "admin"` in a controller with no app/views/layouts/admin.html.erb (fix: the closest layout, or create it) |
| `rusp/unknown-route-helper` | warning | a `*_path` / `*_url` call that config/routes.rb doesn't define and no method of the app or Rusp is named (fix: the closest route helper) |
| `rusp/missing-view` | warning | a routed action with no template of its name (any format, in its controller's folder or an ancestor's) that doesn't render, redirect or head, itself, through the methods it calls or a callback; or whose `respond_to` has a bare `format.html` / `format.turbo_stream` without that format's template (fix: create the view, as `rusp generate controller` writes it; one per missing format) |
| `rusp/unrouted-action` | warning | a public controller method no route reaches (make it private if it isn't an action) (fixes: *Add route*, the action added to the `only:` of the controller's `resources` when it is one of the seven, else the `get` line `rusp generate controller` writes; *Make it private*, the method moved below `private`) |
| `rusp/missing-action`, `rusp/missing-controller` | warning | a route (on its line in config/routes.rb) going to an action the controller doesn't define (and has no template for), or to a controller that doesn't exist; a `resources` line lists every missing action and suggests `only:` / `except:` (fixes: add the actions above the controller's `private`; create the controller with every action routed to it) |
| `rusp/unknown-action` | warning | `only:` / `except:` of a `before_action` naming an action the controller doesn't have |
| `rusp/unknown-column` | error | `where(col:)`, `find_by`, `create`, `new`, `order(:col)`, `pluck`, `group`, ... on a model (from the model constant, or bare in the model's own file) and `validates :col` naming a column the schema (db/schema.rb, else the migrations) doesn't have, nor an attribute, association or method of the model (fix: the closest column) |
| `rusp/missing-model` | error | `has_many` / `has_one` / `belongs_to` / `has_and_belongs_to_many` whose model (inferred, or `class_name:`) doesn't exist (polymorphic ones aren't checked) |
| `rusp/missing-method` | error | `before_action` / `after_action` / `around_action` / `skip_*`, `rescue_from ... with:`, and model callbacks (`before_save :x`, `validate :x`, ...) naming a method that isn't defined |
| `rusp/missing-translation` | warning | `t("key")` / `t(".key")` (lazy keys resolved like the build: `posts.index.key`) with a key no config/locales file has (only when the app has locale files; a call with `default:` isn't checked) (fix: the closest key) |
| `rusp/unset-ivar` | warning | in a view, an instance variable that no action rendering it sets: the action named like the view, and actions that `render` it, with their `before_action`s and the methods they call (partials and layouts aren't checked) |
| `rusp/unknown-helper` | error | in a template, a call (`name(...)` or `name arg`) that no helper, controller method, route, Rusp helper or local variable is named |
| `rusp/undefined-method` | error | `Model.name` / `Klass.name` naming no class method of an app class (its own and inherited `def self.`, scopes, enums and what the build generates for them, the Active Record class API Rusp provides, its mixins'); `record.name` on a variable a method assigned one record (`@post = Post.find(...)`, `new`, `find_by`, `first`, `create`...; an instance variable every action assigns the same way counts in the controller's views too) naming no column, attribute, association, method or derived name (`title_changed?`, `build_author`) of the model nor Rusp's record API (fix: the closest name) |
| `rusp/undefined-constant` | error | a constant nothing defines (the app's classes and constants, Rusp's, Ruby's) that is a likely typo of one that exists (fix: that one); a constant close to nothing known may be a gem's, and isn't reported |
| `rusp/wrong-arity` | error | a call to a method the app defines (`Klass.name(...)`, `record.name(...)`, or a call with parentheses inside the class) with fewer or more arguments than its `def` takes |
| `rusp/deprecated` | error / warning | an API Rails removed: an error, struck through, when Rusp doesn't have it either (`before_filter`, `update_attributes`, `render text:`, `Model.scoped`, `attr_accessible`, `find_all_by_*`, `Rails.application.secrets`), a warning, struck through, when it still works (`enum status: {...}`, `redirect_to :back`, `to_s(:db)`); the fix writes the replacement |
| `rusp/different` | warning | what Rusp leaves out or does another way (`Rails.application.reloader` / `executor`, `ActiveSupport::Inflector.inflections`, `config.middleware`) |
| `rusp/unused-method` | hint | a private method nothing in its class, its subclasses or their callbacks names: faded (DiagnosticTag.Unnecessary) |
| `spinel` | error / warning | Spinel's whole-program analysis, on save: undefined methods and constants, type errors, constructs it refuses, syntax errors, at the name in the file and line they come from (templates too) |
| `spinel/widened` | hint | a parameter or return Spinel widened to untyped (the boxed, slower path): shown faintly, not as a mistake |
| `rusp/build` | error | what `rusp build` itself stops on (an unclosed `<%`, a bad route) |
| `rusp check/...` | error / warning | from `rusp check --json`, when this rusp has it: gems Spinel can't compile (on their Gemfile line), config files |
| lint rules | as the rule | from `rusp lint --json` on the saved file, when the app's Gemfile has the `rusp_linter` gem: every rule of `rusp lint` (listed with the gem), not repeated here |

**Quick fixes** (the light bulb, Cmd+. / Ctrl+.) come with the
diagnostics above that name one: a misspelling is replaced (*Change to
title*, *Replace with Comment*), what is missing is created with what
`rusp generate` writes (cli/stubs.rb, shared by both) or added where it
goes. A fix that creates a file is a workspace edit that creates it, and
the file opens (`window/showDocument`) when the editor supports it; an
editor whose workspace edits can't create files gets a command instead
(`workspace/executeCommand`), and the server writes the file.

`rusp lsp --check DIR` prints every file's diagnostics (the same checks, no
editor needed) and exits 1 when there is an error (`--errors`: the errors
only, as `rusp server` prints them); the example apps give none.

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
* **References and rename**: a method, a constant, a column (`.title`,
  `:title`, `title:` across models, controllers and views), an instance
  variable across a controller and its views, a local variable within its
  method; rename edits every one of them (`prepareRename` says what will
  be renamed), and renaming a column one table has also creates the
  migration (`rename_column :posts, :title, :headline`). Type definition jumps from a variable holding a record
  (`@post = Post.find(...)`) to its model; implementation is definition.
* **Workspace symbols**: classes, modules, methods and route helpers of
  the whole app, matched as you type (`pc` finds PostsController).
* **Signature help** inside a call to a method the app or Rusp defines:
  its parameters, the current one highlighted.
* **Folding and selection ranges**: classes, methods, `do ... end` and
  `if` blocks, comment runs, `<% ... do %> ... <% end %>` in views;
  selection grows word, line, method, class.
* **Document links**: `render "form"`, `partial:` and `layout "x"` open
  their template; `to: "posts#show"` in the routes opens the controller.
* **Code lenses**: above each action, the routes that reach it (`GET
  /posts/:id`); above each test, *Run test* (`rusp test FILE:LINE` in a
  terminal, in VS Code).
* **Inlay hints**: Spinel's inferred type after each assigned variable,
  once the analysis of a save is in (`count: Integer`).
* **Semantic tokens**: constants, method definitions and instance
  variables, for themes that colour them.
* **Call hierarchy**: who calls a method of the app, and what it calls.
* **Formatting** in the omakase style (rubocop-rails-omakase's
  defaults): `"double quotes"` for a plain `'string'`, `[ :a, :b ]` and
  `{ a: 1 }` / `{ |x| x }` with spaces inside, no trailing spaces, tabs
  in the indentation as two spaces, one blank line at most, one final
  newline; nothing that changes the program. `rusp lint --format` writes
  the app's files the same way.
* **The protocol**: incremental sync (`change: 2`), `$/cancelRequest`
  (requests are answered at once, in order), the background analysis as
  `window/workDoneProgress`, `workspace/didChangeConfiguration`
  (`{"rusp": {"spinelAnalysis": false}}`) and
  `workspace/didChangeWorkspaceFolders` (an added folder with an app
  becomes the app when none is open). One app per server: a multi-root
  workspace with several apps uses the app of the file opened last.

### How it works

* **Written in Ruby, compiled by Spinel.** The server is a Spinel program
  (gems/rusp_lsp/lsp.rb), compiled when Rusp is released, for each
  platform (rusp-lsp in the release's assets, beside Spinel). `rusp check
  --fix` downloads it, checks it against the sha256 the gem's
  toolchain.json lists and keeps it in the per-user cache, so an editor's
  first start doesn't wait for it; `rusp lsp` itself downloads nothing (a
  missing server: one line on stderr, run `rusp check --fix`). It is never
  compiled on a user's machine: only a clone of Rusp, whose toolchain.json
  lists no assets, compiles it from its sources (about 25 s of CPU, again
  when they change). The binary starts in milliseconds and checks a file
  in a few milliseconds. What it reads of Rusp's own sources at startup
  is kept in the cache too (rusp-api.txt, read again when they change),
  and `rusp lsp` remembers the server it ran, so the next start runs it
  before the rest of the rusp command loads. Spinel suits it: the index is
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
* **Every keystroke**: the edited file's part of the index is read again
  (that file only), and its checks run against the index at once
  (`textDocument/didChange`; the edits already waiting when the server
  reads are checked once, at the end of the burst). The diagnostics carry
  the document's version, and their columns count UTF-16 units as editors
  do. Other files' diagnostics are checked again only when the edit can
  change them: when what the index takes from the file changed (a class,
  a method, a `has_many`, a constant, a route, a column, a locale key)
  every file is, and an edit inside a controller's method its templates
  and the routes are. They wait in a queue until the typing pauses
  (200 ms), then are checked one file at a time while no message waits,
  each published when it is done, so a keystroke never waits for more
  than one file's checks. On examples/campfire (15 models, 34
  controllers, 98 routes, 41 templates, 123 files) a keystroke's
  diagnostics arrive in about 5 ms (the slowest file takes under 10 ms of
  CPU, `rusp lsp --check examples/campfire --time`), a completion answers
  in about 1 ms, and the first file opened gets its diagnostics about
  0.2 s after the server starts; test/lsp_feature_test.rb asserts under
  100 ms at the 95th percentile for keystrokes and completions, and under
  a second for the first diagnostics.
* **On save, in the background**: Spinel's analysis of the whole program,
  as `rusp build` would compile it. The server copies the app into
  tmp/rusp/lsp/<app>/ (rsync; tmp/, log/, storage/ and node_modules
  left out), runs `rusp build --sources` there and then
  `spinel tmp/rusp/main.rb --emit-types` (the analysis and its diagnostics,
  no C compiler, no binary), and maps what Spinel reports back to the app's
  files (the build's copies of models and controllers keep their lines;
  an error in a compiled template is placed at the name it quotes in the
  template). It never touches the tmp/rusp/ a running `rusp server` uses. The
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
npm install                      # vscode-languageclient and vsce, into ./node_modules
npm run package                  # -> rusp.vsix
code --install-extension rusp.vsix
```

The extension runs the app's own `bin/rusp lsp` (every Rusp app has
one), so it starts even when VS Code was opened from the Dock or Finder
and doesn't see the PATH a shell profile sets. A start that takes more
than a moment (the first one installs the server) shows a progress
notification; when the server can't start, VS Code says why and the
Output panel ("Rusp") has the details. The folder must be trusted (in
Restricted Mode VS Code says why the extension is off: it runs the app's
bin/rusp).
Without an LSP client for Rusp (this extension, or the setups below) the
editor shows no Rusp diagnostics at all: `rusp lint` and `rusp server`
report the same checks in the terminal.

Settings: `rusp.path` (the rusp command; default `rusp`: the app's
bin/rusp, else `rusp` on PATH; e.g. `/path/to/rusp/bin/rusp` for a clone), `rusp.spinelAnalysis` (default on),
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

### Emacs

Eglot (built into Emacs 29):

```elisp
(with-eval-after-load 'eglot
  (add-to-list 'eglot-server-programs
               '((ruby-mode ruby-ts-mode web-mode) . ("rusp" "lsp"))))
(add-hook 'ruby-mode-hook #'eglot-ensure)
```

lsp-mode:

```elisp
(with-eval-after-load 'lsp-mode
  (lsp-register-client
   (make-lsp-client :new-connection (lsp-stdio-connection '("rusp" "lsp"))
                    :major-modes '(ruby-mode ruby-ts-mode web-mode)
                    :server-id 'rusp)))
```

### Settings

`RUSP_LSP_SPINEL=0` (no background Spinel analysis), `RUSP_LSP_DEBOUNCE_MS`
(default 400) and `RUSP_LSP_LOG` (a file the server appends its log to; it
always logs to stderr, which editors show as the server's output). See
[settings.md](settings.md#editor-support).

### Limits

* Classes and methods are found by indentation, as `rusp build` reads
  them: a `class` or `def` ends at the `end` in its column.
* Receivers are typed only where the index can tell: a constant
  (`Post.ne`), and a variable a method assigns one record of a model
  (`@post = Post.find(...)`, the instance variables every action of a
  controller assigns the same way). Any other receiver (`post.comments.first.bdy`)
  is Spinel's to report, on save.
* The undefined-method check stays quiet for a class whose superclass or
  mixin comes from a gem, a reopened Ruby or Rusp class, a `Rusp::Model`,
  and a line with `respond_to?`, `defined?` or `rescue`.

## Gems

**Rusp supports a gem only if Spinel can compile it into the binary:
the real gem, from RubyGems, its Ruby compiled with the app and its C
extension (if any) compiled by Spinel's C-extension layer. No fallback
interpreter, no embedded CRuby, no loading at run time.** `rusp build`
and `rusp gems:check` refuse a gem that does not compile, naming the
file, line and construct, and Rusp's built-in alternative when there is
one. Where a gem depends on the framework's own libraries (railties,
activesupport, actionpack...), Rusp provides their API itself (below), so
the gem's gemspec resolves and its `require "rails"` finds Rusp.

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
`trilogy`) are C extensions: they go through Spinel's C-extension layer
(below) and are refused today for the parts of CRuby's C API it does not
implement yet (sqlite3 2.12: 11 functions and macros, among them
`rb_ary_delete_at`, `rb_thread_local_aref`, `RTYPEDDATA_DATA`; trilogy
2.13: 22, the IO checks and `rb_wait_for_single_fd` among them; mysql2
0.5: 18, `rb_thread_select`, `rb_enc_copy`, `rb_fiber_current`...; pg 1.7:
54, encodings, `rb_io_wait`, the fiber scheduler, `rb_time_timespec_new`).
`rusp gems:check` also lists an adapter config/database.yml uses without
its gem, and `rusp gems:check --fix` adds the gem line or puts it in place
of the driver gem's.

**The framework API gems depend on is provided by Rusp.** Most gems
written for Rails apps name `railties`, `activesupport`, `actionpack`,
`activerecord` (...) in their gemspec. Those libraries are not compiled:
their own dependencies are C extensions (concurrent-ruby, nokogiri) and
run-time loaders (zeitwerk, rack's autoloads), and Rusp already is the
framework. A dependency on one of `rails`, `railties`, `activesupport`,
`actionpack`, `actionview`, `activemodel`, `activerecord`, `activejob`,
`actionmailer`, `actioncable`, `activestorage`, `actiontext`,
`actionmailbox` (or `zeitwerk`, below) resolves against Rusp's implementation of its API
(version 8.1.4 for the gemspec's requirement: `>= 7.0` is met, `< 7` is
a conflict), its dependencies are not followed, and `rusp gems:check`
lists it as `provided by Rusp`. The gem's requires then find
`lib/rusp/provided` (a feature root of such a build only):
`require "rails"`, `"rails/railtie"`, `"active_support"`,
`"action_controller"`, ...; any other feature of those libraries the gem
requires (`"active_support/core_ext/object/blank"`) gets a one-line file in
`tmp/rusp/provided/` that requires the library's own. What is there:

| API | Provided as |
|---|---|
| `Rails::Railtie`, `Rails::Engine` | `initializer` blocks kept and run at boot in declaration order, `config` (an OrderedOptions), `config.after_initialize`; `rake_tasks`, `generators`, `console` are ignored (no rake in a compiled app) |
| `ActiveSupport.on_load(:name)` | kept and run at boot, after the initializers, with the class the name stands for as self (`instance_exec`; `:action_controller` and `:action_controller_base` on `ActionController::Base`, i.e. `Rusp::Controller`; `:active_record`, `:active_job`, `:action_mailer` on theirs when the app has them) |
| `Rails.version`, `Rails::VERSION`, `Rails.configuration`, `Rails.error`, `Rails.application` (its `config`, `env`, `root`), `Rails.env/root/logger` | Rusp's environment, directory and logger |
| `ActiveSupport::Concern` | the concern shape Spinel compiles: dependencies, `ClassMethods`, `included do`, `class_methods do` |
| `ActiveSupport::Deprecation`, `Notifications` (`instrument`, `subscribe`), `OrderedOptions`, `SecurityUtils`, `Inflector`, `JSON` | small implementations over Rusp's logger, JSON and comparisons; an `OrderedOptions` setting is read and written by method (`config.my_gem.enabled = true`, `opts.key!`) through accessors `rusp build` generates for the names the app and its gems use on one (no `method_missing`: a hook is a candidate of every call Spinel cannot type, and widens what it answers) |
| `ActiveSupport::CurrentAttributes` (a gem's, or the app's own `class Current < ActiveSupport::CurrentAttributes`, as `bin/rails generate authentication` writes it) | `attribute :a, :b` becomes readers and writers on the instance and the class at build time (cli/lowering.rb), `delegate :user, to: :session, allow_nil: true` methods on both; each request starts with the class's attributes empty |
| `ActionDispatch::Request.new(env)` | in a Rack middleware: `session` (the controller's), `headers["X-Name"]`, `path`, method predicates, `xhr?` |
| core extensions | `blank?`/`present?`/`presence` and Array/Hash `compact_blank` (Rusp's), String inflections (`underscore`, `camelize`, `demodulize`, `constantize`, `safe_constantize`...). Not the Array, Hash and Object ones yet: a method added to every Array or Hash changes the types Spinel infers for Rusp's own |

The app's own code gets this ActiveSupport too, with no gem that needs it,
when it uses `ActiveSupport::Concern` (a concern's `included do` and
`class_methods do`) or `ActiveSupport::CurrentAttributes`.

**bcrypt: provided by Rusp, compatible with bcrypt-ruby 3.1.** `gem
"bcrypt"` (or a gem depending on it, devise's `~> 3.0`) resolves to
`lib/rusp/provided/bcrypt.rb` (version 3.1.22 for the requirement) over
Rusp's own bcrypt (`lib/rusp/crypto/bcrypt.rb`, its EksBlowfish in C
through Spinel's FFI), so the build needs no C-extension toolchain. The
API is bcrypt-ruby's: `BCrypt::Password.create(secret, cost:)`,
`BCrypt::Password.new(hash)` (`#==`, `#is_password?`, `#cost`, `#salt`,
`#version`, `#checksum`; it holds the hash and answers `to_s`/`to_str`,
`eql?`, `hash`, `size`, `bytesize`, `[]` as the String would, where
bcrypt-ruby's is a String subclass: a subclass of String widens every
String Spinel types in the program), `BCrypt::Engine.cost` /
`cost=` / `hash_secret` / `generate_salt` / `valid_salt?` /
`autodetect_cost` / `calibrate`, `BCrypt::Engine::DEFAULT_COST` /
`MIN_COST` / `MAX_COST`, and `BCrypt::Errors::InvalidHash` /
`InvalidSalt` / `InvalidCost` / `InvalidSecret` (each a `BCrypt::Error`).
Hashes go both ways: `$2a$` and `$2b$`, costs 4 to 31, only a secret's
first 72 bytes counting, the empty secret included
(test/gems_feature_test.rb checks bcrypt-ruby 3.1.22's hashes in the
binary, and the binary's in bcrypt-ruby). A copy of the gem in
vendor/gems is compiled as a C extension instead, where Spinel's
C-extension layer is installed.

The generated program calls `Rails.rusp_boot` once the app is loaded
(after config/initializers; a single-file app right after its gems).
An app whose gems name none of these libraries loads none of this: its
binary is unchanged.

**Resolved at build time from the gem's source.** Two shapes Spinel
cannot compile as written (the class graph is fixed when the program is
compiled) are lowered by `rusp build` into a copy of the gem's require
paths, `tmp/rusp/gems_lowered/NAME-VERSION/`, line for line (refusals and
backtraces keep the gem's line numbers; the gem's files are not changed):

* a load hook's mixin of a module into a framework class
  (`ActiveSupport.on_load(:action_controller) { include M }`,
  `ActionController::Base.include M`, `ActionController::Base.send :include, M`,
  `extend`/`prepend` too): the line becomes `nil`, and
  `ActionController::Base.include(M)` (the module qualified as the gem's
  nesting finds it) is placed at the top level before `Rails.rusp_boot`
  runs the rest of the hook. A mixin under a condition or of a module
  named by an expression stays in the hook (and Spinel refuses it);
* a Zeitwerk loader (`loader = Zeitwerk::Loader.for_gem` or
  `for_gem_extension(Ns)`, `loader.setup`): `zeitwerk` is provided by Rusp
  (its 2.7.0 API, whose methods do nothing at run time), and the setup
  line requires a generated `rusp_zeitwerk_NAME.rb` beside the gem's
  files: the namespaces Zeitwerk would make from directories with no file
  of their own (with the loader's inflections), then every file the loader
  manages, its `ignore`d paths left out, each after the files that define
  its superclass and the modules it mixes in. `loader.eager_load` becomes
  `nil` (everything is loaded at setup).

What Spinel does not compile yet in this API is refused by Spinel at the
gem's line, like any construct: a load hook's mixin the build cannot
place (above), and the macros that define
methods under names a class body passes (`delegate :name, to: :user`,
`mattr_accessor`, `class_attribute`) when they are defined on Module, as
ActiveSupport defines them, and `Object#try` (a send of a computed name in
a method of Object, whose presence keeps a concern's `included` block from
being expanded). These are not provided yet; a gem that calls one is
refused at its line. All are Spinel features in progress (the class graph
is fixed when the program is compiled, so the mixin or the method has to
be placed then).

**C extensions.** A gem with an `ext/` C extension is compiled through
Spinel's C-extension layer, the one that builds the sqlite3 and racc
packages Spinel ships: the extension's C is compiled against the part of
CRuby's C API Spinel implements, its `Init_` function is recorded, and the
program links the result; the gem's Ruby is compiled with the app as any
gem's. The recipe is read from the gem's `extconf.rb`, never run:
`create_makefile`'s feature, the C sources beside it, its
`$defs << "-D..."`, and the C libraries its `have_library` / `pkg_config`
calls name (found by pkg-config, else `-l`). It is built once per gem
version and Spinel revision into the gems cache (`cext-<gem>-...`). An
extension that uses more of the C API than Spinel provides, or C++ or
assembly, stays refused, with the compiler's first complaint:

```
REFUSED  needsgvl 0.1.0: a C extension -- its gemspec declares a C extension (ext/needsgvl/extconf.rb);
         Spinel's C-extension layer does not compile it yet: needsgvl.c:4:10: error: call to undeclared function 'rb_fiber_current'
```

The real `bcrypt` gem (3.1.22) compiles this way, its C and its Ruby
(`BCrypt::Password.create`, `==`), so `gem "bcrypt"` works as written.

**Gemfile subset.** `source` and `ruby` (ignored), `gem "name"`, with
version requirements (`"~> 1.2"`, `">= 1.0", "< 2"`; `=`, `!=`, `>`,
`>=`, `<`, `<=`, `~>`), `path:`, `require:` (`false`, or the file to
require), `group:` / `groups:`, `group :a, :b do ... end` and
`path "dir" do ... end` blocks. `git:`, `github:` and `gemspec` are not
supported (Rusp never fetches; vendor the gem instead). A Gemfile.lock
next to the Gemfile pins the versions it lists; without one, `rusp.lock`
records the versions the first build resolved and pins them the same way
([Pinning Spinel](#pinning-spinel)). For `rusp build APP.rb`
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
  gem "rusp_console"     # rusp console
  gem "rusp_lsp"         # rusp lsp, the language server editors start
end
```

They are first-party gems, versioned with Rusp, used by the `rusp`
command and never compiled into the app. Without rusp_console or
rusp_linter, `rusp console` and `rusp lint` say to add them. Both ship
with the framework Rusp installs, so the Gemfile line is all they need.
`rusp server` runs the app on Fluxpinel, which comes with the Spinel
toolchain, and reloads on save with no gem. `rusp gems:check --fix` (and
the conversion of an existing app) puts them in place of the development
gems they replace: rubocop and its plugins, standard and brakeman become
rusp_linter, web-console rusp_console; listen and spring are removed
(`DEV_GEMS` in cli/gems.rb).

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
own code. The generated manifest (`tmp/rusp/main.rb`) requires the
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
| a C extension (`ext/`, `extensions` in the gemspec, a `.so`/`.bundle` in lib/) that Spinel's C-extension layer does not compile (C API it lacks, C++, no sources), or a precompiled one | Rusp compiles a C extension only through that layer (the C API Spinel implements, see "C extensions" above) and loads nothing at run time |
| `require` / `require_relative` / `autoload` / `load` of a path computed at run time, outside a method body | run-time loading: the binary holds only the files it was compiled with (a literal, `File.expand_path("lit", __dir__)`, `File.join(__dir__, "lit")` and a literal list's loop variable are resolved at compile time and are fine). In a method body it is a check, not a refusal: it compiles, and the call raises LoadError where it runs (a gem's `eager_load!` an app never calls) |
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
config/initializers/telemetry.rb; `gems true|false` there, or
`RUSP_GEM_TELEMETRY=1|0`, decides explicitly), `rusp build` writes
`tmp/rusp/gem_telemetry.rb`: for each class of a gem or of an integration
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

**Rails-ecosystem gems** (Spinel 76523c459, the pin's compiler; the gems
fetched from RubyGems; "scan" is `rusp gems:check --fast`, "Spinel" a
compile of the gem): what still stands between each gem and the binary,
by who fixes it: the provided API (Rusp), a Spinel feature, or a C
extension.

| Gem | Scan | What blocks it |
|---|---|---|
| bcrypt 3.1.22 | ok | nothing in the gem: its C extension compiles through Spinel's C-extension layer and the gem compiles and runs on its own; in a Rusp app its `require "openssl"` (for `OpenSSL::Random.random_bytes` alone) loads Rusp's own implementation of it (lib/rusp/provided/openssl.rb), not Spinel's openssl package, which widens the program's types beside Rusp; a gem that needs more of OpenSSL gets the package, and Rusp leaves it the name `Digest` |
| pundit 2.5.2 | ok (activesupport provided) | none found by the scan; with bcrypt in one app, Spinel's analysis passes once the provided API adds no Array/Hash methods (the last build was not finished) |
| platform_agent 1.0.1 | ok (activesupport provided) | `delegate` (Spinel: a define_method macro defined on Module) |
| geared_pagination 1.2.0 | ok (activesupport, railties provided) | its on_load hook includes a module (`ActionController::Base.send :include`): Spinel |
| inertia_rails 3.24.0 | ok (railties provided) | engine hooks that include and prepend (Spinel); ActionDispatch::Request, Flash, Routing::Mapper, Renderers and Rack middleware APIs not provided yet (Rusp) |
| vite_rails 3.11.1 | ok (railties provided) | vite_ruby needs zeitwerk (run-time autoload); rack-proxy needs rack (`eval`, `binding` in rack/builder) |
| lexxy 1.0.4 | ok (its ext/ builds an asset, not C) | engine and ActionText APIs (Rusp) |
| rqrcode 3.2.0 | ok | chunky_png: a computed `send` on self in a module a class extends (Spinel) |
| stripe 22.0.0 | ok (346 autoloads read correctly) | Spinel's verdict not taken here (1,521 files) |
| faraday 2.17.0, httparty 0.25.1, image_processing 2.3.3 | ok | Spinel's verdict not taken here |
| http 6.0.7 | refused | llhttp's C extension computes its method IDs (`rb_intern2`); `binding` in http/options.rb |
| pagy 43.9.0 | refused | autoload paths built with Pathname, `require_relative cond ? "a" : "b"` (Spinel) |
| kaminari 1.3.3 | refused | `eval` of a String, refinements, includes on a class held in a variable |
| devise 5.0.4 | refused | warden needs rack; responders builds classes at run time; on_load includes |
| friendly_id 5.7.0, activerecord-tenanted 0.9.0 | refused | the data layer's internals they patch; zeitwerk |
| ruby_llm 2.3.0 | refused | zeitwerk |
| sqlite3 2.12.0, pg 1.7.1, mysql2 0.5.7, trilogy 2.13.3 | refused | C API Spinel's C-extension layer lacks (see "Database adapters are gems") |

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

### Tiers and the build cache

`script/test` runs the same suites by tier, several at once, and prints a
table per suite: result, runs, assertions, failures, the builds that came
from the cache and the ones compiled, and the time.

```sh
script/test quick       # before a push: static, Fluxpinel and cached compiled smoke suites
script/test full        # every suite (what run_all.sh runs), in parallel
script/test smoke       # the compiled smoke apps, building what the cache lacks
script/test dev         # the development server's suites
script/test views http  # named suites
script/test --list      # which tier runs which suite (test/tiers.rb)
```

| Tier | What | In |
|---|---|---|
| static | source rules, docs, lint, the CLI with stand-in toolchains, JavaScript under node: no Spinel, no Fluxpinel | quick, full |
| flux | behaviour suites on Fluxpinel, Spinel's interpreter, with nothing compiled: the unit tests, views, http, record, admin, platform, services, multidb, storage services, request logs, Active Record parity, `rusp test` compatibility | quick, full |
| smoke | the same assertions on compiled binaries: views and http compiled, the blog app's black-box suite | quick (from cached builds only), full |
| dev | the development server and commands on Fluxpinel (`rusp server`, the checks, the footprint, the Rails-named commands): nothing compiled, but minutes each | full, `script/test dev` |
| full | every other compiled suite, the fuzzers, the integrations' and first-party gems' suites | full |

Every assertion runs in `full`. `quick` leaves out the development server's
suites and the compiled suites that have no cached build.

A behaviour suite runs its app on either engine (`test/support/engine.rb`):
with `RUSP_TEST_ENGINE=flux` it skips the compile and serves
`rusp build --interpreted` (the release program as Ruby, production
defaults, the features the app uses switched on in Ruby instead of by `-D`;
`--dev` for the development build's) on Fluxpinel, the same requests and
assertions. A test that checks a compiled path only (a JSON body decoded in
C, the hub's shared ring) says so and runs compiled only: the unit tests'
compiled run is in `full`, views' and http's in `smoke`.

The build cache (`test/support/spinel_cache.rb`): `script/test` puts a copy
of the Spinel directory first as `SPINEL` (`tmp/spinel-shim/<revision>/`,
links to everything but `spinel`), so each build a suite asks for, through
`rusp build` or straight from Spinel, is looked up by a digest of what
decides its output: Spinel itself, its arguments, the C compiler's
environment, and the contents of every file the program loads (Spinel's
`--dump-load-graph`), the `--link` archives and the `--embed-file` files.
A build seen before is copied out of `tmp/test-builds/` with Spinel's output
and exit status; nothing is analysed or compiled. Any change to the
framework, the app or Spinel is another key, so the cache is never stale,
only cold. Builds of one key wait for each other, so suites running in
parallel compile a shared app once. Two more settings make the apps the
suites generate the same on every run: `Dir.mktmpdir` in a suite gives the
same directory each time (`test/support/stable_tmp.rb`: a binary holds its
source paths), and `rusp new` copies its credentials from
`test/fixtures/new_app_credentials` (`RUSP_NEW_CREDENTIALS`), except in the
suites that test the credentials themselves. Test builds use `-O0`
(`RUSP_TEST_OPT`), except in the suites that measure the binary (size, CPU
time, memory, stack depth), which build as a release build does. The one
check of Spinel's determinism (`rack_feature_test.rb`: two builds of one app,
the same bytes) compiles its second build past the cache.

### The merge gate and the budgets

`script/gate BRANCH` decides whether a branch may go into the integration
branch (alpha6): it merges BRANCH in a worktree of its own
(`.claude/worktrees/gate`, reused so its caches stay warm), runs
`script/test quick --retry 1` and `script/budgets` there, and prints PASS
or FAIL with the reasons: a merge conflict, a failing suite (unless every
failing test in it is in `test/known_failures.txt`, the base's own
failures, a list that only shrinks), a budget exceeded. A suite that fails
once and passes on its second run is reported as flaky, not as a failure.
`--apply` fast-forwards the base to the merge that passed, and refuses if
the base moved meanwhile.

`script/budgets` measures what a busy machine does not move much and holds
it against `test/budgets.yml`: the instructions from exec to the first
answer of the hello app and per request (hello, JSON, the CRUD benchmark's
`GET /articles/1`; kernel included, the whole process tree, from
`proc_pid_rusage` as `bench/pidstat` reads it), the bytes allocated per
request (`test/fixtures/budgets/app.rb` reads the collector's count, with no
collection during the run), hello's binary size and idle footprint, and the
CPU time (user + system, not wall) of `rusp new`, a warm `rusp check --fix`,
`rusp db:migrate` with nothing pending and `rusp server` to its first
answer. Medians of five runs; each budget has its tolerance. A value past
it fails; an improvement lowers the budget with `script/budgets --update`,
committed with the numbers. The gate holds a branch to the stricter of the
base's budgets and the branch's own, so a branch cannot raise one.

`RUSP_TEST_BUILD_CACHE` moves the cache (`0` turns it off),
`RUSP_TEST_BUILD_WRAP` runs each real compile under a command (a shared
machine's build-slot lock: a build from the cache takes no slot), and
`builds.jsonl` in the cache logs every build with its suite, key and time.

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

## Pinning Spinel

Every app has a `rusp.lock` beside its Gemfile that pins the Spinel it is
built with, so a newer Spinel on the machine cannot change or break an
existing app. Commit it, like Gemfile.lock:

```
# rusp.lock: the Spinel this app is built with. Commit it, like Gemfile.lock.
spinel 76523c459a8b15a454449bb0f5e19cba3f3333af
spinel_repo https://github.com/AdamMusa/spinel
rusp 0.1.0
# gems: pinned in Gemfile.lock
```

* `spinel` is the full commit hash of the Spinel revision, `spinel_repo`
  the repository it is taken from; `rusp` the version of Rusp that wrote
  the file.
* Gems: when the app has a `Gemfile.lock`, it pins them and `rusp.lock`
  does not repeat it. Without one, `rusp.lock` holds a `gem NAME VERSION`
  line per gem a build resolved (pure-Ruby gems compiled into the binary),
  and later builds pick those versions; a gem the Gemfile drops loses its
  line.
* `rusp new` writes it from the Spinel in use. An app that has none (made
  before this file existed) gets one at its first build, from the Spinel
  in use, and the build says so once.

**The check.** `rusp build`, `rusp server`, `rusp test`, `rusp console`
(and everything that builds: `rusp runner`, the `db:` tasks, `rusp
routes`) compare the active Spinel's revision with the lock. A match
builds; a mismatch stops before anything is compiled, naming both
revisions and the fixes:

```
rusp: Spinel mismatch: this app is locked to Spinel 76523c459a8b (rusp.lock), but the Spinel in use is 1f2e3d4c5 (/opt/spinel/spinel).
Rusp does not build an app with another Spinel than its lock. Either use the locked one:
  rusp check --fix               builds 76523c459a8b into ~/.cache/rusp/spinel; Rusp then uses it here
or move the app to the one in use (rebuilds, runs the tests; then commit rusp.lock):
  rusp spinel:update 1f2e3d4c5
or build once without the lock, for an experiment:
  RUSP_SPINEL_UNLOCKED=1 rusp build
```

`RUSP_SPINEL_UNLOCKED=1` builds with whatever Spinel is active, prints a
warning naming both revisions, and leaves `rusp.lock` as it is.

**Which Spinel is active.** `SPINEL` when it is set (and it is checked
against the lock like any other); else the locked revision when `rusp
spinel:install` has built it; else the Spinel the `rusp` command was
compiled with. Outside an app (`rusp new`), and in an app that has no lock
yet, the revision of `SPINEL_VERSION` is used when it is installed.

**`rusp spinel:install [REV]`** fetches and builds a revision into
`~/.cache/rusp/spinel/<full hash>/`: `git clone`, `git checkout REV`,
`make deps && make` in a scratch directory that is moved into place when
the build succeeded (cli/spinel_install.sh). REV defaults to the app's
lock, and outside an app to `SPINEL_VERSION`. Revisions sit side by side,
so apps locked to different Spinels each find theirs. `RUSP_SPINEL_REPO`
names another repository (a mirror, or a local checkout: one whose
`vendor/prism` and `vendor/rbs` are fetched already, at the versions the
revision's Makefile names, lends them, so no network is needed),
`RUSP_SPINEL_CACHE` another directory. With the gem, `rusp spinel:install`
works before any Spinel exists: the launcher runs it itself.

**`rusp spinel:update [REV]`** moves the lock to REV, by default the
revision this Rusp release is verified with (`SPINEL_VERSION`, which
`rusp --version` prints). It installs REV when needed (or uses `SPINEL`
when that is REV), writes the lock, rebuilds the app and runs its tests
with it if it has any; a failed build or test puts the old lock back.
Then commit `rusp.lock`.

**`rusp check`** (and `rusp doctor`, the same command) shows the active
Spinel and whether it is the revision of the app's lock.

**The gem's launcher** (`exe/rusp`) compiles the `rusp` command itself
with the same Spinel: inside an app, the locked revision when installed;
outside, the one of `SPINEL_VERSION`. Each Spinel build gets its own
compiled command in the cache, so switching between apps locked to
different revisions does not recompile.

**The repository.** A pin is a repository and a revision. Every Rusp
version is built on Rusp's fork of Spinel, github.com/AdamMusa/spinel: it
carries upstream's commits (github.com/matz/spinel) plus only fixes that
pass Spinel's own tests, and each Rusp release's revision is tagged there
as `rusp-v<version>` (`rusp-v0.1.0.alpha1`), so a release can always be
rebuilt. `SPINEL_VERSION` has
the revision on its first line and the repository on its second;
toolchain.json repeats both, and each install records where its Spinel
came from (`.rusp-repository` beside it). `rusp check` reports a Spinel
whose revision or repository is not the pinned one, `rusp build` refuses
it, and `rusp check --fix` and `rusp spinel:install` clone from the pinned
repository (`RUSP_SPINEL_REPO` replaces it as the source, for a mirror or
a local copy, while the pin still names the repository recorded).

Another revision is the first line of `SPINEL_VERSION` (a fork commit,
tagged `rusp-v<version>` for the release), then the assets rebuilt with
`script/release_toolchain.rb --spinel DIR` from a checkout of the fork at
it; apps move with `rusp spinel:update` or `rusp upgrade`, which write
both lines of their lock. `script/release_toolchain.rb` and
`script/release_gem.rb` refuse a `SPINEL_VERSION` whose repository is not
the fork, or whose revision the fork does not carry as the tag
`rusp-v<version>` (`git ls-remote`; `RUSP_RELEASE_UNCHECKED=1` skips that
for an offline dry run, with a warning). A lock without `spinel_repo` is
read as the fork.

`SPINEL_VERSION` holds the Spinel commit Rusp is verified against.
`cli/build.sh` and `rusp build APP.rb` (a single-file app, which has no
lock) warn when the compiler in use is another revision
(`RUSP_SKIP_SPINEL_CHECK=1` silences it).

## Encrypted credentials

The files and commands are Rails' own, so an existing app's files and a
Rails developer's habits work unchanged:

```sh
rusp credentials:edit                  # config/credentials.yml.enc in $VISUAL (else $EDITOR)
rusp credentials:edit -e production    # config/credentials/production.yml.enc, key config/credentials/production.key
rusp credentials:show [-e ENV]         # the decrypted text the app reads in ENV
rusp credentials:fetch aws.access_key_id
rusp credentials:keys                  # every value's path
rusp credentials:diff --enroll         # `git diff` shows the files decrypted (--disenroll undoes it)
```

* **Format:** ActiveSupport::EncryptedFile's: AES-128-GCM (Rusp::Crypto,
  no OpenSSL) of the YAML text serialized as a Marshal String, written
  `base64(ciphertext)--base64(iv)--base64(tag)`. A file
  `bin/rails credentials:edit` wrote opens here and the other way round
  (`test/credentials_feature_test.rb` checks both directions against
  files ActiveSupport wrote). A wrong key or a modified file is refused:
  "Couldn't decrypt config/credentials.yml.enc. Perhaps you passed the
  wrong key?"
* **Keys:** 16 random bytes as 32 hex characters, created (mode 600, never
  printed) on the first `credentials:edit`, with `/config/*.key` or
  `/config/credentials/*.key` added to `.gitignore` when it does not
  already leave the file out. `RUSP_MASTER_KEY`, then `RAILS_MASTER_KEY`,
  win over any key file; `RUSP_MASTER_KEY_FILE` names another file.
* **Per environment:** in environment X the app reads
  `config/credentials/X.yml.enc` when it exists (key:
  `config/credentials/X.key`, else `config/master.key`), else
  `config/credentials.yml.enc`. The commands' `-e X` (`--environment X`,
  a prefix such as `prod` expands) picks X; without it, `RUSP_ENV`
  (development when unset).
* **Editing:** the decrypted text goes to a mode-600 file in `tmp/` that
  is deleted afterwards; an editor that exits non-zero saves nothing.
  Invalid YAML is saved with a warning, as the app could not read it.
  Without `$VISUAL` or `$EDITOR` the command says how to set one.
* **Earlier Rusp files** (AES-256-GCM, a 64-character key) still open; the
  next `credentials:edit` rewrites them in the current format under a new
  key in the key file (deploy with the new key). With the old key in
  `RUSP_MASTER_KEY` it asks you to move it to the key file first.
* **In the app** (`Rails.application.credentials` is the same object):

  ```ruby
  Rusp.credentials[:api_key]                   # nil when not set
  Rusp.credentials[:aws][:access_key_id]       # a nested mapping indexes like a Hash
  Rusp.credentials.dig(:aws, :access_key_id)   # dig(:hosts, 0) into a list
  Rusp.credentials.fetch(:stripe_key)          # KeyError if missing; fetch(:k, "default")
  Rusp.credentials.aws.access_key_id
  Rusp.credentials.api_key!                    # KeyError if blank; api_key? -> true/false
  Rusp.credentials.keys                        # [:api_key, :aws, ...]; to_h -> nested Hash
  ```

  The YAML may nest to any depth and use quoted, block (`|`, `>`) and
  list values, typed as the YAML loader types them: `port: 5432` is an
  Integer, `ratio: 0.5` a Float, `yes`/`true` true, `~` nil, `:fast` a
  Symbol, `[a, b]` an Array (timestamps and dates stay Strings).

  The methods (`credentials.aws`) are generated by `rusp build` for the
  names the app's code calls on `Rusp.credentials`,
  `Rails.application.credentials` or a variable assigned from them.
  Where the build can decrypt every file and a name's values are all of
  one type, its method has that type (`credentials.port` an Integer the
  compiler sees as one); `credentials[:x]` and the other methods answer
  a value typed at run time. Without a key the credentials are empty, unless
  `config.require_master_key = true` (`RUSP_REQUIRE_MASTER_KEY=1`), which
  stops the boot (and `rusp runner`) with "Missing encryption key to
  decrypt file with."
* `rusp build` embeds every encrypted file in the binary; the key is read
  at run time, so a deploy is still one file plus the key.

Only apps with credentials (or that read them) load `rusp/credentials`.

## Logging, health check, .env

* `RUSP_LOG_LEVEL=debug|info|warn|error` (default `debug` in development,
  `info` elsewhere, `warn` under test). `Rusp.logger.info("...")` from app
  code.
* `RUSP_LOG_FORMAT=json`: one JSON object per line
  (`time`, `level`, `pid`, `msg`; request lines add `request_id`, `method`,
  `path`, `query`, `status`, `duration_ms`, `user_agent`).
* Request logging is on in development and with `RUSP_LOG=1`. A logged
  request gets an id: the client's `X-Request-Id` if it is a short safe
  token (so a proxy's id carries through), else a new one; the response
  echoes it in `X-Request-Id`.

### Request logs

A logged request reads as it does in Rails' log
(lib/rusp/support/request_log.rb). In development:

```
Started GET "/posts/1" for 127.0.0.1 at 2026-12-28 10:00:00 -0500
Processing by PostsController#show as HTML
  Parameters: {"id" => "1"}
  Post Load (0.4ms)  SELECT "posts".* FROM "posts" WHERE "posts"."id" = ? LIMIT ?  [["id", 1], ["LIMIT", 1]]
  ↳ app/controllers/posts_controller.rb:in 'PostsController#show'
  CACHE Post Load (0.0ms)  SELECT "posts".* FROM "posts" WHERE "posts"."id" = ? LIMIT ?  [["id", 1], ["LIMIT", 1]]
  ↳ app/controllers/posts_controller.rb:in 'PostsController#show'
  Comment Count (0.1ms)  SELECT COUNT(*) FROM "comments" WHERE "comments"."post_id" = ?  [["post_id", 1]]
  ↳ app/views/posts/_meta.html.erb
  Rendered posts/_meta.html.erb (Duration: 0.3ms | GC: 0.0ms)
  Rendered collection of comments/_comment.html.erb [3 times] (Duration: 0.6ms | GC: 0.0ms)
  Rendered posts/show.html.erb within layouts/application (Duration: 1.9ms | GC: 0.0ms)
  Rendered layout layouts/application.html.erb (Duration: 3.1ms | GC: 0.0ms)
Completed 200 OK in 7ms (Views: 2.6ms | ActiveRecord: 0.5ms (3 queries, 1 cached) | GC: 0.0ms)
```

* **Levels.** Started, Processing, Parameters, `Redirected to`, Completed
  and the error of a failed request (after its Completed line, as
  `ArgumentError (message):` and the backtrace) are info lines; SQL,
  template, partial, collection and fragment-cache lines are debug lines.
  Development's level is `debug`, so it shows everything; production's
  is `info`, so a production app with `RUSP_LOG=1` writes the info lines
  only, each with the time, the process and the request id:
  `10:00:00 [rusp 4242] [7f3a9c1e-2] Completed 200 OK in 3ms (...)`.
  Requests are not logged in production unless `RUSP_LOG=1` (or
  `config.log_requests = true`).
* **One write per request.** A request's lines, with whatever the app
  logged while it ran (`Rusp.logger.info`), go out together when it ends,
  so concurrent requests never interleave. Static files are not logged
  (as Rails keeps asset requests out of its log).
* **SQL.** Each statement with its name (`Post Load`, `Post Count`,
  `Post Exists?`, `Post Create`, `Post Update`, `Post Destroy`,
  `TRANSACTION`, or `SQL`), its time, its bound values by column, and the
  source it ran from: the action, or the template or partial rendering
  when it ran. (A release build keeps no line table at run time, so the
  source names the file and method, not the line.) Queries answered by
  the query cache are `CACHE` lines and count as cached in the Completed
  line. The framework's own tables (jobs, cache, schema migrations) are
  timed and counted but not shown. `RUSP_LOG_SQL=0` turns SQL lines off in
  development, `RUSP_LOG_SQL=1` on in any environment and at any level.
* **Times.** Durations come from the monotonic clock; GC time from
  Spinel's collector, which times every collection (under `rusp s`,
  which interprets the app, GC time reads 0). Views is the time spent
  rendering templates, less the queries they ran; ActiveRecord is the
  time of the queries.
* **Filtered parameters.** Parameters, and values bound to columns in SQL
  lines, whose name contains `passw`, `email`, `secret`, `token`, `_key`,
  `crypt`, `salt`, `certificate`, `otp`, `ssn`, `cvv` or `cvc` (Rails'
  defaults) are logged as `[FILTERED]`. `config.filter_parameters +=
  [:passw, :token]` (in `config/application.rb`, an environment's file or
  an initializer, Rails' `filter_parameter_logging.rb` included) sets the
  list instead (`RUSP_FILTER_PARAMETERS`, comma-separated). Free text
  (`password=...` in a query string or a message) is filtered in every
  log line as before.
* **Color.** SQL lines are colored as Rails colors them when the log is
  a terminal; `NO_COLOR` (any value) or `RUSP_LOG_COLOR=0`
  (`config.colorize_logging = false`) turns colors off, `RUSP_LOG_COLOR=1`
  on when the log is not a terminal.
* **Jobs, mail, WebSockets.** `Enqueued GreetJob (Job ID: 7) to
  Rusp(default) with arguments: {...}`, `[GreetJob] [7] Performing ...`
  and `Performed GreetJob (Job ID: 7) from Rusp(default) in 3.21ms` (or
  `Error performing ...`), `Delivered mail "Subject" (12.3ms)`, and the
  Action Cable lines (`Started GET "/cable" [WebSocket]`, `RoomChannel is
  transmitting the subscription confirmation`, `RoomChannel is streaming
  from room_1`, `RoomChannel#speak`, `Finished "/cable" [WebSocket]`) are
  written while requests are logged.
* **JSON.** With `RUSP_LOG_FORMAT=json` a request stays one JSON object,
  as above.
* **Cost.** Off (production's default), each instrumentation point is one
  global read: hello, the CRUD API and the room page run the same
  instructions per request as before. On, a production request's three
  info lines cost less than the single line they replace (one write, the
  timestamps formatted once a second). See docs/production.md.

### Instrumentation events

Rusp publishes Rails' instrumentation events while something subscribes
to them, whether requests are logged or not: `process_action.action_controller`
(`controller`, `action`, `params`, `format`, `method`, `path`, `status`,
`view_runtime`, `db_runtime`, `gc_runtime`, `queries_count`,
`cached_queries_count`, `location`), `start_processing.action_controller`,
`redirect_to.action_controller`, `sql.active_record` (`sql`, `name`,
`binds`, `cached`), `render_template.action_view` (`identifier`, `layout`),
`render_partial.action_view`, `render_collection.action_view`,
`enqueue.active_job`, `perform.active_job` and `deliver.action_mailer`,
each with its duration:

```ruby
Rusp.subscribe("process_action.action_controller") do |e|
  Rusp.logger.info("#{e["controller"]}##{e["action"]} #{e["status"]} in #{e.duration_ms}ms (db #{e["db_runtime"]}ms)")
end
```

A gem that calls `ActiveSupport::Notifications.subscribe` (lograge and
the like) gets them through Rusp's ActiveSupport
(lib/rusp/provided/active_support.rb), with the payload keyed by Symbols
and, for a block of one parameter, an Event with `duration`.
* `GET /up` answers `200 OK` once the app has booted, for load balancers
  and container health checks: Rails' line in `config/routes.rb`,
  `get "up" => "rusp/health#show", as: :rusp_health_check` (change its path
  there, or delete it). An app from before the line keeps an implicit
  `/up` (`Rusp.health_check "/healthz", body: "ok"` or `false` in
  `config/application.rb`, deprecated, still change it).
* **Health probes** (readiness), next to the route: `health_probe
  :database` runs `SELECT 1` on every check, and `health_probe(:name) {
  ... }` adds checks of your own (a block answering true or false; an
  exception counts as false and is logged):

  ```ruby
  # config/routes.rb
  get "up" => "rusp/health#show", as: :rusp_health_check
  health_probe :database
  health_probe(:cache) { Rusp.cache.write("health", 1); true }
  health_probe(:disk) { File.writable?("storage") }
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
| `log_requests` | `RUSP_LOG` | request logs (on in development; `false` turns them off there) |
| `log_sql` | `RUSP_LOG_SQL` | |
| `colorize_logging` | `RUSP_LOG_COLOR` | SQL lines in color on a terminal (`false`: never) |
| `filter_parameters += [:passw, ...]` | `RUSP_FILTER_PARAMETERS` | parameters (and bound columns) logged as `[FILTERED]`; Rails' list by default |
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
