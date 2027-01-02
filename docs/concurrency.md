# Concurrency in a process: actors, tasks and supervisors

Inside one Rusp process, concurrent work runs on the event loop without
threads. There are two units, both scheduled by the loop in C:

| | `Rusp::Actor` | `Rusp.spawn` / `Rusp::Task` |
|---|---|---|
| What it is | an object that handles messages, one at a time | a block on a C coroutine |
| While it waits | no stack: its object and a table slot | a copy of the stack it used |
| Waits on | its mailbox (and, inside a handler, anything) | anything (channels, timers, queries) |
| Fault tolerance | links, monitors, `trap_exit`, `Rusp::Supervisor` | `Rusp::TaskSupervisor`, `Task#value` raises |
| Use it for | many long-lived units: sessions, rooms, caches, pipelines | a one-off piece of work that waits: fan-out, a background job |

For processes of their own (a crash that takes the process down, a worker
pool), see [fault-tolerance.md](fault-tolerance.md).

- [Actors](#actors)
- [Asking](#asking)
- [Let it crash](#let-it-crash)
- [Links and trap_exit](#links-and-trap_exit)
- [Monitors](#monitors)
- [Supervisors](#supervisors)
- [Tasks and channels](#tasks-and-channels)
- [How it runs](#how-it-runs)
- [Cost](#cost)

## Actors

```ruby
class RoomCounter < Rusp::Actor
  def initialize(room)
    super()                 # first, as in any Ruby subclass
    @room = room
    @online = 0
  end

  def started               # once, before the first message
    @online = 0
  end

  def receive(message)      # each message, in order
    case message
    when :join then @online += 1
    when :leave then @online -= 1
    when :count then @online
    end
  end

  def stopped(reason)       # as it ends
    nil
  end
end

counter = RoomCounter.spawn("lobby")   # new + start
counter << :join                       # queued; returns at once
counter.tell(:join)                    # the same
counter.ask(:count)                    # => 2
counter.alive?                         # => true
counter.stop                           # ends it (reason :normal)
```

A message is any Ruby value. An actor handles one message at a time, so
its fields need no lock. Messages to an actor that has ended are dropped.

Call `super()` first in `initialize`: an actor subclass that skips it still
works, but every actor's bookkeeping field then carries a nil check.

## Asking

`ask` sends a message and waits for what `receive` answers for it:

```ruby
counter.ask(:count)              # => 2
counter.ask(:count, 50)          # at most 50 ms, else Rusp::Cancelled
```

The caller waits without blocking the loop: a request, a task or another
actor's handler parks until the answer comes; code on the loop's own stack
(a script, a console) runs the loop until then. If `receive` raises, `ask`
raises the same exception (and the actor ends, see below). Asking an actor
that has ended raises `Rusp::ActorError`, and so does an actor asking
itself.

## Let it crash

An exception that escapes `receive` (or `started`) ends that actor, with
the exception as its reason. Nothing else stops: the other actors, the
requests and the loop go on. What the actor held is dropped with it; its
supervisor starts a fresh one. A crash that no link or monitor hears of is
written to stderr.

`stop(reason = :normal)` ends an actor: on itself, once the current
message is handled; on another actor, as an exit signal (below). `kill`
ends one whatever it traps, with reason `:killed`.

## Links and trap_exit

```ruby
a.link(b)       # both ways
a.unlink(b)
```

When a linked actor ends abnormally (any reason but `:normal`), the other
ends too, with the same reason, and so on along its own links. An actor
that traps exits gets a message instead:

```ruby
class Keeper < Rusp::Actor
  def started
    self.trap_exit = true
  end

  def receive(message)
    if message.is_a?(Rusp::Actor::Exit)
      # message.actor ended; message.reason says why
    end
  end
end
```

`stop` on a trapping actor from another actor (or from outside) also
arrives as an `Exit` message, so it can clean up first; `kill` cannot be
trapped. Linking to an actor that has ended already sends the signal at
once, with reason `:noproc`. Exit signals are delivered through the
loop, never by recursion: a chain of 10,000 linked actors ends in one pass.

## Monitors

```ruby
ref = watcher.monitor(worker)
# when worker ends, watcher receives Rusp::Actor::Down:
#   down.actor, down.reason, down.ref == ref
watcher.demonitor(ref)   # no Down for it any more
```

A monitor is one-way and never ends the watcher. Monitoring an actor that
has ended sends `Down` at once, reason `:noproc`.

## Supervisors

```ruby
sup = Rusp::Supervisor.new(strategy: :one_for_all, max_restarts: 3, within_ms: 5000)
sup.child(:cache) { Cache.spawn(1000) }
sup.child(:indexer, restart: :transient) { Indexer.spawn }
sup.start
sup[:cache] << :warm        # the child's current actor
```

A supervisor is an actor that traps exits and links to its children. Each
block answers a started actor and is called again for each restart.

- `:one_for_one`: only the child that ended restarts.
- `:one_for_all`: the other children are stopped (reason `:shutdown`,
  the last first), then all start again in order.
- `:rest_for_one`: that child and the ones declared after it.

Per child, `restart: :permanent` (the default) restarts after any end,
`:transient` only after an abnormal one (not `:normal` or `:shutdown`),
`:temporary` never. More than `max_restarts` restarts within `within_ms`
and the supervisor gives up: it stops its children and ends with
`:shutdown`. A supervisor can be the child of another, whose strategy then
applies to it: a supervision tree. `sup.stop(:shutdown)` stops a tree,
leaves first.

## Tasks and channels

`Rusp.spawn { ... }` runs a block on a C coroutine of its own, with no
object to wait on; `Rusp::Task.spawn { ... }` does too and answers a task
whose `value` waits for the result (raising what ended it). Both may wait
anywhere: `Rusp::TaskChannel#pop` and `#push` (bounded), `Rusp.sleep_ms`,
a database query in a request. `Rusp::TaskSupervisor` restarts tasks by
the same strategies and intensity as `Rusp::Supervisor`.

An actor's handler may use all of these; a task may send to and ask
actors.

## How it runs

Actors live in a C ring of ids. A message to an idle actor puts its id on
the ring; a runner (one C coroutine) takes ids off it and runs each
actor's handler for what its mailbox holds, at most 64 messages before it
goes to the back, with no switch between one actor and the next. A handler
that waits parks the runner with it, and the ring goes on in a new runner:
one slow handler holds up no other actor. Every 4,096 handlers the runner
lets the loop read its sockets and run its other coroutines. Without
coroutines (`RUSP_CO=0`, a threaded build) the ring runs on the loop's own
stack, and a handler that waits does not park.

## Cost

An actor waiting for a message keeps its object: 32 bytes plus Spinel's
48-byte object header for an actor with no fields of its own, and 8 bytes
in Rusp's table. Its first message waits inside the object; links,
monitors and a longer mailbox take a box made the first time they are
needed. Measured (median of three runs, instructions net of start-up):
149 B per parked actor at 100k and 125 B at 1M, 277 B monitored, 323 B
linked; a ping-pong round trip in 794 instructions and a ring hop in 514.
A parked `Rusp.spawn` keeps a copy of its stack: about 1.3 KB. Against
other runtimes: [performance-data.md](performance-data.md#lightweight-processes).
