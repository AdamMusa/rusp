# Rusp and the Rails Guides

Rusp follows Rails' conventions, so the [Rails Guides](https://guides.rubyonrails.org/)
are how you learn it: models, migrations, controllers, views, routes, jobs,
mail and channels work the way they describe. This page lists, guide by
guide, only what is different in Rusp, then what Rusp adds. Anything not
mentioned here works as the Rails guide says. Rusp's own guides are the
reference for its APIs and settings.

Each section has a status:

* **Same as Rails**: what the guide teaches works in Rusp.
* **Same, with differences**: the guide applies; the bullets say what does not.
* **Not supported yet**: Rusp has no equivalent.

Three differences apply to every guide:

* **There is no `rails` command.** Every command is a `rusp` command:
  `rusp new`, `rusp server`, `rusp db:migrate` (see [the Command Line](#the-rails-command-line)).
* **The app is compiled.** `rusp build` turns your code and Rusp into one
  native executable with Spinel. Code that makes or looks up methods while
  the program runs cannot be compiled: `define_method`, `method_missing`,
  `send` with a computed name, `eval`, `instance_variable_get`, `constantize`,
  `String#to_sym` on run-time strings. The build stops at each one with its
  `file:line` (see [What Spinel compiles](#spinel-and-its-rules)). Rusp's own
  DSLs (attribute methods, associations, callbacks, route helpers, template
  lookup) are written out as plain Ruby by the build, so they work as usual.
* **Rails' names are aliases.** `ActiveRecord::Base`, `ActiveRecord::Migration`,
  `ActiveModel::*`, `ActionController::Base`/`API`/`Live`, `ActiveJob::Base`,
  `ActionMailer::Base`, `ActionCable::Connection::Base`/`Channel::Base`
  (`ApplicationCable`), `ActiveSupport::TestCase`,
  `ActionDispatch::IntegrationTest`/`SystemTestCase` and `Rails.application`,
  `Rails.env`, `Rails.root` and `Rails.logger` name Rusp's classes, so an
  app's files read as written. Mailboxes inherit from `Rusp::Mailbox`.
* **Form objects.** A plain class with `include ActiveModel::Model` (or
  `API`, `Validations`, `Attributes`) is a model without a table: `rusp
  build` gives it ApplicationRecord as its superclass, so validations,
  errors, callbacks and attribute assignment work as Rails' do.
* **Gems are compiled in.** The Gemfile lists only gems Spinel can compile
  (`rusp gems:check` says which); the database adapters are Rusp's own gems,
  `rusp_sqlite`, `rusp_pg` and `rusp_mysql`.

## Getting Started

[Rails guide: Getting Started](https://guides.rubyonrails.org/getting_started.html). **Same, with differences.**

* Install Spinel and the `rusp` gem: [installation.md](installation.md).
* `rusp new blog` (`--database=postgresql` or `mysql`; `--api`) writes the
  conventional layout, with only the files Rusp reads: `app/`,
  `config/application.rb`, `config/routes.rb`, `bin/rusp`, `bin/dev`, a
  Gemfile with the adapter gem, `public/`, `test/`. It downloads nothing.
  `bin/rusp` is the app's command; there is no `bin/rails`, and no
  `bin/setup`: `rusp check --fix` installs the toolchain, once.
* `rusp check --fix`, `bin/rusp generate scaffold Post title:string body:text`,
  `bin/dev`: `rusp server` runs the app on Spinel's interpreter and reloads
  it on every change; `rusp db:migrate`, `test`, `console` and `runner` run
  on it too, so nothing is compiled until `rusp build`
  ([tooling.md](tooling.md#development-commands-fluxpinel-nothing-compiled)).
* SQLite is compiled into the binary; there is no separate database server to install.
* Moving an existing app: [migrating.md](migrating.md).

## Active Record Basics

[Rails guide: Active Record Basics](https://guides.rubyonrails.org/active_record_basics.html). **Same, with differences.**

* A model's primary key is an integer `id`: no composite keys, no
  `self.primary_key = "uuid"` (associations accept `primary_key:`).
* `datetime`, `date` and `time` columns read as UTC text
  (`"2026-12-22 10:00:00"`, what a `Time` prints with `to_s`/`to_fs(:db)`),
  not `Time` objects; comparisons and ordering work on the text.
  `Rusp::I18n.l` and `Rusp.to_time` format and parse. Automatic timestamps
  keep microseconds in `datetime(6)` columns (the default for new columns,
  as in Rails 7+; a `datetime` with no precision stores whole seconds),
  which `cache_version` uses; readers show the second.
* JSON writes datetimes as ISO 8601 with milliseconds, as Rails does;
  `Rusp.json_time_format = :db` in `config/app.rb` writes the stored text
  ([data-layer.md](data-layer.md#json)).
* Decimals are Floats; there is no BigDecimal.
* Unselected attributes read as `nil` (no `MissingAttributeError`).
* SQLite, PostgreSQL and MySQL through the `rusp_sqlite`, `rusp_pg` and
  `rusp_mysql` gems (not `sqlite3`, `pg`, `mysql2` or `trilogy`, which are
  C extensions): [data-layer.md](data-layer.md#postgresql-and-mysql).

## Active Record Migrations

[Rails guide: Migrations](https://guides.rubyonrails.org/active_record_migrations.html). **Same, with differences.**

* `class CreatePosts < ActiveRecord::Migration` (a `[8.0]` version tag is accepted and ignored).
* Migrations are compiled into the binary: `bin/<app> db:migrate` runs
  them on a server, and `db:schema:load` loads the `db/schema.rb` of the build.
* `t.references`, `t.timestamps`, `add_reference`, `add_foreign_key` and
  `create_join_table` have Rails' defaults: a reference is nullable with
  no foreign key unless `null: false` / `foreign_key: true` say so, a
  foreign key has no ON DELETE action unless `on_delete:` names one, and
  timestamps are `NOT NULL`.
* `comment:` and `scale:` are accepted and ignored on SQLite, and so is
  `precision:` except on `datetime` (`datetime(6)` by default, plain
  `datetime` with `precision: 0`); decimals are stored as REAL.
* For `remove_column`, `drop_table` or `execute` in a migration without
  `down`, write the reverse as `# down: SQL` comments ([tooling.md](tooling.md#rollbacks)).

## Active Record Validations

[Rails guide: Validations](https://guides.rubyonrails.org/active_record_validations.html). **Same, with differences.**

* Every built-in validator and option is supported; `message:` cannot be a Proc.
* `errors.messages` and `errors.details` are keyed by the attributes as
  declared (Symbols); `errors.to_h` uses String keys.
* For params outside a model, `Rusp::Validator` adds rule-based validation
  ([data-layer.md](data-layer.md#validating-params-ruspvalidator)).

## Active Record Callbacks

[Rails guide: Callbacks](https://guides.rubyonrails.org/active_record_callbacks.html). **Same, with differences.**

* `after_commit` runs once per save, not once per record per transaction.
* Blocks and lambdas given to callbacks become methods at build time, so
  they cannot use local variables of the class body.

## Active Record Associations

[Rails guide: Associations](https://guides.rubyonrails.org/association_basics.html). **Same, with differences.**

* `inverse_of:` must be declared; inverses are not detected automatically.
* Association extensions (`has_many :x do ... end`, `extend:`) cannot be
  compiled: write a scope or a class method.
* `dependent: :destroy_async` destroys at once.
* `dependent:` runs after the model's own `before_destroy` callbacks
  (declare those with `prepend: true` to run them first).

## Active Record Query Interface

[Rails guide: Query Interface](https://guides.rubyonrails.org/active_record_querying.html). **Same, with differences.**

* `extending` cannot be compiled (it adds methods to a relation at run time).
* `includes` always preloads with separate queries; conditions on the
  included table need `joins`. `joins` does not alias tables.
* `explain` is SQLite's `EXPLAIN QUERY PLAN`; `optimizer_hints` is accepted and ignored.
* `lock` takes no row locks on SQLite (it locks the database file);
  isolation levels are ignored.
* `upsert_all` with `on_duplicate:` raw SQL is not supported.
* A scope body that returns `nil` returns `nil`, not `all`.
* Everything else, method by method: [data-layer.md](data-layer.md#differences-from-the-rails-guides).

## Layouts and Rendering

[Rails guide: Layouts and Rendering](https://guides.rubyonrails.org/layouts_and_rendering.html). **Same, with differences.**

* Templates are ERB: `.html.erb`, `.text.erb` (mail) and `.turbo_stream.erb`.
  Other formats render from the action (`render json:`, `render plain:`);
  there are no Jbuilder, Builder, Haml or Slim templates.
* Templates are compiled into the binary by `rusp build`.
* View helpers shared by templates go on `Rusp::Controller` (a file in
  `app/helpers` reopening it). `helper_method`, `helper` and
  `add_flash_types` are accepted and do nothing: a view renders with its
  controller as its context, and every module of `app/helpers` is in every view.
* Rusp adds view components and live components: [views-and-frontend.md](views-and-frontend.md).

## Action View Form Helpers

[Rails guide: Form Helpers](https://guides.rubyonrails.org/form_helpers.html). **Same, with differences.**

* `form_with` (model, url, scope, nested `fields_for`) and the builder's
  fields: text, text area, password, email, telephone, URL, search, number,
  range, color, date, time, datetime, file, hidden, check box, radio button,
  `select`, `collection_select`, `label`, `submit`, errors.
* Not supported yet: `form_tag`/`form_for` and the `*_tag` helpers,
  `collection_check_boxes`, `collection_radio_buttons`,
  `grouped_collection_select`, `date_select`/`time_select`, month and week fields.

## Action Controller Overview

[Rails guide: Action Controller Overview](https://guides.rubyonrails.org/action_controller_overview.html). **Same, with differences.**

* `rescue_from` takes `with:`; the block form is not supported.
* `params.expect` is not supported yet; use `params.require(...).permit(...)`.
* Signed and encrypted cookies use Rusp's format (AES-256-GCM).
  `Rusp::RailsCompat.enable!` reads and writes the cookie and signed-id
  formats of an existing Rails app, to take over its users' sessions.
* Streaming with `ActionController::Live` and server-sent events:
  [http-and-files.md](http-and-files.md#streaming-responses).

## Rails Routing from the Outside In

[Rails guide: Routing](https://guides.rubyonrails.org/routing.html). **Same, with differences.**

* `rusp routes` lists them.
* Not supported: engines and `mount`, custom URL helpers (`direct`, `resolve`).
* Request constraints accept `Rusp::RouteConstraint` objects and lambdas;
  API versions can be matched from headers (`api_version 2 do ... end`):
  [http-and-files.md](http-and-files.md#routing).

## Action Mailer Basics

[Rails guide: Action Mailer Basics](https://guides.rubyonrails.org/action_mailer_basics.html). **Same, with differences.**

* Mailers inherit from `ActionMailer::Base` (`Rusp::Mailer`); templates, layouts, attachments,
  `deliver_now` and `deliver_later` work as in Rails.
* Delivery is chosen with `RUSP_MAIL_DELIVERY` (`smtp`, `log`, `file`, `test`)
  or `Rusp.mail_delivery :ses / :postmark / :resend / :sendgrid / :mailgun`:
  [views-and-frontend.md](views-and-frontend.md#mail).
* Previews are served at `/rusp/mailers` (`RUSP_MAIL_PREVIEWS=1` in production).
* Not supported yet: interceptors and observers.

## Action Mailbox Basics

[Rails guide: Action Mailbox Basics](https://guides.rubyonrails.org/action_mailbox_basics.html). **Same, with differences.**

* Mailboxes inherit from `Rusp::Mailbox` and are routed with
  `Rusp.mailbox_routing` instead of `routing` in `ApplicationMailbox`.
* Ingresses: the relay, Mailgun, Postmark and SendGrid:
  [views-and-frontend.md](views-and-frontend.md#inbound-email-mailboxes).

## Active Job Basics

[Rails guide: Active Job Basics](https://guides.rubyonrails.org/active_job_basics.html). **Same, with differences.**

* Jobs inherit from `ActiveJob::Base` (`Rusp::Job`). `perform_later(user,
  "note", notify: true)` hands `perform(user, note, notify: false)` the same
  arguments, a record found again by its class and id, as Active Job does;
  Symbols and Symbol keys inside them come back as Strings (they go through
  JSON). A Hash given alone, `perform_later("user_id" => 1)`, reaches
  `perform(args)` as that Hash (Rusp's own form).
* Tests: `assert_enqueued_with(job:, args:)`, `assert_enqueued_jobs`,
  `perform_enqueued_jobs`, `assert_performed_with`, and `travel_to`,
  `travel`, `freeze_time` (Time.now is frozen there until `travel_back` or
  the end of the test).
* The queue is Rusp's own, in the app's database (or Redis with
  `Rusp.job_queue :redis`); there are no other queue adapters.
* The job runner is a process the binary supervises; there is no separate worker to run.
* Rusp adds unique jobs, batches, chains and a scheduler:
  [app-services.md](app-services.md#jobs-and-queues).

## Action Cable Overview

[Rails guide: Action Cable Overview](https://guides.rubyonrails.org/action_cable_overview.html). **Same, with differences.**

* Same channel API (`subscribed`, `stream_from`, `stream_for`, `transmit`,
  `reject`, actions called with `perform`) and the `actioncable-v1-json`
  protocol, so Action Cable clients connect unchanged. The server is
  Rusp's own, on the same event loops as HTTP.
* `ApplicationCable::Connection` and `ApplicationCable::Channel` work as
  written, `identified_by` included (the build makes the names readable in
  every channel).
* `ActionCable.server.broadcast("chat:1", message)` or
  `Rusp.broadcast("chat:1", message)`. Across servers:
  `Rusp.cable_adapter :database` or `:redis`, or `config/cable.yml`.
* Rusp adds presence: [app-services.md](app-services.md#presence).
* Details: [views-and-frontend.md](views-and-frontend.md#websocket-channels).

## Active Storage Overview

[Rails guide: Active Storage Overview](https://guides.rubyonrails.org/active_storage_overview.html). **Same, with differences.**

* `has_one_attached`, `has_many_attached`, signed URLs, direct uploads and
  the disk, S3, Google Cloud Storage, Azure and mirror services.
* Several files attach with `photos.attach_all(files)`; uploaded files come
  from `params.require(:user).file(:avatar)` / `.files(:photos)`.
* Variants are `variant(resize: "100x100", format: "webp")`, made by Rusp's
  own image code inside the binary (PNG, JPEG, GIF and lossless WebP; no
  lossy WebP or HEIC, no image tool to install), on the first request in
  the worker that serves it, then cached.
* Not supported yet: analyzers (image dimensions, video previews).
* [http-and-files.md](http-and-files.md#stored-files-ruspstorage).

## Action Text Overview

[Rails guide: Action Text Overview](https://guides.rubyonrails.org/action_text_overview.html). **Same, with differences.**

* `has_rich_text` stores sanitized HTML in the model's own column;
  `f.rich_text_area` is Rusp's own small editor, not Trix.
* Not supported yet: embedded attachments.
* [views-and-frontend.md](views-and-frontend.md#rich-text).

## Caching with Rails

[Rails guide: Caching](https://guides.rubyonrails.org/caching_with_rails.html). **Same, with differences.**

* Fragment caching (`cache`, nesting, `render ..., cached: true`),
  recyclable keys (`cache_key`, `cache_version` from `updated_at` to the
  microsecond), `touch:` cascades, `fresh_when` (records, lists, `etag:`),
  `stale?` and `expires_in` (`stale_while_revalidate:`, `stale_if_error:`)
  work as in Rails. `Rusp.cache` replaces `Rails.cache`, with `fetch`
  (`expires_in:`, `version:`, `race_condition_ttl:`, `force:`, `skip_nil:`),
  `read`/`write`/`delete`/`exist?`, `read_multi`/`write_multi`/`fetch_multi`,
  `increment`/`decrement` and `clear`.
* Stores: memory (the default, per worker; an explicit write, delete or
  clear in one worker makes the others miss), SQLite (in its own file,
  shared by the workers), Redis (shared by servers). No memcached, no
  `delete_matched`.
* A fragment key holds a digest of all of `app/` instead of each template's
  dependency digest, and a cached block's CSRF token is each viewer's own.
* The ETag of `fresh_when`/`stale?` also covers the build and the session.
* `cache_page` is Rusp's own: whole responses kept per worker, gzipped
  once, invalidated by any commit to the database.
* [caching.md](caching.md).

## Securing Rails Applications

[Rails guide: Security](https://guides.rubyonrails.org/security.html). **Same, with differences.**

* CSRF protection, sessions, strong parameters, secure headers, CSP and
  host authorization are on as the guide describes; the settings are
  `Rusp.*` calls and `RUSP_*` variables ([settings.md](settings.md)).
* HTTP parsing, TLS, crypto and JSON are Rusp's own code, not OpenSSL or
  gems; [security.md](security.md) is the threat model and what each defends.

## Testing Rails Applications

[Rails guide: Testing](https://guides.rubyonrails.org/testing.html). **Same, with differences.**

* `rusp test` runs `test/**/*_test.rb` unchanged on Spinel's interpreter
  (nothing is compiled), with Minitest's assertions and output, in random
  order (`--seed N`).
  `Minitest::Test`, `ActiveSupport::TestCase`,
  `ActionDispatch::IntegrationTest`, `ActionController::TestCase` and
  `ActionDispatch::SystemTestCase` are Rusp's test classes; `test "..."
  do`, `setup`/`teardown` blocks, `assert_select`, `assert_difference`
  and `assert_changes` (strings too), `assert_enqueued_jobs` and the URL
  helpers work. `gem "minitest"` in the test group is accepted.
* A test method must be defined in the class that runs it; inherited test methods do not run.
* System tests drive the page without a browser (`driven_by` is accepted
  and ignored), so JavaScript does not run.
* Fixtures work as in Rails; factories are built in (`Rusp.factory`).
* Not supported: RSpec, parallel testing (`parallelize` is accepted and
  ignored; the tests of one program run in one process).
* [tooling.md](tooling.md).

## Configuring Rails Applications

[Rails guide: Configuring](https://guides.rubyonrails.org/configuring.html). **Same, with differences.**

* `config/application.rb` (`class Application < Rusp::Application`),
  `config/environments/<env>.rb` and `config/initializers/*.rb` work as in
  Rails: a new app's `config/application.rb` is the module and its
  Application class, code that sets things up goes in
  `config/initializers/*.rb`, the health check is Rails' `get "up" =>
  "rusp/health#show", as: :rusp_health_check` line in `config/routes.rb`,
  and who may use the built-in tools is said in the routes (`authenticate
  :user, ->(u) { u.admin? } do mount Rusp::Jobs => "/jobs" end`,
  [modules.md](modules.md)). `config.*` settings Rusp has (`hosts`, `force_ssl`, `time_zone`,
  `log_level`, `action_mailer.delivery_method`, `active_storage.service`
  and more) take effect; others are commented out by the build, with a
  warning. Environment variables override both; `rusp config [ENV]` shows
  each value and where it came from.
* Rusp's own settings are `Rusp.*` calls in those files
  (`Rusp.storage_service :s3`, `Rusp.content_security_policy "..."`), and
  every environment variable is listed in [settings.md](settings.md).
* `RUSP_ENV` is the environment; a release binary starts in `production`
  when it is unset ([tooling.md](tooling.md#environments-and-configuration)).

## The Rails Command Line

[Rails guide: the Command Line](https://guides.rubyonrails.org/command_line.html). **Same, with differences.**

There is no `rails` or `bin/rails` command: each one has a `rusp` command
of the same name. Status: **same** (same name and options), **alias** (the
Rails name or option was added to a Rusp command), **added** (done by
Rusp), **pointer** (nothing to do in a Rusp app: the command prints one
line saying what to use instead, and exits 0). The full list is
`test/fixtures/rails_commands.txt`, run by `test/rails_commands_feature_test.rb`.

| Rails | Rusp | Status |
|---|---|---|
| `rails new NAME` | `rusp new NAME` | same |
| `rails new --database=X` / `-d X` | `rusp new NAME -d postgresql` (`mysql`, `sqlite3`; `mariadb-*` is mysql) | alias |
| `rails new --api` | `rusp new NAME --api` | same |
| `rails new --skip-git` (`-G`), `--skip-docker`, `--skip-ci`, `--skip-test` (`-T`), `--skip-javascript` (`-J`), `--skip-hotwire`, `--skip-active-record` (`-O`) | the same options: those files are left out | added |
| `rails new` other `--skip-*`, `--minimal` | accepted; a note says a fresh Rusp app has none of those files | pointer |
| `rails new -j esbuild` (`--javascript`) | import maps; a note: a Vite frontend goes in `frontend/` | pointer |
| `rails new -m`, `--dev`/`--edge`/`--main`, `-n`, `-r`, `--devcontainer`, `--package-manager` | a note each | pointer |
| `rails server` (`s`) `-p`, `-b` | `rusp server -p PORT -b HOST` | same |
| `rails server -e ENV`, `-d`, `-P FILE` | `rusp server -e ENV`; `-d` runs it in the background (`log/<env>.log`, `tmp/pids/server.pid`) | added |
| `rails server -u`, `-c`, `-C` | a note each | pointer |
| `rails console` (`c`) `--sandbox`, `-e` | `rusp console [ENV] --sandbox` (on Fluxpinel) | same |
| `rails generate` (`g`), `rails destroy` (`d`) | `rusp generate`, `rusp destroy` | same |
| generators: scaffold, model, controller, migration, resource, mailer, job, channel, authentication, system_test, integration_test, task | the same names | same |
| generators: application_record, helper, mailbox, scaffold_controller, script, stimulus | the same names | added |
| generators: active_record:application_record | `rusp generate application_record` | alias |
| generators: benchmark, generator, jbuilder, active_record:multi_db, test_unit:* | one line each | pointer |
| fields `name:type:index`, `:uniq`, `name:index`, `references`/`belongs_to` | the same syntax | same / added |
| field types `digest`, `token`, `rich_text`, `attachment(s)`, `references{polymorphic}` | `has_secure_password`, `has_secure_token`, `has_rich_text`, `has_one_attached`/`has_many_attached`, `polymorphic: true` | added |
| generator options `--skip-routes`, `--skip-migration`, `--skip-test`/`--no-test-framework`, `--skip-fixture`, `--skip-template-engine`, `--parent`, `--force` | the same options | added |
| `--skip` (`-s`); `--pretend` (`-p`) | existing files are never overwritten; `--pretend` prints one line and generates nothing | same; pointer |
| `rails db:create`, `db:drop`, `db:migrate`, `db:rollback`, `db:migrate:redo`, `db:migrate:up`, `db:migrate:down`, `db:migrate:status`, `db:reset`, `db:seed`, `db:setup`, `db:prepare`, `db:version`, `db:schema:load`, `db:schema:dump` | the same names after `rusp` (also `bin/<app> db:...` on a server) | same |
| `rails db:migrate:reset`, `db:system:change --to=X` | the same names | added |
| `rails db:seed:replant` | `rusp db:reset` | alias |
| `rails db:encryption:init`, `db:fixtures:load`, `db:environment:set`, `db:schema:cache:dump`/`clear`, `db:test:prepare` | one line each | pointer |
| `rails routes` | `rusp routes` | same |
| `rails routes -g`, `-c`, `-E`, `-u`; `rails unused_routes` | the same options; `rusp unused_routes` | added |
| `rails runner` | `rusp runner` (`r`) | same |
| `rails runner -e ENV`, `rails runner -` | the same | added |
| `rails credentials:edit`, `credentials:show` | the same names, the same files (`config/credentials.yml.enc`, `config/master.key`, `RAILS_MASTER_KEY`) | same |
| `rails credentials:edit --environment X` (`-e X`), `credentials:show -e X` | the same: `config/credentials/X.yml.enc` with `config/credentials/X.key` | same |
| `rails credentials:diff --enroll`, `--disenroll` | the same (`.gitattributes`, the `rails_credentials` git diff driver) | same |
| `rails credentials:fetch PATH` | the same | same |
| `rusp credentials:keys` | every value's path | added |
| `rails encrypted:edit`, `encrypted:show` | one line each | pointer |
| `rails dbconsole` (`db`) | `rusp dbconsole` | same |
| `rails dbconsole -e`, `--mode`, `--header` | the same | added |
| `rails test` (`t`) `FILE:LINE`, `-n` | `rusp test` (runs system tests too) | same |
| `rails test:system`, `test:models`, `test:controllers`, ... (one folder each) | the same names | added |
| `rails test:all`, `test:db` | `rusp test` | alias |
| `rails about`, `notes` (`-a`), `stats`, `secret`, `log:clear`, `tmp:clear`, `middleware`, `initializers`, `time:zones`, `boot` | the same names | added |
| `rails restart`, `tmp:create`, `plugin new`, `app:update`, `app:template`, `dev:cache`, `devcontainer`, `zeitwerk:check`, `query` | one line each | pointer |
| `rails assets:precompile`, `assets:clobber`, `assets:clean`, `assets:reveal` | one line each (`rusp build` embeds the assets) | pointer |
| `rails cache_digests:*`, `importmap:install`, `javascript:install`, `yarn:install`, `stimulus:*`, `turbo:*`, `action_text:*`, `action_mailbox:*`, `active_storage:install` | one line each | pointer |
| `rails NAME`, `rake NAME` (a task of `lib/tasks`) | `rusp NAME` or `rusp task NAME`; `rusp tasks` lists them | same |
| `rails version`, `rails help` | `rusp version`, `rusp help` | same |

And commands Rails does not have:

| Rusp | |
|---|---|
| `rusp build` | compiles the app to one executable, `bin/<app>` (`--report`: the size the app and each gem add) |
| `rusp export DIR` | writes the app out as a static site |
| `rusp config [ENV]` | the settings of an environment and where each value came from |
| `rusp gems:check` | which of the Gemfile's gems Spinel can compile into the binary |
| `rusp supervisor` | the running server's supervision tree |
| `rusp down`, `rusp up` | maintenance mode |
| `rusp check` | checks the toolchain (Spinel at the pinned revision, Fluxpinel, the C compiler, SQLite) and that the app builds, without writing a binary; `--fix` sets the toolchain up; `--json` for tools ([tooling.md](tooling.md#rusp-check)) |
| `rusp doctor` | the same as `rusp check` |
| `rusp upgrade [VERSION]` (`rusp update`) | moves the app to another Rusp version with its Spinel; `--dry-run` first; going back is immediate ([tooling.md](tooling.md#rusp-upgrade)) |
| `rusp spinel:install [REV]`, `rusp spinel:update [REV]` | builds the Spinel `rusp.lock` pins; moves the lock to another revision, rebuilds and tests ([tooling.md](tooling.md#pinning-spinel)) |

* `rusp console` runs the app on Spinel's interpreter, Fluxpinel, which `rusp check --fix` installs with Spinel; it is the rusp_console gem's (development group).
* rubocop and brakeman: `rusp lint` (the rusp_linter gem) checks for what Spinel cannot compile, security basics and leftovers, with `--fix`.
* On a server, the binary runs its own tasks: `bin/<app> db:migrate`, `bin/<app> down`.
* [tooling.md](tooling.md#the-cli).

## The Asset Pipeline

[Rails guide: the Asset Pipeline](https://guides.rubyonrails.org/asset_pipeline.html) and
[Working with JavaScript](https://guides.rubyonrails.org/working_with_javascript_in_rails.html). **Same, with differences.**

* `app/assets/<kind>/` (served at `/assets/`) and `public/` are embedded in
  the binary and fingerprinted, as Propshaft does; there is no
  `assets:precompile` to run.
* Import maps work as in Rails 8 (`config/importmap.rb`,
  `javascript_importmap_tags`; Turbo and Stimulus are vendored).
* JavaScript bundling: a Vite frontend (`frontend/` with its
  `package.json`) is built once by `rusp build` with the machine's Node or
  Bun and embedded, so the server needs no Node; `vite_*` helpers, Inertia
  and single-page apps work on it ([views-and-frontend.md](views-and-frontend.md#a-vite-frontend)).
* Tailwind CSS as tailwindcss-rails has it: `rusp build` runs the Tailwind
  CLI into `app/assets/builds/tailwind.css` and `rusp server` its watcher
  ([views-and-frontend.md](views-and-frontend.md#tailwind-css)).
* Not supported: Sprockets, Sass, and jsbundling's esbuild or Bun scripts.
* [views-and-frontend.md](views-and-frontend.md#assets).

## Debugging Rails Applications

[Rails guide: Debugging](https://guides.rubyonrails.org/debugging_rails_applications.html). **Same, with differences.**

* There is no `debug` or `byebug` breakpoint in a compiled app.
* Development shows exception pages; `RUSP_LOG_LEVEL=debug` and
  `RUSP_LOG_SQL=1` log more; `rusp console` evaluates code against the
  app's database.

## Rails Internationalization (I18n) API

[Rails guide: I18n](https://guides.rubyonrails.org/i18n.html). **Same, with differences.**

* `config/locales/*.yml`, `t`, `l`, lazy lookup, interpolation, `*_html`
  keys and pluralization work as in Rails; the YAML is compiled into the
  binary at build time.
* Plural rules cover English-like, French and Portuguese, and
  Japanese, Chinese and Korean forms.
* [views-and-frontend.md](views-and-frontend.md#i18n).

## Credentials

[Rails guide: Custom Credentials](https://guides.rubyonrails.org/security.html#custom-credentials). **Same.**

* The files are Rails' own: `config/credentials.yml.enc` with
  `config/master.key`, and per environment
  `config/credentials/production.yml.enc` with
  `config/credentials/production.key`, in ActiveSupport::EncryptedFile's
  format (AES-128-GCM, a Marshal-serialized YAML string). A file
  `bin/rails credentials:edit` wrote opens in `rusp credentials:edit`, and
  the other way round; an existing app's files work as they are.
* `RAILS_MASTER_KEY` (or `RUSP_MASTER_KEY`) wins over any key file; the
  environment's own file wins over the main one in that environment.
* `rusp credentials:edit [-e ENV]` opens `$VISUAL` or `$EDITOR`, creates
  the key (git-ignored) and the file on first use; `credentials:show`,
  `credentials:fetch`, `credentials:diff --enroll` as in Rails.
* `Rails.application.credentials` and `Rusp.credentials`: `[:key]`,
  `credentials[:aws][:access_key_id]`, `dig(:aws, :access_key_id)`,
  `fetch`, `keys`, `to_h`, `aws.access_key_id`, `api_key!`, `api_key?`;
  `config.require_master_key = true` stops the boot without the key.
* Values have their YAML types, as `YAML.unsafe_load` gives them
  (`port: 5432` is an Integer, `yes` is true, `:fast` a Symbol, a list an
  Array, a nested mapping indexes like a Hash). Timestamps and dates stay
  Strings. Method access (`credentials.aws`) is generated by `rusp build`
  for the names the app's code calls, typed from the decrypted files.
* [tooling.md](tooling.md#encrypted-credentials).

## Deploying

[Rails guide: Getting Started](https://guides.rubyonrails.org/getting_started.html) (deploying). **Same, with differences.**

* There is no Puma, Kamal or container image to build: `rusp build`
  writes one executable, and deploying is copying it to the server and
  running it under a supervisor such as systemd.
* `SIGHUP` reloads a new build without dropping a request.
* [deploy.md](deploy.md).

## New in Rusp

What Rails does not have.

### One native binary

`rusp build` compiles your app and Rusp into one executable, SQLite
included: no Ruby, gems or system libraries on the server. Deploying is
copying it; `SIGHUP` checks the new build (`--check`), re-executes it on
the same listening socket and lets in-flight requests finish on the old
workers. [deploy.md](deploy.md)

### Spinel and its rules

Spinel compiles the whole program ahead of time, so the build refuses
runtime metaprogramming in app code before compiling anything, one line
per use:

```
app/models/post.rb:12: define_method is runtime metaprogramming, which Spinel cannot compile (see docs/data-layer.md, "Limits of the data layer")
```

Rusp is verified with one Spinel revision (`SPINEL_VERSION`, printed by
`rusp --version`; `rusp doctor` checks it). Libraries have to be code
Spinel compiles: Ruby without runtime metaprogramming and without C
extensions. Services outside the core ship as first-party integrations,
compiled in only when the app names them. [integrations.md](integrations.md),
[data-layer.md](data-layer.md#limits-of-the-data-layer)

### Supervision

The binary is its own process manager: a master process forks the
workers (one non-blocking event loop each, started as load grows and
stopped when idle) and a job runner, and restarts any that crashes, with
backoff. A crash only affects the requests that worker was serving. Apps
add their own supervised children (`Rusp.supervise`), and `rusp supervisor`
shows the running tree.
[fault-tolerance.md](fault-tolerance.md), [deploy.md](deploy.md#zero-downtime-deploys-sighup)

### Live views

Views and components that keep their state on the server, like Phoenix
LiveView: an event arrives over the WebSocket, the server sends only the
slots of the template that changed, the page updates in place; live
navigation, streams, forms, JS commands and hooks.
[views-and-frontend.md](views-and-frontend.md#live-views-rusplive)

### The dashboard and the admin panel

A telemetry dashboard (requests, traces, database, sockets, cache, logs,
errors, jobs) at `/dashboard`, a job monitor at `/jobs`, a mail inbox at
`/mail` (development) and an admin panel for your models at `/admin`, each
a mount line in `config/routes.rb`; the admin's access is
`app/controllers/admin/application_controller.rb`, as an
`Admin::ApplicationController` is in a Rails app.
[modules.md](modules.md), [telemetry-and-dashboard.md](telemetry-and-dashboard.md),
[admin.md](admin.md)

### Presence

Who is connected to a channel, with join and leave updates pushed to
every subscriber, replicated across the workers without a database write.
[app-services.md](app-services.md#presence)

### Built in, where Rails uses gems

Authentication with OAuth, two-factor and magic links
(`rusp generate authentication`), authorization policies, pagination,
soft deletes, full-text search, feature flags, notifications, webhooks,
batches and chains of jobs, view components, an OpenAPI document, Markdown
rendering and syntax highlighting. [app-services.md](app-services.md),
[data-layer.md](data-layer.md), [api.md](api.md),
[views-and-frontend.md](views-and-frontend.md)

### Performance settings

Workers, event loops, connection limits, timeouts, memory recycling and
the database's write handling are environment variables, each in
[settings.md](settings.md); [deploy.md](deploy.md) has the production
settings.
