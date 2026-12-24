# Application services

Jobs and queues, the scheduler, events and instrumentation, notifications,
authorization, presence, a shared cache and an authentication generator:
the parts of Rails, Laravel and Phoenix that sit around the request cycle.
All of them are plain Ruby compiled by Spinel; none uses reflection at run
time. Where behaviour depends on the app's own classes (which job class a
queued row names, which policy method an action asks, which listener an
event reaches), `facet build` writes the dispatch as ordinary code into
`build/services.rb`:

```ruby
# build/services.rb (generated)
module Facet
  def self.facet_job_for(name)
    case name
    when "Facet::MailDeliveryJob" then Facet::MailDeliveryJob.new
    when "CleanupJob" then CleanupJob.new
    end
  end
end

class PostPolicy
  def facet_query(q)
    case q
    when "update?" then update?
    else super
    end
  end
end
```

`facet build` loads each service only when the app uses it (it reads the
sources: `config/schedule.rb`, `app/listeners`, `Facet::Notifiable`,
`app/policies`, `Presence`, `cache_store`), so an app pays nothing for
what it does not use. The example app is [`examples/services`](../examples/services);
its black-box suite is `test/services_feature_test.rb`.

App layout additions: `app/listeners/`, `app/notifications/`,
`app/policies/`, `app/controllers/concerns/`, `config/schedule.rb`.

## Jobs and queues

```ruby
class WelcomeEmailJob < Facet::Job
  queue_as :mailers                 # named queue (default "default")
  queue_with_priority 10            # lower runs first (default 0)
  unique_for 60                     # same class + arguments: dropped for 60 s
  retry_on Net::ReadTimeout, wait: :exponentially_longer, attempts: 8
  retry_on attempts: 5              # any other error (2**n s backoff)
  discard_on Facet::RecordNotFound  # dropped, not retried, not kept
  before_perform :log_start         # or a block: before_perform { |job| ... }
  after_perform { |job| Facet.log("done #{job.job_id} after #{job.executions} attempt(s)") }

  def perform(args)
    user = User.find(args["user_id"])
  end
end

WelcomeEmailJob.perform_later("user_id" => 1)                   # -> job id (0 if a unique duplicate)
WelcomeEmailJob.set(wait: 60).perform_later(...)
WelcomeEmailJob.set(wait_until: Time.now + 3600, queue: :low, priority: -5).perform_later(...)
WelcomeEmailJob.perform_now(...)                                # here, with callbacks
```

* `wait:` of `retry_on` is seconds, or `:exponentially_longer` /
  `:polynomially_longer` (attempts⁴ + 2 s, as Rails). Default 3 s for
  error-specific rules.
* Unique jobs hold a lock in `facet_job_locks` from enqueue until the job
  finishes, is discarded or fails for good, or until `unique_for` expires.
* The runner claims jobs by priority, then due time. `FACET_QUEUES=critical,default,*`
  orders queues (and, without `*`, restricts the runner to the listed ones).
* The supervisor starts the job-runner process with the workers when the
  app defines jobs of its own, uses the scheduler, the SQLite cache or
  telemetry, or finds jobs already queued at boot. An app whose only jobs
  are Facet's (mail delivery, notifications, event listeners) starts it on
  the first enqueue instead (the worker signals the master, SIGUSR2; the
  runner is up within ~50 ms and stays up, restarted if it dies), which
  saves a process at idle. `FACET_JOBS_EAGER=1` always starts it at boot.
* A job instance knows `arguments`, `job_id`, `executions` (attempt number)
  and `queue_name`.
* Jobs created by older Facet versions are migrated in place (new columns
  are added to `facet_jobs`); the job tables are created in the master
  before workers fork.

### Dashboard

In development (or with `FACET_JOBS_DASHBOARD=1`; outside development it then needs HTTP Basic with `FACET_JOBS_PASSWORD`, else 403) the framework mounts:

| | |
|---|---|
| `GET /facet/jobs` | `{"counts": {"ready","scheduled","running","failed"}, "queues": {name: {...}}, "failed": [{id, class, queue, args, attempts, error, failed_at}], "schedule": [...]}` |
| `POST /facet/jobs/:id/retry` | a failed job runs again (attempts reset) |
| `POST /facet/jobs/:id/discard` | deletes a waiting or failed job |

The POST actions accept JSON requests only (`Content-Type: application/json`),
which browsers cannot send cross-site without a CORS preflight.

## Scheduler

```ruby
# config/schedule.rb
Facet.schedule(timezone: "UTC") do
  every 5.minutes, CleanupJob                    # a job class: enqueued
  every 1.hour, PingJob, at: ":15"               # hh:15
  every 10.seconds, name: "heartbeat" do         # a block: runs in the job runner
    Facet.cache.increment("beats")
  end
  daily at: "03:00", timezone: "Asia/Tokyo" do ... end
  hourly ReportJob, at: 30
  weekly DigestJob, on: :monday, at: "08:00", timezone: "America/New_York"
  monthly InvoiceJob, on: 1, at: "06:00"
  cron "0 4 * * 1", ReportJob, args: { "kind" => "weekly" }, without_overlapping: true
end
```

* Runs inside the supervised job-runner process (no extra daemon).
* **At most once per tick, across restarts:** each entry's last tick is
  kept in `facet_schedule`; a tick is claimed with a compare-and-set
  before it runs, so a runner that crashes and restarts never runs it
  again. Ticks missed while the runner was down are skipped (cron's
  behaviour).
* **Time zones:** UTC by default (`FACET_SCHEDULE_TZ` changes the default);
  a tz database name (DST-aware, through the C library) or a fixed offset
  (`"+09:00"`), per schedule or per entry.
* **Overlap prevention:** `without_overlapping: true` enqueues a job entry
  only when its previous run has finished (a lock the job's completion
  releases; `expires_after:` bounds it, default 24 h).
* Cron syntax: five fields, `*`, lists, ranges, steps, `mon`/`jan` names,
  and Vixie cron's either-day-field rule.
* Durations: `5.minutes`, `2.hours`, `1.day`, `30.seconds`, `1.week`
  (Integer is reopened), or `Facet.minutes(5)` and friends.
* `Facet::Scheduler.current_tick` is the tick being run; the dashboard
  lists each entry's next run, last tick, run count and last error.

## Events and instrumentation

```ruby
Facet.events.subscribe("order.placed") { |e| Facet.log("order #{e[:order_id]}") }
Facet.events.subscribe("order.*") { |e| ... }          # prefix wildcard; "*" for all

class SendReceipt < Facet::Listener                      # app/listeners/send_receipt.rb
  listen "order.placed", queued: true                    # in the job runner (queue "events")
  def handle(event)
    Order.find(event[:order_id])
  end
end

Facet.events.emit("order.placed", order_id: 1)            # or emit(name, { "order_id" => 1 })

value = Facet.instrument("payment.charge", amount: 5) { gateway.charge }
# subscribers get the payload plus duration_ms (and "exception" if it raised)
```

* `Event#[]` takes Symbols or Strings (queued listeners receive the payload
  through JSON). `e.name`, `e.payload`, `e.duration_ms`.
* Sync subscribers and listeners run inside `emit`; their errors
  propagate (as in Laravel).
* Built-in events, published only while someone listens:
  `"http.request"` (method, path, status, duration_ms) and `"sql.query"`
  (sql, duration_ms). A failing subscriber of these is logged, never
  breaks the request or query.
* `Facet::LogSubscriber.attach(sql: true, requests: false)` logs them. SQL
  is logged by default in development (`FACET_LOG_SQL=0` turns it off,
  `FACET_LOG_SQL=1` on in any environment); the framework's own tables
  (`facet_jobs`, ...) are not logged.

## Notifications

```ruby
class CommentPosted < Facet::Notification               # app/notifications/comment_posted.rb
  queued                                                  # optional: deliver in the job runner

  def initialize(comment)
    @comment = comment
  end

  def via
    [:database, :mail, :broadcast]
  end

  def to_database                                         # JSON in the notifications table
    { "comment_id" => @comment.id, "body" => @comment.body }
  end

  def to_mail                                             # a Facet::Message
    mail to: notifiable.email, subject: "New comment", body: @comment.body
  end

  def to_broadcast                                        # default: to_database
    { "body" => @comment.body }
  end
end

class User < ApplicationRecord
  include Facet::Notifiable
end

user.notify(CommentPosted.new(comment))      # queued or not, as the class says
user.notify_now(CommentPosted.new(comment))
user.notifications                           # newest first: each, to_a, count, first, limit, find, as_json
user.notifications.unread.count
user.notifications.unread.mark_as_read
user.notifications.first.data["body"]
user.notifications.first.mark_as_read / read? / notification_type
```

* The `notifications` table comes from a framework migration (applied
  with the app's own).
* The broadcast channel sends `{"type":"notification","id":..,"notification_type":..,"data":{..}}`
  with `Facet.broadcast` to `user.notification_stream`
  (`"notifications:User:5"`; override it in the model). Stream it from a
  channel that checks the connection's user.
* Mail uses the mailer API (`Facet::Mailer#mail`), delivered with
  `deliver_now`, or `deliver_later` for queued notifications.
* Queued notifications render their payloads when `notify` runs (so no
  object needs serializing) and are delivered by `NotificationDeliveryJob`.

## Authorization

```ruby
class PostPolicy < ApplicationPolicy                     # app/policies/post_policy.rb
  def update?
    !user.nil? && (user.id == record.user_id || user.admin?)
  end
end

class PostsController < ApplicationController
  verify_authorized except: [:index]                     # an after_action
  def update
    @post = Post.find(params[:id])
    authorize @post                                      # PostPolicy#update?, from the action
    authorize @post, :publish?                           # explicit
  end
end
```

```erb
<% if policy(@post).update? %><%= link_to "Edit", edit_post_path(@post) %><% end %>
<% if allowed?(:admin) %>...<% end %>
```

```ruby
Facet.gate(:admin) { |user| !user.nil? && user.admin? }
Facet.gate(:edit_settings) { |user, team| team.owner_id == user.id }
allowed?(:admin) / denied?(:admin) / authorize_gate(:edit_settings, @team)
Facet.allows?(:admin, user)
```

* A denial raises `Facet::NotAuthorized` (a `Facet::Forbidden`): 403,
  `{"error": "not allowed to update? this Post", "status": 403}` for JSON
  clients. `rescue_from Facet::NotAuthorized` customizes it.
* Pundit defaults: `index? show? create? update? destroy?` are false;
  `new?` asks `create?`, `edit?` asks `update?`.
* Policies are found by name (`Post` → `PostPolicy`; `authorize :dashboard`
  → `DashboardPolicy`); `policy_scope(Post)` calls the policy's
  `resolve(Post.all)`.
* The user is `current_user` (override `authorization_user`, e.g. to
  return `token_owner` in an API).
* `facet build` generates `PostPolicy.policy_actions "update?", ...` and the
  `facet_query` dispatch from the public `...?` methods of each policy.

## Presence

```ruby
class RoomChannel < Facet::Channel
  def subscribed
    stream_from "room:#{params[:id]}"
    Facet::Presence.track("room:#{params[:id]}", connection[:user_id].to_s, { "name" => "Ada" })
    transmit_presence_state("room:#{params[:id]}")
  end

  def away(data)
    Facet::Presence.update("room:#{params[:id]}", connection[:user_id].to_s, { "status" => "away" })
  end
end

Facet::Presence.list("room:1")
# {"5" => {"metas" => [{"name" => "Ada", "phx_ref" => "…", "online_at" => 1766400000}]}}
```

Subscribers receive Phoenix-style diffs as broadcasts on the stream,
`{"type":"presence_diff","joins":{...},"leaves":{...}}`, and
`transmit_presence_state` gives the joining client
`{"type":"presence_state","state":{...}}`. A key with several connections
(two tabs) has several metas.

How it stays consistent across worker processes: every worker holds a
replica of every entry, in memory -- no database write per join or leave.
An entry belongs to the process that tracked it; joins and leaves travel
over the broadcast hub (shared-memory rings between the workers) just
ahead of the `presence_diff` they cause, so a worker has applied a change
before any of its clients hears of it. A worker that starts or restarts
asks the others for their entries. An entry tracked from a channel (in
`subscribed` or an action) belongs to that subscription and is untracked
when it ends (unsubscribe, socket closed, rejection). When a worker dies,
`list` stops returning its entries at once (the process is gone), and the
master tells the other workers, which drop the entries and send their own
subscribers the leaves.
`Facet::Presence.untrack(stream, key)`, `untrack_ref(ref)` and
`count(stream)` complete the API; `track_presence(key, meta, stream:)` in a
channel ties an entry to that subscription explicitly.

## Cache shared by all workers

```ruby
# config/app.rb
Facet.cache_store = :sqlite          # default :memory (per process)

Facet.cache.fetch("stats", expires_in: 60) { expensive }   # any JSON value
Facet.cache.write("k", { "a" => 1 }, expires_in: 300)
Facet.cache.read("k")                # {"a" => 1}
Facet.cache.increment("hits")        # atomic across processes (one UPSERT)
Facet.cache.decrement("left", 2)
Facet.cache.delete("k") / exist?("k") / clear
```

Solid Cache style: one table (`facet_cache`) in the app's database. Values
go through JSON (Hash keys come back as Strings); expired entries are
invisible at once and swept by the job runner every minute. The in-memory
store gained `increment`/`decrement`/`exist?` too, so code runs on either.

## Authentication generator

```
$ facet generate authentication
```

Creates (Rails 8 style, server-rendered):

* `User` (`email`, `password_digest`, PBKDF2 via `Facet::SecurePassword`,
  email normalized, password length and confirmation validated) and
  `Session` (one row per signed-in browser: user, random token, IP, user
  agent) with their migrations.
* `app/controllers/concerns/authentication.rb`, included in
  `ApplicationController`: `current_user`, `authenticated?`,
  `require_authentication` (a before_action: redirects to `/sign_in` and
  back afterwards), `start_new_session_for(user)`, `terminate_session`.
  The browser holds the session token in a signed, HttpOnly, SameSite=Lax
  cookie; signing in rotates the CSRF token.
* Sign up (`/sign_up`), sign in (`/sign_in`, rate limited: 10 attempts per
  3 minutes per IP, across workers), sign out (`DELETE /sign_out`).
* Password reset: `/passwords/new` mails (`PasswordsMailer`, through the
  job queue) a link with a signed token that expires after 15 minutes and
  stops working once the password changes; resetting signs the user out
  everywhere.
* Views with CSRF-protected forms, and the routes.

`require_authentication` is opt-in per controller
(`before_action :require_authentication, except: [:index, :show]`), so
existing pages keep working. WebSocket connections can authenticate with
the same cookie (see `examples/services/app/channels/application_connection.rb`).

## Not done (yet)

* **Job batches** and multi-tenancy: not implemented.
* **Scheduler** entries run in the single job-runner process, between
  jobs: a long job delays the scheduler, and a tick that comes due while
  it runs is skipped (by design, at most once). Use job targets for heavy
  work.
* **Presence** liveness is the operating system's process table (the
  supervisor runs every worker on one host), not network heartbeats. The
  job runner can track entries (they reach every worker) but keeps no
  replica, so it cannot answer a restarted worker's request for state.
* Job classes, listeners and policies must be defined in `app/` (or in
  `lib/facet`) for `facet build` to put them in the dispatch tables.
* Request and SQL instrumentation wrap `App#call` and `DB.execute` (only in
  apps that use events), at the cost of one global read per call when
  nobody listens.
* A denied authorization renders the framework's plain 403 page for HTML
  (use `rescue_from Facet::NotAuthorized` for a template).
