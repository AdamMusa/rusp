# WebSocket performance

How Facet's WebSocket server (Action Cable protocol, `lib/facet/cable.rb`
and the WebSocket half of `lib/facet/server.rb`) is built for speed, what
it measures against hand-written C, Bun (uWebSockets), Rust, Go and Node,
and where it still loses.

## Results

RESULTS_TABLE

## No runtime metaprogramming

Nothing on the WebSocket path is looked up by name at run time.

* **Channel registry.** `facet build` reads `app/channels` and writes
  `build/channels.rb`: one `Facet.channels` call whose block is a `case`
  over the class names (`when "ChatChannel" then ChatChannel.new`).
  `Facet::LiveChannel` and `Turbo::StreamsChannel` are listed only when
  the app has live components or uses Turbo streams. An unknown name
  (`"Object"`, `"NoSuchChannel"`) matches no `when`, so the subscription
  is rejected -- there is no class lookup to trick.
* **Actions.** For each channel class the build writes
  `facet_perform_action(action, data)`, a `case` over the class's public
  methods that calls them directly (`when "speak" then speak(data)`,
  `else super`); `Facet::Channel#facet_perform_action` sends anything
  else to `receive`. This replaces `CHANNEL_ACTIONS` + `send`.
* **Connection class.** `Facet.cable_connection { ApplicationConnection.new }`
  is generated when the app defines one; the default is a plain
  `Facet::CableConnection`. This replaces `const_get("ApplicationConnection")`
  and the class-valued `facet_build`.
* **Hand-written programs** (compiled with `spinel` directly, like
  `examples/wsbench/app.rb`) write the same three things:

  ```ruby
  Facet.channels do |name|
    case name
    when "BenchChannel" then BenchChannel.new
    end
  end

  class BenchChannel < Facet::Channel
    def facet_perform_action(action, data)
      case action
      when "echo" then echo(data)
      when "broadcast" then broadcast(data)
      else super(action, data)
      end
    end
  end
  ```

`grep -nE "const_get|send\(|method_missing|define_method|facet_build"`
over `cable.rb`, `server.rb`, `presence.rb`, `live.rb` finds only the C
`send(2)` syscall in the native glue.

## The message path

**Input.** A WebSocket read lands in the loop's 64 KB read buffer (an
`IO::Buffer`). Frames are parsed where they lie: the header bytes with
`get_value(:U8)`, the payload unmasked in place four bytes at a time
(`get_value(:u32) ^ key`), which Spinel compiles to plain loads and
stores -- ten times faster than `getbyte`/`setbyte` over a String. Only a
frame split across reads is copied out (to the socket's input), and the
next read reassembles it in a second buffer. A socket with nothing
pending never allocates an empty String per read.

**The Action Cable scanner.** The common command,

    {"command":"message","identifier":"{\"channel\":\"C\"}","data":"{\"action\":\"echo\",\"id\":1}"}

is recognized by a small scanner (`Facet::CableScanner`) that runs over
the unmasked bytes in the read buffer, keys in any order:

* it locates the identifier's bytes and matches them against the
  socket's subscriptions without building a String (each subscription
  keeps its identifier in the escaped form a client sends);
* it parses the data object *from its escaped form* -- the inner quotes
  are `\"` -- straight into the Hash the action receives: string values
  without escapes, integers (up to 2^63 - 1), `true`/`false`/`null`.
  Object keys repeat from message to message, so they are interned
  (frozen, no allocation after the first time).

Anything else -- another command, nested data, an escape inside a string,
a float, non-ASCII bytes (which must be checked as UTF-8), invalid JSON --
makes the scanner answer "not mine" before anything has happened, and the
generic path (`JSON.parse` of the envelope, then of the data) takes the
message, so behaviour never depends on which path ran. A differential
fuzzer (random envelopes and data, random byte corruption) checks that
whatever the scanner accepts it reads exactly as `JSON.parse` does, and
the framework unit tests pin the edge cases.

**Output.** `transmit` frames the reply straight into the socket's output
buffer: header bytes, the identifier's cached prefix
(`{"identifier":"…","message":`), the payload from `JSON.generate`, `}`.
A broadcast builds its frame once per distinct identifier on the loop
(identifiers are interned, so subscribers that share one compare by
identity) and appends it to each subscriber's buffer. Frames are *corked*:
they accumulate during a pass of the event loop and each socket gets one
`write` at its end. A drained buffer goes back to a pool and the socket
points at one shared, frozen empty buffer. Large writes go from the
String's own bytes (borrowed through `IO::Buffer.for`) instead of the
copy Spinel's FFI makes for a `:str` argument.

**No dynamic dispatch in the hot loops.** Spinel compiles a call on a
value whose class it cannot pin to a `switch` over every class that has
the method. The delivery loop reads typed parallel lists (the subscribers'
sockets and identifiers, `CableStream#sock_at`/`#ident_at`), the corked
set is a typed list swapped between passes, and the hot methods carry
inline RBS signatures; the generated C for `cable_deliver`, `ws_frames`,
`ws_message`, `ws_flush` and `uncork` has no dynamic dispatch left.

## Memory per socket

What an idle, subscribed socket holds:

| | before | after |
|---|---|---|
| connection table entry | Hash entry (~160 B) | 8-byte slot in an fd-indexed Array (`ConnTable`) |
| upgrade request | kept for the socket's life (read buffer + parsed headers Hash) | dropped after `connect`; the target and the headers a channel may want (cookies, host) kept as one String, *shared* between sockets that sent the same ones |
| `CableConnection` | 2 Hashes, a fragment String, untyped fields | plain struct; subscriptions as one field (an Array only from the second), identifiers Hash only if set, fragment only while one is in progress |
| `Channel` | a Params Hash, a streams Array, an identifier JSON String, the allowed-actions list | plain struct; params parsed on first use, first stream held directly, identifier and its JSON shared per loop |
| output buffer | its own, with the capacity of its largest burst | the shared empty buffer |

Two Spinel details mattered. An object whose fields are first assigned
outside `initialize` carries a 16-bit "assignment order" slot per field
(for `instance_variables`); setting every field in `initialize` makes it
a plain C struct (`CableConnection` went from 200 to 112 bytes). And an
empty `{}` or `[]` is untyped -- typed factories and RBS pins keep the
tables unboxed. Measured on one worker after a full GC: 794 B of live
heap per socket before these changes to the structures, 466 B after.

The harness measures (RSS with 5,000 sockets − RSS idle) / 5,000, summed
over all processes. With eight worker processes each worker pays a fixed
cost the first time it serves a WebSocket (code pages of the handshake
and WebSocket paths, its first slabs): about 0.4 MB per worker, which is
most of the difference between Facet's figure and its marginal cost per
socket (about 1.3 KB with one worker).

## Broadcasts between workers

Before: every worker had a socket pair to the master, which read each
broadcast record and wrote it to every other worker -- two extra
syscalls per receiving worker and a second process wake-up on the path.

Now the master maps one block of shared memory before it forks anything
(`Facet::Hub.setup`), so every worker -- and every restarted one --
sees the same pages:

* one **single-producer/single-consumer byte ring** (256 KB) per
  (sender, receiver) pair; senders are the workers, the job runner and
  the master;
* per receiver, a **wake pipe** and a *pending* flag. A sender copies its
  records into the ring, publishes the new head, and writes one byte to
  the pipe only if it flips the flag from 0 to 1; the receiver clears the
  flag before it drains its rings. A busy receiver therefore costs its
  senders no syscall at all.

The records keep the old format (`"<stream bytes>:<payload bytes>\n…"`).
A worker queues everything it broadcasts during one pass and puts it into
the rings at the end of the pass, like corked socket writes. What does
not fit stays queued (up to 64 MB per receiver, then dropped with a log
line); the ring is marked blocked and the receiver wakes the sender once
it has made room.

Failure handling: the head is published only after whole records, so a
sender killed mid-write leaves nothing visible; a restarted receiver sets
its tails to the current heads (what its predecessor left is stale); the
master marks a dead worker's slot so senders stop queueing for it, then
tells the others which process is gone. The `kill -9` test in
`test/api_cable_test.rb` covers it.

## Presence

`Facet::Presence` used to keep entries in SQLite (a write per join and
leave, and a sweeper in the job runner). Each worker now holds a replica
of every entry in memory. Joins and leaves travel over the hub as framework
records (streams beginning with a NUL byte), queued just ahead of the
`presence_diff` they cause, so a worker has applied a change before any of
its clients hears of it. A worker that starts asks the others for their
entries; when a worker dies, the master's notice makes every worker drop
that process's entries and deliver the leaves to its own subscribers (and
one of them logs it). `list` still skips entries of processes that are
gone. Same API, same messages, same tests.

## Slow consumers

A socket whose queue passes 8 MB is cut off when a frame would be added,
not at the next once-a-second sweep: no more frames are queued for it and
the end of the pass closes it. Sockets that stop draining are still closed
after the write timeout.

## What still loses, and why

STILL_LOSES

## Reproducing

```sh
bench/build.sh                                  # baselines (C, Go, Rust, Bun 1.5, wsload)
spinel examples/wsbench/app.rb -o build/wsbench
bench/lock.sh run ruby bench/ws_run.rb          # writes bench/ws_results.md
ruby bench/c-ws/protocol_test.rb 7310           # RFC 6455 / Action Cable checks against a running server
```
