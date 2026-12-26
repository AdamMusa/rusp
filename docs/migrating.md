# Moving an existing app to Rusp

A Rusp app has the conventional layout: `app/models`, `app/controllers`,
`app/views`, `app/jobs`, `app/mailers`, `app/channels`, `config/routes.rb`,
`config/environments`, `db/migrate`, `lib/tasks`, `test/`. An app with
that layout, a Rails app for one, moves over with one command, `rusp
convert` (next section); the sections after it are what the command does
and what is left for a human: the files Rusp does not use, the shapes
that work as they are written, and the few things to edit.

## `rusp convert`

```
rusp convert PATH/TO/RAILS_APP PATH/TO/NEW_APP [--force] [--no-check]
```

(`rusp migrate-from-rails` is the same command.) It writes a new Rusp app
in `NEW_APP` and never changes `RAILS_APP`. `NEW_APP` must be missing or
empty; `--force` writes over the files of a directory that has some.

1. **A fresh app.** `NEW_APP` starts as what `rusp new` writes (named
   after the directory), so `bin/rusp`, the credentials, the error pages
   and anything else the app has no version of come from Rusp.
2. **The app's own code and data are copied:** `app/` (models,
   controllers, views, helpers, jobs, mailers, channels, assets,
   javascript, components), `config/routes.rb`, `config/locales`,
   `config/environments`, the initializers Rusp can run, `config/database.yml`,
   `storage.yml`, `cable.yml`, `cache.yml`, `queue.yml`, `importmap.rb`,
   `db/migrate`, `db/schema.rb`, `db/seeds.rb`, `lib/` (and `lib/tasks`
   when it has tasks), `public/`, `test/` (fixtures included),
   `vendor/javascript`, the app's own scripts in `bin/` and `script/`, and
   its documentation (`README.md`, `docs/`). The app's version of a file
   replaces the one `rusp new` wrote, except for `Dockerfile`,
   `.dockerignore`, `.gitignore` and a stock `bin/setup` / `bin/dev`.
   No empty folder and no `.keep` is copied.
3. **Left out, each with its reason in the report:** what only the old
   stack reads (`config.ru`, `config/boot.rb`, `config/environment.rb`,
   `config/puma.rb`, bootsnap and spring files, `Rakefile`, `bin/rails`,
   `bin/rake`, `bin/bundle`, `Procfile`, `Gemfile.lock`, `.ruby-version`),
   tool configuration (RuboCop, Brakeman, bundler-audit, Thruster, Kamal,
   CI), Solid Cache/Queue/Cable schemas and `config/recurring.yml`,
   Jbuilder templates, `app/views/pwa`, `public/assets` (precompiled),
   `node_modules`, `vendor/bundle`, and the contents of `tmp/`, `log/`
   and `storage/` (copy `storage/` yourself to keep the data). The
   credentials file is left out too: Rails encrypts it with a 128-bit key
   and Marshal, Rusp with a 256-bit key and YAML, so the values move by
   hand (`bin/rails credentials:show`, then `rusp credentials:edit`).
4. **Mechanical rewrites, never application logic:**

   | File | Rewrite |
   |---|---|
   | `config/application.rb` | `require` lines (boot, `rails/all`, `Bundler.require`) removed; `< Rails::Application` becomes `< Rusp::Application`; settings Rusp has kept, the others removed (with the comment lines above them) and listed |
   | `config/environments/*.rb` | `Rails.application.configure do` becomes `Rusp.configure do \|config\|`; same filtering (the `tmp/caching-dev.txt` toggle goes too); Rusp's defaults for the environment are added for settings the file does not make |
   | `config/initializers/*.rb` | same filtering; an initializer is left out (and named under "Needs a human") when nothing is left, when it uses a hook Rusp has no counterpart for (`ActiveSupport.on_load`, `to_prepare`, `after_initialize`, `Dir[...]` requires), configures Active Storage's or Action Text's classes, or configures a gem the Gemfile no longer has |
   | `db/migrate/*.rb`, `db/schema.rb` | `ActiveRecord::Migration[x.y]` / `Schema[x.y]` lose the version tag |
   | `config/routes.rb` | the `rails/health#show` route is commented out (`GET /up` is built in) |
   | `config/database.yml` | the databases of Solid Cache, Queue and Cable are removed |
   | `config/importmap.rb` | a pin to a file that is not in `app/javascript` or `vendor/javascript` is vendored from the gem of the local install that ships it (stimulus, turbo, actioncable); otherwise the pin is commented out and listed |
   | `test/test_helper.rb` | `ENV["RAILS_ENV"]`, `require_relative "../config/environment"`, `require "rails/test_help"` removed |
   | `*.rb`, `*.rake` | `require` lines of the framework and the bundle removed |
   | `bin/*`, `script/*`, `*.md` | `bin/rails X`, `rails X`, `rake X`, `bundle exec rails X` become `bin/rusp X` (`db:prepare` is `db:migrate`, `test:system` is `test`, ...); a command with no counterpart is left and listed |

5. **The Gemfile.** Gems Rusp has built in are removed, each listed with
   what replaces it: `rails` and its parts, `puma`, `pg`, `mysql2`,
   `sqlite3` (the database is the built-in adapter `config/database.yml`
   selects), `bcrypt`, `propshaft`, `sprockets`, `importmap-rails`,
   `turbo-rails`, `stimulus-rails`, `solid_*`, `bootsnap`, `tzinfo-data`,
   and the development tools (`debug`, `web-console`, RuboCop, Brakeman,
   `capybara`, `selenium-webdriver`, `kamal`, `thruster`). Gems whose job
   Rusp does under its own API are commented out with a `# rusp:` note
   naming it: `devise` (`rusp generate authentication`), `sidekiq` and
   `resque` (Rusp jobs), `kaminari` and `pagy` (pagination), `pundit`
   (policies), `jbuilder` (`Rusp::Resource`), `redis`, `image_processing`,
   ... Every other gem goes through `rusp gems:check`'s resolver, scan and
   Spinel probe: kept when Spinel compiles it, commented out with the
   reason otherwise (not installed, a C extension, a plugin that depends
   on a part of Rails, a `git:` source, a Spinel refusal). Group blocks
   left empty go, and so do `ruby` and `git_source` lines.
6. **The check.** `rusp build` runs on the result (`--no-check` skips it).
   Its problems, and what the conversion found in the code (calls into the
   gems that were commented out, `.haml` / `.slim` templates, scripts that
   load `config/environment`, `lib/` files nothing requires),
   are listed as file:line with the construct and a suggested fix.
7. **The report.** `NEW_APP/CONVERSION.md` has a summary table, "Needs a
   human" (the build's problems grouped by kind, then the conversion's
   findings), every rewritten file with what changed, the Gemfile's
   kept / removed / commented gems, the settings removed (file:line of the
   old app), every path left out with its reason, the files where Rusp's
   own version was kept, the copied files by folder, and the next steps.
   The terminal gets the same counts and the first items.

```
$ rusp convert ~/src/blog ~/src/blog-rusp
...
Converted to /Users/me/src/blog-rusp (the old app is unchanged):
  49 files converted automatically (38 copied, 11 rewritten)
  32 left out, 5 replaced by Rusp's own
  Gemfile: 0 kept, 21 removed (built in), 2 commented out
  33 settings Rusp does not use, removed
  rusp build: builds
Report: /Users/me/src/blog-rusp/CONVERSION.md
$ cd ~/src/blog-rusp && bin/rusp db:migrate && bin/rusp server
```

What `rusp convert` does not do: port code that calls a gem it commented
out, turn the Content-Security-Policy or CORS DSL into `Rusp.content_security_policy`
or `Rusp.cors`, move credentials, or rewrite `.haml` / `.slim` / Jbuilder
templates. Those are the "Needs a human" lines. `test/convert_feature_test.rb`
converts `test/fixtures/rails_app` and builds and serves the result.

What does not move is what an ahead-of-time compiled program cannot do:
code evaluated or loaded at run time, and gems Spinel cannot compile
(see [Gems](tooling.md#gems): `rusp gems:check` says which, file by file).

## Files Rusp does not use

| An app that has | Does |
|---|---|
| `config.ru` | deletes it: `bin/<app>`, the binary `rusp build` writes, is the server |
| `config/puma.rb` | deletes it: workers, threads and the port are `RUSP_WORKERS`, `PORT` and the settings of [deploy.md](deploy.md) |
| `config/boot.rb`, `config/environment.rb` | deletes them: `rusp build` loads the app in its own order (core, gems, integrations, `config/application.rb`, initializers, models, controllers, routes) |
| `Rakefile` | deletes it: the tasks of `lib/tasks/*.rake` run with `rusp task NAME` (below) |
| `bin/rails`, `bin/rake` | replaces them with the `rusp` command (`rusp server`, `rusp console`, `rusp db:migrate`, `rusp test`, `rusp task`) |
| `bin/setup`, `bin/dev` | keeps its own or takes the ones `rusp new` writes; `rusp server` builds, runs and reloads |
| `config/spring.rb`, `config/bootsnap` settings, `tmp/cache` | deletes them: there is nothing to preload or cache, the app is compiled |
| `Gemfile`, `Gemfile.lock` | keeps them and edits the Gemfile (below) |
| `.ruby-version` | may keep it: the app is compiled by Spinel, and Ruby is needed only to run the test suites of Rusp itself |

## What works as written

These shapes compile and run unchanged (`test/compat_feature_test.rb`
builds an app with every one of them):

```ruby
# config/routes.rb
Rails.application.routes.draw do
  resources :notes
  root "pages#home"
end

# config/application.rb
module Shop
  class Application < Rails::Application
    config.time_zone = "UTC"          # moved into the build's settings
  end
end

# config/environments/production.rb
Rails.application.configure do
  config.log_level = :info
end

# app/models/application_record.rb
class ApplicationRecord < ActiveRecord::Base
  primary_abstract_class
end

# app/controllers/application_controller.rb
class ApplicationController < ActionController::Base
end

# app/jobs/application_job.rb
class ApplicationJob < ActiveJob::Base
end

# app/mailers/application_mailer.rb: its subclasses inherit `default from:` and the layout
class ApplicationMailer < ActionMailer::Base
  default from: "shop@example.com"
  layout "mailer"
end

# app/channels/application_cable/connection.rb
module ApplicationCable
  class Connection < ActionCable::Connection::Base
    identified_by :current_user       # current_user also reads in every channel

    def connect
      self.current_user = User.find_by(id: cookies.signed[:user_id]) || reject_unauthorized_connection
    end
  end
end

# app/channels/application_cable/channel.rb
module ApplicationCable
  class Channel < ActionCable::Channel::Base
  end
end

# app/channels/chat_channel.rb
class ChatChannel < ApplicationCable::Channel
  def subscribed
    stream_from "chat"
  end

  def speak(data)
    ActionCable.server.broadcast("chat", { "from" => current_user.name, "body" => data["body"] })
  end
end
```

Also: `Rails.application.config` and `Rails.application.credentials`
(Rusp's settings object and encrypted credentials: `config/credentials.yml.enc`
and `config/master.key` in Rusp's format, see step 3 above), `Rails.env`
(`Rails.env.production?`), `Rails.root` (`Rails.root.join("storage")` is
a path String), `Rails.logger`; `ActiveRecord::Migration[8.0]`
migrations and `db/schema.rb`; `ActiveRecord::RecordNotFound` and the
other error classes; the model, controller, view, mailer and job APIs the
other guides describe; test classes that inherit `ActiveSupport::TestCase`,
`ActionDispatch::IntegrationTest` and `ActionDispatch::SystemTestCase`
(`fixtures :all`, `parallelize` and `driven_by` are accepted and do
nothing: fixtures are loaded for every test, system tests run in process
with no browser), and `test "does a thing" do` blocks.

What a Rails 8 scaffold writes works too: `params.expect(:id)` and
`params.expect(post: [:title, :body])` (`require` + `permit`),
`form.textarea` and `form.checkbox`, `<%= notice %>` and `<%= alert %>`,
`csp_meta_tag`, `stylesheet_link_tag :app` (every stylesheet under
`app/assets`), and in `ApplicationController` `allow_browser versions:
:modern` and `stale_when_importmap_changes`, which are accepted and do
nothing (every browser is served; the import map changes only with a new
build).

The settings files (`config/database.yml`, `storage.yml`, `cable.yml`,
`cache.yml`, `queue.yml`) and `config/initializers/` are read by `rusp
build`; [tooling.md](tooling.md#the-apps-layout) lists what each setting becomes, and the
build reports a setting it does not support.

## Tasks: `lib/tasks/*.rake`

```ruby
# lib/tasks/shop.rake
namespace :shop do
  desc "Counts the notes"
  task count: :environment do
    puts "notes: #{Note.count}"
  end

  task restock: [:count] do
    Product.where(stock: 0).each { |p| RestockJob.perform_later("id" => p.id) }
    Rake::Task["shop:count"].invoke
  end
end
```

```
$ rusp tasks
rusp shop:count    # Counts the notes
rusp shop:restock  # (no description) lib/tasks/shop.rake:7
$ rusp shop:count          # or: rusp task shop:count
notes: 12
```

The rake files are compiled with the app, as `rusp runner` compiles a
script (`build/rake_tasks.rb`): each task is a method whose body is the
task's block as written, so helper methods and constants of the files
work. Read: `namespace :x do`, `desc "..."`, `task :name do`,
`task name: :environment do` (the app is always loaded), `task name:
[:a, :b]` (prerequisites run first, each once), a task with no block,
`Rake::Task["x"].invoke`. Task arguments (`task :x, [:arg]`) are not:
read `ENV["ARG"]` instead. The words after the task name are its `ARGV`.

## What to edit

* **The Gemfile.** Keep only gems Spinel can compile into the binary;
  most of what an app's Gemfile lists is built into Rusp, and `rusp
  gems:check` names the built-in feature for each (database adapters,
  the server, jobs, cache, cable, authentication, storage, pagination...).
  A gem with a C extension, or one that evaluates or loads code at run
  time, is refused with the file and line ([Gems](tooling.md#gems)).
* **`test/test_helper.rb`.** Take the one `rusp new` writes: lines that
  require the test framework or the environment have nothing to load.
* **Code evaluated at run time.** `eval`, `instance_eval` of a String,
  `send` of a name made at run time, `method_missing`-based DSLs on
  objects the compiler cannot trace: the build reports them, and the fix
  is the literal form (a `case` over names, a block). See Spinel's
  limitations, which `rusp build` quotes in its errors.
* **Files loaded at run time.** `require` of a computed path, or a
  directory of plugins loaded by name: require them literally.
* **Standard-library classes.** `StringIO`, `Date`, `Time.parse`,
  `URI`, `CGI`, `Shellwords`, `Pathname`, `BigDecimal`, `Forwardable`,
  `SimpleDelegator`, `Tempfile`, `FileUtils`, `Timeout`, `IPAddr`, `CSV`,
  `StringScanner` work without a `require`, as they did in the old app:
  `rusp build` requires the package for each one the app's code names.
  `JSON`, `Base64`, `Digest` and `SecureRandom` are Rusp's own and `Set`
  is Spinel's: always there.
* **`lib/`.** It is a require root, as in the old app: `require
  "restricted_http/private_network_guard"` finds
  `lib/restricted_http/private_network_guard.rb`. Only `app/` is loaded
  by itself, so a lib file is compiled in when something requires it;
  constants that were autoloaded from `lib/` need that `require`.
* **Job arguments.** A job's `perform` receives one Hash with String keys
  (the arguments went through JSON): `perform_later("id" => 1)`, then
  `args["id"]`.

## Generators

`rusp generate` writes files in these same places, so new code and moved
code look alike: `scaffold` (model, migration, controller, views, route,
`test/models`, `test/controllers`, `test/system`, `test/fixtures`),
`model`, `controller` (with `test/controllers`), `mailer` (a subclass of
`ApplicationMailer`, its views, `test/mailers`; `application_mailer.rb`
and the mailer layouts when missing), `job` (a subclass of
`ApplicationJob`; `application_job.rb` when missing), `channel` (a
subclass of `ApplicationCable::Channel`, `test/channels`;
`app/channels/application_cable/*` when missing). `rusp destroy` removes
what each wrote.

## Paths `rusp new` does not write

`rusp new` writes the conventional layout path for path
(test/fixtures/conventional_app_paths.txt, checked by
test/layout_feature_test.rb). These paths of that layout it leaves out;
an app moving over can delete them:

| Path | Why |
|---|---|
| `.github/dependabot.yml` | CI configuration for the gem bundle's tools |
| `.github/workflows/ci.yml` | CI configuration for the gem bundle's tools |
| `.rubocop.yml` | a linter of the interpreter's toolchain |
| `.ruby-version` | no interpreter version: Spinel compiles the app |
| `Rakefile` | tasks run through rusp (lib/tasks) |
| `app/views/pwa/manifest.json.erb` | Rusp compiles HTML, text and Turbo Stream templates; a manifest goes in public/ |
| `app/views/pwa/offline.html.erb` | part of the progressive web app files above |
| `app/views/pwa/service-worker.js` | part of the progressive web app files above; a script goes in public/ |
| `bin/brakeman` | a scanner of the gem bundle |
| `bin/bundler-audit` | a scanner of the gem bundle (rusp gems:check checks the Gemfile) |
| `bin/ci` | a CI runner script; bin/rusp test runs the tests |
| `bin/rails` | bin/rusp is the app's command |
| `bin/rake` | tasks run through bin/rusp |
| `bin/rubocop` | a linter of the interpreter's toolchain |
| `bin/thrust` | an HTTP proxy for an app server; the binary serves directly |
| `config.ru` | the binary is the server |
| `config/boot.rb` | rusp build loads the app in its own order |
| `config/bootsnap.rb` | a load-time cache; nothing is loaded at run time |
| `config/bundler-audit.yml` | a scanner of the gem bundle |
| `config/ci.rb` | a CI runner's configuration |
| `config/environment.rb` | rusp build loads the app in its own order |
| `config/initializers/assets.rb` | asset versions: Rusp fingerprints each file by its content |
| `config/initializers/filter_parameter_logging.rb` | no parameter filter setting |
| `config/initializers/inflections.rb` | no inflection rules setting |
| `config/puma.rb` | the binary is the server |
| `public/406-unsupported-browser.html` | served for a browser-version gate Rusp does not have |
| `test/controllers/.keep` | the generated test/controllers/pages_controller_test.rb is there instead |
| `app/javascript/controllers/application.js` | installer; the Stimulus library is not vendored |
| `app/javascript/controllers/hello_controller.js` | installer; a Stimulus example |
| `config/recurring.yml` | installer; recurring jobs are config/schedule.rb |
| `db/cache_schema.rb` | installer; Rusp creates its cache table itself |
| `db/queue_schema.rb` | installer; Rusp creates its job tables itself |
| `db/cable_schema.rb` | installer; Rusp creates its broadcast table itself |
| `bin/jobs` | installer; the job runner is part of the binary |

Files whose contents differ though the path is the same: `config/routes.rb`
(`Rusp.routes do`; the other form is accepted), `config/application.rb` (its
class inherits `Rusp::Application`), the environment files (only settings Rusp
has), `bin/setup` and `bin/dev` (they call `bin/rusp`), `Gemfile` (no
framework gems), `test/test_helper.rb`, and `app/controllers/application_controller.rb`
(`protect_from_forgery` is written out). `rusp new` also writes a start page
(`pages#home`, its view and test) and `config/telemetry.rb`, which have no
counterpart.
