# Moving an existing app to Rusp

A Rusp app has the conventional layout: `app/models`, `app/controllers`,
`app/views`, `app/jobs`, `app/mailers`, `app/channels`, `app/javascript`,
`config/routes.rb`, `config/environments`, `config/initializers`,
`db/migrate`, `lib/tasks`, `test/`. An app with
that layout, a Rails app for one, moves over with one command, `rusp
convert` (next section); the sections after it are what the command does
and what is left for a human: the files Rusp does not use, the shapes
that work as they are written, and the few things to edit. Then `rusp
check` lists everything that still stops the build at once (gems, config
files, code Spinel refuses).

## `rusp convert`

```
rusp convert PATH/TO/RAILS_APP PATH/TO/NEW_APP [--force] [--no-check] [--verbose]
```

(`rusp migrate-from-rails` is the same command.) It writes a new Rusp app
in `NEW_APP` and never changes `RAILS_APP`. A missing or empty `NEW_APP`
becomes the app. An existing directory with files in it is where the app
goes, as with `cp` and `mv`: `rusp convert . ~/code` writes
`~/code/<the app's name>` (`<name>-rusp` when that is the app itself).
`--force` writes over the files of `NEW_APP` itself instead.

1. **A fresh app.** `NEW_APP` starts as what `rusp new` writes (named
   after the directory), so `bin/rusp`, the credentials, the error pages
   and anything else the app has no version of come from Rusp.
   An app with no users gets none either: the new app is what `rusp new
   --skip-auth` writes (no users table, sign-in pages or their tests).
   An app with its own users (`app/models/user.rb`, a `create_users`
   migration or an `Authentication` concern, as `bin/rails generate
   authentication` writes them) keeps its own sign-in: the new app is
   what `rusp new --skip-auth` writes, so there is no second users table,
   no second set of sign-in controllers and views, and the admin panel
   (when the routes mount it) is behind HTTP Basic (`config/admin.rb`).
   An app whose users sign in with Devise (`devise :database_authenticatable`
   in `app/models/user.rb`, `devise_for :users`) gets Rusp's own
   authentication in Devise's place, at Devise's paths and route names:
   * the `devise` call becomes Rusp's User model (`Rusp::SecurePassword`,
     its sessions; the password length from Devise's initializer), and a
     migration renames `encrypted_password` to `password_digest` (both are
     bcrypt, so existing passwords still sign in; a `config.pepper` does
     not carry over);
   * `devise_for :users` becomes Rusp's sign-in, sign-up and password
     routes at `/users/sign_in`, `/users/sign_up` and `/users/password`,
     under Rusp's names and Devise's (`new_user_session_path`,
     `user_session_path`, `destroy_user_session_path`,
     `new_user_registration_path`, `user_registration_path`,
     `new_user_password_path`, `user_password_path`); the sign-in form
     takes Devise's `user[email]` fields too;
   * `authenticate_user!` becomes `require_authentication`,
     `user_signed_in?` `authenticated?` (`current_user` is the same);
     `devise_parameter_sanitizer`'s sign-up keys are permitted by the
     registrations controller; Devise's messages and the statuses of its
     `config.responder` are kept, and so are Devise's redirect hooks
     (`after_sign_in_path_for`, `after_sign_up_path_for`,
     `after_sign_out_path_for`, `stored_location_for`): an app's own
     override in its controllers still decides where a user goes;
   * in tests, `Devise::Test::IntegrationHelpers` becomes `SignInHelpers`
     (`sign_in user`, `sign_out`, in `test/test_helper.rb`), and the users
     fixtures' `encrypted_password` becomes `password_digest`;
   * the app's own Devise pages (`app/views/devise/sessions/new`,
     `registrations/new`, `passwords/new`, and the shared partials they
     render) replace Rusp's, with Devise's names mapped (`resource` →
     `@user`, `session_path(resource_name)` → `user_session_path`,
     `devise_mapping.registerable?` → what the model has,
     `minimum_password_length` → the initializer's setting; an `if`
     on a module that is gone is dropped); a page that still names what
     has no counterpart (omniauth providers) keeps Rusp's;
   * Devise's gem, initializer, locale file and its other views, and
     controllers that subclass Devise's, are left out. What Rusp's
     authentication does not do (`:lockable`, `:timeoutable`,
     `:omniauthable`, the options of `devise_for`) is listed in the report.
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
   No empty folder and no `.keep` is copied. Jbuilder templates
   (`*.json.jbuilder`, the JSON views of a scaffold) are copied as they
   are: `rusp build` compiles them, and the `jbuilder` gem line goes.
3. **Left out, each with its reason in the report:** what only the old
   stack reads (`config.ru`, `config/boot.rb`, `config/environment.rb`,
   `config/puma.rb`, bootsnap and spring files, `Rakefile`, `bin/rails`,
   `bin/rake`, `bin/bundle`, `Procfile`, `Gemfile.lock`, `.ruby-version`),
   tool configuration (RuboCop, Brakeman, bundler-audit, Thruster, Kamal,
   CI), Solid Cache/Queue/Cable schemas and `config/recurring.yml`,
   Active Storage's migrations (`*.active_storage.rb`: Rusp creates its
   own `storage_blobs` and `storage_attachments` tables),
   `app/views/pwa` (unless the routes serve it: `rails/pwa#manifest` is
   Rusp's PWA controller too, and `rusp-offline` is pinned for its service
   worker), `public/assets` (precompiled),
   `node_modules`, `vendor/bundle`, and the contents of `tmp/`, `log/`
   and `storage/` (copy `storage/` yourself to keep the data). The
   credentials are copied as they are (`config/credentials.yml.enc`,
   `config/master.key`, `config/credentials/*`): Rusp reads Rails' format,
   so `rusp credentials:show` prints them in the new app. Without a
   `config/master.key` in the old app, put the key in `RAILS_MASTER_KEY`.
4. **Mechanical rewrites, never application logic:**

   | File | Rewrite |
   |---|---|
   | `config/application.rb` | `require` lines (boot, `rails/all`, `Bundler.require`) removed; `< Rails::Application` becomes `< Rusp::Application`; settings Rusp has kept, the others removed (with the comment lines above them) and listed; the code paths (`config.paths`, `autoload_paths`, `autoload_lib`) stay as written: `rusp build` reads them |
   | `config/environments/*.rb` | `Rails.application.configure do` becomes `Rusp.configure do \|config\|`; same filtering (the `tmp/caching-dev.txt` toggle goes too); where `rusp new` wrote the environment's file, its settings are added for those the app's file does not make |
   | `config/initializers/*.rb` | same filtering; an initializer is left out (and named under "Needs a human") when nothing is left, when it uses a hook Rusp has no counterpart for (`ActiveSupport.on_load`, `to_prepare`, `after_initialize`, `Dir[...]` requires), configures Active Storage's or Action Text's classes, or configures a gem the Gemfile no longer has |
   | `config/routes.rb` | the `rails/health#show` route points at Rusp's health check, keeping its name (`rails_health_check_path`); `cable "/cable"` is added when the app has channels or Turbo Stream broadcasts (Rails mounts Action Cable there by itself) |
   | `config/database.yml` | the databases of Solid Cache, Queue and Cable are removed |
   | `config/importmap.rb` | a pin to a file that is not in `app/javascript` or `vendor/javascript` is vendored from the gem of the local install that ships it (stimulus, turbo, actioncable); otherwise the pin is commented out and listed |
   | `test/test_helper.rb` | `ENV["RAILS_ENV"]`, `require_relative "../config/environment"`, `require "rails/test_help"` removed |
   | `*.rb`, `*.rake` | `require` lines of the framework and the bundle removed |
   | `bin/*`, `script/*`, `*.md` | `bin/rails X`, `rails X`, `rake X`, `bundle exec rails X` become `bin/rusp X` (`db:prepare` is `db:migrate`, `test:system` is `test`, ...); a command with no counterpart is left and listed |

5. **The Gemfile.** A database driver gem becomes Rusp's adapter gem
   (`sqlite3` → `rusp_sqlite`, `pg` → `rusp_pg`, `mysql2` and `trilogy`
   → `rusp_mysql`), and the adapter gem `config/database.yml` needs is
   added when missing (`rusp gems:check --fix` does the same). Gems Rusp
   has built in are removed, each listed with what replaces it: `rails`
   and its parts, `puma`, `bcrypt`, `propshaft`, `sprockets`, `importmap-rails`,
   `turbo-rails`, `stimulus-rails`, `solid_*`, `bootsnap`, `tzinfo-data`,
   and the development tools (`debug`, `web-console`, RuboCop, Brakeman,
   `capybara`, `selenium-webdriver`, `kamal`, `thruster`). Rusp is
   batteries-included, so no gem stands in for one it cannot compile: a
   gem whose job a Rusp tool does is dropped for that tool, and the report
   names it: `devise` (Rusp's authentication, as above, or `rusp generate
   authentication`), `sidekiq`, `good_job` and `resque` (Rusp jobs),
   `mission_control-jobs` (the job monitor), `avo`, `activeadmin`,
   `administrate` and `rails_admin` (the admin panel), `letter_opener`
   (the dev mailbox at `/mail`), `tailwindcss-rails` (Tailwind is built
   in), `kaminari` and `pagy` (pagination), `pundit` (policies),
   `jbuilder` (`Rusp::Resource`), `redis`, `image_processing`, ... A route
   that mounted such a gem's engine (`mount MissionControl::Jobs::Engine`,
   `mount Sidekiq::Web`, `mount_avo`, `mount Avo::Engine`,
   `ActiveAdmin.routes(self)`, `mount LetterOpenerWeb::Engine`) mounts
   Rusp's tool at the same path, and `delivery_method = :letter_opener`
   becomes `:inbox`. Pagy's calls become Rusp's pagination:
   `@pagy, @posts = pagy(Post.all, limit: 10)` is
   `@posts = (Post.all).page(params[:page]).per(10)` (and `@pagy = @posts`),
   `pagy_nav(@pagy)` is `paginate(@pagy)`, `@pagy.pages` / `.count` /
   `.page` / `.next` / `.prev` are `total_pages` / `total_count` /
   `current_page` / `next_page` / `prev_page`, and the page size defaults
   to the app's `Pagy::DEFAULT[:limit]`. ViewComponent's components
   become Rusp's: `< ViewComponent::Base` is `< Rusp::Component`,
   `helpers.x` is `x`, a template's `<%= content %>` is `<%= yield %>`;
   slots (`renders_one`, `renders_many`) and `with_collection_parameter`
   are listed. Every other gem goes through `rusp gems:check`'s
   resolver, scan and Spinel probe: kept when Spinel compiles it, dropped
   otherwise, with the reason (not installed, a C extension, a plugin that
   depends on a part of Rails, a `git:` source, a Spinel refusal) and the
   places the app used it, as a manual step. Group blocks
   left empty go, and so do `ruby` and `git_source` lines. Rusp's
   development gems (`rusp_linter`, `rusp_console`, `rusp_lsp`: `rusp lint`,
   `rusp console`, `rusp lsp`) go in the `group :development` block, which
   is added when none is left, as `rusp new` writes it.
   An app tested with RSpec gets its specs as tests `rusp test` runs
   (`rspec-rails`, `factory_bot_rails` and `shoulda-matchers` leave the
   Gemfile): `spec/models/book_spec.rb` is `test/models/book_test.rb`
   (`spec/requests` goes to `test/integration`), `RSpec.describe Book` is
   `class BookTest < ActiveSupport::TestCase` (`type: :request`:
   `ActionDispatch::IntegrationTest`), nested `describe` / `context`
   groups are flattened into the tests' names, `let` is a method made once
   per test (a nested group's `let` of the same name wins), `before` /
   `after` / `let!` run for the tests of their group, and the matchers are
   assertions: `eq`, `be`, `be_nil`, `be_<predicate>`, `include`, `match`,
   `contain_exactly`, `have_attributes`, `all`, `satisfy`,
   `change { }.by / from / to` (and `.and` compounds), `raise_error`,
   `have_http_status`, `redirect_to`, `have_enqueued_job`, shoulda's
   `validate_presence_of`, `validate_inclusion_of`, `belong_to` /
   `have_many`, and one-liners (`it { should be_valid }`, `is_expected`).
   FactoryBot's factories become `Rusp.factory` in `test/factories/`
   (`sequence`, `association`, nested factories as parents, a trait as a
   factory of its own: `create(:book, :classic)` is
   `create(:book_classic)`). A test that uses what has no Minitest form
   here (RSpec mocks, shared examples, an unknown matcher, `xit`) is kept
   with a `skip` naming it, and "Needs a human" lists it.
6. **The check.** `rusp build` runs on the result (`--no-check` skips it).
   Its problems, and what the conversion found in the code (calls into the
   gems that were dropped, `.haml` / `.slim` templates, scripts that
   load `config/environment`, `lib/` files nothing requires),
   are listed as file:line with the construct and a suggested fix.
7. **The report.** `NEW_APP/CONVERSION.md` has a summary table, "Needs a
   human" (the build's problems grouped by kind, then the conversion's
   findings), every rewritten file with what changed, the Gemfile's
   kept / removed / dropped gems (with where the app used each dropped
   one), the settings removed (file:line of the
   old app), every path left out with its reason, the files where Rusp's
   own version was kept, the copied files by folder, and the next steps.
   "To check" lists what works differently or was not carried over,
   though nothing stops the app from running: `storage/` not copied, attachments in Rusp's
   own tables, the admin panel behind HTTP Basic when the app has its own
   sign-in, the settings removed and the gems with no Rusp equivalent.
   The terminal gets one line per step, with its time (a spinner while
   it runs), then what needs a human (file:line and the fix, the first
   12), what to check, and what to run. `--verbose` (`-v`) prints every file each step
   writes instead, and `rusp build`'s own output.

```
$ rusp convert ~/src/blog ~/src/blog-rusp
Converting ~/src/blog to a Rusp app in ~/src/blog-rusp (~/src/blog is only read)

         new  ~/src/blog-rusp, as `rusp new blog-rusp` writes it  0.9s
     gemfile  0 kept, 20 removed (built in), 1 dropped for Rusp's built-in tools, 1 dropped (no Rusp equivalent)  0.4s
        copy  49 files (38 as they were, 11 rewritten), 32 left out, 33 settings Rusp does not use removed, gem "sqlite3" -> "rusp_sqlite"  0.2s
        scan  nothing for a human  0.8s
       build  builds  6m 12s
        boot  bin/blog-rusp routes: every class loads  0.3s
      create  ~/src/blog-rusp/CONVERSION.md (every file, gem and setting, and why)

Converted ~/src/blog to ~/src/blog-rusp in 6m 15s: it builds.
  Nothing needs a human.

  ╭─ Next steps ─────────────╮
  │  cd ~/src/blog-rusp      │
  │  bin/rusp db:migrate     │
  │  bin/rusp server         │
  ╰──────────────────────────╯
```

What `rusp convert` does not do: port code that calls a gem it commented
out, turn the Content-Security-Policy or CORS DSL into `Rusp.content_security_policy`
or `Rusp.cors`, move credentials, or rewrite `.haml` / `.slim`
templates (Jbuilder templates are copied: `rusp build` compiles them). Those are the "Needs a human" lines. `test/convert_feature_test.rb`
converts `test/fixtures/rails_app` and builds and serves the result.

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
(Rusp's settings object and encrypted credentials: `config/credentials.yml.enc`
and `config/master.key` as Rails writes them, see step 3 above), `Rails.env`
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
script (`tmp/rusp/rake_tasks.rb`): each task is a method whose body is the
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
* **Job arguments.** `perform_later(user, "x", notify: true)` reaches
  `perform` as the same arguments (a record found again by its id); Symbols
  and Symbol keys inside them come back as Strings (they went through JSON).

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
