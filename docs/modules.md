# The built-in tools, as modules

Every app `rusp new` creates comes with six parts that most apps need
and that each app should be able to change:

| Part | Where | Like |
|---|---|---|
| [Authentication](#authentication) | `mount Rusp::Auth => "/"`: `/sign_in`, `/sign_up`, ... | Devise, Rails 8's authentication generator |
| [Authorization](#authorization) | policies, permissions, groups | Pundit policies plus Django's permissions and groups |
| [Admin](#admin) | `/admin` | the Django admin |
| [Dashboard](#dashboard) | `/dashboard` | Phoenix LiveDashboard |
| [Jobs](#jobs) | `/jobs` | Mission Control Jobs |
| [Mailbox](#mailbox) | `/mail` (development only) | letter_opener_web, MailDev, Mailpit |
| [Health check](#health-check) | `/up` | Rails 8's `/up` |

Each tool is a first-party gem, versioned with Rusp, that `rusp new` puts
in the Gemfile ([The tools are gems](#the-tools-are-gems)), and a module
with a small public interface: a mount line, a few settings, and
controllers and views your app can replace. Its settings sit
where a Rails app keeps them: the routes say where each tool is and who may
use it, the admin's access is a controller of the app, and
`config/application.rb` holds only the Application class. None of them
reaches into another's internals: the admin knows your users only through
its `Admin::ApplicationController`, the dashboard and the job monitor only
through `current_user` and the routes' `authenticate` blocks.

```ruby
# config/routes.rb (as rusp new writes it)
Rusp.routes do
  root "pages#home"

  # Health status on /up: 200 once the app boots and serves, 503 when a probe fails.
  # For load balancers, uptime monitors and the Dockerfile's HEALTHCHECK (docs/modules.md).
  get "up" => "rusp/health#show", as: :rusp_health_check
  # health_probe :database                                       # SELECT 1 on every check
  # health_probe(:cache) { Rusp.cache.write("health", 1); true }

  # Rusp's tools (docs/modules.md): change a path, delete a line to leave a tool
  # out of the binary, or mount another module at the same path.
  # The dashboard and the job monitor open without a sign-in in development and
  # test; elsewhere they are closed (404) until you let people in, in every
  # environment:
  #
  #   authenticate :user, ->(u) { u.admin? } do
  #     mount Rusp::Dashboard => "/dashboard"
  #     mount Rusp::Jobs => "/jobs"
  #   end
  mount Rusp::Auth => "/"             # sign up, sign in, passwords... (config/initializers/auth.rb)
  mount Rusp::Admin => "/admin"
  mount Rusp::Dashboard => "/dashboard"
  mount Rusp::Jobs => "/jobs"
  mount Rusp::Mailbox => "/mail" if Rusp.env.development?
end
```

- [The tools are gems](#the-tools-are-gems)
- [For every tool](#for-every-tool)
- [Authentication](#authentication) ([Customize auth](#customize-auth))
- [Authorization](#authorization)
- [Admin](#admin)
- [Dashboard](#dashboard)
- [Jobs](#jobs)
- [Mailbox](#mailbox)
- [Health check](#health-check)
- [Access to the dashboard and the job monitor](#access-to-the-dashboard-and-the-job-monitor)
- [Settings in their older places](#settings-in-their-older-places)
- [Live tools](#live-tools)
- [One look](#one-look)
- [How it works](#how-it-works)
- [Binary size](#binary-size)

## The tools are gems

| Gem | What it holds | Mounted |
|---|---|---|
| `rusp_auth` | `rusp generate authentication` and `generate oauth`, `Rusp::TOTP`, `Rusp::OAuth` | (code in your app) |
| `rusp_admin` | the admin panel, its build-time half and `rusp generate admin` | `mount Rusp::Admin` |
| `rusp_dashboard` | the dashboard | `mount Rusp::Dashboard` |
| `rusp_jobs` | the job monitor | `mount Rusp::Jobs` |
| `rusp_mail` | the development mailbox (in the development group) | `mount Rusp::Mailbox` |

What Rails has in its core stays in Rusp's: the job API (`Rusp::Job`,
`ActiveJob::Base`, queues, retries, recurring jobs), sending and receiving
mail (`Rusp::Mailer`, Action Mailbox), `has_secure_password`, API tokens,
`Rusp::Policy` and `Rusp::Authorization` (permissions and groups), the
telemetry the dashboard reads, and the `mount` routing itself. The gems live in Rusp's `gems/` and are released with every Rusp
version; the rusp gem carries a copy of each, so `rusp new` and the
generators work before `bundle install`.

```ruby
# Gemfile (as rusp new writes it)
gem "rusp_auth", "0.1.0.alpha6"
gem "rusp_admin", "0.1.0.alpha6"
gem "rusp_dashboard", "0.1.0.alpha6"
gem "rusp_jobs", "0.1.0.alpha6"

group :development do
  gem "rusp_mail", "0.1.0.alpha6"
end
```

A tool is compiled in when a line mounts it and the Gemfile names its gem.
A mount line whose gem the Gemfile lacks stops the build, with the line to
add (`rusp gems:check --fix` adds it; `rusp check` reports it), as a
`config/database.yml` adapter without its gem does; so does code of the
app that uses `Rusp::TOTP` or `Rusp::OAuth` without rusp_auth. An app
without a Gemfile (one from before gems) is not asked.

No tool gem uses another's code, and the core names none of them: each
plugs in where a Rails gem would (a mount line in `config/routes.rb`, the
routes' `authenticate` blocks, `current_user`, the job API's events), so
removing one leaves its mount point free for another gem mounted at the
same path (see **Replace** below). The permissions and groups the admin
enforces (`Rusp::Authorization`) are core, beside the policies, so the admin
works with any authentication.

## For every tool

**Keep** it: do nothing. `rusp new` mounted it; `rusp build` compiles it in.

**Move** it: change the path on its mount line (`mount Rusp::Jobs =>
"/ops/jobs"`), or set `config.<tool>.path` (an environment variable,
below) to move it without a rebuild. Mount lines work inside `scope` and
`constraints` blocks like any route:

```ruby
constraints(->(r) { r.header("x-forwarded-for").to_s.start_with?("10.") }) do
  mount Rusp::Jobs => "/jobs"          # only from the internal network
end
```

**Configure** it, per environment, in `config/environments/<env>.rb` (or
an initializer, `config/initializers/tools.rb`):

```ruby
Rusp.configure do |config|
  config.admin.path = "/backoffice"       # RUSP_ADMIN_PATH
  config.admin.enabled = false            # RUSP_ADMIN=0: no routes at run time
  config.dashboard.path = "/ops"          # RUSP_DASHBOARD_PATH
  config.dashboard.enabled = false        # RUSP_DASHBOARD=0
  config.dashboard.public = true          # RUSP_DASHBOARD_PUBLIC=1 (see Access)
  config.jobs.path = "/ops/jobs"          # RUSP_JOBS_PATH
  config.jobs.enabled = false             # RUSP_JOBS_MONITOR=0
  config.jobs.public = true               # RUSP_JOBS_PUBLIC=1 (see Access)
  config.mailbox.path = "/letters"        # RUSP_MAIL_INBOX_PATH
  config.mailbox.enabled = false          # RUSP_MAIL_INBOX=0
end
```

An environment variable set on the server beats the setting
([settings.md](settings.md#the-mounted-tools)). There is no
`config.admin.public`: the admin is always behind its login.

**Override** its controller or views with app files of the same name
(the tool's own file is used when yours is missing):

| Tool | Controller | Views (with the instance variables they get) |
|---|---|---|
| Admin | `app/controllers/admin/application_controller.rb` (its access and login: [admin.md](admin.md#access)); `app/controllers/rusp_admin_controller.rb` (reopens the generated class; override any method) | `app/views/rusp_admin/login.html.erb` (`@admin_login_error`) |
| Dashboard | `app/controllers/rusp_dashboard_controller.rb` (replaces the generated one) | |
| Jobs | `app/controllers/rusp_jobs_controller.rb` (replaces it) | `app/views/rusp_jobs/index.html.erb` (`@jobs_queues`, `@jobs_list`), `show.html.erb` (`@job`) |
| Mailbox | `app/controllers/rusp_mailbox_controller.rb` (replaces it) | `app/views/rusp_mailbox/index.html.erb` (`@inbox_messages`), `show.html.erb` (`@inbox_message`) |

A replacement controller starts from what `rusp build` writes in
`build/modules.rb`, for example:

```ruby
# app/controllers/rusp_mailbox_controller.rb
class RuspMailboxController < ApplicationController
  include Rusp::MailInbox::Actions        # inbox_index, inbox_show, inbox_html, ...
  before_action :rusp_mailbox_guard       # development only

  def index
    render plain: "#{Rusp::MailInbox.message_ids.size} message(s)"
  end

  def show
    inbox_show
  end
  # html text raw attachment destroy clear poll: inbox_<name>
end
```

**Override** one page with a route of your own above the mount line: as in
Rails, the first route drawn for a verb and path wins, mounted tools
included (`get "/dashboard", to: "dashboard#show"` above `mount
Rusp::Dashboard => "/dashboard"` is your page; below it, the tool's).

**Replace** it with another module (a gem's, or your own) mounted at the
same path. Anything with a `self.rusp_mount(router, path)` can be
mounted; `router` is the routes block's router, so it draws routes the
usual way:

```ruby
# config/routes.rb
mount BackOffice => "/admin"              # instead of Rusp::Admin

# lib/back_office.rb (or a gem)
module BackOffice
  def self.rusp_mount(router, path)
    router.get path, to: "back_office#index"
    router.get path + "/:page", to: "back_office#show"
  end
end
```

**Remove** it: delete its mount line and its gem. `rusp build` compiles a tool in only
when a line mounts it, so the binary is the one you would have had
without it (byte for byte: `test/modules_feature_test.rb` checks), and
its files (`app/admin`, `config/initializers/admin.rb`, `app/controllers/admin/application_controller.rb`) are left out of the build.
`rusp new --skip-admin`, `--skip-dashboard`, `--skip-jobs`,
`--skip-mailbox` (or `--skip-tools` for all four) write neither line nor
gem; `--skip-auth` writes no authentication and no rusp_auth.

**Swap** a tool for the gem a Rails app would use: remove Rusp's (its
gem and its mount line) and mount the other one at the same path. The
path is free once Rusp's line is gone, and nothing of Rusp's tool stays
in the build (the check: `test/modules_feature_test.rb`'s
`test_a_mount_line_needs_its_gem`, `test_k_override_replace_remove` and
`test_customize_auth_one_file_at_a_time`). A gem can take the place only
if Spinel compiles it (`rusp gems:check` says which do); one that does
not is left out, and Rusp's own tool does the job with no gem at all.

| Rusp's | Instead, in a Rails app | What to change |
|---|---|---|
| `rusp_jobs`, `mount Rusp::Jobs => "/jobs"` | mission_control-jobs | `mount MissionControl::Jobs::Engine, at: "/jobs"`; the job API (`ActiveJob::Base`) stays Rusp's |
| `rusp_admin`, `mount Rusp::Admin => "/admin"` | avo, activeadmin, administrate | their mount line or routes at `/admin`; delete `app/admin`, `config/initializers/admin.rb` and `app/controllers/admin/application_controller.rb` |
| `rusp_auth`, `mount Rusp::Auth => "/"` | devise, rodauth | their routes (`devise_for :users`, the Rodauth plugin); delete the model's `auth` line and give `ApplicationController` the library's `current_user` |

No Rusp tool uses another's code, so swapping one leaves the others as
they are (the admin's permissions are core: they work with any
authentication).

Hooks a removed tool's code defined (`Rusp::Jobs.authenticate_with` in an
initializer, say) go with it: the build no longer has the method.
`rusp new --api` mounts none of the tools; add the lines yourself.

`rusp build --report` lists the tools in the binary; `rusp check` lists the
mount lines, warns about a dashboard or job monitor left open in
production, and reports settings left in their older places
([below](#settings-in-their-older-places)).

## Authentication

Authentication is the `rusp_auth` gem, mounted like the other tools:

```ruby
# config/routes.rb (rusp new writes this one line)
mount Rusp::Auth => "/"
```

That line draws sign up, sign in and out, password reset, email
confirmation, two-factor sign-in (TOTP with recovery codes) and magic
links, with rate limits, at `/sign_in`, `/sign_up`, `/passwords/new`, ...
The routes keep their names, so `sign_in_path`, `sign_out_path`,
`sign_up_path`, `new_password_path`, `edit_password_path`,
`new_confirmation_path`, `confirmation_path`, `two_factor_path`,
`two_factor_challenge_path`, `two_factor_recovery_codes_path`,
`new_magic_link_path` and `magic_link_path` work in views and redirects.
`rusp routes` lists each one, marked `(mount Rusp::Auth)`.

The app holds only what is its own: the `users` and `sessions`
migrations, `app/models/session.rb`, and a two-line model:

```ruby
class User < ApplicationRecord
  has_secure_password
  auth # sign-in, confirmation, two-factor and magic-link tokens
end
```

`current_user`, `user_signed_in?` (`authenticated?`), `authenticate_user!`
(`require_authentication`) and `require_confirmed_email` work in every
controller and view ([app-services.md](app-services.md)).

### Customize auth

It works like Devise, with fewer files. Each change is one file; every
other page and controller stays the gem's.

**Where a user lands** after signing in, signing up or out: one method in
`ApplicationController`, with Devise's names:

```ruby
class ApplicationController < ActionController::Base
  def after_sign_in_path_for(user)
    "/dashboard"
  end
  # after_sign_up_path_for(user), after_sign_out_path_for(scope),
  # stored_location_for(scope) (the page asked for before signing in)
end
```

**A page:** `rusp generate auth:views` copies the gem's views into
`app/views/auth/` (or only some: `rusp generate auth:views sessions
passwords`). Edit one, say `app/views/auth/sessions/new.html.erb`, to
restyle the sign-in page; the views you did not generate stay the gem's.

**A controller:** `rusp generate auth:controllers sessions` writes
`app/controllers/sessions_controller.rb`, a subclass of the gem's:

```ruby
class SessionsController < Rusp::Auth::SessionsController
  def create
    super # then anything of yours
  end
end
```

**Features,** in one place, `config/initializers/auth.rb`:

```ruby
Rusp::Auth.setup do |c|
  c.two_factor = false            # no /two_factor, no code at sign-in
  c.magic_links = false
  c.sign_up = false               # invite users yourself
  c.confirmations = false         # no confirmation mail
  c.password_length = 12..128
  c.sign_in_after_reset = true    # a password reset signs the user in
end
```

or on the mount line, which draws only the routes named:
`mount Rusp::Auth => "/", only: [:sign_in, :sign_up, :passwords]`.
**Move** it: `mount Rusp::Auth => "/users"` puts every page under
`/users` (the route names stay). OAuth ("Sign in with GitHub"): `rusp
generate oauth github`, whose providers go in `config/initializers/auth.rb`.

**Replace** it: delete the mount line and the gem, and give
`ApplicationController` your own `current_user` (any object; the routes'
`authenticate` rule gets it), or use another library's mounted at the
same paths. Then change the admin's methods in
`app/controllers/admin/application_controller.rb` (below). **Remove** it:
delete the mount line and `gem "rusp_auth"` (and the model's `auth`
line): nothing of it is compiled in. `rusp new --skip-auth` writes none of
it. Without users the admin falls back to HTTP Basic
(`RUSP_ADMIN_PASSWORD`), and in production the dashboard and job monitor
stay closed until a routes constraint or rule opens them.

Apps made before keep their explicit routes and the controllers, views and
concern `rusp generate authentication --full` writes into the app (what
`rusp new` wrote before 0.1.0.alpha6); they keep working as they are.

The first admin: `bin/rusp admin:create you@example.com` (asks for the
password; `--password` or `RUSP_ADMIN_CREATE_PASSWORD` for scripts),
which also makes an existing user an admin. In `bin/rusp console`:
`User.create!(email: "you@example.com", password: "...", admin: true)`
or `User.find_by(email: "...").update!(admin: true)`.

## Authorization

Three layers, each usable alone:

**Superusers.** A user whose `admin` column is true has every permission.

**Permissions and groups.** Every model has four permissions,
`<table>.view`, `<table>.add`, `<table>.change` and `<table>.delete`
(`posts.view` ...). Your own:

```ruby
# config/initializers/permissions.rb
Rusp::Authorization.permission "posts.publish", "Can publish posts"
```

A group (a role) holds permissions and has members; a user has the
permissions of their groups and those granted to them directly. Edit
groups on the admin's Groups page, or in code:

```ruby
Rusp::Authorization.save_group(0, "Editors", ["posts.view", "posts.change"], [user.id.to_s])
Rusp::Authorization.add_to_group(user, "Editors")
Rusp::Authorization.grant(user, "posts.publish")
Rusp::Authorization.allowed?(user, "posts.change")    # true / false
has_permission?("posts.change")                        # controllers and views (current_user)
```

The admin enforces them for every model and action: a user sees only the
models they may view, only the buttons they may use, and every request is
checked on the server (403 otherwise). An admin action named `publish`
needs `<table>.publish`.

**Policies** for your own controllers, in plain Ruby
([app-services.md](app-services.md)):

```ruby
# app/policies/post_policy.rb
class PostPolicy < Rusp::Policy
  def update?
    !user.nil? && (record.user_id == user.id || permission?("posts.change"))
  end

  def resolve(scope)                 # policy_scope(Post)
    user&.admin? ? scope : scope.where(published: true)
  end
end

class PostsController < ApplicationController
  verify_authorized except: [:index]   # an after_action: forgetting `authorize` raises
  def index
    @posts = policy_scope(Post)
  end

  def update
    @post = Post.find(params[:id])
    authorize @post                    # PostPolicy#update?; a denial is Rusp::NotAuthorized: 403
  end
end
# views: <% if allowed_to?(:update?, @post) %> ... <% end %>
```

**Replace** the policy layer: `authorize`, `policy_scope`, `policy` and
`allowed_to?` are plain methods of `Rusp::Controller`, so a module that
defines its own (another authorization library, included in
`ApplicationController`) takes their place everywhere. Replace the
permission rules: `Rusp::Authorization.check_with { |user, permission|
... }` answers every check, the admin's included (several rules must all
agree).

## Admin

`/admin`: a login page, a dashboard, every model with a resource file in
`app/admin` (list with search, filters, scopes, sorting and pagination;
show with associated records; new, edit, delete; bulk and custom
actions; CSV export), the Groups page and the audit log. The resources
are one file per model in `app/admin`, yours to edit, like a ModelAdmin
([admin.md](admin.md)): `rusp generate admin Post` writes one filled in
from the schema. A resource that declares no `columns`, `form` or
`filters` (as the `app/admin/user_admin.rb` that `rusp new` writes) reads
them from the schema on every build, so a new column shows up by itself.

It is always behind the login. Signed out, every page sends you to
`/admin/login`; with no admin yet, the login page says how to make one.
A signed-in user who is not staff (a superuser, or a member of a group
with a permission) gets 403.

Who may use it, and how its login signs in and out, is a controller of the
app (rusp new writes it over the generated authentication; the whole file
is in [admin.md](admin.md#access)):

```ruby
# app/controllers/admin/application_controller.rb
class Admin::ApplicationController < Rusp::Admin::Controller
  before_action :authenticate_admin

  private

  def authenticate_admin                    # every page but the login form
    return if admin_login_page?
    user = current_user
    return redirect_to_admin_login if user.nil?
    refuse_admin unless authorize_admin(user)
  end

  def sign_in_admin(email, password) ... end   # the login form: the user (start_new_session_for), or nil
  def sign_out_admin = terminate_session
  def authorize_admin(user) = Rusp::Authorization.staff?(user)   # who may use it
end
```

`config/initializers/admin.rb` keeps the panel's settings (the brand, the dashboard's
widgets). Another authentication: change `authenticate_admin` to ask its
`current_user` (and drop `sign_in_admin`: signed-out visitors go to your
sign-in page). The hooks older apps have in `config/initializers/admin.rb`
(`Rusp::Admin.sign_in_with`, `sign_out_with`, `authorize`,
`authenticate_with`, `http_basic`) still work
([below](#settings-in-their-older-places)).

## Dashboard

`/dashboard`: what the server is doing, pushed by the server over its own
live socket (`<path>/cable`) once a second when something changed, for
the whole server whichever worker answers ([telemetry-and-dashboard.md](telemetry-and-dashboard.md)):

| Page | Shows |
|---|---|
| Home | versions, uptime, every process (state, uptime, memory, CPU, requests, errors, WebSockets, restarts, heartbeat), requests per second and latency charts |
| OS data | CPUs, load, memory and what is available, swap, the disk the app runs from, and per process its memory, CPU time and open sockets (HTTP keep-alive connections and WebSockets) |
| Metrics | requests/s, p50/p95/p99, errors, SQL/s over 5 min to 24 h; per-route table; your metrics |
| Requests, Traces | slow, failed and recent requests; traces with nested spans |
| Database | statements and time, fingerprints, the SQLite file, tables, migrations |
| WebSockets, Cache | connections, subscriptions, streams; cache hits, misses and the hit rate |
| Logs, Errors | every process's newest log lines; exceptions grouped |
| Jobs | the job runner, throughput, queues, jobs by state, retry and discard |
| Supervision | the supervision tree, restarts, boot steps |

`GET /dashboard/data/<page>` answers the numbers as JSON (processes,
requests, SQL, cache, jobs, OS data, the last minute per second). Access:
[below](#access-to-the-dashboard-and-the-job-monitor).

## Jobs

`/jobs`: the queues (ready, scheduled, running, failed, done in the last
hour; pause and resume), jobs by state, a job's arguments (secret-looking
values hidden), its error and backtrace, retry and discard (one, or every
failed job of a queue), and the recurring entries of
`config/schedule.rb` with their next run. `GET /jobs/data` answers the
counts as JSON. Every change is a POST with the session's CSRF token.
Access: [below](#access-to-the-dashboard-and-the-job-monitor).

## Mailbox

`/mail`, in development: every mail the app sends lands here instead of
the log (the `inbox` delivery method, the default of a development build
that mounts it). A list of messages, each as HTML (in a sandboxed frame:
no scripts, no forms), as text, as its raw source (or a `.eml` download),
with its attachments; delete one or clear all. The inbox is live: a mail
delivered by any process appears in every open inbox at once, and the
HTML/text/source tabs and deletes change in place. Messages are files in
`tmp/mail_inbox/`, so mail sent by the job runner shows up too. An empty
inbox has a "Send a test email" button (a sample message through the
app's mail setup: its delivery method and its `ApplicationMailer`'s
sender; it appears at once) and the line that sends one of the app's own
mailers, to copy.

It exists only in development: `rusp build` compiles it into development
builds alone (a release binary does not contain it), and even there it
answers 404 unless `RUSP_ENV` is `development` and the browser is on the
same machine: `rusp s -b 0.0.0.0` does not show your mail to the network
(`RUSP_DEV_NETWORKS=192.168.1.` lets a phone on your network in). The
same goes for development's detailed error pages, which other clients see
as the plain 500, and for the `/rusp/dashboard` of apps without the mount
line. In production the
configured delivery method is used (`config.action_mailer.delivery_method
= :smtp`, or a provider's). Choosing another delivery method in
development (`RUSP_MAIL_DELIVERY=log`) also wins over the inbox.

## Health check

`GET /up` answers 200 `OK` once the app has booted and is serving, and 503
while a supervision group has failed (a crash loop) or a probe fails: what
load balancers, uptime monitors and the generated Dockerfile's
`HEALTHCHECK` (which curls `/up`) look at. It is Rails' line in
`config/routes.rb`, with the probes next to it:

```ruby
# config/routes.rb
get "up" => "rusp/health#show", as: :rusp_health_check
health_probe :database                                     # SELECT 1 on every check: 503 when it fails
health_probe(:cache) { Rusp.cache.write("health", 1); true }
```

Change the path there (and in the Dockerfile), or delete the line to turn
it off (then `/up` is 404). Probes can live in a health controller of your
own instead, routed in its place:

```ruby
# config/routes.rb: get "up" => "health#show", as: :health_check
class HealthController < Rusp::HealthController
  health_probe(:disk) { File.writable?("storage") }
end
```

A client that asks for JSON gets each check's result. An app whose
routes predate the line (no mount lines) keeps the implicit `/up`.

## Access to the dashboard and the job monitor

By default they open without a sign-in in development and test (to a
browser on this machine, as the mail inbox does) and are closed everywhere
else: in production, with nothing opting them in, they answer 404 with a
short page saying how to open them, so they are never served publicly by
accident. The admin keeps its own login in every environment.

The app opts a tool in from `config/routes.rb`, as a Rails app does with
Mission Control or Sidekiq's web UI; then it applies in every environment:

```ruby
# config/routes.rb
authenticate :user, ->(u) { u.admin? } do
  mount Rusp::Dashboard => "/dashboard"
  mount Rusp::Jobs => "/jobs"
end
```

* The block's tools need a signed-in user (`current_user`) that the
  lambda accepts (`authenticate :user do ... end` without one: any
  signed-in user). Signed out, a page sends the visitor to `/sign_in` (or
  the admin's login when the app has no sign-in page) and back after; a
  user the lambda refuses gets 404, as if the tool were not there.
* A **`constraints` block** opts in too, and alone decides:

  ```ruby
  constraints ->(req) { req.header("x-forwarded-for").to_s.start_with?("10.") } do
    mount Rusp::Jobs => "/jobs"          # only from the internal network
  end
  ```

  Requests the constraint refuses get 404.
* `authenticate` wraps mount lines only (the admin, which has its own
  login, stays outside); your own routes are guarded by their controllers.
* **Your own rule** on top, in an initializer:
  `Rusp::Jobs.authenticate_with { |c| c.request.header("x-ops-key") == ENV["OPS_KEY"] }`
  (the block gets the controller: `current_user`, `session`, `request`,
  `http_basic_credentials`; several rules must all pass; alone, a rule
  replaces the default).
* **Open it** to everyone: `config.jobs.public = true` /
  `config.dashboard.public = true` (or `RUSP_JOBS_PUBLIC=1`,
  `RUSP_DASHBOARD_PUBLIC=1`). In production the server logs a warning at
  boot and `rusp check` warns too: anyone who finds the page can see job
  arguments and retry or discard jobs.

The mailbox exists only in development builds and opens only to this
machine; inside an `authenticate` block it also needs the signed-in user.
The admin has no `public`.

## Settings in their older places

Apps made before these moves keep working; `rusp check` reports each old
call as deprecated with where it moves, and `rusp check --fix` moves those
it can move without guessing:

| Old place | Now | `--fix` |
|---|---|---|
| `Rusp.health_check "/up", database: true` (config/application.rb) | `get "up" => "rusp/health#show", as: :rusp_health_check` and `health_probe :database` in config/routes.rb | yes (`false` deletes the route line) |
| `Rusp.health_probe(:x) { ... }` (one line) | `health_probe(:x) { ... }` next to the route | yes |
| `Rusp::Dashboard.authenticate :admin` (and `Jobs`, `Mailbox`) | the mount line inside `authenticate :user, ->(u) { u.admin? } do ... end` | yes |
| `Rusp::Admin.sign_in_with`, `sign_out_with`, `authorize` (config/initializers/admin.rb) | `sign_in_admin`, `sign_out_admin`, `authorize_admin` in app/controllers/admin/application_controller.rb | when they are the hooks rusp new wrote (over its authentication) |
| `Rusp.dashboard authorize: ...` / `username:` (config/app.rb) | `mount Rusp::Dashboard` inside `authenticate` | no: say who may see it in the routes |

`--fix` deletes a `config/initializers/admin.rb` or an initializer it left with nothing
but comments.

Settings files sit where a Rails app keeps them: `config/application.rb`
and `config/initializers/<tool>.rb`. The older files are still read in this
release, each with one warning naming where it goes:

| Older file | Now |
|---|---|
| `config/admin.rb` (the admin's settings) | `config/initializers/admin.rb` (`rusp check --fix` moves it when it moves the hooks) |
| `config/telemetry.rb` (telemetry and the dashboard) | `config/initializers/telemetry.rb` |
| OAuth providers in `config/application.rb` (`rusp generate oauth`) | `config/initializers/auth.rb` |
| `config/app.rb` | `config/application.rb` |

`config/initializers/admin.rb` and `config/initializers/telemetry.rb` are
read by the build itself: the admin's is loaded with the admin (after
`app/admin`) and left out of a build without it; the telemetry block is the
build's telemetry settings. A `sign_in_with` block that ends in an `if` with no `else`
is also reported as a security problem: compiled, such a block could
answer another value than nil for a wrong password; end it with
`ok ? user : nil` or let `--fix` move it.

## Live tools

The admin panel, the job monitor, the mail inbox and the dashboard are
live views ([Rusp::Live](views-and-frontend.md#live-views-rusplive)): they
change in place as the app changes, without page loads or polling, over
the tool's own cable endpoint (`<path>/cable`).

* **Admin**: lists, search (as you type), filters, sorting and
  pagination without reloads, the address bar following; the new and edit
  forms checked field by field as they are typed, saves and deletes in
  place; and a record of a model the admin shows that is created, changed
  or destroyed anywhere (a committed write: `after_commit`) reaches every
  open admin page.
* **Jobs**: the counts, the queues and the job lists follow jobs as they
  are enqueued, start, fail and finish (the job runner and the workers
  broadcast, at most every 100 ms per process); retry, discard, pause and
  resume run in place.
* **Mail**: a message delivered by any process (a worker, the job runner)
  appears in the open inbox; the message, its HTML/text/source tabs and
  deletes change in place.
* **Dashboard**: pushed by the server (above), no client tick; its tabs
  and links are live patches too (the tabs are part of the live view, so
  the current one follows), the back button included; its filters
  navigate as they are typed in, and its job actions (retry, discard,
  pause, resume) run in place with their notice.

How: a tool's page is rendered by its own controller, guard and all,
inside a live root (`Rusp::ToolLive`, `lib/rusp/view/tool_live.rb`; the
dashboard is its own live view, `Rusp::DashboardLive`, which reads the
telemetry directly and maps a patched URL to its page). Once
`rusp.js` has joined, the view in the worker that holds the socket renders
the tool's pages by running them through the app in process, with the
socket's cookies: the same routes, constraints, `before_action`s, CSRF
checks and access rules (the admin's login, groups and permissions, the
job monitor's admin rule, the inbox's this-machine rule) decide what it
may show and do, exactly as for a page load. A request they refuse is
answered as before: the browser loads the URL and gets the login page,
the 403 or the 404. Signing out ends the session the socket's cookie
names, so the next render of every open page is refused too. Links inside
the tool become live patches, GET forms navigate as they are typed in,
POST forms run in place and follow their redirect (a redirect out of the
tool, or a download, loads normally), and a file upload goes with the
page's own submit. A page's update is a diff of blocks (the page is cut
after table rows, list items and other blocks): one changed row costs
that row. A view's own form never refreshes it (it shows the answer, and
its notice); changes from elsewhere render it again at most every 250 ms,
and not while it holds a form's errors.

Measured on a development build with one worker (`/admin/posts` with 25
of 30 rows, the job monitor, the inbox, the dashboard's requests page;
bytes are the WebSocket messages' or the page's, instructions the
server's, both per event):

| Event | Before (page load or poll) | Live |
|---|---|---|
| a record changed elsewhere (`/admin/posts` open) | reload: 15,013 B, 3.6M instructions | push: 962 B, 8.6M |
| next page or another sort | page load: 10,611 B, 2.9M | live patch: 18,946 B down, 72 B up, 5.9M |
| a search keystroke | (submit) page load: 5,077 B, 2.1M | 5,454 B down, 88 B up, 3.4M |
| a job enqueued, run and failed (`/jobs` open) | reload: 16,659 B, 3.0M | three pushes: 29,676 B, 10.3M |
| a mail delivered (`/mail` open) | a 48 B poll every 2 s (0.8M each), then a 5,989 B reload | push: 14,420 B, 11.3M |
| the dashboard, per second | 29 B up (tick), 7,572 B down | 0 B up, 126 B down |

The live pages carry the new look (icons, badges), so a page is larger
than the old one; an update that changes a row sends that row, but one
that changes most of the page (another page of a list, a new message at
the top of the inbox, which moves the selection) sends most of it, and
each render runs the page through the app in process. The join's reply
is the page again (25-35 KB for these pages): the price of the page's
first diff.

## One look

The four tools share one stylesheet (`/rusp-tools.css`, from
`lib/rusp/assets/tools.css`), one small script (`/rusp-tools.js`: the
light/dark toggle, confirmations, shortcuts) and one page shell
(`Rusp::ToolShell`, `lib/rusp/view/tool_ui.rb`): a sidebar with an icon
for each section, each admin resource and each other mounted tool; a
header with the admin's global search and the signed-in admin; cards with
counts; tables whose row actions are icons (view, edit, delete; retry and
discard); badges for job states and the parts of a mail; flashes as toasts.
A page with nothing to show yet says so with care: an illustration in the
accent colour (inline SVG, following light and dark), a title, one line
of what will appear there, the action that makes it appear, a snippet of
the app's own code to copy and a link to these docs. The inbox ("Your
inbox is empty", with "Send a test email" and a delivery through one of
the app's mailers), the job monitor (no jobs yet, with one of the app's
jobs enqueued; nothing failed), the dashboard before the app's first
request, and an admin resource with no records (its first one, and
`Model.create!(...)`). Light and dark follow the
system (the header's toggle overrides it, per browser), and the pages
work down to a phone's width. The icons are drawn for Rusp, one SVG
sprite (`/rusp-tools.svg`, from `lib/rusp/assets/tools.svg`) that the
browser caches with the stylesheet; a page carries a short `<use>` per
icon (`Rusp::ToolIcons`). No icon font, no CDN.

## How it works

`rusp build` (`cli/modules.rb`) reads the mount lines as text. Each tool
gem has a build-time half (`gems/rusp_<tool>/cli.rb`) that registers its
mount constant, which builds compile it in, its library and its controller;
the core names no tool. Then the build:

* writes `build/routes.rb`, your routes with each mount line compiled to
  `X.rusp_mount(self, "/path")`; a tool left out of this build becomes
  `nil` on the same line, so line numbers stay the same;
* compiles in each mounted tool's library from its gem (`gems/rusp_admin`,
  `gems/rusp_dashboard`, `gems/rusp_jobs/monitor.rb`,
  `gems/rusp_mail/inbox.rb`; the app's `vendor/gems` copy, or the one
  RubyGems installed, when there is one) and rusp_auth's
  `authorization.rb` with the admin; the mailbox only in development builds, the dashboard and the
  job monitor not in test builds;
* writes `build/modules.rb`: the controllers of the mounted dashboard,
  job monitor and mailbox (subclasses of your `ApplicationController`,
  so your filters and `current_user` apply, with the default access
  rule), the parts of `Rusp::Authorization` that read your users table,
  and `bin/<app> admin:create`. Nothing of a removed tool stays in
  `build/`.

An app whose routes mount none of Rusp's tools (one written before them)
keeps the older defaults: the admin whenever `app/admin` has resources,
at `/admin`; the dashboard at `/rusp/dashboard` in development builds.

## Binary size

Release builds of a fresh `rusp new` app, on macOS arm64 with Spinel
49eda357 (binaries grow in 16 KB pages), and the idle footprint of each
(`RUSP_ENV=production`, the server's processes 3 s after it answers):

| Build | `bin/<app>` | idle |
|---|--:|--:|
| every tool and `mount Rusp::Auth` | 12,665,536 bytes (12.1 MB) | 7.06 MB |
| the same, `--skip-auth` | 11,806,016 bytes | 6.70 MB |
| an app with the admin, dashboard and jobs mounted | 12,582,896 bytes | 7.11 MB |
| without the admin | 11,227,856 bytes | 6.58 MB |
| without the dashboard | 11,741,488 bytes | 4.89 MB |
| without the job monitor | 12,401,200 bytes | 6.88 MB |
| without all four tools | 9,674,368 bytes | 3.74 MB |

So each gem adds: rusp_admin 1.3 MB (0.53 MB idle), rusp_dashboard 0.8 MB
(2.2 MB idle: mounting it turns telemetry on), rusp_jobs 0.18 MB (0.23 MB
idle), rusp_auth 0.86 MB (0.36 MB idle); the mailbox is never in a release
build. `rusp build --report` names the tools in your binary and the size
each part adds.
