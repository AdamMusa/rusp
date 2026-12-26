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
```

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
| `rusp new NAME [--api]` | app skeleton, now with `test/` (helper + a sample test), `db/seeds.rb`, `Dockerfile`, `.dockerignore`; `.env` and `config/master.key` are git-ignored |
| `rusp generate scaffold/model/controller/api/channel NAME ...` | scaffold and model also write tests and fixtures |
| `rusp generate migration AddPinnedToNotes pinned:boolean` | `AddXToTable`, `RemoveXFromTable` (with a `# down:` line), `CreateTable`, or an empty migration |
| `rusp generate mailer Orders confirmation` / `job Restock` | with a test each |
| `rusp generate resource Product name:string` | model, migration, empty controller, `resources` route |
| `rusp generate policy Product` / `notification OrderShipped` / `listener SendReceipt order.placed` | app/policies (+ ApplicationPolicy, a test), app/notifications, app/listeners |
| `rusp generate middleware RequestStamp` | app/middleware, and `Rusp.use RequestStamp.new` appended to config/app.rb |
| `rusp generate component Card title tone` / `live Counter` | view component (class + template), live component (class + template) |
| `rusp generate serializer Product id name` / `validator Email` | app/resources (API resource), app/validators (EachValidator) |
| `rusp generate integration_test Checkout` / `system_test Signup` | test/integration, test/system |
| `rusp generate admin [Model]` / `rusp destroy admin Model` | admin panel resources in `app/admin` and `config/admin.rb` ([admin.md](admin.md)) |
| `rusp destroy KIND NAME` | removes what the generator wrote, and its route line |
| `rusp build` | release build: whole program, `bin/<app>` (generates the controllers' dispatch into `build/dispatch.rb`) |
| `rusp build APP.rb [-o OUT]` | a single-file app (`examples/hello`, `examples/blog`): its controllers' dispatch is generated beside OUT and loaded before its `Rusp.run` |
| `rusp export DIR [--base /PATH]` | builds the app and writes it out as a static site (pages, `public/` files, `404.html`) for GitHub Pages or any file server; fails on a broken internal link, see [deploy.md](deploy.md#static-export-github-pages) |
| `rusp server` | development build with Spinel's `--incremental` (to `build/<app>-dev`; `bin/<app>` is always a release build), then runs it |
| `rusp test` | above |
| `rusp db:migrate`, `db:rollback [STEP=n]`, `db:seed`, `db:reset`, `db:status`, `db:version` | also `bin/<app> db:...` in production |
| `rusp runner 'puts Note.count'` / `rusp runner script.rb args` | compiles the app's code with the script and runs it once |
| `rusp credentials:edit`, `credentials:show` | encrypted secrets, below |
| `rusp down [--retry N] [--secret S] [--message M] [--allow /prefix]`, `rusp up` | maintenance mode, see [deploy.md](deploy.md#maintenance-mode) |
| `rusp features`, `features:enable NAME [SCOPE]`, `features:disable`, `features:percentage NAME N`, `features:forget` | feature flags, see [app-services.md](app-services.md#feature-flags) |
| `rusp doctor` | Spinel and its revision (the install steps when it is missing), `cc`, SQLite, the port, the app's key and tests, the admin panel's resources and access rule |
| `rusp console [ENV] [--sandbox]` | IRB with the app's models, on Fluxpinel, see below |
| `rusp lsp [--build \| --check DIR [--time]]` | the language server editors start (development gem `rusp_lsp`), see [Editor support](#editor-support) |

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
* Needs Fluxpinel, built once beside Spinel
  (`cd $SPINEL_DIR && make fluxpinel`), or `RUSP_INTERPRETER`; `rusp
  doctor` reports it. Without it, `rusp console` says so and points at
  `rusp runner`.
* On a server: run it from the app's source checkout with the
  production environment's variables (`RUSP_ENV=production`,
  `DATABASE_URL`). The release binary itself has no console.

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
  in `config/app.rb` (or `health_check ...` inside `Rusp.routes`) changes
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
  unset or `development` (never in production), without overriding
  variables already set. `RUSP_DOTENV=0` disables it.
