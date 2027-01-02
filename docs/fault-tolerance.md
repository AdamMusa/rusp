# Fault tolerance: the supervision tree

A Rusp app is one binary, and when it serves it is a small tree of
processes: a master that owns the listening socket, and the children it
supervises. Every long-running process the master owns is a child with a
specification, children belong to groups, and each group has a restart
strategy and a restart intensity. A crash is contained to one process and
handled by rules you can read, instead of being retried blindly forever.

Inside a process, the same model applies to actors (links, monitors,
`trap_exit`, supervisors with strategies and a restart intensity): see
[concurrency.md](concurrency.md).

- [The tree](#the-tree)
- [Child specifications](#child-specifications)
- [Strategies](#strategies)
- [Nested groups](#nested-groups)
- [Restart intensity and failed groups](#restart-intensity-and-failed-groups)
- [App children: `Rusp.supervise`](#app-children-ruspsupervise)
- [Boot steps and the listener](#boot-steps-and-the-listener)
- [Dynamic children: `Rusp.supervisor`](#dynamic-children-ruspsupervisor)
- [Unique tasks: `Rusp.unique_task`](#unique-tasks-ruspunique_task)
- [Shutdown and reloads](#shutdown-and-reloads)
- [What a crash affects](#what-a-crash-affects)
- [Fresh and fast](#fresh-and-fast)
- [Seeing it: `bin/<app> supervisor`, the dashboard, `/up`, telemetry](#seeing-it)
- [Settings](#settings)
- [Cost](#cost)
- [Limits](#limits)

## The tree

```
master (pid 4242: the listening socket, no request is served here)
├─ system    database       boot step: pending migrations, the job tables
│            checkpointer   SQLite WAL checkpoints (task in the master; a process with RUSP_CHECKPOINTER=process)
├─ services  inbox_poller   your Rusp.supervise children, by group, in the order declared
├─ jobs      job runner     the job queue and the scheduler (config/schedule.rb)
└─ web       worker.0 .. worker.N-1   one event loop each
```

Groups start in this order and stop in the reverse order: on shutdown the
workers drain first, then the job runner finishes its job, then your
services stop, and the system group goes last. Inside a group, children
start in the order they are declared and stop in reverse.

How many workers run and which of them accept connections is not the
tree's decision: the elastic controller places load (docs/performance-http.md),
and with `RUSP_MIN_WORKERS` a worker the load does not need is `idle`
(not forked) rather than failed. The tree restarts a worker that dies; it
never forks one for load.

## Child specifications

| Field | Meaning |
|---|---|
| id | `worker.3`, `jobs`, `checkpointer`, or your child's name |
| start | how the child is started (a fork of the master, which has the whole app loaded) |
| restart | `:permanent`: restarted after any exit. `:transient`: restarted only after an abnormal exit (a signal, a non-zero status, a stale heartbeat). `:temporary`: never restarted |
| shutdown | seconds between SIGTERM and SIGKILL when the master stops it |
| group | which group it belongs to; its position there is its start order |
| heartbeat | (app children) seconds without `child.alive!` before it is restarted |

Built-in children: workers and the job runner are `:permanent`; a
worker's shutdown timeout is `RUSP_SHUTDOWN_GRACE_MS` plus 2 s (it stops
accepting and finishes its in-flight requests within the grace itself),
the job runner's the grace plus 5 s, the checkpointer's 5 s.

Every child also keeps its own backoff: restarted at once after it exits,
but 100 ms, doubling up to 5 s, while it keeps dying within a second of
starting. A worker that exits to
hand its memory back (`RUSP_RECYCLE_MB`) or because it was idle
(`RUSP_MIN_WORKERS`) did not fail: it is replaced (or left idle) without
backoff and without counting as a restart.

## Strategies

Per group:

* `:one_for_one` (the default): only the child that exited is restarted.
* `:rest_for_one`: the child's later siblings are stopped too, the last
  first and one at a time, and everything restarts in order. For
  dependents: a bridge started after the connection it uses.
* `:one_for_all`: every child of the group is stopped and restarted.

The web group is always one-for-one: a crashed worker never takes its
siblings down.

```ruby
Rusp.supervision_group :feeds, strategy: :rest_for_one
Rusp.supervise :feed_connection, group: :feeds do |child| ... end
Rusp.supervise :feed_bridge, group: :feeds do |child| ... end   # restarts with the connection
```

### Nested groups

A group can sit inside another, with its own strategy and intensity:

```ruby
Rusp.supervision_group :feeds, strategy: :one_for_all
Rusp.supervise :feed_registry, group: :feeds do |child| ... end
Rusp.supervision_group :feed_runners, parent: :feeds, max_restarts: 10, within: 60
Rusp.supervise :runner_a, group: :feed_runners do |child| ... end
Rusp.supervise :runner_b, group: :feed_runners do |child| ... end
```

The nested group takes the place of its `Rusp.supervision_group` line
among its parent's children: here `feed_registry`, then the runners.
Inside it, its own strategy applies (a crashed runner restarts alone). To
its parent it is one member: when the parent's strategy restarts members,
a nested group's children are stopped and restarted with them, in order.
When the nested group fails its own intensity, that counts as one restart
of the parent (which can fail in turn), and the parent's strategy takes
its siblings along: with `one_for_all` above, the registry is restarted
together with the runners when their cool-down ends. While a group is
failed, the groups nested in it wait for its retry. The built-in groups
(system, jobs, web) are not nested.

## Restart intensity and failed groups

A group allows at most `max_restarts` restarts within `within` seconds
(default 5 in 10; the web group allows one per worker if that is more).
One more and the group is **failed**:

* the master logs it at error level:
  `supervision: group feeds FAILED: 6 restarts within 10s (limit 5); last: feed_bridge (pid 812) exited (status 1). Its stopped children stay down for 10s, then the group is retried; the health check answers 503 meanwhile`;
* it emits the `rusp.supervisor.group_failed` telemetry event (handlers run
  in the master: page someone from there);
* `GET /up` answers **503** with the reason (`FAILED: group feeds failed: ...`),
  so a load balancer takes the instance out instead of sending traffic
  into a crash loop;
* the group's crashed children stay down (`held`) for `cooldown` seconds
  (default 10); its children still running are left alone, and every
  other group carries on;
* after the cool-down the group is retried with a fresh count
  (`rusp.supervisor.group_retry`); if the cause is gone it stays up and
  `/up` answers 200 again, otherwise it fails again after the next burst.

The master itself never exits because a child keeps crashing: a crash loop
is visible (logs, telemetry, `/up`, the dashboard, `bin/<app> supervisor`),
not hidden behind endless restarts, and not escalated into an outage of
every group.

```ruby
Rusp.supervision_group :feeds, max_restarts: 3, within: 60, cooldown: 30
Rusp.supervision_group :jobs, max_restarts: 10, within: 60      # the built-in groups take settings too
```

## App children: `Rusp.supervise`

```ruby
# config/app.rb, config/application.rb or config/initializers/*.rb
Rusp.supervise :inbox_poller, restart: :permanent, shutdown: 30, group: :services, heartbeat: 60 do |child|
  until child.stopping?
    Inbox.poll_once            # models, jobs, mailers, Rusp.broadcast: the whole app is loaded
    child.alive!               # heartbeat
    child.sleep_for(5)         # wakes early when the server stops
  end
end
```

Each runs in its own process, forked from the master after the app has
booted; it serves no HTTP. The block gets a child with:

| | |
|---|---|
| `child.stopping?` | the server is stopping (SIGTERM from the master): finish and return |
| `child.alive!` | heartbeat; with `heartbeat: N`, no beat for N seconds and the master stops it (SIGTERM, then SIGKILL after `shutdown:`) and restarts it as an abnormal exit |
| `child.sleep_for(s)` | sleeps, waking early when the server stops; false if it was woken |
| `child.name`, `child.restarts` | its name; how many times it was restarted |
| `child.log(msg)` | a log line prefixed with its name |

The block returning is a normal exit (status 0); an exception escaping it
is logged and is an abnormal exit (status 1). `Rusp.broadcast` from a
child reaches the workers' WebSocket subscribers (each app child has its
own slot in the broadcast hub). Children need the master: with
`RUSP_WORKERS=0` (one process, no master) they are not started and the
boot log says so.

## Boot steps and the listener

```ruby
Rusp.boot_step :warm_cache, group: :services, timeout: 120 do |step|
  Product.featured.each { |p| Rusp.cache.write("product/#{p.id}", p.to_json) }
  step.log("warmed")
end
Rusp.supervise :feed_bridge, group: :services, ready: 30 do |child|
  conn = Feed.connect
  child.ready!                 # the workers start after this
  conn.each_message { |m| Rusp.broadcast("feed", m) ; break if child.stopping? }
end
```

A boot step runs once while the server starts, at its place in the tree
(the default group is `system`, after the database step): what follows it
starts only once it has finished. It runs in a short-lived process forked
from the master, so it prepares what outlives that process -- the
database, files, a cache store, a remote service -- and leaves no state
in the master. The database setup (pending migrations, the job tables) is
the first step of the system group.

A step that raises, exits non-zero or outlives its `timeout:` stops the
startup: what had started is stopped in reverse order, the log says
`boot step warm_cache failed (status 1 after 210 ms); not starting`, and
the program exits with status 1. No worker has accepted a connection.

`ready: N` on a child makes the startup wait (up to N seconds) for its
`child.ready!` before going on; a child that exits or is not ready in time
stops the startup the same way.

**The listener starts last.** The listening socket is opened just before
the first worker forks, after every boot step and every child before the
workers: until then connections are refused, not queued for an app that is
half started. After a SIGHUP reload the socket is inherited and never
closed: the previous workers keep serving while the new tree boots.

## Dynamic children: `Rusp.supervisor`

One supervised process per long-lived entity -- a tenant's queue
consumer, a room's bot, a connection to a remote hub -- started and stopped
by app code while the server runs:

```ruby
# config/initializers/consumers.rb: the group and its children's code
Rusp.supervision_group :tenant_consumers, dynamic: true, max_children: 200,
                       restart: :transient, shutdown: 15, heartbeat: 0 do |child|
  consumer = Consumer.new(child.name, child.arg)   # child.name: the id it was started with
  consumer.poll until child.stopping?
end

# anywhere in the app: a controller, a job, a channel, another child
ref = Rusp.supervisor.start_child(:tenant_consumers, tenant.slug, arg: tenant.queue_url)
ref.os_pid     # its process (ref.name: the id, ref.group_name: the group)
ref.created    # false: one with that id was running already, and this is it
Rusp.supervisor.stop_child(:tenant_consumers, tenant.slug)   # => false when there was none
Rusp.supervisor.child?(:tenant_consumers, tenant.slug)
Rusp.supervisor.children(:tenant_consumers)                  # => ["acme", "globex"]
```

* Ids are unique per group: starting an id that is running answers the
  running child.
* The master does the fork: the asking process writes its request into
  the shared mapping, wakes the master through a pipe and waits for the
  answer (a few milliseconds; at most 10 s before
  `Rusp::SupervisionError`).
* The child's code is the group's block, declared at boot (a process
  forked by the master cannot carry a closure from a worker's memory); it
  gets the id and the `arg:` string.
* `restart:` per start (default the group's: `:transient`, so a child that
  returns is gone and its id free, and one that crashes is restarted); the
  group's restart intensity and cool-down apply as to any group, and a
  dynamic group is one-for-one.
* `max_children:` (default 100) caps the group: one more start raises
  `Rusp::SupervisionError` ("group tenant_consumers: max_children (200)
  reached"); so does starting one in a failed group or while the server
  stops.
* On shutdown they stop with their group, in reverse order of starting.
* Nothing exists until the first `start_child`: no process, no request
  slot in use.

## Unique tasks: `Rusp.unique_task`

```ruby
result = Rusp.unique_task("reindex:#{shop.id}") { Search.reindex(shop) }   # => :ok or :error
```

The block runs once across the whole server for a key: in the first
caller's process, while every other caller with the same key -- in any
worker, the job runner, any child -- waits for that run and gets the same
`:ok` or `:error` (`:error` when the block raised; the exception is logged
once, by the runner). When the run ends the key is free: the next call
runs the block again.

It is crash-safe: if the runner's process dies in the middle (a crash, a
kill), its waiters get `:error` at once and the key is released (the
master releases the keys of every process it reaps, and a waiter checks
that the runner still exists). The keys live in the master's shared
mapping: no file, no database, nothing until the first call.

A waiter polls every 2 ms; in a worker that holds its event loop, so long
tasks belong in a job or a child. Keys are at most 127 bytes; at most 128
keys run at once; calling the same key again from inside its own run
raises. With `RUSP_WORKERS=0` (one process) the block simply runs.

## Shutdown and reloads

SIGTERM or SIGINT to the master stops the tree in reverse order, one step at
a time: all the workers together (they stop accepting and drain: requests in
flight finish, idle keep-alive connections close, and a connection whose
request is on the way -- bytes not yet read, or accepted in the last second
and not yet written to -- is answered with `Connection: close`), then the
job runner, then your groups (last group first, last child first), then the
system group. A child still running at the end of its shutdown timeout is
killed (`... did not stop within 1000ms; killed`). Under systemd use
`KillMode=mixed` (docs/deploy.md) so the stop signal goes to the master
alone and the order holds; with the default mode every process gets SIGTERM
at once. A terminal's Ctrl-C reaches every process at once too.

SIGHUP (zero-downtime reload) is unchanged: the new program boots, forks a
new tree on the inherited socket and asks the previous processes (app
children included) to drain; for a moment both generations of an app child
run.

## What a crash affects

| What dies | What is lost | What contains it |
|---|---|---|
| a worker (segfault, abort, OOM kill) | that worker's connections only: its in-flight requests, its keep-alive connections, its WebSockets (at most `RUSP_WORKER_SOCKETS`, 16,384 by default, per worker); presence entries it owned are dropped | the other workers keep their connections and take over accepting at once (the listening socket is shared and the kernel keeps queueing); connections being passed to the dead worker wait in its inbox for its successor; the tree restarts it after its backoff |
| an error that escapes a worker's event loop, or `Rusp.crash!` | that worker's connections | let it crash: the worker logs the error with its backtrace and exits (status 70); the tree forks a fresh worker from the master, whose state is pristine because the master never serves (`RUSP_LOOP_RESTART=1` restarts the loop in place instead, for setups that cannot afford a fork) |
| a worker whose loop stops turning (a request stuck in a long computation or a blocking call) | that worker's connections | every worker stores a heartbeat on the supervision board at each housekeeping tick of its loop (every 100 ms); one older than `RUSP_WORKER_STALL_MS` (default 10 s; 0: off) is killed with SIGKILL and replaced, the stall logged and counted as a crash -- counted in CPU time: once a worker misses its heartbeat, its CPU time is noted, and it is killed when it has run `RUSP_WORKER_STALL_MS` on a CPU without a loop pass (a loop that spins). A worker that waits for a CPU (on a loaded machine a password hash that needs a second of CPU can take far longer on the clock), is stopped, or sits in a blocking call is left alone: starved is not stuck |
| an exception that escapes one connection's handling | that connection (closed) | the loop carries on; it counts in the worker's error budget |
| a worker past `RUSP_WORKER_MAX_MB` (off by default) | nothing: it stops accepting and finishes its in-flight requests | a fresh worker replaces it at once (not counted as a crash) |
| a worker that keeps failing (more than `RUSP_WORKER_ERROR_BUDGET` exceptions escaping a connection's handling or the event loop within `RUSP_WORKER_ERROR_WINDOW_S`; defaults 50 in 10 s; a request's own failure, answered 500, does not count: a client could retire workers at will) | nothing: it is assumed poisoned and retires gracefully (stops accepting, finishes its in-flight requests) | a fresh worker replaces it at once; a retirement is not counted as a crash (the group's restart intensity still escalates crash loops) |
| an exception in a request | that request (500) | the event loop carries on |
| the job runner | the job it was running, which is retried (jobs left `running` go back to `ready` when the runner restarts); a scheduler tick missed while it is down is skipped | jobs are durable in the database: workers keep enqueueing; the tree restarts the runner |
| an app child | that child's work in progress | its group's strategy: alone (one-for-one) or with its dependents; nothing outside its group is touched |
| a child crashing in a loop | the group's crashed children, held for the cool-down | the group is failed and reported; other groups keep running |
| the master (kill -9) | supervision: nothing restarts children any more | each worker notices its master is gone within a second and drains; your service manager (systemd `Restart=always`, Docker) restarts the binary |

## Fresh and fast

A worker that crashes is replaced at once: the master's SIGCHLD wakes its
loop, it reaps the worker and forks the replacement in the same turn
(backoff applies only to a child that keeps dying within a second of
starting: 100 ms, doubling to 5 s). The replacement is a fork of the
master, which has the app booted and has never served a request, so it
starts clean; it inherits the listening socket, and the other workers
never stop accepting. The master measures the time from the exit to the
replacement's first loop pass (accepting) and logs it
(`worker 1 replaced in 3 ms (exit to accepting)`); the dashboard lists every
replacement with its reason, time and that latency. The target is under 50
ms on a quiet machine; `test/supervision_feature_test.rb` segfaults a
worker under load, checks that no request on the other worker fails and
prints the measured time.

What a crash loses: the requests in flight on that worker (their
connections are closed or reset: the client sees an error and may retry),
its keep-alive connections and WebSockets (clients reconnect), and
anything the worker held only in its memory (an in-process cache, rate
limit counters, presence entries). Jobs are at-least-once: a job the job
runner was running when it died goes back to `ready` and runs again, so
jobs must be safe to repeat. Database transactions that had not committed
are rolled back by the database.

## Seeing it

`bin/<app> supervisor` (or `rusp supervisor` in development) prints the
running server's tree, from the state file the master keeps
(`tmp/supervisor.txt` in its working directory, `RUSP_SUPERVISOR_FILE` to
move it, `""` for none; a master in C writes it from a second after the
start):

```
Supervision tree: master pid 4242, port 3000, up 2h 05m
CHILD           KIND     STATE    PID   UPTIME  RESTARTS  POLICY     SHUTDOWN  HEARTBEAT                   LAST EXIT
system (one_for_one; 5 in 10s, cool-down 10s): running; restarts in window: 0
  checkpointer  task     running  4242  2h 05m  0         permanent  5s        -                           -
services (one_for_one; 5 in 10s, cool-down 10s): running; restarts in window: 0
  inbox_poller  service  running  4250  1h 12m  1         permanent  30s       2s ago (timeout 1m 00s)     signal 9, 1h 12m ago
web (one_for_one; 8 in 10s, cool-down 10s): running; restarts in window: 0
  worker.0      worker   running  4243  2h 05m  0         permanent  12s       -                           -
```

It exits with 1 when no server is running from that directory and 2 when a
group is failed, so it works as a check in scripts.

The dashboard's **Supervision** page (`/rusp/dashboard/supervision`) shows
the same tree, live, with nested groups indented, dynamic children by id,
the boot steps with their timing, and the unique-task keys running now
(their runner, how long, how many callers wait). `/up` answers 503 while a group is failed. Telemetry
events, with handlers running in the master:

| Event | Measurements | Metadata |
|---|---|---|
| `rusp.supervisor.exit` | uptime (ms), restarts | child, group, reason, action (`restart`, `held`, `exited`) |
| `rusp.supervisor.group_failed` | restarts, within (s), cooldown (s) | group, reason |
| `rusp.supervisor.group_retry` | held | group, reason |

## Settings

| | Default | |
|---|---|---|
| `RUSP_MAX_RESTARTS` | 5 | default restart intensity: restarts ... |
| `RUSP_MAX_RESTARTS_WITHIN_S` | 10 | ... within this many seconds |
| `RUSP_GROUP_COOLDOWN_S` | 10 | how long a failed group's crashed children stay down |
| `RUSP_SUPERVISOR_FILE` | `tmp/supervisor.txt` | the state file for `bin/<app> supervisor` (`""`: none) |
| `RUSP_WORKER_ERROR_BUDGET`, `RUSP_WORKER_ERROR_WINDOW_S` | 50, 10 | exceptions that may escape a connection's handling or the event loop within the window before the worker is retired and replaced (0: off; requests' 500s do not count) |
| `RUSP_WORKER_MAX_MB` | 0 (none) | a hard memory cap: a worker whose footprint passes it, busy or not, finishes its in-flight requests and is replaced (recycling covers idle workers that grew; docs/performance-memory.md) |
| `RUSP_WORKER_STALL_MS` | 10000 | a worker that runs this long on a CPU without a loop pass is killed and replaced (0: off) |
| `RUSP_LOOP_RESTART=1` | (off) | restart a crashed event loop inside its worker instead of replacing the worker |
| `RUSP_CHECKPOINTER=process` | (in the master) | run the WAL checkpointer in a child of its own |
| `Rusp.supervision_group name, strategy:, max_restarts:, within:, cooldown:, parent:` | | per group; `parent:` nests it |

## Cost

Nothing on the request path: the workers' event loops do not know the tree
exists. Checked on `examples/hello` (one worker, 16 pipelined requests per
write): the C that Spinel generates for every function a request goes
through is the same as before the tree (only class ids are renumbered), and
the worker's instructions per request stay within run-to-run noise (`/`:
11.1k before, 11.5k after; `/users/42`: 18.0k and 18.1k; the machine's own
noise is about 5%). One lesson from that check: the first version named a
child spec's accessors `kind`, `pid`, `app` and `label`, which other
framework classes define too, and Spinel's inference widened those names:
+3.4k instructions per hello request, from classes the request never
touches. The tree's classes use names of their own. A worker reads the shared state only when `/up` or the dashboard's
page is asked for (one C call for `/up` when nothing is failed). The master
rebuilds the published state only when something changes (and once a
second while children send heartbeats). The checkpointer stays a task inside
the master by default, so the tree adds no process and no memory unless you
declare children. `test/supervision_feature_test.rb` kills children with
SIGKILL and SIGSEGV and checks the policies, strategies, intensity, the 503,
heartbeats, the shutdown order and timeouts.

### Binary size

`rusp build` compiles the parts of the tree an app opts into -- its own
children, groups and nested groups, boot steps, dynamic children, unique
tasks (`lib/rusp/server/supervision_tree.rb`) -- only when a file the
program loads names `Rusp.supervise`, `supervision_group`, `boot_step`,
`unique_task` or `Rusp.supervisor` (otherwise it passes
`-D RUSP_SUPERVISION_TREE=false`; `RUSP_SUPERVISION_TREE=1` forces them
in). Every app keeps the fixed groups with all their defaults. The
published state and `bin/<app> supervisor`'s table are built in C, and so
are the tree's log lines, which the generated code would make far larger.
A hello app is 2,625,176 bytes against 2,410,120 before the tree.

## Limits

* Boot steps run again on every SIGHUP reload, in the new program; one
  that fails there makes the new program exit, and the previous workers
  drain once they notice their master is gone (as a failing migration did
  before): the service manager restarts the binary. Check a release with
  `bin/<app> --check` and its steps in staging first.
* A boot step cannot leave state in memory for the workers (it runs in its
  own process); put what it prepares in the database, a file or a cache store.
* Dynamic children are not carried across a SIGHUP reload: the new
  program starts with its dynamic groups empty (the previous children
  drain with the previous generation); start them again from app code
  (a boot step or a child that reads which entities need one).
* At most 16 dynamic children at a time have a slot in the broadcast hub;
  `Rusp.broadcast` from the others reaches no WebSocket.
* The tree lives in the master: if the master itself is killed, nothing
  restarts the children (they drain and exit); restarting the binary is the
  service manager's job.
* Heartbeats are for app children; workers are watched by the elastic
  controller instead (a loop that has not turned for half a second stops
  being given connections), not restarted for being slow.
* An app child has no telemetry slot: what it does is not in the dashboard's
  request and SQL numbers.
* Children are restarted with SIGTERM-then-SIGKILL semantics only; a child
  holding an external lock should release it on `child.stopping?`.
* Ordered shutdown needs the stop signal to reach the master alone
  (`KillMode=mixed` under systemd, Docker's default `docker stop`).
