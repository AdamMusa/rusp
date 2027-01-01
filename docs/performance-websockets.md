# WebSocket performance

How Rusp's WebSocket server (Action Cable protocol, `lib/rusp/cable/cable.rb`
and the WebSocket half of `lib/rusp/server/server.rb`) is built for speed, what
it measures against hand-written C, Bun (uWebSockets), Rust, Go and Node,
and where it still loses.

## Results

Round 4 (2026-12-25), `bench/ws_rounds.rb`: three interleaved rounds,
5 s per cell, medians, every server at nice 0 under the benchmark lock
(Apple M2, 8 cores, load generator on the same machine, load average
7-22 from other work). "Rusp, master" is the tree this round started
from, measured in the same rounds. Instructions are retired per message
(per delivery for fan-out), all of a server's processes, kernel included.
Full tables with p50s and cycles: [bench/ws_rounds_results.md](../bench/ws_rounds_results.md);
the `ws_run.rb` table with memory: [bench/ws_results.md](../bench/ws_results.md).

| | Echo msg/s (64) | p99 | instr. | Echo msg/s (1,000) | Fan-out/s, 100 | instr. | Fan-out/s, 1,000 | p99 | instr. | Fan-out/s, 1,000, 64 in flight | Echo msg/s (10,000) | Fan-out/s, 10,000 | instr. |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| **Rusp** | 86,044 | 2.78 ms | 53,605 | 67,209 | 495,679 | 7,496 | **579,943** | 22.6 ms | 6,415 | **1,128,312** | 21,489 | **593,727** | **5,707** |
| Rusp, master | 62,834 | 8.92 ms | 56,097 | 71,419 | 500,372 | 7,699 | 547,202 | 22.0 ms | 6,905 | 894,077 | 26,840 | 590,336 | 6,580 |
| C (hand-written) | **108,698** | 2.56 ms | **46,487** | **93,411** | **502,480** | 7,387 | 522,604 | 30.6 ms | **6,183** | 886,468 | 21,605 | 306,492 | 6,900 |
| Go (gorilla) | 98,723 | 7.36 ms | 137,890 | 88,785 | 296,800 | 24,365 | 236,786 | 44.8 ms | 23,433 | 164,118 | 21,142 | 76,487 | 40,718 |
| Rust (tokio-tungstenite) | 91,224 | **1.98 ms** | 91,439 | 87,558 | 262,369 | 27,336 | 258,753 | 38.4 ms | 26,353 | 291,088 | 23,444 | 172,379 | 29,377 |
| Bun (uWebSockets) | 88,799 | 2.36 ms | 50,209 | 76,116 | 473,310 | **6,980** | 508,800 | 27.7 ms | 6,280 | 886,647 | 24,037 | 501,112 | 6,315 |
| Node (ws) | 34,916 | 18.1 ms | 83,851 | 40,588 | 119,851 | 30,498 | 113,582 | 116.6 ms | 30,963 | 107,863 | **53,843** | 100,566 | 37,775 |
| Phoenix | 72,749 | 7.94 ms | 168,914 | 78,714 | 192,648 | 52,064 | 180,667 | 64.7 ms | 55,071 | 151,187 | 26,771 | 63,585 | 87,488 |

Rusp leads the three larger fan-out cells (1,000 subscribers, 1,000 with
64 in flight, 10,000) on throughput, and the 10,000-subscriber one on
instructions per delivery too (at 1,000 it retires 2-4% more than C and
Bun); the 100-subscriber fan-out is a three-way tie with C and Bun on
throughput (Bun retires 7% fewer instructions). It loses every echo cell: C, Go and Rust use every core
for 64 and 1,000 clients while Rusp's sockets share one worker (see
"Placement" in Round 4), and at 10,000 clients Node leads everyone by
2x. The single-run `ws_run.rb` table of the same day agrees (Rusp echo
84k against C 108k; fan-out 521k/540k/1.11M against C's 541k/560k/1.04M
and Bun's 504k/540k/1.08M; 625k to 10,000 subscribers against Bun's
563k).

## No runtime metaprogramming

Nothing on the WebSocket path is looked up by name at run time.

* **Channel registry.** `rusp build` reads `app/channels` and writes
  `tmp/rusp/channels.rb`: one `Rusp.channels` call whose block is a `case`
  over the class names (`when "ChatChannel" then ChatChannel.new`).
  `Rusp::LiveChannel` and `Turbo::StreamsChannel` are listed only when
  the app has live components or uses Turbo streams. An unknown name
  (`"Object"`, `"NoSuchChannel"`) matches no `when`, so the subscription
  is rejected -- there is no class lookup to trick.
* **Actions.** For each channel class the build writes
  `rusp_perform_action(action, data)`, a `case` over the class's public
  methods that calls them directly (`when "speak" then speak(data)`,
  `else super`); `Rusp::Channel#rusp_perform_action` sends anything
  else to `receive`. This replaces `CHANNEL_ACTIONS` + `send`. For the
  actions whose code reads `data` only by key (`data["body"]`,
  `data.key?("x")`) or hands it whole to `transmit` or `Rusp.broadcast`,
  it also writes `rusp_perform_view(action, data)`: those run on a view
  of the message's bytes (`Rusp::CableData`, round 7), and get the
  parsed Hash wrapped in one when a message takes the generic path.
* **Connection callback.** A connection class with no `connect` in its
  chain gets `rusp_connects?` answering false; with nothing of the app's
  to run at an upgrade, the handshake is answered in C (round 7).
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
    def rusp_perform_view(action, data)
      case action
      when "echo" then echo(data)
      when "broadcast" then broadcast(data)
      else return false
      end
      true
    end

    def rusp_perform_action(action, data)
      case action
      when "echo" then echo(Rusp::CableData.wrap(data))
      when "broadcast" then broadcast(Rusp::CableData.wrap(data))
      else super(action, data)
      end
    end
  end
  ```

`grep -nE "const_get|send\(|method_missing|define_method|rusp_build"`
over `cable.rb`, `server.rb`, `presence.rb`, `live.rb` finds only the C
`send(2)` syscall in the native glue.

## The message path

(As of round 4. Since round 6 the frames, queues, subscriptions and
fan-out described here are C: see "Round 6" below.)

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

(As of round 3. Since round 6 an idle socket is no Ruby object: see
"Round 6" below.)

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
first were started on demand.

**Placement, implemented.** An upgrade request that is the first request
on its connection now goes, socket and bytes, to the next of the first
`RUSP_WS_WORKERS` (default 4) workers in turn (`EventLoop#ws_target`,
skipping one that is not running or is full), in one SCM_RIGHTS
datagram on the elastic inbox (`rusp_el_send_ws`: `W` and the request);
that worker answers the handshake and runs `connect`. Nothing with
channel state ever moves: placement happens before the handshake, and a
socket stays on its worker for life. An upgrade whose request does not
fit in a local datagram (2,000 bytes; macOS caps them at 2,048) stays on
the worker that read it. With on-demand workers (opt-in since the fixed
pool became the default) the supervisor keeps the first
`RUSP_WS_WORKERS` forked while any socket is open, and they do not
retire. `RUSP_WS_WORKERS=1` puts every socket on its accepting worker,
as before. Same rounds, spread against one worker
([bench/ws_rounds_spread.md](../bench/ws_rounds_spread.md); load average
95-155, so every absolute number is depressed): echo with 64 clients
27,940 against 17,106 msg/s (p99 67 against 76 ms), 1,000 clients even
(45k/47k), fan-out to 1,000 166k against 172k deliveries/s at 12% more
instructions each, and with 64 in flight 201k against 282k at 31% more:
each worker's pass sees fewer of the broadcasts, so fewer of them are
joined into one write per socket.

Two follow-ups. A worker that started to drain (recycling sets its
deadline to now) used to take a hand-off that reached it in that pass,
answer the handshake, and close the socket a moment later with the rest
(one 1,000-subscriber cell failed on it: `close 1006 ... unexpected
EOF`); a worker that is no longer accepting now leaves its inbox to its
successor. And a coalescing window for the receiving workers (wait up to
200 or 500 µs after a drain that found broadcasts, so the next pass
joins more of them per socket) was measured and dropped: in the same
rounds it moved the instructions per delivery by less than the noise
(64 in flight: 2,391 without, 2,450 and 2,471 with; one worker 2,155) at
load average 200-300. What is left of the cost is probably the kernel's:
four workers writing to loopback sockets at once contend in it, as the
eight-worker measurements of December 23 showed.
`test/ws_placement_feature_test.rb` checks the even split, that no
socket moves, that an oversized upgrade stays put and that the
WebSocket workers are kept while sockets are open.

### Open question for a quiet machine: what spreading costs the fan-out

Spread over four workers, a delivery costs 12-31% more instructions than
with every socket on one worker (64 in flight: 2,391-2,580 against
1,966-2,155), and the 64-in-flight cell lost up to 29% of its
deliveries/s. Two explanations fit, and the measurements so far (load
average 95-330) cannot tell them apart:

1. **Fewer joins.** Each worker's pass sees fewer broadcasts, so fewer
   of them are concatenated into one write per socket (`ws_share`), and
   a delivery costs more `sendto` calls. A coalescing window on the
   receiving workers (200 or 500 µs) should have raised the joins; it
   moved nothing beyond the noise, which argues against this one.
2. **Kernel contention (the working hypothesis).** A `sendto` on a
   loopback socket runs the receiver's TCP input in the sender's thread;
   four workers doing that at once contend on the kernel's socket and
   interface locks and spin, which retires instructions without doing
   more work. The eight-worker measurements of 2026-12-23 showed the
   same shape: a delivery cost four times the kernel time with eight
   workers that it did with one.

How to tell, on a quiet machine (load average under 2), with the same
`RUSPS="spread=build/wsbench,one=build/wsbench RUSP_WS_WORKERS=1"` rounds
of `bench/ws_rounds.rb -only Rusp`, cells `fan1000` and `fan1000w`:

* **Write syscalls per delivery, per worker.** Count each worker's
  `sendto`/`write` calls over a cell (`sudo dtrace -n
  'syscall::sendto:entry,syscall::write:entry /execname == "wsbench"/
  { @[pid] = count(); }'`) and divide by its deliveries. Equal for
  spread and one worker: joins are not the cause (rules out 1). Higher
  for spread by about the instruction gap: 1 is the cause, and the fix
  is batching across passes.
* **Kernel time per syscall.** With the counts equal, compare the time
  inside each `sendto` (`syscall::sendto:entry/return` with
  `vtimestamp` deltas, quantized per worker), or the system share of
  each worker's CPU (`proc_pid_rusage` user against system, as
  `bench/bin/pidstat` reads them). More kernel time per call with four
  writers than with one, at equal call counts: contention confirmed.
* **Where the kernel spends it.** `sudo dtrace -n 'profile-997 /execname
  == "wsbench"/ { @[stack()] = count(); }'` during a spread cell: lock
  spinning (`lck_mtx_lock_spin*`, `lck_rw_lock_*`) high in the stacks
  under `sendto` names the lock. (`sample` cannot see kernel frames, and
  the earlier profiles in this document are user-space only.)
* **A control without loopback.** The same rounds with the load
  generator on a second machine over the network: if spreading stops
  costing instructions there, the contention is in the loopback path,
  which a deployment does not have.

If contention is confirmed, the levers are fewer concurrent writers for
a broadcast (spreading over two workers instead of four, or putting the
subscribers of one stream on fewer workers), not anything in user space.

## Round 5 (2026-12-26): handed sockets that reset, the handshake, smaller sockets

Measured on a machine at load average 300-540 (other agents' work), so
throughput moves by two between runs of one binary; instructions are
retired per connection or message, all of the server's processes, kernel
included (`bench/bin/pidstat`), and compared at similar throughput,
since fewer messages per wake-up cost more instructions each.

**A handed-over socket could be reset.** Placement passes an upgrade's
socket to another worker (SCM_RIGHTS) and closed the sender's copy right
after `sendmsg`. Now and then the client then saw its welcome followed by
`ECONNRESET` (2-3 of 12,000 upgrades; the whole 10,000-client echo cell
failed on one): the descriptor was still in flight, and the receiving
worker found the connection already reset when it read the subscribe.
The sender now takes the descriptor out of its poller, keeps it open,
and closes it once the receiver has it: each worker publishes when it
last found its inbox empty (`rusp_el_received`, a monotonic nanosecond
stamp on the elastic board), and a descriptor sent before that has
arrived (five seconds at most, for a receiver that died). Idle HTTP
connections moved between workers (`el_move`) are held the same way.
36 runs of 1,000 upgrades without a reset, against 2-3 per 12 before.

**Placement passes fewer sockets.** A pass costs a `sendmsg`, a
`recvmsg`, a registration, a close and a wake-up of the other worker,
about 125k instructions a socket: 370k per connect, subscribe and close
with placement against 248k with `RUSP_WS_WORKERS=1`. The first
`RUSP_WS_WORKERS` now all accept while any socket is open, sockets no
longer count towards `RUSP_WORKER_SPREAD` (they had all eight workers
accepting at 10,000 sockets, and half of them were passed on), and a
worker among them keeps a socket while it holds at most the fewest plus
a little (`ws_target`); only one accepted elsewhere, or one that evens
out an imbalance, moves. 10,000 sockets end 2,521 / 2,448 / 2,524 / 2,507.

**The handshake allocates less.** The upgrade looks up its five headers
in the raw head (`Request#header`, no Hash of them all); the head a
socket keeps is copied out of the raw block in C (`rusp_head_keep`,
`Request#rusp_ws_head`); `Sec-WebSocket-Accept` is one C call
(`rusp_ws_accept_bin`: SHA-1 and base64, one String instead of four); a
subscribe whose identifier this loop knows is recognised by a C scanner
(`rusp_cable_scan_sub`) and looked up by its escaped form, with no JSON
parse; and accepted sockets inherit `TCP_NODELAY`, `SO_NOSIGPIPE` and
`O_NONBLOCK` from the listener on macOS (checked once per listener), so
`accept` is followed by one `fcntl` instead of four syscalls; a passed
socket skips its `O_NONBLOCK` (the flag belongs to the open socket).

Per connection (connect, subscribe, close, 10,000 clients, `wsload -mode
hold`): 330-370k instructions before, 246-263k after; with
`RUSP_WS_WORKERS=1` 248k before, 214k after. C retires 150-170k.

**The heartbeat rides along.** A socket whose client sent anything
within the ping interval gets its ping in the same write as its next
frame (`ws_out`), not a write of its own; one that gets no frame within
500 ms is pinged alone, as before, so the gap between pings stays under
4 s (the stock client gives up after 6). With 10,000 echoing clients
that was 3,300 writes a second.

**Echo with 10,000 clients**, in the same lock runs (instructions per
message include the connections' setup, as the harness counts them):

| | msg/s | instructions/msg |
|---|--:|--:|
| Rusp, before | 28,361 / 49,679 / 52,561 | 78,546 / 62,813 / 61,075 (one run of three failed: reset) |
| Rusp, after | 29,647 / 46,176 | 69,537 / 57,192 |
| C | 35,241 | 43,738 |

About 7-11% fewer instructions per message at the same throughput.
At this load Node ran at 12-13k msg/s (single-threaded, it gets one
core's share); its 52-54k came from quiet runs, where the comparison
still has to be made.

**Smaller sockets.** A collected object carries a 48-byte header and is
rounded to a 16-byte size class, so fields count in classes:

| | before | after |
|---|---|---|
| `Connection` | 18 fields, each flag padded to a word: 192 B | words first, the eight flags in one word, `head_ms` (HTTP) and `qbytes` (WebSockets) one field: 144 B |
| `CableConnection` | 12 fields: 160 B | 7; extra subscriptions, identifiers, a fragment, cookies and session in a `CableConnectionExtra` made on first use: 112 B |

With the handshake's garbage cut as above, footprint per idle socket
(`bench/scale_run.rb idle 50000`, eight workers, one lock run): Rusp
0.65 KB with pings and without, Bun 0.87 KB, C 0.29 KB (was 0.79-0.94
KB for Rusp). Of what is left, ~380 B are the three objects per socket
(`Channel`, 128 B, unchanged), the rest the collector's headroom while
sockets connect (`RUSP_GC_HEADROOM_KB=256 RUSP_GC_PCT=10` measured ~0.6
KB at 20,000 against ~0.75, at the price of more collections under load,
so the defaults stay) and the arrays indexed by descriptor and by stream.

## Round 6 (2026-12-26): WebSockets on the C side

The engine of a WebSocket is C now (`lib/rusp/cable/sockets.rb`,
`Rusp::WsNative`, driven by `EventLoop` in `lib/rusp/server/server.rb`);
Ruby keeps the classes an app writes or subclasses and runs their
callbacks. One C context per event loop holds:

* **the sockets**, a 48-byte struct each, found by descriptor (an array
  of pointers indexed by fd): flags, the time of its last read, the first
  subscription inline, and two pointers that stay NULL while it is idle --
  its output queue and the rarely used rest (more subscriptions, more
  streams, a frame split across reads, a fragmented message);
* **subscriptions and streams**: a stream is an array of 8-byte entries
  (descriptor, identifier id); a subscription remembers its slot there,
  so leaving is a swap-remove, no search; identifiers keep their bytes
  as the client escapes them (to match a message's envelope) and the
  prefix of their messages;
* **output**: a queue of refcounted frames per socket. `transmit` frames
  the payload straight into the socket's own buffer (one copy, from the
  loop's scratch String); a broadcast builds its frame once per identifier
  and every subscriber's queue takes a reference, never a copy; whatever
  a socket has queued leaves in one `writev` at the end of the pass (its
  own replies right after its read). Corking, fan-out pacing
  (`RUSP_FANOUT_BURST`), the write timeout, the queue cap, the idle
  timeout and its probe, backpressure accounting and the heartbeat (riding
  on the next frame, or alone) are all there;
* **input**: frames are parsed and unmasked where they lie in the loop's
  read buffer; control frames are answered in C; a message is handed to
  Ruby in place (or copied once, when it came in fragments).

A socket that must close (its client closed, a protocol error, a
timeout, a failed write) is only marked dead in C and listed; Ruby runs
its `unsubscribed` and `disconnect` callbacks between events and only
then is the struct freed and the descriptor closed, so a descriptor is
never reused while Ruby may still name it. Nothing in C points into Ruby
memory: strings passed in are copied before the call returns, and Ruby
holds plain integers. The frame parser and the tables have a fuzz target
of their own (`ruby test/fuzz/native.rb ws`, ASan and UBSan: frames fed in
random chunks through both input paths, subscriptions, streams and
deliveries driven by the input bytes, every socket freed at the end).

**No Ruby object for an idle socket.** The HTTP `Connection` is dropped at
the upgrade. A channel class whose code writes no instance variable
(`rusp build` generates `rusp_stateless?` for it; hand-written programs
can define it) gets one object per identifier per loop, pointed at the
socket before each callback; a subscription that takes state of its own
(a presence entry) gets its own object from then on, and a subscription
whose class has state always has. Likewise one `CableConnection` serves
every socket whose connection code set nothing (no identifiers, cookies
or session; a connection class with no instance variable written): the
socket keeps only its request head, interned. What an idle subscribed
socket costs: its C struct, its stream entry, and four 8-byte array
slots indexed by descriptor.

Measured on a machine at load average 300-800 (instructions retired by
every process of a server, kernel included, so the load moves them by a
few percent; footprint is the load-insensitive memory figure). "Base"
is the tree before this round; C is the hand-written server, measured in
the same runs. Bun was not run (its fixed port is outside the range this
round could use); its figures are round 5's.

| | Base | Rusp | C | Bun (round 5) |
|---|--:|--:|--:|--:|
| Footprint per idle socket (50,000 held, `scale_run.rb idle`-style, 20 s hold) | 0.62 KB | **0.28 KB** | 0.30 KB | 0.87 KB |
| Instructions per echo message (64 clients) | 56,593 | 53,924 | **45,663** | |
| Instructions per delivery, fan-out to 100 | 8,751 | 8,386 | **7,774** | 6,980 |
| Instructions per delivery, fan-out to 1,000 | 7,026 | 6,774 | **5,783** | |
| Instructions per connect + subscribe + close (10,000, `wsload -mode hold`) | 272,775 | 246,285 | **156,857** | |

Memory per idle socket now beats C's. The message and connection
figures moved by 4-10%: of an echo message's time, 80% is the three
system calls (`kevent`, `read`, `sendto`), which C makes too; what is left
in user space is mostly the app's own data -- the Hash the action
receives, and `transmit` serializing it (a Hash whose values the scanner
types only at run time, so its entries are walked as boxed values). The
handshake is still parsed and answered in Ruby (the request, its
headers, the 101): that is most of the 90,000 instructions per connection
between Rusp and C.

## Round 7 (2026-12-26): the handshake and a message's data in C

Round 6 left two things in Ruby that C does not pay for: the upgrade
handshake (the request parsed, its headers looked up one by one, the 101
assembled from Strings, a connection object built and dropped) and, per
message, the Hash the action receives and `transmit` serializing it entry
by entry. Both are C now, and the app-facing API is unchanged.

**The handshake.** An app with no `connect` of its own (no connection
class, or one without `connect` anywhere in its chain: `rusp build`
generates `rusp_connects?` false for it) has nothing of the app's to run
at an upgrade, so the first read of a connection goes to
`WsNative.rusp_ws_hs` straight from the read buffer. It takes the request
only whole and only as strictly as `HttpGuard` takes heads -- `GET`, a
cable path, HTTP/1.1, field lines `token ":" value CRLF` with no control
bytes, each handshake header once, no body framing, nothing pipelined
behind it, an Origin that is absent or the request's own Host -- and then
writes the 101 (SHA-1 and base64 in C) and the welcome as the socket's
first output and opens the socket; no String, `Request` or `Connection`
work is left but dropping the accepted connection's object. Anything else
answers 0 and changes nothing: the bytes go the Ruby way, which answers
its errors (the 400s, the 403 of a foreign Origin) as before. The kept
request head (target and headers but `Upgrade`, `Connection`,
`Sec-WebSocket-*`) is on the C side too, interned and refcounted (4 bytes
per descriptor for its id), and becomes a String only when a channel asks
its connection for the request, cookies or session.

**Placement.** An upgrade another worker is to answer leaves unparsed
(checked by the same C function in a mode that opens nothing). Each
worker's socket count is on the elastic board at once (it was published at
the next tick, so a burst of upgrades read stale counts and sent sockets
back and forth), and a socket stays where it was accepted while its
worker holds at most the fewest plus twice the accept gate's slack. On a
10,000-client burst that took the default configuration from ~190,000
instructions per connection to within a few percent of
`RUSP_WS_WORKERS=1`.

**The heartbeat.** A socket opened since its slot's last heartbeat round
skips that round: the client counts from its welcome, and the next round,
one interval on, brings its first heartbeat -- as a server that pings
every socket on one timer sends it. It was pinged alone half a second
after its welcome (a write per connection that held a second).

**Subscribe.** A subscribe whose identifier this loop knows is found by
its escaped bytes in a C index (`WsNative.rusp_ws_known_sub`), so the
command costs no String and no Hash lookup by name before `subscribed`
runs.

**A message's data.** The scanner already found the data object's bytes
in the read buffer; now nothing else is made of them unless an action
needs it. `Rusp::CableData` is a view of the scanned message: `data["k"]`
decodes one value on the C side, and `transmit(data)` and
`Rusp.broadcast(stream, data)` frame the JSON straight from the client's
bytes into the socket's queue or the shared broadcast frame -- exactly
what `JSON.generate` writes for the Hash (keys in first-seen order, a
repeated key once with its last value, the HTML-safe escapes). One view
per loop, pointed at each message in turn, so it is only for actions that
cannot keep it: `rusp build` writes `Channel#rusp_perform_view` for the
actions whose code reads `data` only by key (`data["body"]`,
`data.key?("x")`) or hands it whole to `transmit` or `Rusp.broadcast`;
every other action gets the Hash, as before. Strings are scanned eight
bytes at a time (the scanner's and the writer's), and a socket's small
queued frames are joined into one buffer and written with one `write`: on
loopback a gather send of eight 150-byte frames costs the kernel ~2,000
instructions more than a write of the same bytes.

The parsers have fuzz targets of their own (`ruby test/fuzz/native.rb
wshs wsdata`, ASan and UBSan): what the handshake takes is a head
`rusp_head_parse` takes whole, the 101 it writes to a real socket carries
the RFC's accept key, its kept head is the target and the kept lines; the
JSON written from a view is byte for byte what a plain byte-by-byte writer
gives, every lookup answers a key's last field, and tokens that do not
describe the buffer are refused. The Spinel-compiled parsers fuzzer checks
the view against the Hash and `JSON.generate` on every message the C
scanner takes.

Measured on a machine at load average 170-390 (other agents' work), three
interleaved rounds per cell, medians, every process of a server counted,
kernel included; "base" is the tree before this round, C the
hand-written server, both in the same rounds.

| | Base | Rusp | C |
|---|--:|--:|--:|
| Instructions per connect + subscribe + close (10,000, `wsload -mode hold`) | 229,928 | **135,750** | 141,263 |
| ... with the workers forked before the cell (another set of rounds) | 236,403 | **132,250** | 145,624 |
| System calls per connection | 15.1 | **10.2** | 12.8 |
| Instructions per echo message (64 clients) | 67,192 | **63,460** | 66,906 |
| System calls per echo message | 2.80 | 2.84 | 3.31 |
| Instructions per delivery, fan-out to 100 | 8,549 | **6,535** | 6,882 |
| Instructions per delivery, fan-out to 1,000 | 7,980 * | 7,281 | **7,247** |
| System calls per delivery, fan-out to 100 / 1,000 | 0.38 / 0.37 * | **0.30 / 0.35** | 0.37 / 0.40 |
| Footprint per idle socket (50,000 held, `scale_run.rb idle`, 20 s hold) | 0.30 KB | **0.19 KB** | 0.30 KB |

\* From an earlier set of rounds the same evening (Rusp 7,595, C 6,800
there): in these the base's workers stopped the moment the cell's sockets
closed, before they were counted (the quiet-worker fix below), and two of
its three fan-out-to-1,000 runs lost their counts.

Rusp now retires fewer instructions than C per connection (4%), per
echo message (5%) and per delivery to 100 subscribers (5%), and as many
(within 0.5%) per delivery to 1,000; it makes fewer system calls in every
cell (per connection: no `setsockopt`s per accept, the registration
batched, no ping alone). An idle socket costs two thirds of what it costs
C (the head is no Ruby String and no array slot any more, and fewer
objects per connection leave the collector less headroom to keep). On a
machine this loaded the three runs of one server spread by ~10% (C's
echo: 60,225 to 78,669), so these are ties or narrow leads, not margins. The message and fan-out figures include what the cell costs the server's
processes besides the messages -- the workers forked by the on-demand pool
as the clients connect, the master -- which the single-process C server
does not pay; counted per process, a worker's own fan-out delivery costs
about what C's does (6,800 instructions at 1,000 subscribers in one run,
C 6,200-7,000).

**A worker that served WebSockets only** stopped the moment its last
socket closed: its quiet seconds counted HTTP requests alone, so after a
few seconds of messages it was "quiet", and the next burst of upgrades
forked it again. A WebSocket's read and a delivery now count as work.

**No leak:** ten minutes of connect, subscribe and close in batches of
2,000, with 32-client echo runs alongside, against four workers: the
server's footprint grew from 12.2 to 13.2 MB in the first four minutes
(the collector's heap reaching its working size) and stayed at 13.2-13.3
MB for the last six (each worker 2.6-2.7 MB).


## What still loses, and why

Since round 7 a connection and an echo message cost Rusp about what they
cost the hand-written C server (instructions, all processes) and an idle
socket less; what is left of the gaps below is mostly placement (sockets
spread over workers for throughput) and the on-demand pool's forks, which
a single-process server does not have.

As of round 4 (2026-12-25):

* **Echo with 64 and 1,000 clients** (86k/67k msg/s against C's 109k/93k,
  Go's 99k/89k, Rust's 91k/88k). Rusp's instructions per message are
  within 7% of Bun's (53,605 against 50,209; C 46,487), and 83% of a
  message's samples are the three syscalls; the rest is spread thin.
  What C, Go and Rust have and Rusp does not in these cells is more than
  one core: elastic workers put every socket on one worker. Sockets are
  now spread over four workers at their upgrade (Round 4, "Placement,
  implemented"), which lifts the echo by up to 63% in the same rounds;
  the price is 12-31% more instructions per delivery in the fan-out
  cells, and the echo has not yet been measured on a quiet machine
  against C's 109k.
* **Echo with 10,000 clients** (21-34k msg/s in quiet runs; Node 52-54k,
  Bun 24-37k). Per message: 68-78k instructions in a run of this cell
  alone before round 5, 57-70k after (C 44k at the same load). The
  handshake now costs 246-263k instructions per connection against C's
  150-170k, and a message ~55k against C's ~37k once that is taken out;
  the user-space share of a message is about a quarter (the data Hash,
  its serialization through an untyped `transmit`, the collector), the
  rest is the three syscalls. Under load Node falls to 12-13k; on a
  quiet machine it has not been measured against this round.
* **Fan-out to 100, per delivery** (7,496 instructions against Bun's
  6,980): the user-space share is gone from the profile (`sendto` and
  nothing else at 1,000 subscribers); at 100 a broadcast's fixed cost
  (the action's Hash, `JSON.generate`, the frame) is spread over fewer
  deliveries.
* **Memory: floor and slope.** Idle sockets held by `bench/scale_run.rb
  idle` (fixed pool of 8 workers, spread placement, 2026-12-25, load
  average 300-330: the larger steps did not connect every socket, so
  the slope uses the counts that did): footprint 17.5 MB idle, 24 MB
  with 5,000 sockets, 32 MB with 18,185, 47 MB with 47,009; RSS 28, 43
  and 66 MB. Between 5,000 and 47,009 sockets that is 0.56 KB per socket
  of footprint and 0.93 KB of RSS; the rest is the per-process floor
  (about 2.2 MB per worker, 8 forked at boot by default), which
  placement does not add to with the pool already forked.
* **Memory per held socket** went from 1.8 KB (RSS) and an 11.4 MB
  footprint with 5,000 sockets to 5.5-5.8 KB and 23-24 MB between round
  3's results and master 645c71a; this round's code changes nothing there
  (master and this branch, two runs each: 34.8-35.4 MB and 34.2-35.0 MB
  RSS, 23.9-24.5 and 23.4-24.3 MB footprint). C holds 5,000 sockets in
  2.7 MB, Bun in 15.9 MB.
* **Throughput in noisy runs** still moves by a factor of two between
  runs of one server (Rusp's echo: 63-87k in one set of rounds, 35-53k in
  the next at load 30-50); the instruction counts move by a few percent.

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
