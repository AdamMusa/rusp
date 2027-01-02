# Application services

Jobs and queues, the scheduler, events and instrumentation, notifications,
authorization, presence, a shared cache and an authentication generator:
the parts of a web application that sit around the request cycle, most of
which Rails leaves to gems. Jobs follow the [Active Job guide](https://guides.rubyonrails.org/active_job_basics.html)
with the differences noted below.
All of them are plain Ruby compiled by Spinel; none uses reflection at run
time. Where behaviour depends on the app's own classes (which job class a
queued row names, which policy method an action asks, which listener an
event reaches), `rusp build` writes the dispatch as ordinary code into
`tmp/rusp/services.rb` (a `case` over class names).

`rusp build` loads each service only when the app uses it (it reads the
sources: `config/schedule.rb`, `app/listeners`, `Rusp::Notifiable`,
`app/policies`, `Presence`, `cache_store`), so an app pays nothing for
what it does not use. The example app is [`examples/services`](../examples/services);
its black-box suite is `test/services_feature_test.rb`.

App layout additions: `app/listeners/`, `app/notifications/`,
`app/policies/`, `app/controllers/concerns/`, `config/schedule.rb`.

## Jobs and queues

```ruby
class WelcomeEmailJob < Rusp::Job
  queue_as :mailers                 # named queue (default "default")
  queue_with_priority 10            # lower runs first (default 0)
  unique_for 60                     # same class + arguments: dropped for 60 s
  retry_on Net::ReadTimeout, wait: :exponentially_longer, attempts: 8
  retry_on attempts: 5              # any other error (2**n s backoff)
  discard_on Rusp::RecordNotFound  # dropped, not retried, not kept
  before_perform :log_start         # or a block: before_perform { |job| ... }
  after_perform { |job| Rusp.log("done #{job.job_id} after #{job.executions} attempt(s)") }

  def perform(args)
    user = User.find(args["user_id"])
  end
end

WelcomeEmailJob.perform_later("user_id" => 1)                   # -> job id (0 if a unique duplicate)
WelcomeEmailJob.set(wait: 60).perform_later(...)
WelcomeEmailJob.set(wait_until: Time.now + 3600, queue: :low, priority: -5).perform_later(...)
WelcomeEmailJob.perform_now(...)                                # here, with callbacks
```

Active Job's forms work too: `StampJob.perform_later(post, "x", upcase:
true)` calls `perform(post, suffix, upcase: false)` with the record found
again by its class and id (stored as `{"_aj_globalid" => "gid://rusp/Post/1"}`);
Symbols and Symbol keys come back as Strings.

* `wait:` of `retry_on` is seconds, or `:exponentially_longer` /
  `:polynomially_longer` (attempts⁴ + 2 s). Default 3 s for
  error-specific rules.
* Unique jobs hold a lock in `rusp_job_locks` from enqueue until the job
  finishes, is discarded or fails for good, or until `unique_for` expires.
* The runner claims jobs by priority, then due time. `RUSP_QUEUES=critical,default,*`
  orders queues (and, without `*`, restricts the runner to the listed ones).
* The supervisor starts the job-runner process with the workers when the
  app defines jobs of its own, uses the scheduler, the SQLite cache or a
  telemetry exporter, or finds jobs already queued at boot (telemetry alone,
  as with the dashboard, does not: the runner reports itself once it runs).
  An app whose only jobs
  are Rusp's (mail delivery, notifications, event listeners) starts it on
  the first enqueue instead (the worker signals the master, SIGUSR2; the
  runner is up within ~50 ms and stays up, restarted if it dies), which
  saves a process at idle. `RUSP_JOBS_EAGER=1` always starts it at boot.
* A job instance knows `arguments`, `job_id`, `executions` (attempt number)
  and `queue_name`.
* Jobs created by older Rusp versions are migrated in place (new columns
  are added to `rusp_jobs`); the job tables are created in the master
  before workers fork.

### Batches

```ruby
batch = Rusp::Batch.new("import", args: { "import_id" => 7 })
          .add(ImportRowJob, "row" => 1)
          .add(ImportRowJob, "row" => 2)
          .on_success(ImportDoneJob)        # every job succeeded            (then)
          .on_failure(ImportFailedJob)      # the first job that failed for good (catch)
          .on_complete(ImportCleanupJob)    # finished or cancelled, either way (finally)
          .dispatch

b = Rusp::Batch.find(batch.id)
b.total_jobs; b.pending_jobs; b.processed_jobs; b.failed_jobs; b.progress   # 0..100
b.finished?; b.cancelled?; b.cancel; b.as_json; Rusp::Batch.recent(20)

class ImportRowJob < Rusp::Job
  def perform(args)
    return if batch&.cancelled?     # batch / batch_id inside a job
  end
end
```

The batch and its jobs are written in one transaction (a runner never
sees half a batch), in `rusp_batches`. A job counts once: when it
succeeds, or when it fails for good (its retries used up, or
`discard_on`). When the last one is done the batch is finished: the
success job runs if none failed, then the complete job; the failure job
runs as soon as the first job fails. Callback jobs receive the batch's
`args` plus `"batch_id"`. `cancel` deletes the jobs still waiting and runs
the complete job. Retrying a dead job from the dashboard later does not
change the counts.

### Chains

```ruby
chain = Rusp::Chain.new(args: { "podcast_id" => 7 })      # merged into every job's args
          .add(ProcessPodcastJob, "step" => "process")
          .add(OptimizePodcastJob)
          .add(ReleasePodcastJob)
          .on_failure(PodcastFailedJob)                     # gets "failed_job" and "chain_id"
          .dispatch
c = Rusp::Chain.find(chain.id)
c.position; c.total; c.status                               # "running", "finished", "failed"
chain_id                                                    # inside a chained job
```

A chain enqueues each job only once the previous one
succeeded (after its retries, as its class declares). When a job fails
for good or is discarded, the chain stops (the rest never runs) and
`on_failure` is enqueued. The chain is a row of `rusp_chains`; the job
runner enqueues the next step in the same transaction that advances it.

### Dashboard

In development (or with `RUSP_JOBS_DASHBOARD=1`; outside development it then needs HTTP Basic with `RUSP_JOBS_PASSWORD`, else 403) the framework mounts:

| | |
|---|---|
| `GET /rusp/jobs` | `{"counts": {"ready","scheduled","running","failed"}, "queues": {name: {...}}, "failed": [{id, class, queue, args, attempts, error, failed_at}], "schedule": [...]}` |
| `POST /rusp/jobs/:id/retry` | a failed job runs again (attempts reset) |
| `POST /rusp/jobs/:id/discard` | deletes a waiting or failed job |

The POST actions accept JSON requests only (`Content-Type: application/json`),
which browsers cannot send cross-site without a CORS preflight.

## Scheduler

```ruby
# config/schedule.rb
Rusp.schedule(timezone: "UTC") do
  every 5.minutes, CleanupJob                    # a job class: enqueued
  every 1.hour, PingJob, at: ":15"               # hh:15
  every 10.seconds, name: "heartbeat" do         # a block: runs in the job runner
    Rusp.cache.increment("beats")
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
  kept in `rusp_schedule`; a tick is claimed with a compare-and-set
  before it runs, so a runner that crashes and restarts never runs it
  again. Ticks missed while the runner was down are skipped (cron's
  behaviour).
* **Time zones:** UTC by default (`RUSP_SCHEDULE_TZ` changes the default);
  a tz database name (DST-aware, through the C library) or a fixed offset
  (`"+09:00"`), per schedule or per entry.
* **Overlap prevention:** `without_overlapping: true` enqueues a job entry
  only when its previous run has finished (a lock the job's completion
  releases; `expires_after:` bounds it, default 24 h).
* Cron syntax: five fields, `*`, lists, ranges, steps, `mon`/`jan` names,
  and Vixie cron's either-day-field rule.
* Durations: `5.minutes`, `2.hours`, `1.day`, `30.seconds`, `1.week`
  (Integer is reopened), or `Rusp.minutes(5)` and friends.
* `Rusp::Scheduler.current_tick` is the tick being run; the dashboard
  lists each entry's next run, last tick, run count and last error.

## Events and instrumentation

```ruby
Rusp.events.subscribe("order.placed") { |e| Rusp.log("order #{e[:order_id]}") }
Rusp.events.subscribe("order.*") { |e| ... }          # prefix wildcard; "*" for all

class SendReceipt < Rusp::Listener                      # app/listeners/send_receipt.rb
  listen "order.placed", queued: true                    # in the job runner (queue "events")
  def handle(event)
    Order.find(event[:order_id])
  end
end

Rusp.events.emit("order.placed", order_id: 1)            # or emit(name, { "order_id" => 1 })

value = Rusp.instrument("payment.charge", amount: 5) { gateway.charge }
# subscribers get the payload plus duration_ms (and "exception" if it raised)
```

* `Event#[]` takes Symbols or Strings (queued listeners receive the payload
  through JSON). `e.name`, `e.payload`, `e.duration_ms`.
* Sync subscribers and listeners run inside `emit`; their errors
  propagate.
* Built-in events, published only while someone listens:
  `"http.request"` (method, path, status, duration_ms) and `"sql.query"`
  (sql, duration_ms), and Rails' instrumentation events
  (`"process_action.action_controller"`, `"sql.active_record"`,
  `"render_template.action_view"`, ...: [tooling.md](tooling.md#instrumentation-events)).
  A failing subscriber of these is logged, never breaks the request or
  query.
* `Rusp::LogSubscriber.attach(sql: true, requests: false)` logs them as
  one line each. SQL is logged by default in development, inside the
  request's log lines ([tooling.md](tooling.md#request-logs);
  `RUSP_LOG_SQL=0` turns it off, `RUSP_LOG_SQL=1` on in any environment);
  the framework's own tables (`rusp_jobs`, ...) are not logged.

## Notifications

```ruby
class CommentPosted < Rusp::Notification               # app/notifications/comment_posted.rb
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

  def to_mail                                             # a Rusp::Message
    mail to: notifiable.email, subject: "New comment", body: @comment.body
  end

  def to_broadcast                                        # default: to_database
    { "body" => @comment.body }
  end
end

class User < ApplicationRecord
  include Rusp::Notifiable
end

user.notify(CommentPosted.new(comment))      # queued or not, as the class says
user.notify_now(CommentPosted.new(comment))
user.notifications                           # newest first: each, to_a, count, first, limit, find, as_json
user.notifications.unread.count
user.notifications.unread.mark_as_read
user.notifications.first.data["body"]
user.notifications.first.mark_as_read / read? / notification_type
```

### More channels: webhooks, Slack, your own

```ruby
class OrderShipped < Rusp::Notification
  def via
    [:database, :webhook, :slack, :sms]
  end

  def to_webhook        # a signed JSON POST (see "Outgoing webhooks")
    webhook notifiable.webhook_url, { "event" => "order.shipped", "id" => @order.id }, secret: notifiable.webhook_secret
  end

  def to_slack          # a Slack incoming webhook
    slack "Order #{@order.id} shipped", blocks: [{ "type" => "section", "text" => { "type" => "mrkdwn", "text" => "*Shipped*" } }]
  end

  def to_channel(name)  # the payload for channels registered by the app
    { "to" => notifiable.phone, "text" => "Your order shipped" }
  end
end

# config/application.rb
Rusp.notification_channel(:sms) { |user, payload| SmsGateway.deliver(payload["to"], payload["text"]) }
```

* `:webhook` and `:slack` always deliver through the job runner (an HTTP
  call each, retried). Slack's URL is `slack url:`, else the notifiable's
  `slack_webhook_url` (define it in the model), else `SLACK_WEBHOOK_URL`.
* A custom channel's block gets the notifiable and the payload (a Hash
  that went through JSON); for queued notifications it runs in the job
  runner (`NotificationChannelJob`), which finds the notifiable again by
  class and id.
* The `notifications` table comes from a framework migration (applied
  with the app's own).
* The broadcast channel sends `{"type":"notification","id":..,"notification_type":..,"data":{..}}`
  with `Rusp.broadcast` to `user.notification_stream`
  (`"notifications:User:5"`; override it in the model). Stream it from a
  channel that checks the connection's user.
* Mail uses the mailer API (`Rusp::Mailer#mail`), delivered with
  `deliver_now`, or `deliver_later` for queued notifications.
* Queued notifications render their payloads when `notify` runs (so no
  object needs serializing) and are delivered by `NotificationDeliveryJob`.

## Outgoing webhooks

```ruby
Rusp::Webhook.deliver("https://example.com/hooks", { "event" => "order.paid", "id" => 5 },
                       secret: ENV["HOOK_SECRET"].to_s, headers: { "X-Tenant" => "acme" })

# the receiving side (in a Rusp app; other frameworks check the same header)
Rusp::Webhook.verify(ENV["HOOK_SECRET"].to_s, request["rusp-signature"], request.body)  # true / false
```

Deliveries are jobs (`WebhookDeliveryJob`, queue `webhooks`): JSON POSTed
from the job runner, retried with exponential backoff (6 attempts) until
the receiver answers 2xx. With a secret, each request carries
`Rusp-Signature: t=<unix time>,v1=<hex HMAC-SHA256 of "<t>.<body>">`
(Stripe's scheme; `verify` refuses signatures older than five minutes,
`tolerance:` changes it), and every request a `Rusp-Webhook-Id` that
stays the same across retries, so receivers can drop duplicates. Loaded
only by apps that use `Rusp::Webhook`, `to_webhook` or `to_slack`.

## Incoming webhooks: verifying signatures

```ruby
class StripeWebhooksController < ApplicationController
  skip_forgery_protection

  def create
    return head(:bad_request) unless Rusp::Webhook.verify_stripe(request, ENV["STRIPE_WEBHOOK_SECRET"].to_s)
    event = JSON.parse(request.body)
    # ...
    head :ok
  end
end

Rusp::Webhook.verify_github(request, ENV["GITHUB_WEBHOOK_SECRET"].to_s)
Rusp::Webhook.verify_hmac(request, secret, header: "X-Shopify-Hmac-Sha256", encoding: "base64")
Rusp::Webhook.verify_hmac(request, secret, header: "X-Signature", prefix: "sha256=", algorithm: "sha256",
                           timestamp_header: "X-Timestamp", template: "{timestamp}.{body}", tolerance: 300)

# on strings (a job, a test):
Rusp::Webhook.stripe_valid?(payload, signature_header, secret, tolerance: 300)
Rusp::Webhook.github_valid?(payload, "sha256=...", secret)
Rusp::Webhook.hmac_valid?(secret, payload, signature, algorithm: "sha512", encoding: "hex", prefix: "")
```

* **Stripe** (`Stripe-Signature: t=<unix>,v1=<hex>,v1=...`): each `v1` is
  the HMAC-SHA256 of `"<t>.<raw body>"`; valid when one of them matches
  (all are compared, so a secret roll with two `v1` values works) and `t`
  is within `tolerance` seconds (default 300, Stripe's) of now, either
  way. `v0` and other schemes are ignored; a header with two `t` values is
  refused.
* **GitHub** (`X-Hub-Signature-256: sha256=<hex HMAC-SHA256 of the body>`);
  the SHA-1 `X-Hub-Signature` is not accepted.
* **Generic**: HMAC with `sha1`, `sha256`, `sha384` or `sha512`, encoded
  `hex` (case-insensitive), `base64` or `base64url`, after an optional
  `prefix:`; over the body, or over `template:` with `{timestamp}` and
  `{body}` when the sender signs a timestamp (then `timestamp_header:`
  names it, and a timestamp more than `tolerance` seconds away is
  refused). That covers Shopify, Slack (`template: "v0:{timestamp}:{body}"`,
  `prefix: "v0="`), Twilio-style and most in-house schemes.

Every MAC is compared in constant time; nothing about the secret or the
signature is logged. Verify `request.body` (the raw bytes) before parsing
it. These helpers need no HTTP client: an app that only verifies does not
link it. The header parsing is fuzzed under ASan+UBSan
(`test/fuzz/parsers.rb webhook`); `lib/rusp/integrations/webhooks/test/unit/webhook_verify_test.rb` checks
GitHub's documented example and OpenSSL-made Stripe and HMAC signatures,
and `test/integrations_feature_test.rb` drives them through an app.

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
Rusp.gate(:admin) { |user| !user.nil? && user.admin? }
Rusp.gate(:edit_settings) { |user, team| team.owner_id == user.id }
allowed?(:admin) / denied?(:admin) / authorize_gate(:edit_settings, @team)
Rusp.allows?(:admin, user)
```

* A denial raises `Rusp::NotAuthorized` (a `Rusp::Forbidden`): 403,
  `{"error": "not allowed to update? this Post", "status": 403}` for JSON
  clients. `rescue_from Rusp::NotAuthorized` customizes it.
* Defaults: `index? show? create? update? destroy?` are false;
  `new?` asks `create?`, `edit?` asks `update?`.
* Policies are found by name (`Post` → `PostPolicy`; `authorize :dashboard`
  → `DashboardPolicy`); `policy_scope(Post)` calls the policy's
  `resolve(Post.all)`.
* The user is `current_user` (override `authorization_user`, e.g. to
  return `token_owner` in an API).
* `rusp build` generates `PostPolicy.policy_actions "update?", ...` and the
  `rusp_query` dispatch from the public `...?` methods of each policy.

## Broadcasts across servers (database adapter)

```ruby
# config/application.rb
Rusp.cable_adapter :database, polling_interval: 0.1, message_retention: 86_400
```

Within one machine a broadcast (`Rusp.broadcast`, Turbo Stream and live
component broadcasts, channels) reaches every worker through the
shared-memory hub at once. With several servers behind a load balancer,
the database adapter also writes each broadcast to `rusp_cable_messages`
in the app's database, and the first event loop of every worker reads the
rows other servers wrote every `polling_interval` seconds (default 0.1;
the loop's tick) and delivers them to its own subscribers: WebSockets,
live components, server-sent event streams. A server's processes share an
origin tag (inherited by its workers and job runner), so its own rows are
skipped: the hub delivered them. Rows older than `message_retention`
seconds are trimmed once a minute. SQLite (one machine, several server
processes), PostgreSQL and MySQL all work. Only apps that call
`Rusp.cable_adapter` compile it; others pay one global test per
broadcast. `Rusp.cable_adapter :redis` does the same through Redis
pub/sub (see "Redis" below).

## Presence

```ruby
class RoomChannel < Rusp::Channel
  def subscribed
    stream_from "room:#{params[:id]}"
    Rusp::Presence.track("room:#{params[:id]}", connection[:user_id].to_s, { "name" => "Ada" })
    transmit_presence_state("room:#{params[:id]}")
  end

  def away(data)
    Rusp::Presence.update("room:#{params[:id]}", connection[:user_id].to_s, { "status" => "away" })
  end
end

Rusp::Presence.list("room:1")
# {"5" => {"metas" => [{"name" => "Ada", "phx_ref" => "…", "online_at" => 1766400000}]}}
```

Subscribers receive join/leave diffs as broadcasts on the stream,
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
`Rusp::Presence.untrack(stream, key)`, `untrack_ref(ref)` and
`count(stream)` complete the API; `track_presence(key, meta, stream:)` in a
channel ties an entry to that subscription explicitly.

## Feature flags

```ruby
# config/application.rb
Rusp.feature(:new_checkout) { |user| !user.nil? && user.beta? }   # a resolver
Rusp.feature(:dark_mode)                                          # off unless switched on
Rusp.feature(:search_v2, default: true)
```

```ruby
Rusp::Feature.active?(:new_checkout, current_user)
feature_active?(:new_checkout)              # controllers and views: for current_user (feature_actor)
feature_active_for?(:new_checkout, team)    # any actor: a record ("Team:3") or a String
Rusp::Feature.activate(:dark_mode)         # on for everyone
Rusp::Feature.activate(:dark_mode, user)   # on for one actor
Rusp::Feature.deactivate(:dark_mode, user) # off for one actor
Rusp::Feature.activate_percentage(:new_checkout, 25)
Rusp::Feature.forget(:dark_mode, user)     # drop one override (the global one without an actor)
Rusp::Feature.purge(:dark_mode)            # drop every override
Rusp::Feature.list                         # each flag with its global state and counts
```

```erb
<% if feature_active?(:new_checkout) %><%= render "checkout/v2" %><% end %>
```

```
$ bin/shop features                         # or `rusp features` in development
beta_dashboard           default off, resolver
dark_mode                on, 1 actor override(s)
new_checkout             default off, 25% of actors
$ bin/shop features:enable dark_mode User:5
$ bin/shop features:percentage new_checkout 50
```

A flag is decided for an
actor by the first of: an override for that actor; the global on/off
override; the percentage of actors (SHA-256 of flag and actor, so an actor
stays in as the percentage grows, and no actor is never in it); the
resolver block; the default. Overrides live in `rusp_features` (a
framework migration) and so hold across workers, restarts and deploys.
Each check is one indexed query; `feature_active?` memoizes per request.
Nothing is cached in a worker's memory, so recycled or restarted workers
never see stale flags.
An undeclared flag raises (typos fail loudly). Resolver results are not
stored: a resolver should be cheap and deterministic.

## Cache shared by all workers

```ruby
# config/application.rb
Rusp.cache_store = :sqlite          # default :memory (per worker, coherent)

Rusp.cache.fetch("stats", expires_in: 60) { expensive }   # any JSON value
Rusp.cache.fetch("report", expires_in: 300, race_condition_ttl: 10) { slow }
Rusp.cache.fetch(post.cache_key, version: post.cache_version) { ... }
Rusp.cache.write("k", { "a" => 1 }, expires_in: 300)
Rusp.cache.read("k")                # {"a" => 1}
Rusp.cache.read_multi("a", "b") / write_multi(h) / fetch_multi("a", "b") { |k| ... }
Rusp.cache.increment("hits")        # atomic across processes (one UPSERT)
Rusp.cache.decrement("left", 2)
Rusp.cache.delete("k") / exist?("k") / clear
```

One table in its own SQLite file (`db/production_cache.sqlite3` next to
the database, or `RUSP_CACHE_PATH`), so cache writes never touch the app
database or its version (what `cache_page` entries are checked against).
Values go through JSON (Hash keys come back as Strings); expired entries
are invisible at once and swept by the job runner. The memory store has
the same API; an explicit write, delete or clear in one worker makes the
others miss that key. For a cache shared by several servers,
`Rusp.cache_store = :redis` (see "Redis" below). The model, the stores
and their trade-offs: [caching.md](caching.md).

## Redis: cache, broadcasts, jobs and rate limits across servers

```ruby
# config/application.rb: each line compiles in what it names, and nothing else
Rusp.cache_store = :redis                               # the cache, shared by every server
Rusp.cable_adapter :redis, channel_prefix: "shop"       # broadcasts across servers
Rusp.job_queue :redis                                    # the job queue (the database queue stays the default)
Rusp.rate_limit_store :redis                             # rate_limit / Rusp.throttled? across servers
```

```
REDIS_URL=redis://:password@10.0.0.5:6379/0       # or redis://user:password@host/db (ACL), rediss://... (TLS)
REDIS_PROTOCOL=3                                  # RESP3 (HELLO 3); default RESP2
REDIS_TIMEOUT=5                                   # seconds, connect and each reply
REDIS_CA_FILE=/etc/ssl/redis-ca.pem               # rediss://: trust this CA (default: the system store)
RUSP_CACHE_REDIS_URL / RUSP_CABLE_REDIS_URL / RUSP_JOBS_REDIS_URL / RUSP_RATE_LIMIT_REDIS_URL   # a server per use (optional)
```

Rusp's own Redis client (the `redis` integration: `lib/rusp/integrations/redis/redis.rb`) is in Ruby over
Rusp's sockets and TLS client, like the PostgreSQL and MySQL clients: no
hiredis, no gem. It speaks RESP2 and RESP3, logs in with a password or an
ACL user, selects the database, pipelines, and reconnects when the server
closed an idle connection (a restart, an idle timeout). Apps can use it
directly:

```ruby
r = Rusp.redis                                 # one connection per process (re-made after fork)
r.call("SET", "k", "v", "PX", 60_000)           # => "OK"; replies as String/Integer/nil/Array/Hash
r.pipeline([["INCR", "a"], ["GET", "a"]])       # one round trip; an error reply stays in its slot
r.get("k"); r.set("k", "v", px: 1000, nx: true); r.del("k"); r.publish("ch", "m")
Rusp::Redis.new("rediss://cache.internal:6380/1", timeout: 2.0, protocol: 3)
```

An error reply raises `Rusp::Redis::CommandError`; a lost connection
`Rusp::Redis::ConnectionError` (a command that was sent when it broke is
sent again only if it is idempotent: reads such as GET, MGET, EXISTS, SCAN;
`call_retry` marks your own); a hostile or broken server
`Rusp::Redis::ProtocolError` (the reply parser bounds bulk strings to
`RUSP_REDIS_MAX_BULK`, default 64 MiB, aggregates to 1,048,576 elements,
nesting to 32 and lines to 64 KiB; it is fuzzed in process under
ASan+UBSan, `ruby test/fuzz/parsers.rb --asan resp`).

**Every call blocks the calling worker** until Redis answers: a fraction
of a millisecond on a local network, at most `REDIS_TIMEOUT`. Call Redis
from jobs for anything slow; the four uses below are designed around it.
An app that uses none of them (and does not name `Rusp::Redis` or
`Rusp.redis`) compiles none of this code and pays nothing.

* **Cache** (`Rusp.cache_store = :redis`): the `Rusp.cache` API of the
  SQLite store (`fetch`, `read`, `write`, `delete`, `exist?`, `clear`,
  atomic `increment`/`decrement`), shared by every server. Keys live under
  `RUSP_CACHE_NAMESPACE` (default `rusp:cache:`); `clear` deletes only
  those (SCAN + UNLINK), never FLUSHDB, so the cache can share a database.
  Values go through JSON; `expires_in:` is a PX expiry (Redis expires
  entries itself). Counters are one EVAL each and get their expiry when
  created. Reads and writes fail soft when Redis is down or slow (a miss;
  logged at most every 10 s); counters raise.
* **Broadcasts across servers** (`Rusp.cable_adapter :redis`): every
  broadcast (`Rusp.broadcast`, Turbo Streams, live components, channels)
  is also PUBLISHed on `<channel_prefix>:rusp_cable` with the server's
  origin; the first event loop of every worker holds a SUBSCRIBE
  connection and reads it on the loop's tick without blocking, so a
  broadcast reaches WebSockets, live components and server-sent event
  streams on the other servers within ~100 ms (on its own server, at once,
  through the shared-memory hub; its own messages are skipped). Delivery
  is at most once. A lost subscription is re-made on a
  later tick (backoff 1-10 s; a connect attempt waits at most 250 ms,
  `RUSP_CABLE_REDIS_CONNECT_TIMEOUT`).
* **Job queue** (`Rusp.job_queue :redis`; `RUSP_JOBS_ADAPTER=database`
  switches back at run time): the Rusp::Job API unchanged (`perform_later`,
  `set(wait:, wait_until:, queue:, priority:)`, `unique_for`, `retry_on`,
  `discard_on`, callbacks, `RUSP_QUEUES`, batches and chains). Jobs are
  hashes under `RUSP_JOBS_NAMESPACE` (default `rusp:jobs:`), waiting in a
  sorted set by due time; a runner claims one with a Lua script that moves
  the best due job (queue order, priority, due time, among the 100
  earliest due) into a `running` set atomically, so runners on any number
  of servers never take the same job. Runners refresh a heartbeat key; the
  jobs of a runner that stopped beating go back to the queue (on start and
  every 30 s): at-least-once delivery. `Rusp::RedisJobs.counts`, `dead`,
  `retry_dead(id)`, `discard(id)` replace the dashboard's jobs page, which
  shows the database queue only.
* **Rate limits** (`Rusp.rate_limit_store :redis`): `rate_limit to:,
  within:` and `Rusp.throttled?` count in Redis (one EVAL: INCR, PEXPIRE
  on a new window), so a limit holds across every server instead of one
  server's workers. That is a round trip on the request path of limited
  routes only, bounded by `RUSP_RATE_LIMIT_REDIS_TIMEOUT` (default
  0.25 s). If Redis is unreachable the hit is counted in the server's
  shared-memory table and Redis is left alone for a second: the limit
  degrades to per server, failing neither open (every request let
  through while the shared store is down) nor closed (a Redis outage would
  become a site outage).

`lib/rusp/integrations/redis/test/redis` (an app) uses all four; `lib/rusp/integrations/redis/test/redis_feature_test.rb` runs two of
its servers against one real `redis-server` (started on private ports,
with a password, an ACL user and TLS), plus a fake server that answers
garbage.

## Authentication generator

```
$ rusp generate authentication
```

Creates (server-rendered, all of it code
the app owns):

* `User` (`email`, `password_digest` (bcrypt via `Rusp::SecurePassword`),
  `email_confirmed_at`, the two-factor columns `otp_secret` (encrypted with
  `encrypts`), `otp_required`, `otp_last_step`, `otp_recovery_codes`,
  `magic_link_nonce`; email
  normalized, password length and confirmation validated) and `Session`
  (one row per signed-in browser: user, random token, IP, user agent) with
  their migrations.
* `app/controllers/concerns/authentication.rb`, included in
  `ApplicationController`: `current_user`, `authenticated?`,
  `require_authentication` (a before_action: redirects to `/sign_in` and
  back afterwards), `require_confirmed_email` (a before_action that
  requires a confirmed address), `start_new_session_for(user, remember:)`, `terminate_session`.
  The browser holds the session token in a signed, HttpOnly, SameSite=Lax
  cookie (Secure behind HTTPS); signing in rotates the CSRF token. A
  session row older than 30 days is refused and deleted.
* Sign up (`/sign_up`), sign in (`/sign_in`, rate limited: 10 attempts per
  3 minutes per IP, across workers), sign out (`DELETE /sign_out`).
* **Remember me**: a checkbox on the sign-in form. Ticked, the cookie lasts
  30 days; otherwise it ends with the browser session.
* **Email confirmation**: sign-up mails (`AuthenticationMailer`, through the
  job queue) a signed link valid for 3 days and bound to the address
  (changing the email invalidates it). `GET /confirmations/:token`
  confirms; `/confirmations/new` asks for another link (rate limited).
  Unconfirmed users can sign in; put `before_action :require_confirmed_email`
  on what needs a confirmed address. `user.email_confirmed?`,
  `user.confirm_email!`.
* **Password reset**: `/passwords/new` mails a link with a signed token that
  expires after 15 minutes and stops working once the password changes;
  resetting signs the user out everywhere and confirms the address.
* **Magic-link sign-in** (passwordless):
  `/magic_links/new` mails a link valid for 15 minutes. Opening it shows a
  button (a POST, so mail scanners that fetch links do not use it up);
  pressing it signs in once: the token is bound to the user's
  `magic_link_nonce`, which one conditional UPDATE moves (of two requests
  with the same link, exactly one wins). It confirms the address, and a
  user with two-factor sign-in still goes through the challenge. Unknown
  addresses get the same answer and no mail.
* **Two-factor sign-in (TOTP)**: `/two_factor` shows a QR code
  (`Rusp::QRCode`, an inline SVG) and the key for an authenticator app;
  the first valid code turns it on and shows ten single-use recovery codes
  (stored as SHA-256 digests). From then on the password alone leads to
  `/two_factor/challenge`, which takes a code (each one is accepted once:
  the last used time step is stored) or a recovery code, within 5 minutes
  of the password. Turning it off asks for the password; new recovery codes
  can be made at any time.
* Views with CSRF-protected forms, the routes, and
  `test/integration/authentication_test.rb`.

Mailed links use `RUSP_HOST` (e.g. `https://shop.example.com`) when set,
so a forged `Host` header cannot point them elsewhere; set it in production
(or restrict hosts with `RUSP_HOSTS`).

`require_authentication` is opt-in per controller
(`before_action :require_authentication, except: [:index, :show]`), so
existing pages keep working. WebSocket connections can authenticate with
the same cookie (see `examples/services/app/channels/application_connection.rb`).
`test/auth_feature_test.rb` generates an app, builds it and drives every
flow over HTTP.

### Sign in with GitHub, Google, ... (OAuth)

```
$ rusp generate oauth github google      # after `rusp generate authentication`
```

Adds an `identities` table (`user`, `provider`, `uid`, `email`; unique on
provider + uid) and `Identity` model, `has_many :identities` on `User`,
`OauthController` with `GET /auth/:provider` and
`GET /auth/:provider/callback`, "Sign in with ..." buttons on the sign-in
page, and one line per provider in `config/initializers/auth.rb`:

```ruby
Rusp::OAuth.provider :github, client_id: ENV["GITHUB_CLIENT_ID"].to_s, client_secret: ENV["GITHUB_CLIENT_SECRET"].to_s
Rusp::OAuth.provider :acme, client_id: "...", client_secret: "...",      # any OAuth 2 / OpenID Connect provider
                      authorize_url: "https://id.acme.test/oauth/authorize", token_url: "https://id.acme.test/oauth/token",
                      userinfo_url: "https://id.acme.test/oauth/userinfo", scope: "openid email profile"
```

Presets: `github` (the primary address and its verified flag from
`/user/emails`), `google`, `gitlab`, `microsoft` (OpenID Connect userinfo);
every URL, the scope and the field names (`uid_field:`, `email_field:`,
`name_field:`, `avatar_field:`) can be overridden. Register the app at the
provider with the callback URL `https://YOUR-HOST/auth/<provider>/callback`
(the host comes from `RUSP_HOST`, else the request).

The flow is the authorization-code grant with PKCE (S256) and a random
`state`, both kept in the encrypted session between the two requests; a
callback with a missing or different state, a provider error
(`?error=access_denied`) or a failed token exchange goes back to the
sign-in page with the reason. The callback then:

1. signs in the user an existing identity belongs to;
2. when someone is signed in, links the provider account to them (or
   refuses, if it belongs to another user);
3. links to the user with the same email address **only if the provider
   says the address is verified** (no account takeover through an
   unverified address), else
4. creates a user (a random password; the address is confirmed when the
   provider verified it, otherwise a confirmation mail goes out).

Users with two-factor sign-in still go through `/two_factor/challenge`.
In your own controllers: `redirect_to oauth_authorize_url(provider,
callback_url), allow_other_host: true`, then `profile =
oauth_profile(provider, callback_url)` (`uid`, `email`, `email_verified`,
`name`, `avatar_url`, `access_token`, `raw`; raises `Rusp::OAuth::Error`).
The token and user requests go through `Rusp::HTTP` (Rusp's own TLS
client) and block the worker for their duration. `test/auth_feature_test.rb`
runs the whole flow against a fake GitHub that checks the PKCE verifier.

### TOTP and QR codes in your own code

```ruby
secret = Rusp::TOTP.random_secret                         # Base32, 160 bits
Rusp::TOTP.provisioning_uri(secret, user.email, issuer: "Shop")
step = Rusp::TOTP.verify(secret, params[:code], after: user.otp_last_step)  # nil, or the step to store
codes = Rusp::TOTP.recovery_codes                         # 10 x "xxxxx-xxxxx"
stored = Rusp::TOTP.digest_codes(codes)
rest = Rusp::TOTP.use_recovery_code(stored, params[:code]) # nil, or the remaining digests
```

```erb
<%= qr_code_svg(@uri, size: 200) %>
```

`Rusp::TOTP` is RFC 6238 (HMAC-SHA1, 6 digits, 30 s, one step of clock
drift either side), checked against the RFC's vectors in
`test/unit/auth_test.rb`. `Rusp::QRCode` encodes byte mode at error
correction level M, versions 1-40, choosing the mask by the standard's
penalty rules. Both load only when the app mentions them.

`flash.now[:notice] = "..."` sets a message for the page being rendered
(not the next request).

## Not done (yet)

* Multi-tenancy: not implemented.
* **Scheduler** entries run in the single job-runner process, between
  jobs: a long job delays the scheduler, and a tick that comes due while
  it runs is skipped (by design, at most once). Use job targets for heavy
  work.
* **Presence** liveness is the operating system's process table (the
  supervisor runs every worker on one host), not network heartbeats. The
  job runner can track entries (they reach every worker) but keeps no
  replica, so it cannot answer a restarted worker's request for state.
* Job classes, listeners and policies must be defined in `app/` (or in
  `lib/rusp`) for `rusp build` to put them in the dispatch tables.
* Request and SQL instrumentation wrap `App#call` and `DB.execute` (only in
  apps that use events), at the cost of one global read per call when
  nobody listens.
* A denied authorization renders the framework's plain 403 page for HTML
  (use `rescue_from Rusp::NotAuthorized` for a template).
