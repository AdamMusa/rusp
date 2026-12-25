# Facet tooling: tests, the CLI, and how Facet itself is tested

## Testing your app: `facet test`

```ruby
# test/integration/notes_test.rb
class NotesTest < Facet::IntegrationTest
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
class NoteTest < Facet::TestCase
  def test_title_is_required
    refute Note.new.valid?
  end

  test "fixtures are loaded" do        # Rails' declarative form works too
    assert_equal "Groceries", notes(:groceries).title
  end
end
```

```
$ facet test                                   # every test/**/*_test.rb
$ facet test test/models/note_test.rb          # one file
$ facet test test/models/note_test.rb:12       # the test defined on line 12
$ facet test -n test_create                    # names containing test_create
$ facet test -n "/Notes.*create/" -v           # a regexp; one line per test
```

`facet test` writes `build/test_main.rb` (the app as `facet build` loads it,
minus `Facet.run`, plus `lib/facet/testing/test_case.rb`, `test/test_helper.rb`, the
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
  written out as HTTP bytes, parsed by the real `Facet::Parser`, dispatched
  with `Facet::APP.call`, and the `Response` is serialized exactly as the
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
  no `instance_methods`, so `facet test` reads the `def test_...` lines
  (and `test "..." do` lines, rewritten to `def test_...`) of each class
  and generates plain code that instantiates the class and calls each test
  method by name. A test method must be defined (by `def test_x` with no
  arguments) in the class that runs it: test methods inherited from a
  parent test class are not run for the subclass.
* **file:line.** A compiled program's backtrace names only the frame that
  raised (methods are inlined), so the copies of your test files that get
  compiled (`build/test/...`, same line numbers) have
  `$facet_at = "file:line";` prefixed to each assertion and request line.
  Failures report that line; errors also show the raising frame.
* **A fresh database per run**, in memory (`FACET_TEST_DATABASE=path` to use
  a file), with every migration applied and the job table created.
* **Isolation per test:** before each test every table is emptied (ids
  restart at 1) and the fixtures are inserted again. A transaction per test
  (Rails' default) is not used because SQLite cannot nest `BEGIN`, and the
  app's own `transaction` blocks must keep working inside tests.
* Tests run in file order, one process, `FACET_ENV=test` (log level
  `warn`), `FACET_MAIL_DELIVERY=test`.

### The DSL

`Facet::TestCase` (models, plain Ruby):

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
| `assert_enqueued Job`, `assert_enqueued Job, count: 2, args: {"id" => 1}`, `assert_no_enqueued`, `enqueued_jobs` | the durable queue (`facet_jobs`) |
| `perform_enqueued_jobs` | runs every waiting job (and the jobs they enqueue) now |
| `deliveries`, `assert_emails(n) { }`, `assert_no_emails { }` | `Facet::DELIVERIES` (mail is captured, not sent) |
| `sequence("user")` | `"user-1"`, `"user-2"`, ... for unique data |

`Facet::IntegrationTest < Facet::TestCase` adds:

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
`Facet::TestCase` (or `Facet::IntegrationTest`).

### System tests (pages driven like a user, no browser)

```ruby
# test/system/notes_test.rb
class NotesSystemTest < Facet::SystemTest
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

Capybara's `rack_test` driver, in Facet: `Facet::SystemTest` (an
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

`test/fixtures/<table>.yml`, the common YAML subset:

```yaml
groceries:
  title: Groceries
  pinned: true          # true/false -> 1/0
  body: "quoted: ok"
first_comment:          # in comments.yml
  note: groceries       # -> note_id = id of groceries in notes.yml
```

Rows get ids 1, 2, ... in file order; `created_at`/`updated_at` are filled
in when the table has them. `notes(:groceries)` reads one back.

### Factories

```ruby
# test/factories.rb (or test/factories/*.rb)
Facet.factory :user do
  email { |n| "user#{n}@example.com" }      # n counts builds of this factory: 1, 2, ...
  password "password123"
  admin false
end

Facet.factory :admin, class: "User", parent: :user do
  admin true
end

Facet.factory :post do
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

FactoryBot's everyday DSL. Spinel has no `send`, so `facet test` reads
the factories and generates a typed method per factory (`build_user`,
`create_user`, `create_user_list`, `attributes_for_user`), and rewrites
`build(:user, ...)`-style calls in the test files to them; each returns
its own model class. A value in braces is evaluated for every build (with
`n`), a bare value is a literal, a bare name or `association` builds the
associated record with its factory unless the test passes the record or
its `_id`. Keys a factory does not declare go through
`assign_attributes`. Fixtures and factories mix freely.

## The CLI

`facet help` lists everything; `facet help COMMAND` or `facet COMMAND
--help` explains one.

| Command | |
|---|---|
| `facet new NAME [--api]` | app skeleton, now with `test/` (helper + a sample test), `db/seeds.rb`, `Dockerfile`, `.dockerignore`; `.env` and `config/master.key` are git-ignored |
| `facet generate scaffold/model/controller/api/channel NAME ...` | scaffold and model also write tests and fixtures |
| `facet generate migration AddPinnedToNotes pinned:boolean` | `AddXToTable`, `RemoveXFromTable` (with a `# down:` line), `CreateTable`, or an empty migration |
| `facet generate mailer Orders confirmation` / `job Restock` | with a test each |
| `facet generate resource Product name:string` | Rails' resource: model, migration, empty controller, `resources` route |
| `facet generate policy Product` / `notification OrderShipped` / `listener SendReceipt order.placed` | app/policies (+ ApplicationPolicy, a test), app/notifications, app/listeners |
| `facet generate middleware RequestStamp` | app/middleware, and `Facet.use RequestStamp.new` appended to config/app.rb |
| `facet generate component Card title tone` / `live Counter` | view component (class + template), live component (class + template) |
| `facet generate serializer Product id name` / `validator Email` | app/resources (API resource), app/validators (EachValidator) |
| `facet generate integration_test Checkout` / `system_test Signup` | test/integration, test/system |
| `facet generate admin [Model]` / `facet destroy admin Model` | admin panel resources in `app/admin` and `config/admin.rb` ([admin.md](admin.md)) |
| `facet destroy KIND NAME` | removes what the generator wrote, and its route line |
| `facet build` | release build: whole program, `bin/<app>` (generates the controllers' dispatch into `build/dispatch.rb`); a JavaScript frontend is built once and embedded ([views-and-frontend.md](views-and-frontend.md#javascript-frameworks)) |
| `facet build APP.rb [-o OUT]` | a single-file app (`examples/hello`, `examples/blog`): its controllers' dispatch is generated beside OUT and loaded before its `Facet.run` |
| `facet server` | development build with Spinel's `--incremental` (to `build/<app>-dev`; `bin/<app>` is always a release build), then runs it; with a Vite frontend, also Vite's dev server ([views-and-frontend.md](views-and-frontend.md#development-facet-server)) |
| `facet test` | above |
| `facet db:migrate`, `db:rollback [STEP=n]`, `db:seed`, `db:reset`, `db:status`, `db:version` | also `bin/<app> db:...` in production |
| `facet runner 'puts Note.count'` / `facet runner script.rb args` | compiles the app's code with the script and runs it once |
| `facet credentials:edit`, `credentials:show` | encrypted secrets, below |
| `facet down [--retry N] [--secret S] [--message M] [--allow /prefix]`, `facet up` | maintenance mode, see [deploy.md](deploy.md#maintenance-mode) |
| `facet features`, `features:enable NAME [SCOPE]`, `features:disable`, `features:percentage NAME N`, `features:forget` | feature flags, see [app-services.md](app-services.md#feature-flags) |
| `facet config [ENV]` | the environment's settings and where each value came from (`bin/<app> config` in production); see [Environments](#environments-and-configuration) |
| `facet gems:check [--verbose] [--fast]` | resolves the Gemfile (vendor/gems, Facet's gems/, the local RubyGems install), scans each gem and asks Spinel (a cached probe compile per gem; `--fast` skips it); exit 1 when one is refused or missing ([Gems](#gems)) |
| `facet build --report` | the release build, then the code size Facet, the app and each gem add ([Gems](#gems)) |
| `facet doctor` | Spinel and its revision, `cc`, SQLite, the port, the app's key and tests, the admin panel's resources and access rule |
| `facet console [ENV] [--sandbox]` | IRB with the app's models, on Fluxpinel, see below |

### Rollbacks

Migrations are blocks with no `down`, and Spinel has no eval, so `facet
build` derives the reverse of each migration from its source and compiles
it into the binary: `create_table` -> `DROP TABLE`, `add_column` -> `DROP
COLUMN`, `add_index` -> `DROP INDEX`, in reverse order. For anything else
(`remove_column`, `drop_table`, `execute`), write the reverse as comments;
without them a rollback stops with an error:

```ruby
Facet.migration 20261222160000, "remove body from notes" do
  remove_column :notes, :body
  # down: ALTER TABLE "notes" ADD COLUMN "body" TEXT
end
```

### Seeds

`db/seeds.rb` is compiled into the binary as the body of a method (so it
cannot define classes) and runs with `db:seed` and after `db:reset`.

### Incremental builds

`facet server`, `facet test` and `facet runner` pass `--incremental` to
Spinel: the generated C is cut into units and unchanged units come from
`~/.cache/spinel`. Measured on examples/notes' test binary (85 units): a
rebuild after editing one test hit the cache for all 85 units, and the C
step took 2.6 s instead of ~20 s. Spinel's front end (type inference and C
generation over the whole program) still runs in full, 25–60 s depending on
machine load, so a rebuild is not instant. `FACET_INCREMENTAL=0` turns it
off; `facet build` (release) never uses it, since units do not inline
across each other.

### `facet console`

```
$ facet console                  # development
$ facet console production       # or -e production; DATABASE_URL / DATABASE_PATH as for the app
$ facet console --sandbox        # every change rolled back on exit
Loading development environment (Facet 0.1.0)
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

Rails' console, tinker or iex need code evaluated at run time, which the
binary Spinel compiles cannot do. Three designs were weighed:

* a REPL over a compiled interpreter of a restricted expression language
  (every model method in a generated dispatch table): typed and fast, but
  a new language, not Ruby, and every block (`find_each { }`, `map { }`)
  would need special support;
* recompiling a `facet runner` per line: real Ruby, a minute per line;
* the app's Ruby on Spinel's interpreter, Fluxpinel: real Ruby with
  eval, blocks and IRB, over the same Facet code.

Facet takes the third. `facet console` writes the app's sources as
`facet server` does (`facet build --sources`: preprocessed models, views,
routes, the generated dispatch, well under a second), and starts
Fluxpinel on them with IRB (`fluxpinel -r build/console.rb --irb`).
Facet's native calls (the vendored SQLite, compiled once as a shared
library, the crypto, the JSON escaper) run in the interpreter as their C,
so the console reads and writes the app's database through the same code
the binary uses, PostgreSQL and MySQL included. The interpreter is slower
than the binary, which does not matter at a prompt.

* `--sandbox` (`-s`): one transaction around the session (records' own
  transactions become savepoints), rolled back on exit, as in Rails.
* `app`: requests through the app in process (`app.get`, `app.post
  path, params: {...}`, `app.response`, `app.body`), as an integration
  test makes them.
* `reload!`: writes the sources again and restarts the console.
* Needs Fluxpinel, built once beside Spinel
  (`cd $SPINEL_DIR && make fluxpinel`), or `FACET_INTERPRETER`; `facet
  doctor` reports it. Without it, `facet console` says so and points at
  `facet runner`.
* On a server: run it from the app's source checkout with the
  production environment's variables (`FACET_ENV=production`,
  `DATABASE_URL`). The release binary itself has no console.

## Gems

**Facet supports a gem only if Spinel can compile it into the binary.
Every other gem is refused. No fallback interpreter, no embedded CRuby,
no loading at run time, and no C-extension shims.** `facet build` and
`facet gems:check` refuse a gem that does not compile, naming the file,
line and construct, and Facet's built-in alternative when there is one.

An app can have a Gemfile. `facet build` resolves it from gems already on
the machine (or in the Facet checkout) and compiles them into the binary
with the app. Many gems' jobs are built into Facet (the table below), so
most apps need few or none.

```ruby
# Gemfile
source "https://rubygems.org"

gem "rainbow", "~> 3.1"
gem "word_wrap"
gem "facet-hello"                 # a first-party gem, from Facet's gems/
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

**Gemfile subset.** `source` and `ruby` (ignored), `gem "name"`, with
version requirements (`"~> 1.2"`, `">= 1.0", "< 2"`; `=`, `!=`, `>`,
`>=`, `<`, `<=`, `~>`), `path:`, `require:` (`false`, or the file to
require), `group:` / `groups:`, `group :a, :b do ... end` and
`path "dir" do ... end` blocks. `git:`, `github:` and `gemspec` are not
supported (Facet never fetches; vendor the gem instead). A Gemfile.lock
next to the Gemfile pins the versions it lists. For `facet build APP.rb`
the Gemfile is the one beside APP.rb.

**Groups.** A release build (`facet build`) compiles the default and
`:production` groups; `facet server` (and `facet build --dev`) adds
`:development`, `facet test` adds `:test`. Gems of other groups are not
resolved, checked or compiled into the binary.

**Resolution.** Each gem is looked up, newest matching version first, in
this order:

1. `path:` (the directory given);
2. the app's `vendor/gems/NAME-VERSION/` (or `vendor/gems/NAME/`, its
   version read from its gemspec): an app can pin or patch any gem,
   first-party ones included;
3. Facet's first-party gems, `FACET_HOME/gems/NAME/` in the Facet checkout
   (versioned with Facet itself, so they always match the framework);
4. the local RubyGems install (`gem env gempath`, or
   `FACET_GEM_PATH=dir1:dir2`; `FACET_GEM_PATH=` with nothing skips it):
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

**First-party gems.** What Laravel ships as separate packages becomes a
Facet gem under `gems/facet-NAME/` in the Facet repository (facet-admin,
facet-s3, facet-redis, facet-oauth, ... as features move there; today
`gems/facet-hello` is the example). An app adds `gem "facet-hello"`;
`facet build` finds it in `FACET_HOME/gems/`, checks and compiles it like
any other gem. A first-party gem may use Facet's lib: when the Gemfile
names one, Facet's `lib/` is also a `-I` root, so `require "facet/..."`
in the gem resolves to the very files the app loads (Spinel loads a file
once, whichever way it is named).

**How a gem reaches the binary.** Each resolved gem's require paths
(`lib/`) are passed to Spinel as `-I` feature roots (`docs/require.md`
in Spinel), so a `require "rainbow"` in the app resolves at compile time
and the gem's Ruby is compiled with the app, type-inferred like the app's
own code. The generated manifest (`build/main.rb`) requires the
Gemfile's gems (not their dependencies, not `require: false` ones, not
Spinel's own libraries) right after Facet. The interpreter `facet server`
runs gets `$LOAD_PATH` lines instead. Facet's own `lib/` still requires
no package; only app code (and gems) do.

**The check.** Two passes, and Spinel's is the one that counts:

1. *The source scan* (fast, every build): each gem's entry file and the
   files it reaches by literal `require` / `require_relative` / `autoload`
   (a literal list's `%w[a b].each { |f| require "x/#{f}" }` included),
   plus the gem files the app requires by name, read line by line.
2. *Spinel's verdict*: `facet gems:check` compiles a probe for each
   Gemfile gem: a one-route app that requires it, with the whole of
   Facet's lib, as a real app is (a gem can make Spinel refuse a line
   elsewhere: in Facet's lib or a Spinel package). It is `facet build` in
   a child process with Spinel's `-c` (Spinel's analysis and C
   generation, which is where every refusal is; the C compiler's step is
   left to the real build), about ten seconds per gem. Spinel's refusal
   lines (`spinel: FILE:LINE: ...`) are put on the gem whose directory
   holds FILE; one in Facet's lib or a Spinel package is put on the probed
   gem, saying where it is. Verdicts are cached in
   `~/.cache/facet/gems/` (or `$XDG_CACHE_HOME/facet/gems`,
   `FACET_CACHE_DIR`), keyed by the gem, its dependencies' files, the
   Spinel revision and Facet's lib, so a second check is instant.
   `--fast` skips this pass. A probe proves what requiring the gem
   reaches; a method only the app calls is compiled by the build.

`facet build` runs the scan and reads the cached verdicts (it does not
probe: its own compile is Spinel's verdict on everything), and stops on a
refusal before compiling. When Spinel refuses the build itself, the
refusal lines in a gem's files are mapped back to the gem and printed as
the same report.

A gem is **refused** for:

| Refused | Why |
|---|---|
| a refusal of Spinel's (probe or build), any file:line it names | Spinel cannot compile it: the verdict that stands |
| a C extension (`ext/`, `extensions` in the gemspec, a `.so`/`.bundle` in lib/) | Spinel compiles Ruby, not CRuby's C API, and Facet loads nothing at run time (Spinel's own packages carry a few C libraries, like sqlite3, through its own C-extension layer) |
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
`FACET_GEMS_FORCE=1` lets a build go past the *scan's* refusals (it is a
heuristic over source lines and can be wrong); C extensions and Spinel's
refusals always stop it. `facet gems:check --verbose` lists every finding
(otherwise six of each kind per gem).

**Built in instead.** A gem whose job Facet does gets a note (pure Ruby)
or the alternative with its refusal (C extension):

| Gem | In Facet |
|---|---|
| pg, mysql2, trilogy, sqlite3 | database adapters, built in (`config/database.yml`) |
| bcrypt | `has_secure_password` (Facet's own bcrypt) |
| puma, falcon, unicorn, rack, rackup, nio4r | the server is bin/<app> (event loop, workers, TLS); middleware is `Facet.use` |
| json, oj, multi_json | JSON is built in (`render json:`, `to_json`, `JSON.parse`) |
| redis, redis-client, hiredis | not needed: cache, rate limits, jobs and cable broadcasts use shared memory or the database |
| sidekiq, resque, good_job, delayed_job, solid_queue | Facet jobs (queues, retries, cron, unique jobs, batches) |
| devise, warden, rodauth-rails, omniauth* | `facet generate authentication`, `facet generate oauth` |
| rotp, devise-two-factor, rqrcode, jwt | Facet::TOTP, the QR code service, API tokens |
| pundit, cancancan, action_policy | `facet generate policy` |
| image_processing, mini_magick, ruby-vips | image variants (vips/ImageMagick/sips) |
| aws-sdk-s3 | the S3 service |
| kaminari, pagy, will_paginate, pg_search, ransack, discard, paranoia | pagination, search, soft deletes |
| jbuilder, active_model_serializers, blueprinter | Facet::Resource |
| rack-cors, rack-attack, lograge, dotenv | `Facet.cors`, `rate_limit`, JSON logs, `.env` |
| factory_bot, capybara, rspec-rails, minitest | test/factories.rb, Facet::SystemTest, `facet test` |
| flipper, turbo-rails, importmap-rails, propshaft, view_component, i18n | feature flags, Turbo, import maps, assets, components, i18n |
| nokogiri | no DOM: Facet::RichText.sanitize for HTML, Spinel's REXML for XML |
| rails, activerecord, actionpack, activesupport, ... | Facet is the framework |

**What each gem adds: `facet build --report`.** The release build, then
the code size Facet, the app, Spinel's packages, the runtime and each gem
add:

```
$ facet build app.rb -o build/app --report     # shouty, facet-hello, rainbow
size report for build/app: 2.87 MB (release binary)
  code by origin, from build/report/app-profile (Spinel --profile: the same program, not stripped) and its symbol map:
    C with no Ruby file: Spinel's runtime, glue, Facet's C, SQLite    1.41 MB  60.2%
    Facet (lib/)                                           871.4 KB  36.4%
    gem rainbow 3.1.1                                       41.9 KB  1.7%
    app                                                     31.9 KB  1.3%
    Spinel packages (io)                                     3.8 KB  0.1%
    gem facet-hello 0.1.0                                     896 B  0.0%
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
distance to the next symbol in `nm -n`, and it is counted for the gem
whose directory holds its Ruby file (Facet's lib, the app, Spinel's
packages likewise; C with no Ruby file is the runtime). This is code
only: data, strings and tables are not attributed, and a method Spinel
inlined into its caller counts for the caller (a gem's small methods can
show up as the app's). A build-with/without comparison would catch those
too but takes one full build per gem; the symbol map is exact for what it
counts and costs one extra build.

**Time per gem in telemetry.** With telemetry compiled in (a development
build, or `enabled`, `dashboard` or `prometheus true` in
config/telemetry.rb; `gems true|false` there, or
`FACET_GEM_TELEMETRY=1|0`, decides explicitly), `facet build` writes
`build/gem_telemetry.rb`: for each gem class the manifest loads, a module
of wrappers prepended on it, timing the gem's public methods (bare
`super`, the same parameters: plain Ruby, no run-time metaprogramming).
The outermost call into a gem becomes a `gem NAME` span in the request's
trace and an observation of the summary metric `facet.gem.duration`
(ms, tags `gem` and `route`), shown on the dashboard's Metrics page and
in `GET /facet/metrics` (`facet_gem_duration{gem="rainbow",route="GET /"}`).
A release build without telemetry, or an app without gems, has no
wrappers at all. See docs/telemetry-and-dashboard.md.

**Tried on this machine** (Spinel 76523c459; `facet gems:check` with
its probe, then a single-file app using the gem, `facet build app.rb -o
build/app`, `build/app routes`):

| Gem | Verdict | Why (file:line as reported) | Binary |
|---|---|---|---|
| rainbow 3.1.1 | supported | probe compiles; 2 `method_missing` to check | right: the same ANSI codes as CRuby |
| word_wrap 1.0.0 | supported | probe compiles | right |
| naturally 2.3.0 | supported | probe compiles | right |
| tty-cursor 0.7.1 | supported | probe compiles | right |
| terminal-table 3.0.2 (+ unicode-display_width 2.6.0) | supported | probe compiles; its `%w[...].each { require_relative "./terminal-table/#{f}" }` resolves at compile time | right |
| facet-hello 0.1.0 (first-party) | supported | probe compiles | right |
| unicode-display_width 3.2.0 | refused | its dependency unicode-emoji 4.2.0: `autoload` of a computed path (emoji.rb:61, a generated file picked by `RbConfig`): run-time loading | (built with the earlier, warning-only check: LoadError at run time) |
| rotp 6.4.0 | refused by the build | the probe (requiring it) compiles; a build that calls `ROTP::TOTP#at` is refused in Spinel's own packages/digest/digest.rb:158 ("unsupported equality"), reported as outside the gem's files | (Facet::TOTP is built in) |
| tomlrb 2.0.4 | refused | Spinel: internal error ("a call names the replaced version UploadedFile#size, which no call kept reachable") once it is compiled with Facet | |
| dotenv 3.2.0 | refused | Spinel: dotenv/rails.rb:58 uses Pathname without `require "pathname"` (the file loads because `defined?(Rails)` cannot be folded) | (Facet loads .env itself) |
| babosa 1.0.4 | refused | Spinel: Facet's lib/facet/controller/app.rb:261 (a `respond_to?`-kind reader after babosa's conditional defs), reported against babosa | |
| colored2 3.1.2 | refused | Spinel and the scan: include on a class held in a variable (colored2.rb:6) | |
| tilt 2.10.0 | refused | Spinel: `prepend` of an expression (tilt.rb:28); the scan also: computed require (mapping.rb:342), class_eval of a String variable, `Class.new(variable)` | |
| hashie 5.1.0 | refused | Spinel: define_method in a method body reading its locals (define_accessors.rb:19); the scan: 8 more | |
| mustermann 3.1.1 | refused | the scan: computed require (mustermann.rb:102: pattern types load at run time), `Class.new(superclass.parser)`; Spinel, once `mustermann/sinatra` is required: define_method in a method body (translator.rb:69) | |

So: small, plain gems (string formatting, terminal output, sorting)
compile and run; gems built on run-time loading, run-time class building
or Rails' metaprogramming do not. A gem can also be refused because of
what it does to the whole program (babosa, tomlrb), which only Spinel can
tell: hence the probe.

## Testing Facet itself

`test/run_all.sh` (with `FACET_TEST_PORT`, ports BASE..BASE+49) runs:

1. the black-box HTTP suites: `integration_test.rb` (examples/blog),
   `fullstack_test.rb` (notes), `api_cable_test.rb` (chat);
2. `facet test` in examples/notes (its `test/` folder);
3. `test/unit_framework_test.rb`: Spinel-compiled unit tests of the
   framework in `test/unit/` -- the HTTP parser (pipelining, every split
   point, chunked bodies, trailers, limits, smuggling vectors), the router
   (static table, trie, globs, params, HEAD, `/up`), Params, Response
   serialization, WebSocket framing and the RFC 6455 accept key, hub
   records, inflections, escaping and HMAC vectors, credentials, logging,
   `.env`, and the test DSL. The driver generates the list of tests (as
   `facet test` does), compiles, runs;
4. the feature suites `test/*_feature_test.rb`: `ops_feature_test.rb`
   (`/up`, JSON logs and request ids, log levels, `.env`, `--check`, SIGHUP
   reload with no failed request) and `cli_feature_test.rb` (a scratch app
   through new, generators, `facet test` passing and failing, db tasks,
   runner, credentials, destroy, doctor);
5. `test/fuzz/fuzz.rb`: random and mutated HTTP requests (bit flips,
   inserted tokens such as `Transfer-Encoding: chunked` or huge
   Content-Lengths, truncation, splicing, pipelining, sent in random
   fragments) and WebSocket sessions (reserved opcodes, unmasked frames,
   fragments, huge or truncated lengths, oversized control frames, invalid
   UTF-8, random Action Cable commands) against examples/chat. It fails if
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

`SPINEL_VERSION` holds the Spinel commit Facet is verified against.
`cli/build.sh` and every `facet build` warn when the compiler in use is
another revision (`FACET_SKIP_SPINEL_CHECK=1` silences it); `facet doctor`
reports it.

## Encrypted credentials

`facet credentials:edit` creates `config/master.key` (32 random bytes, hex;
git-ignored) on first use and opens the decrypted
`config/credentials.yml.enc` in `$VISUAL`/`$EDITOR`. The file is AES-256-GCM
(Facet::Crypto, no OpenSSL): `base64(ciphertext)--base64(iv)--base64(tag)`,
the layout Rails uses and the one earlier OpenSSL-based Facet versions
wrote, so existing files open unchanged (`test/unit/crypto_test.rb` opens
one OpenSSL wrote); a wrong key or a modified file is refused. `facet
build` embeds the encrypted file in the binary; at run time the key comes
from `FACET_MASTER_KEY` (or `config/master.key`, or the file named by
`FACET_MASTER_KEY_FILE`). The plaintext is `key: value` lines with one level
of nesting:

```ruby
Facet.credentials[:api_key]
Facet.credentials.dig(:smtp, :password)
Facet.credentials.fetch(:stripe_key)   # raises if missing
```

Only apps with credentials load `facet/credentials`.

## Logging, health check, .env

* `FACET_LOG_LEVEL=debug|info|warn|error` (default `info`, `warn` under
  test). `Facet.logger.info("...")` from app code.
* `FACET_LOG_FORMAT=json`: one JSON object per line
  (`time`, `level`, `pid`, `msg`; request lines add `request_id`, `method`,
  `path`, `query`, `status`, `duration_ms`, `user_agent`).
* Request logging is on in development and with `FACET_LOG=1`. A logged
  request gets an id: the client's `X-Request-Id` if it is a short safe
  token (so a proxy's id carries through), else a new one; the response
  echoes it in `X-Request-Id`.
* `GET /up` answers `200 OK` once the app has booted, for load balancers
  and container health checks. `Facet.health_check "/healthz", body: "ok"`
  in `config/app.rb` (or `health_check ...` inside `Facet.routes`) changes
  it; `Facet.health_check false` removes it; an app route for the same path
  wins.
* **Health probes** (readiness): `Facet.health_check "/up", database: true`
  runs `SELECT 1` on every check, and `Facet.health_probe(:name) { ... }`
  adds checks of your own (a block answering true or false; an exception
  counts as false and is logged):

  ```ruby
  Facet.health_check "/up", database: true
  Facet.health_probe(:cache) { Facet.cache.write("health", 1); true }
  Facet.health_probe(:disk) { File.writable?("storage") }
  ```

  All passing: 200 and the body. Any failing: 503 `FAILED`. A client that
  asks for JSON gets each probe's result and duration:
  `{"status":"ok","checks":{"database":{"status":"ok","ms":0},"cache":{...}}}`
  (never the error text). Apps that declare no probe compile none of this.
* `.env` in the working directory is loaded at boot when `FACET_ENV` is
  `development` (never in production; a release binary with `FACET_ENV`
  unset runs as production), without overriding variables already set,
  and before the environment's config file. `FACET_DOTENV=0` disables it.

## Environments and configuration

`facet new` writes `config/environments/development.rb`, `test.rb` and
`production.rb` (add any other: `staging.rb`). `facet build` compiles all
of them into the binary; at boot the one named by `FACET_ENV` runs,
before Facet itself loads:

| Build | `FACET_ENV` unset means |
|---|---|
| `facet build` (release, `bin/<app>`), `facet build APP.rb` | `production` |
| `facet server`, `facet runner`, `facet routes`, the `db:` tasks | `development` |
| `facet test` | `test` |

The default is written into `FACET_ENV` at boot, so everything that reads
it (the database file, `.env`, error pages, request logs) agrees.

```ruby
# config/environments/production.rb
Facet.configure do |config|
  config.log_level = :info
  config.hosts = ["shop.example.com", ".shop.example.com"]
  config.force_ssl = true
  config.cache_store = :sqlite
  config.action_mailer.delivery_method = :smtp
  config.action_mailer.default_url_options = { host: "shop.example.com" }
end
```

```ruby
Facet.env                 # "production"
Facet.env.production?     # also development?, test?; is?(:staging) for others
Facet.env == "production"
```

**Precedence:** environment variables override config files, which
override Facet's defaults. In development `.env` counts as environment
variables (it is read first). Each setting is one of Facet's existing
knobs, nearly all of them environment variables, and fills its variable
only when the environment has not set it: a server's `FACET_LOG_LEVEL=debug`
beats `config.log_level = :info` without a rebuild. `bin/<app> config`
(`facet config [ENV]` in development) prints every setting, its
variable, its value (secrets filtered) and where the value came from:

```
$ FACET_LOG_LEVEL=debug bin/shop config
environment: production
log_level (FACET_LOG_LEVEL) = debug  -- environment variable
hosts (FACET_HOSTS) = shop.example.com,.shop.example.com  -- config/environments/production.rb
...
```

| Setting | Knob | |
|---|---|---|
| `log_level` | `FACET_LOG_LEVEL` | `:debug`, `:info`, `:warn`, `:error` |
| `log_format` | `FACET_LOG_FORMAT` | `:json` or `:text` |
| `log_requests` | `FACET_LOG` | a line per request (on in development; `false` turns it off there) |
| `log_sql` | `FACET_LOG_SQL` | |
| `show_exceptions` (`consider_all_requests_local`) | `FACET_SHOW_EXCEPTIONS` | exception details in error pages (on in development) |
| `hosts = [...]`, `hosts << "x"` | `FACET_HOSTS` | allowed Host headers; `.example.com` covers subdomains |
| `force_ssl` | `FACET_FORCE_SSL` | HSTS, Secure cookies |
| `trust_proxy`, `proxy_hops` | `FACET_TRUST_PROXY`, `FACET_PROXY_HOPS` | |
| `cache_store` | `FACET_CACHE_STORE` | `:memory` (per process) or `:sqlite` (shared) |
| `asset_host` | `FACET_ASSET_HOST` | prefix of asset URLs in tags (CDN) |
| `public_file_server.headers = {...}` | (no variable) | headers added to every embedded file |
| `action_mailer.delivery_method` | `FACET_MAIL_DELIVERY` | `:log`, `:smtp`, `:file`, `:test` |
| `action_mailer.smtp_settings = { address:, port:, user_name:, password:, tls: }` | `SMTP_HOST`, `SMTP_PORT`, `SMTP_USER`, `SMTP_PASSWORD`, `SMTP_TLS` | keep the password in the environment or credentials |
| `action_mailer.default_url_options = { host: }` | `FACET_MAIL_HOST`, `FACET_HOST` | |
| `action_mailer.show_previews` | `FACET_MAIL_PREVIEWS` | |
| `active_storage.service`, `active_storage.root` | `FACET_STORAGE_SERVICE`, `FACET_STORAGE_PATH` | `:disk` or `:s3` (a config file naming `:s3` compiles the S3 service in) |
| `port`, `bind`, `workers`, `threads` | `PORT`, `HOST`, `FACET_WORKERS`, `FACET_THREADS` | |
| `time_zone` | `TZ` | |
| `database_path`, `database_url` | `DATABASE_PATH`, `DATABASE_URL` | (config/database.yml is also per environment) |
| `migrate_on_boot` | `FACET_MIGRATE` | |
| `session_secure`, `session_expire_after` | `FACET_SESSION_SECURE`, `FACET_SESSION_EXPIRE_AFTER` | |
| `security_headers` | `FACET_SECURITY_HEADERS` | |
| `jobs_inline` | `FACET_JOBS_EAGER` | |
| `cable_origins = [...]` | `FACET_CABLE_ORIGINS` | |
| `set("FACET_ANY_KNOB", value)` | that variable | any other knob of docs/deploy.md |

Environment files hold settings; the rest of the app's setup (middleware,
health probes, `Facet.inertia`, feature flags) stays in `config/app.rb`,
which runs after Facet has loaded. Since the files run before Facet
loads, they can call `Facet.configure` and `Facet.env` and nothing
else of Facet's. A secret never goes in a config file: the binary
carries it (use the environment or encrypted credentials).
