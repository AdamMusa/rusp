# Moving an existing app to Rusp

A Rusp app has the conventional layout: `app/models`, `app/controllers`,
`app/views`, `app/jobs`, `app/mailers`, `app/channels`, `config/routes.rb`,
`config/environments`, `db/migrate`, `lib/tasks`, `test/`. An app with
that layout moves over by copying its directory and going through the
three lists below: the files Rusp does not use, the shapes that work as
they are written, and the few things to edit. Then `rusp check`, which lists everything that stops the build at once
(gems, config files, code Spinel refuses), and `rusp build`.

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
| `Gemfile`, `Gemfile.lock` | keeps them and edits the Gemfile (below); the first build adds `rusp.lock` beside them |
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
(Rusp's settings object and encrypted credentials, the same
`config/credentials.yml.enc` and `config/master.key`), `Rails.env`
(`Rails.env.production?`), `Rails.root` (`Rails.root.join("storage")` is
a path String), `Rails.logger`; `ActiveRecord::Migration[8.0]`
migrations and `db/schema.rb`; `ActiveRecord::RecordNotFound` and the
other error classes; the model, controller, view, mailer and job APIs the
other guides describe; test classes that inherit `ActiveSupport::TestCase`,
`ActionDispatch::IntegrationTest` and `ActionDispatch::SystemTestCase`
(`fixtures :all`, `parallelize` and `driven_by` are accepted and do
nothing: fixtures are loaded for every test, system tests run in process
with no browser), and `test "does a thing" do` blocks.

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
* **Job arguments.** A job's `perform` receives one Hash with String keys
  (the arguments went through JSON): `perform_later("id" => 1)`, then
  `args["id"]`.

## The Spinel lock

The first `rusp build` of a moved app writes `rusp.lock`, which pins the
Spinel revision the app is built with (and, when there is no
Gemfile.lock, the gem versions resolved). Commit it with the app. From
then on every build checks the active Spinel against it and stops on a
mismatch, so a Spinel upgrade on the machine never changes the app by
surprise. To move the app to a newer Spinel deliberately:

```sh
rusp spinel:update          # to the revision this Rusp is verified with
git add rusp.lock && git commit -m "Spinel <rev>"
```

On another machine (a colleague, CI, the build server), `rusp
spinel:install` builds the locked revision once into
`~/.cache/rusp/spinel/`, and the app's builds use it from then on. See
[Pinning Spinel](tooling.md#pinning-spinel).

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
| `bin/ci` | a CI runner script; bin/rusp check and bin/rusp test run in CI ([rusp check](tooling.md#rusp-check)) |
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
