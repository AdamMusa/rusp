# WebSocket performance

How Facet's WebSocket server (Action Cable protocol, `lib/facet/cable/cable.rb`
and the WebSocket half of `lib/facet/server/server.rb`) is built for speed, what
it measures against hand-written C, Bun (uWebSockets), Rust, Go and Node,
and where it still loses.

## Results

`bench/lock.sh run ruby bench/ws_run.rb` (Apple M2, 8 cores, load
generator on the same machine), on this branch merged with master; the
"before" row is master at `e043906` (before this work), measured right
after in the same session with `-only Facet`. Full table:
[bench/ws_results.md](../bench/ws_results.md).

| | Echo msg/s (64 clients) | Echo CPU µs/msg | Fan-out/s, 100 subs | Fan-out/s, 1,000 subs | Fan-out/s, 1,000 subs, 64 in flight | CPU µs/delivery (64 in flight) | KB per idle socket |
|---|--:|--:|--:|--:|--:|--:|--:|
| **Facet, after** | 102,178 | 16.6 | **551,474** | **596,084** | **1,229,372** | 0.53 | 4.4 |
| Facet, before | 99,648 | 21.8 | 521,255 | 577,113 | 1,196,494 | 0.67 | 15.1 |
| C (hand-written) | **103,351** | 14.5 | 531,525 | 587,467 | 1,071,125 | 0.61 | **0.3** |
| Bun 1.5 (uWebSockets) | 64,271 | **11.2** | 390,972 | 551,390 | 1,112,901 | **0.35** | 3.5 |
| Go (gorilla/websocket) | 76,746 | 25.4 | 273,299 | 270,773 | 184,466 | 8.12 | 56.1 |
| Rust (tokio-tungstenite) | 88,028 | 27.2 | 261,385 | 292,425 | 296,767 | 7.56 | 132.5 |
| Node (ws) | 59,938 | 14.7 | 157,966 | 157,229 | 159,781 | 5.71 | 10.8 |

Before → after, same session: CPU per echo message −24%, CPU per
delivery −21%, memory per socket −71%; throughput +3–6% (the
throughput cells are mostly bound by the load generator on this
machine).

**Read the throughput columns with care.** Compilers from other work were
running throughout (load average 18 → 14 during this run, 26–50 in
earlier ones; the harness now records it in the results file). Across
runs the echo column swung by up to ±40% for every server (Facet's
48k–102k, Bun's 64k–80k, Go's 74k–98k); CPU per message and per delivery
move far less with load and are the columns to compare. In an earlier
session (load 26 → 19) the same comparison gave: Facet 13.7 µs/msg,
0.67 µs/delivery, 5.1 KB; C 11.3, 0.51, 0.3; Bun 11.9, 0.37, 3.5.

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
* **Single-file apps** built with `facet build app.rb -o out` get the
  same generated registry and actions (next to the controller dispatch,
  in `out.dispatch.rb`).
* **Hand-written programs** compiled with `spinel` directly (like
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
points at one shared, frozen empty buffer. Socket and ring writes pass
only plain locals to C, so Spinel hands C the String's own bytes rather
than a copy of the whole buffer per call (since master handles signals in
C; a Ruby `trap` used to force the copy).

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

## Elastic workers (2026-12-23)

The 1,000-subscriber fan-out was Facet's worst cell (201k deliveries/s
against Bun's 789k), and the profile said why: 77% of a worker's time was
`sendto`, and a delivery cost four times as much kernel time with eight
workers as with one. The same workload, one A/B run per worker count:

| workers | fan-out/s, 1,000 subs | CPU µs/delivery | p99 | echo µs/msg | fan-out/s, 100 subs |
|--:|--:|--:|--:|--:|--:|
| 1 | **764,699** | **1.13** | **12.9 ms** | **7.8** | **688,253** |
| 2 | 221,870 | 4.86 | 38.6 ms | 7.8 | 670,184 |
| 8 | 392,133 | 3.83 | 41.0 ms | 12.7 | 596,598 |

Eight processes that each wake for every broadcast and write to their
eighth of the sockets pay a context switch, a syscall and cold caches per
broadcast each, and their concurrent writes to loopback sockets contend
in the kernel; a single loop writes the whole burst back to back. With
several workers, the median delivery took 35 ms on some runs: every
worker sleeps between broadcasts and, on a machine whose other cores are
busy (the load generator alone keeps eight threads runnable), waits for a
core when it wakes.

Elastic workers (`lib/facet/server/elastic.rb`, described in
[performance-http.md](performance-http.md#part-3-elastic-workers-2026-12-23))
put new connections on as few workers as the load needs: WebSockets fill
the first accepting worker up to 16,384 sockets (`FACET_WORKER_SOCKETS`),
then the next. WebSockets do not move once connected (their channels live
in the process), so a saturated worker only diverts *new* sockets to the
worker the controller adds. A crash takes at most 16,384 sockets down; the
clients reconnect to the next worker as before. (The limit was 4,096 at
first; with 10,000 clients one worker did better on every count: fan-out
597k/486k deliveries/s at 1.40/1.53 µs against 271k/363k at 1.82/1.94 µs
split over three workers, echo 15.4/15.8 µs per message against
16.9/20.9. A smaller limit trades that for a smaller blast radius.)

Two effects besides CPU per message:

* **Memory per socket** falls with the number of processes that serve
  WebSockets: each worker that serves its first socket touches about 2 MB
  of runtime tables and code. 5,000 held sockets now live on one worker
  instead of eight: 4.7 KB per socket before, 0.8–2.2 KB with the first
  limit (two workers, harness and direct measurement), against Bun's
  3.2–3.5 KB.
* **The hub is off the hot path** for apps whose sockets fit on one
  worker: a broadcast is delivered by the worker that made it, with no
  ring and no wake-up of the others. Beyond 16,384 sockets the hub works
  as before.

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

* **CPU per echo message: Bun (11.2 µs), C (14.5 µs) and, in this run,
  Node (14.7 µs) beat Facet (16.6 µs).** About 80% of Facet's echo CPU
  is the kernel (one `read`, one `send`, a share of a `kevent` per
  message -- the same syscalls the others make). The rest is the scanner
  (~8%: the envelope bytes, the data Hash and its value Strings),
  `JSON.generate` of the reply (~2%: the action receives a real Hash, so
  the reply is re-serialized from it), unmasking, and the per-call
  overhead Spinel adds to every non-inlined method (a GC root frame
  through a thread-local). C parses and re-emits the JSON with no
  allocation at all; Bun does all of it on one thread, with every socket's
  state hot in one cache. (With one worker, Facet measured 9.7 µs per
  echo message against 10.4 µs before the merge with master.)
* **CPU per fan-out delivery: Bun (0.35 µs) beats Facet (0.53 µs);**
  Facet now beats C (0.61 µs). Two thirds of a delivery is the `write`
  per socket per pass; the rest is copying the frame into each socket's
  buffer. Bun runs every socket on one thread, so a burst lands in fewer,
  larger writes; Facet (like C) spreads the sockets over eight processes,
  each of which wakes and writes for every broadcast it receives, so its
  writes carry fewer frames each.
* **Memory per idle socket in the harness: C (0.3 KB) and Bun (3.5 KB)
  beat Facet (4.4 KB).** Facet's marginal cost is about 1.3–2 KB per socket
  (measured with one worker: 466 B of live heap after a full GC, times the
  collector's 2× headroom, plus allocator slack). The rest is per process:
  the harness divides (RSS with 5,000 sockets − RSS idle), summed over all
  nine processes, by 5,000, and each of the eight workers touches about
  2 MB of pages the first time it serves a WebSocket -- runtime tables in
  `__DATA` (the slab allocator's per-size state, the write barrier's
  remembered set) and the code of the handshake and WebSocket paths.
  That is most of the 21 MB difference; Bun, one process, pays its
  equivalent once. Measured the same way with `FACET_WORKERS=1`, Facet
  holds 5,000 sockets at 1.4 KB each.
* **Echo throughput** is within noise of C in this run (102k vs 103k) and
  ahead of Bun, Rust, Go and Node; it is the column that moves most with
  the machine's load.

Facet beats Go, Rust and Node on fan-out throughput (2–8×), CPU per
delivery (10–15× less) and memory per socket (2.5–30× less), beats Go
and Rust on CPU per echo message (1.5–1.6× less), and has the highest
fan-out throughput of all six servers in all three fan-out columns.

### A Spinel pitfall found on the way

After merging master, echo CPU per message doubled. The generated C
showed every offset in the frame parser and the scanner typed as a
Bignum: Spinel types a value grown in a loop (`plen = (plen << 8) | byte`
for the 64-bit frame length, `n = n * 10 + digit` in the scanner) as a
possible Bignum, and that type spread through every integer it touched,
including the `IO::Buffer` offsets (which then went through the generic,
boxed `get_value`). Checking the length's top five bytes instead of
shifting them in, and converting digits with `String#to_i`, brought the
plain machine integers back. `spinel --warn-widen` and a look at the
signatures in `spinel -c` output catch this kind of regression.

## Reproducing

```sh
bench/build.sh                                  # baselines (C, Go, Rust, Bun 1.5, wsload)
spinel examples/wsbench/app.rb -o build/wsbench
bench/lock.sh run ruby bench/ws_run.rb          # writes bench/ws_results.md
ruby bench/c-ws/protocol_test.rb 7310           # RFC 6455 / Action Cable checks against a running server
```
