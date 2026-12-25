# WebSocket performance

How Rusp's WebSocket server (Action Cable protocol, `lib/rusp/cable/cable.rb`
and the WebSocket half of `lib/rusp/server/server.rb`) is built for speed, what
it measures against hand-written C, Bun (uWebSockets), Rust, Go and Node,
and where it still loses.

## Results

`bench/lock.sh run ruby bench/ws_run.rb`, 2026-12-24 00:00-01:00 UTC
(Apple M2, 8 cores, load generator on the same machine, load average
~19 from other work; full table with p99s and memory:
[bench/ws_results.md](../bench/ws_results.md)). "Rusp, 12-23" is the tree
this round started from (the previous results file, measured the same way).

| | Echo msg/s (64) | Echo µs/msg | Fan-out/s, 100 | Fan-out/s, 1,000 | p99, 1,000 | Fan-out/s, 1,000, 64 in flight | µs/delivery | Echo msg/s (10,000) | Fan-out/s, 10,000 | Footprint +5,000 sockets |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| **Rusp** | 81,846 | 10.6 | 477,878 | 536,132 | 24.0 ms | 1,296,117 | 0.43 | 27,445 | 607,838 | 4.8 MB (1.0 KB/socket) |
| Rusp, 12-23 | 117,217 | 12.8 | 576,593 | 201,366 | 43.0 ms | 1,602,711 | 0.45 | -- | -- | (RSS 4.6 KB/socket) |
| Bun (uWebSockets) | **118,481** | **8.1** | **621,541** | **744,032** | **14.1 ms** | **1,517,698** | **0.30** | 33,363 | **627,702** | 11.4 MB (2.3 KB) |
| C (hand-written) | 115,583 | 11.8 | 563,015 | 494,749 | 26.7 ms | 858,230 | 0.62 | 26,006 | 193,051 | 2.3 MB (0.5 KB) |
| Rust (tokio-tungstenite) | 84,380 | 23.2 | 255,910 | 223,851 | 86.3 ms | 252,619 | 8.10 | 25,727 | 100,437 | 647 MB |
| Go (gorilla) | 58,266 | 23.7 | 242,515 | 201,034 | 77.3 ms | 182,501 | 7.32 | 33,590 | 58,955 | 273 MB |
| Node (ws) | 86,350 | 11.3 | 198,294 | 182,726 | 76.7 ms | 184,705 | 5.17 | **46,367** | 122,428 | 50 MB |
| Phoenix | 89,290 | 39.5 | 201,965 | 157,572 | 83.1 ms | 172,158 | 11.31 | 35,758 | 80,888 | 166 MB |

The 1,000-subscriber fan-out, the cell that was furthest behind, went from
201k to 536k deliveries/s (p99 43 -> 24 ms) and now beats C, Rust, Go,
Node and Phoenix; memory per held socket fell from 4.6 KB (RSS) to 1.0 KB
(footprint; the RSS delta is no longer meaningful: idle workers hand pages
back while the sockets are held). **Bun still wins every WebSocket cell of
this run but the 10,000-client echo (Node).** Rusp ran first, at the
noisiest moment: in the run before (load 25 -> 12) the same build measured
echo 101k at 8.9 µs, fan-out 564k/603k, and 1.36M deliveries/s with 64 in
flight against Bun's 109k at 8.8 µs, 622k/640k and 961k. Throughput across
runs moves by 20-40% for every server; CPU per message is closer to
stable, and there Bun is ahead on echo (8.1 vs 8.7-10.6 µs) and per
delivery (0.30 vs 0.35-0.43 µs).

## No runtime metaprogramming

Nothing on the WebSocket path is looked up by name at run time.

* **Channel registry.** `rusp build` reads `app/channels` and writes
  `build/channels.rb`: one `Rusp.channels` call whose block is a `case`
  over the class names (`when "ChatChannel" then ChatChannel.new`).
  `Rusp::LiveChannel` and `Turbo::StreamsChannel` are listed only when
  the app has live components or uses Turbo streams. An unknown name
  (`"Object"`, `"NoSuchChannel"`) matches no `when`, so the subscription
  is rejected -- there is no class lookup to trick.
* **Actions.** For each channel class the build writes
  `rusp_perform_action(action, data)`, a `case` over the class's public
  methods that calls them directly (`when "speak" then speak(data)`,
  `else super`); `Rusp::Channel#rusp_perform_action` sends anything
  else to `receive`. This replaces `CHANNEL_ACTIONS` + `send`.
* **Connection class.** `Rusp.cable_connection { ApplicationConnection.new }`
  is generated when the app defines one; the default is a plain
  `Rusp::CableConnection`. This replaces `const_get("ApplicationConnection")`
  and the class-valued `rusp_build`.
* **Single-file apps** built with `rusp build app.rb -o out` get the
  same generated registry and actions (next to the controller dispatch,
  in `out.dispatch.rb`).
* **Hand-written programs** compiled with `spinel` directly (like
  `examples/wsbench/app.rb`) write the same three things:

  ```ruby
  Rusp.channels do |name|
    case name
    when "BenchChannel" then BenchChannel.new
    end
  end

  class BenchChannel < Rusp::Channel
    def rusp_perform_action(action, data)
      case action
      when "echo" then echo(data)
      when "broadcast" then broadcast(data)
      else super(action, data)
      end
    end
  end
  ```

`grep -nE "const_get|send\(|method_missing|define_method|rusp_build"`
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

is recognized by a small scanner (`Rusp::CableScanner`) that runs over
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
most of the difference between Rusp's figure and its marginal cost per
socket (about 1.3 KB with one worker).

## Broadcasts between workers

Before: every worker had a socket pair to the master, which read each
broadcast record and wrote it to every other worker -- two extra
syscalls per receiving worker and a second process wake-up on the path.

Now the master maps one block of shared memory before it forks anything
(`Rusp::Hub.setup`), so every worker -- and every restarted one --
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

The 1,000-subscriber fan-out was Rusp's worst cell (201k deliveries/s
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

Elastic workers (`lib/rusp/server/elastic.rb`, described in
[performance-http.md](performance-http.md#part-3-elastic-workers-2026-12-23))
put new connections on as few workers as the load needs: WebSockets fill
the first accepting worker up to 16,384 sockets (`RUSP_WORKER_SOCKETS`),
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

`Rusp::Presence` used to keep entries in SQLite (a write per join and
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

## Round 3 (2026-12-24): broadcasts, the scanner in C, no String per reply

**Broadcasts no longer wake idle workers.** The 100-subscriber fan-out
cost 8,297 instructions per delivery against Bun's 6,625, and the
difference was not in the delivery loop: every broadcast was copied into
the hub ring of each of the seven *other* workers and woke each of them
(a pipe write in the sender, a context switch and a drain in each
receiver), though all the sockets lived on one worker. Each consumer
slot of the hub now carries a 256-bit filter of the streams it has
subscribers for (FNV-1a of the name); `hub_publish` and
`Hub.publish_blocking` ask `rusp_hub_targets` for the live workers whose
bit is set and write to those only. A worker sets the bit before it
confirms the subscription, so a broadcast made after the confirmation
always reaches it; bits are cleared only by a rebuild at the next tick
after a stream's last subscriber left (a stale bit costs a wake-up,
never a message), and a restarted worker starts from an empty filter.
Framework records (presence, streams starting with NUL) still go to
every worker.

**Shared frames.** A broadcast frame is built once per identifier, as
before, but a socket with nothing else queued now points at the frame
itself instead of copying it into a pooled buffer (`Connection#out_shared`;
`ws_out` copies it first if a second frame follows in the same pass).
At the end of the pass, runs of corked sockets that share one frame go
to `Native.rusp_write_all`: one FFI call writes the frame to each
descriptor and returns what each `send` answered (a partial write keeps
the shared frame with its offset and waits for room). Action Cable's
three-second ping goes the same way.

**The scanner in C.** `CableScanner#message` (the common `message`
command, its identifier and its flat data object) is now
`CableNative.rusp_cable_scan`: the same grammar, decision for decision,
over the unmasked bytes in the read buffer, writing offsets, types and
integers into a token buffer; Ruby only builds the Hash the action
receives (interned keys come from a per-scanner C table mirrored by
`@keys`, new entries committed only when a message is accepted). The
Ruby scanner stays as `message_rb` (an interpreter runs it, and it is
the reference): 200,000 generated messages (spaces, duplicate keys,
40-byte keys, 80 fields, -0, 2^63, escapes, non-ASCII, floats) and the
parser fuzzer's cable corpus run both against one pair of long-lived
scanners, and they agree on every message (53,117 accepted). Unmasking
is `rusp_ws_unmask`, eight bytes at a time, and the identifier is
compared with `memcmp` (`rusp_buf_eq`), not a byte loop over
`IO::Buffer#get_value`.

**No String per reply.** `Channel#transmit` serializes into a per-loop
scratch String (`EventLoop#cable_scratch`) that `cable_send` copies into
the socket's output right away, instead of a fresh String grown append
by append.

Instructions retired per message (all of a server's processes, kernel
included; interleaved A/B rounds against the tree this round started
from and against Bun in the same runs, medians of three; the machine was
shared, load average 40-150, so throughput moved far more than this):

| | start of round | after | Bun |
|---|--:|--:|--:|
| echo, per message | 67,125 | 56,212 | 50,145 |
| fan-out to 100, per delivery | 8,297 | 6,729 | 6,840 |
| fan-out to 1,000, per delivery | 6,773 | 6,370 | 5,792 |

The fan-out now retires about what Bun does per delivery (the `sendto`
is most of it); the echo is 12% above Bun's. Throughput and CPU-time
cells from the full runs are in [bench/ws_results.md](../bench/ws_results.md).

**A measuring trap: `nice`.** A server started from a shell that nices
background jobs (zsh's `BG_NICE`, +5) runs its Rusp workers at
scheduler priority 26 while Bun's, C's and Rust's threads stay at 31
(`ps -M`): a process forked by a Spinel program loses the nice value on
its priority where a CRuby fork, a Rust thread or Bun's do not (a
two-line Spinel program that forks shows it). On a crowded machine the
lower priority is preempted first: the same build measured echo 41k msg/s
at 19.3 µs per message niced and 94.8k at 9.75 µs not. Run the harness
from a foreground shell (or `nice -n 0`); the Spinel side is reported
separately.

## Round 4 (2026-12-25): measuring, batches, no boxed identity, two security fixes

**Measuring.** `bench/ws_rounds.rb` runs the throughput cells of
`ws_run.rb` with every server once per round, the server order rotated
from round to round, and reports medians of msg/s, p50, p99, CPU time
and the instructions and cycles retired per message, summed per process
over the server's tree (`bench/bin/pidstat`, `proc_pid_rusage`, kernel
included). Per process: an on-demand worker that exits during a cell is
left out instead of subtracted (round 3's negative CPU cells). `RUSPS`
compares builds or environments in the same rounds; the rivals run as
written, each on its own port. Every number below comes from it, at nice
0, under the benchmark lock, on a machine shared with other work (load
average 7-22).

**Where an echo goes.** A `sample` of the worker under the 64-client
echo: 83% of its samples are in `sendto`, `read` and `kevent`; the scanner,
the Hash the action receives, the JSON of the reply and the rest of
Rusp's code are the other 17%, spread over twenty functions, none above
2%. The fan-out profile before this round had two Rusp costs worth
fixing (below); after them it is `sendto` and nothing else.

**A pass's broadcasts as one shared batch.** A socket that already
shared a broadcast frame and got a second one in the same pass used to
copy the first into a buffer of its own and append the second: with 64
broadcasts in flight and 1,000 subscribers, a copy of every frame per
socket. Now it points at the concatenation of the two, built once for
all the sockets that shared the first (and frozen, like the frames), so
the whole run still leaves in one `write_all` at the end of the pass.
Batches stop at 32 KB.

**No boxed String identity on the delivery path.** Spinel compiles a
String `equal?` to a call into its polymorphic runtime, and
`d.out.equal?(f)` in `ws_send_shared` also allocated a String handle per
socket (an attribute read boxed for the call). The idle-buffer tests are
length tests now (an own buffer is never left empty between calls), the
shared-frame test reads the frame into a local first, and the
per-identifier frame table of `cable_deliver` is a typed String table,
so the frame stays unboxed in the per-subscriber loop. `Hub.each_record`
reads a record's head in C (`facet_hub_head`): two Strings per record
instead of six.

Instructions per delivery, master against this round, same rounds
(3 x 5 s, medians):

| | master | Round 4 | Bun | C |
|---|--:|--:|--:|--:|
| fan-out to 100 | 7,699 | 7,496 | 6,980 | 7,387 |
| fan-out to 1,000 | 6,905 | 6,415 | 6,280 | 6,183 |
| fan-out to 1,000, 64 in flight | 2,008 | 1,539 | 1,933 | 1,503 |
| fan-out to 10,000 | 6,580 | 5,707 | 6,315 | 6,900 |
| echo, 64 clients (per message) | 56,097 | 53,605 | 50,209 | 46,487 |

**Security (from the audit).** `ws_read` copied a partial frame whole
into a buffer and back out on every read, so a 1 MiB frame trickled in
small segments cost quadratic CPU (1 MB in 256-byte segments: 0.65 s of
server CPU). While a frame is incomplete (`ws_frame_need` reads its
declared length from the header) the new bytes are now appended to the
socket's own `inbuf` and the frame is parsed once it is all there (under
0.2 s). And a WebSocket that was not waiting to write was never closed,
however long it stayed silent: `RUSP_WS_IDLE_TIMEOUT_MS` (default 60 s,
0 = off) sends a protocol ping to a socket silent for half the period (a
client answers with a pong, which counts as traffic) and closes it when
the whole period passes. Neither touches the echo or fan-out path: the
first runs only for a socket that already holds a partial frame, the
second in the once-a-second sweep. Tests:
`test_a_large_frame_trickled_in_small_pieces_costs_linear_time`,
`test_an_idle_websocket_is_pinged_then_closed`
(`test/security_feature_test.rb`).

**Placement: the biggest lever, not in this round.** All of a server's
WebSockets go to one worker while it has fewer than 16,384 (elastic
workers), which is what makes the fan-out cheap; it also makes every
echo cell a single-core cell against Go, Rust, C and Phoenix, which use
every core. Spreading the sockets over workers (measured with
`RUSP_ELASTIC=0` and 2, 4 or 8 workers, 2 rounds, load 12-20):

| | one worker | 2 workers | 4 workers | 8 workers |
|---|--:|--:|--:|--:|
| echo, 64 clients, msg/s | 52-84k | 71-83k | 96-98k | 58-85k |
| echo, 64 clients, p99 | 4.0-17.9 ms | 3.4-6.5 ms | 2.5-2.9 ms | 8.2-8.4 ms |
| fan-out to 1,000, deliveries/s | 343-494k | 430-440k | 412-481k | 518-563k |
| CPU per delivery, fan-out to 1,000 | 1.67 µs | 1.72-1.74 µs | 1.91-1.93 µs | 1.98-2.00 µs |

Four workers bring the echo to 96-98k msg/s (C 109k, Go 99k, Rust 91k,
Bun 89k in the run above) and cut its p99 by two to six, keep the
fan-out's throughput, and cost 15-20% more CPU per delivery (each
broadcast wakes the other workers). The sockets
of the echo cell connect before there is any load, so the elastic
controller cannot learn this from saturation; and the workers past the
first are started on demand. This is the owner of `elastic.rb`'s call;
the numbers are here for it.

## What still loses, and why

As of round 3 (2026-12-24):

* **Bun, on CPU per delivery** (1.40-1.47 µs against Rusp's 1.69-1.98
  in the full runs; instructions per delivery 6,370 against 5,792). The
  hub no longer wakes idle workers and frames are shared and written in
  one native call; what is left is Rusp's own share of each pass (the
  per-socket bookkeeping in Ruby: the cork list, `ws_share`, the result
  loop of `ws_send_shared`) and more cycles per instruction than Bun's
  loop retires (a larger runtime and a process per core).
* **Echo instructions** (56,212 per message against Bun's 50,145). The
  scanner runs in C and the reply is not a String of its own any more;
  the action still receives a Hash built per message (a Hash, its
  String values and the interned keys' lookup), as Rails does, and the
  reply is serialized from it. Passing the client's bytes through when
  the action returns the Hash unchanged stays undone: Spinel's Hash has no
  change counter, and an identity check plus a walk of the values costs
  about what serializing them does.
* **Throughput in noisy runs** moves by a factor of two between runs for
  every server (Bun's echo: 118k in the previous run, 40k in this one);
  read the CPU columns and the interleaved instruction counts above.
* **The CPU columns of the harness under on-demand workers**: a worker
  that exits while idle takes its CPU time out of the tree `ps` sums, so a
  cell can show too little (0.50-0.70 µs per delivery in the last run,
  even a negative value once). Instructions counted per process while it
  lives (`proc_pid_rusage`) do not have this problem.
* **Memory:** C holds 5,000 sockets in 0.3-0.5 KB each; Rusp in 1.6-1.8
  KB (the connection, its `CableConnection`, the channel, the stream
  entry, and the collector's headroom).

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
ruby bench/ws_protocol_test.rb 7310           # RFC 6455 / Action Cable checks against a running server
```
