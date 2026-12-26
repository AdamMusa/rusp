# Moving an existing app to Rusp

A Rusp app has the conventional layout: `app/models`, `app/controllers`,
`app/views`, `app/jobs`, `app/mailers`, `app/channels`, `app/javascript`,
`config/routes.rb`, `config/environments`, `config/initializers`,
`db/migrate`, `lib/tasks`, `test/`. An app with that layout moves over by
copying its directory, deleting the files Rusp does not use, and going
through the shapes that work as written and the few things to edit.
Then `rusp check`, which lists everything that stops the build at once
(gems, config files, code Spinel refuses), and `rusp build`.

What does not move is what an ahead-of-time compiled program cannot do:
code evaluated or loaded at run time, and gems Spinel cannot compile
(see [Gems](tooling.md#gems): `rusp gems:check` says which, file by file).

## Commands

Every command of a Rusp app is a `rusp` command (`bin/rusp`, which `rusp
new` writes); the app has no other command-line entry point.

| An app's | Rusp |
|---|---|
| `bin/rails new APP` | `rusp new APP` (`--api` for a JSON backend) |
| `bin/rails server` (`s`) | `rusp server` (`s`): builds, runs and reloads on every change |
| `bin/rails console` (`c`) | `rusp console` (`c`) |
| `bin/rails generate` (`g`), `destroy` (`d`) | `rusp generate` (`g`), `rusp destroy` (`d`) |
| `bin/rails db:migrate`, `db:rollback`, `db:seed`, `db:reset` | the same names: `rusp db:migrate`, ... |
| `bin/rails db:prepare`, `db:setup`, `db:create`, `db:drop` | the same names |
| `bin/rails db:schema:load`, `db:schema:dump`, `db:migrate:status` | the same names |
| `bin/rails dbconsole` | `rusp dbconsole` (`db`): sqlite3, psql or mysql |
| `bin/rails routes` | `rusp routes` |
| `bin/rails test` | `rusp test` |
| `bin/rails runner` | `rusp runner` |
| `bin/rails credentials:edit` | `rusp credentials:edit` (`credentials:show`) |
| `bin/rails assets:precompile` | nothing to run: `rusp build` fingerprints and embeds the assets |
| `bin/rake NAME`, `bin/rails NAME` (a task of `lib/tasks`) | `rusp NAME` or `rusp task NAME`; `rusp tasks` lists them |
| | `rusp build`: the whole app as one binary to deploy |
| | `rusp gems:check`: which gems Spinel compiles into the binary |
| | `rusp check` (`rusp doctor`): the toolchain, and does the app build? `--fix` sets the toolchain up |
| | `rusp upgrade [VERSION]`: the app to another Rusp version, with its Spinel |
| | `rusp spinel:install`, `rusp spinel:update [REV]`: the Spinel of `rusp.lock` |

## Files Rusp does not use

An app moving over deletes `config.ru`, `config/puma.rb`, `config/boot.rb`,
`config/environment.rb`, `config/bootsnap.rb`, `Rakefile`, `bin/rails`,
`bin/rake` and the other scripts of `bin/` that start an interpreter, and
the configuration of tools that check a gem bundle. The binary is the
server and loads nothing at run time, so there is nothing to boot, preload
or cache; `rusp` is the command, and `rusp task` runs `lib/tasks`. `rusp
new` itself writes only the files a fresh app uses (the build reads them,
the app runs them, or a developer needs them on day one): no empty folders
(Rusp creates `log/`, `tmp/`, `storage/` and `db/` when it first writes
there), no files that would only restate a default (`config/database.yml`
for SQLite,
the environment files, `cable.yml`, `cache.yml`, `queue.yml` are read when
an app writes them), and no base class before its first subclass (`rusp
generate job` writes `application_job.rb`, `rusp generate mailer` writes
`application_mailer.rb` and the mailer layouts, `rusp generate task` the
first `lib/tasks` file). test/fixtures/conventional_app_paths.txt records
every path of the conventional layout and what `rusp new` does with it,
each with its reason.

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

* **The database gem.** `sqlite3`, `pg`, `mysql2` and `trilogy` are C
  extensions Spinel cannot compile; `rusp_sqlite`, `rusp_pg` and
  `rusp_mysql` take their place (`rusp gems:check --fix` rewrites the line,
  and adds the gem of an adapter config/database.yml uses).
* **The Gemfile.** Keep only gems Spinel can compile into the binary;
  most of what an app's Gemfile lists is built into Rusp, and `rusp
  gems:check` names the built-in feature for each (database adapters,
  the server, jobs, cache, cable, authentication, storage, pagination...).
  A gem with a C extension, or one that evaluates or loads code at run
  time, is refused with the file and line ([Gems](tooling.md#gems)).
* **`test/test_helper.rb`.** Delete its lines that require the test
  framework or the environment (there is nothing to load; `rusp test`
  loads the file, when there is one, before the tests), or the whole file.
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

On another machine (a colleague, CI, the build server), `rusp check
--fix` builds the locked revision once into `~/.cache/rusp/spinel/`, and
the app's builds use it from then on. See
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
