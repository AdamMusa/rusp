# The built-in tools, as modules

Every app `rusp new` creates comes with six parts that most apps need
and that each app should be able to change:

| Part | Where | Like |
|---|---|---|
| [Authentication](#authentication) | `/sign_in`, `/sign_up`, ... (code in your app) | Rails 8's authentication generator |
| [Authorization](#authorization) | policies, permissions, groups | Pundit policies plus Django's permissions and groups |
| [Admin](#admin) | `/admin` | the Django admin |
| [Dashboard](#dashboard) | `/dashboard` | Phoenix LiveDashboard |
| [Jobs](#jobs) | `/jobs` | Mission Control Jobs |
| [Mailbox](#mailbox) | `/mail` (development only) | letter_opener_web, MailDev, Mailpit |
| [Health check](#health-check) | `/up` | Rails 8's `/up` |

Each one is a module with a small public interface: a mount line, a few
settings, hooks, and controllers and views your app can replace. None of
them reaches into another's internals: the admin knows your users only
through the hooks in `config/admin.rb`, the dashboard and the job monitor
only through `current_user` and their own `authenticate_with` rules.

```ruby
# config/routes.rb (as rusp new writes it)
Rusp.routes do
  root "pages#home"

  # 200 when the app boots and serves, for load balancers and uptime monitors (and the
  # Dockerfile's HEALTHCHECK). Delete the line to turn it off; Rusp.health_check "/up",
  # database: true in config/application.rb also checks the database (docs/modules.md).
  get "/up", to: "rusp/health#show", as: "health_check"

  # Rusp's tools (docs/modules.md): change a path, delete a line to leave a tool
  # out of the binary, or mount another module at the same path.
  mount Rusp::Admin => "/admin"
  mount Rusp::Dashboard => "/dashboard"
  mount Rusp::Jobs => "/jobs"
  mount Rusp::Mailbox => "/mail" if Rusp.env.development?
  # ... the authentication routes
end
```

- [For every tool](#for-every-tool)
- [Authentication](#authentication)
- [Authorization](#authorization)
- [Admin](#admin)
- [Dashboard](#dashboard)
- [Jobs](#jobs)
- [Mailbox](#mailbox)
- [Health check](#health-check)
- [Access to the dashboard and the job monitor](#access-to-the-dashboard-and-the-job-monitor)
- [Live tools](#live-tools)
- [One look](#one-look)
- [How it works](#how-it-works)
- [Binary size](#binary-size)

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

**Configure** it, per environment, in `config/application.rb` or
`config/environments/<env>.rb`:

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
| Admin | `app/controllers/rusp_admin_controller.rb` (reopens the generated class; override any method) | `app/views/rusp_admin/login.html.erb` (`@admin_login_error`) |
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

**Remove** it: delete its mount line. `rusp build` compiles a tool in only
when a line mounts it, so the binary is the one you would have had
without it (byte for byte: `test/modules_feature_test.rb` checks), and
its files (`app/admin`, `config/admin.rb`) are left out of the build.
`rusp new --skip-admin`, `--skip-dashboard`, `--skip-jobs`,
`--skip-mailbox` (or `--skip-tools` for all four) write no line;
`--skip-auth` writes no authentication.

Hooks a removed tool's code defined (`Rusp::Jobs.authenticate_with` in an
initializer, say) go with it: the build no longer has the method.
`rusp new --api` mounts none of the tools; add the lines yourself.

`rusp build --report` lists the tools in the binary; `rusp check` lists the
mount lines and warns about a dashboard or job monitor left open in
production.

## Authentication

`rusp new` runs `rusp generate authentication`: users (with an `admin`
boolean), sessions, sign up / in / out, password reset, email
confirmation, two-factor sign-in, magic links, rate limits. It is code in
your app (`app/controllers/concerns/authentication.rb`, the controllers,
views and models): change any of it. `current_user` works in controllers
and views ([app-services.md](app-services.md)).

**Replace** it: delete those files and give `ApplicationController` your
own `current_user` (any object; the tools call `admin?` on it for the
default rule), or use another library's. Then change the hooks in
`config/admin.rb` (below). **Remove** it: `rusp new --skip-auth`. Without
users the admin falls back to HTTP Basic (`RUSP_ADMIN_PASSWORD`) and the
dashboard and job monitor stay locked until you give them a rule.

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
# config/application.rb (after the class) or an initializer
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

The hooks, in `config/admin.rb` (rusp new writes them over the
generated authentication):

```ruby
Rusp::Admin.sign_in_with do |controller, email, password|   # the login form: the user, or nil
  user = User.find_by(email: email.to_s.strip.downcase)
  if user && user.authenticate(password.to_s) && !user.two_factor_enabled?
    controller.start_new_session_for(user)
    user
  end
end
Rusp::Admin.sign_out_with { |controller| controller.terminate_session }
Rusp::Admin.authorize { |request, user| Rusp::Authorization.staff?(user) }   # who may use it

# another authentication (any library's current_user):
# Rusp::Admin.authenticate_with { |controller| controller.current_user&.admin? }
```

`authenticate_with` rules replace `authorize` (all must pass); with them
the admin needs no `sign_in_with` (signed-out visitors get 403, or your
own login when you redirect there). `Rusp::Admin.http_basic "ops",
ENV["ADMIN_PASSWORD"]` adds HTTP Basic in front.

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
`tmp/mail_inbox/`, so mail sent by the job runner shows up too.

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
while a supervision group has failed (a crash loop): what load balancers,
uptime monitors and the generated Dockerfile's `HEALTHCHECK` (which curls
`/up`) look at. It is the `get "/up", to: "rusp/health#show"` line of
`config/routes.rb`: change the path there (and in the Dockerfile), or
delete the line to turn it off (then `/up` is 404). For a check that
also asks the database, and probes of your own:

```ruby
# config/application.rb (after the class)
Rusp.health_check "/up", database: true                     # SELECT 1 on every check: 503 when it fails
Rusp.health_probe(:cache) { Rusp.cache.write("health", 1); true }
```

A client that asks for JSON gets each check's result. An app whose
routes predate the line (no mount lines) keeps the implicit `/up`.

## Access to the dashboard and the job monitor

By default they open without a login in development and test (to a
browser on this machine, as the mail inbox does) and stay closed
everywhere else: with no access rule, production answers 404 with a short
page saying how to turn them on, so they are never served publicly by
accident. The admin keeps its login in every environment. Four ways to
change it, per app:

0. **Behind the admin's login**, in every environment, one line each
   (the same for the mail inbox):

   ```ruby
   # config/initializers/tools.rb
   Rusp::Dashboard.authenticate :admin
   Rusp::Jobs.authenticate :admin
   Rusp::Mailbox.authenticate :admin
   ```

   Signed-out visitors are sent to the admin's login page (or
   `/sign_in`), signed-in non-admins get 403.

1. **Your own rule.** Plug in another authentication, or another notion
   of who may look:

   ```ruby
   # config/application.rb (after the class) or config/initializers/tools.rb
   Rusp::Dashboard.authenticate_with { |c| c.current_user&.ops? }
   Rusp::Jobs.authenticate_with { |c| c.request.header("x-ops-key") == ENV["OPS_KEY"] }
   ```

   The block gets the controller (`current_user`, `session`, `request`,
   `http_basic_credentials`) and answers true or false; several rules
   must all pass. Rules replace the default.
2. **A routes constraint** around the mount line: requests that do not
   match get 404, as if the tool were not there. The tool's own rule
   still applies on top; set it `public` to let the constraint alone
   decide.

   ```ruby
   constraints(->(r) { r.header("x-ops") == "1" }) do
     mount Rusp::Jobs => "/jobs"
   end
   ```
3. **Open it**: `config.jobs.public = true` / `config.dashboard.public =
   true` (or `RUSP_JOBS_PUBLIC=1`, `RUSP_DASHBOARD_PUBLIC=1`). In
   production the server logs a warning at boot and `rusp check` warns
   too: anyone who finds the page can see job arguments and retry or
   discard jobs.

The mailbox exists only in development builds and opens only to this
machine; `Rusp::Mailbox.authenticate :admin` puts it behind the admin's
login too. The admin has no `public`.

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
* **Dashboard**: pushed by the server (above), no client tick.

How: a tool's page is rendered by its own controller, guard and all,
inside a live root (`Rusp::ToolLive`, `lib/rusp/view/tool_live.rb`). Once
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
discard); badges for job states and the parts of a mail; empty states
with an icon and a hint; flashes as toasts. Light and dark follow the
system (the header's toggle overrides it, per browser), and the pages
work down to a phone's width. The icons are drawn for Rusp, one SVG
sprite (`/rusp-tools.svg`, from `lib/rusp/assets/tools.svg`) that the
browser caches with the stylesheet; a page carries a short `<use>` per
icon (`Rusp::ToolIcons`). No icon font, no CDN.

## How it works

`rusp build` (`cli/modules.rb`) reads the mount lines as text and:

* writes `build/routes.rb`, your routes with each mount line compiled to
  `X.rusp_mount(self, "/path")`; a tool left out of this build becomes
  `nil` on the same line, so line numbers stay the same;
* compiles in each mounted tool's library (`lib/rusp/admin`,
  `lib/rusp/telemetry/dashboard*.rb`, `lib/rusp/jobs/monitor.rb`,
  `lib/rusp/mailer/inbox.rb`) and `lib/rusp/auth/authorization.rb` with
  the admin; the mailbox only in development builds, the dashboard and the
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

Release builds of a fresh `rusp new` app (with its authentication), on
macOS arm64 with Spinel 76523c459:

| Mount lines | `bin/<app>` |
|---|--:|
| all four (admin, dashboard, jobs; the mailbox is not in release builds) | 11,752,816 bytes (11.2 MB) |
| none (the four lines deleted) | 8,679,504 bytes (8.3 MB) |

So the admin, the dashboard (with the telemetry it reads) and the job
monitor add about 2.9 MB together. In `test/modules_feature_test.rb`'s app
(a scaffold, a mailer, a job and a policy besides), removing the admin and
the dashboard took 2.9 MB off as well (12.4 to 9.4 MB, the job monitor
kept), so the job monitor itself is small. `rusp build --report` names
the tools in your binary and the size each part adds.
