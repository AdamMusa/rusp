# HTTP core performance

What was changed on the HTTP request path (parsing, routing, dispatch,
controllers, the event loop), why, and what each change bought. The
benchmark app is `examples/hello` (`/`, `/json`, `/users/:id`), measured
with `bench/run.rb` against hand-written C, Go (fasthttp, net/http), Rust
(actix-web) and Bun. All numbers were taken through `bench/lock.sh` on an
Apple M2 (8 cores) that two other engineers were compiling and
benchmarking on at the same time (load average 15–25): requests/second
moved by ±10% between identical runs. The metric optimized is CPU time per
request, split into **user** (Rusp's own code: parsing, routing, the
controller, serialization) and **kernel** (`read`, `sendto`, `kevent`),
because it is far less sensitive to the machine's other load than req/s.

## Part 1: no runtime metaprogramming on the request path

Before, the request path found controllers with `Object.const_get` at boot,
called actions, callbacks and `rescue_from` handlers with `send(symbol)`,
checked actions with `public_method_defined?`, rendered templates with
`send(view_method)` and answered `posts_path` through `method_missing`.

Now `rusp build` generates all of it as plain code (`tmp/rusp/dispatch.rb`,
or `<out>.dispatch.rb` for a single-file app):

```ruby
class PostsController
  def self.rusp_action_id(name)       # boot: "show" -> 1, else -1
    case name
    when "index" then 0
    when "show" then 1
    else -1
    end
  end

  def rusp_action(id)                 # per request: a switch on an Integer
    case id
    when 0 then index
    when 1 then show
    else rusp_no_action(id)
    end
    nil
  end
  # rusp_callback_id / rusp_callback(id)     before/after_action methods
  # rusp_rescue_id / rusp_rescue(id, error)  rescue_from handlers
end

Rusp::CONTROLLERS["PostsController"] = PostsController

class Rusp::Controller
  def posts_path(*args)
    rusp_route_path("posts", args)
  end
end
```

* Routes resolve their action, callbacks and handlers to integers once, at
  boot (`App#boot!`); a typo in a route or a callback name fails the boot.
* Controllers are looked up in the literal `Rusp::CONTROLLERS` registry.
  Framework controllers (`/up`, `/rusp/jobs`, mailer previews) register
  themselves and carry hand-written dispatch. A callback that a framework
  macro declares (`verify_authorized` is `after_action
  :verify_authorized`) is not in the app's source: the generated dispatch
  hands names it does not know to `rusp_framework_callback_id`, which
  `rusp/policy` defines.
* Only public methods the app's controllers define are actions (before,
  any public method, the framework's own helpers included, was).
* Route helpers are real methods: the build generates one for every
  `*_path`/`*_url` name the app's code calls (and that no method of the
  app or of Rusp already defines).
* Templates render through the generated `rusp_view`/`rusp_layout`
  `case` dispatch that already existed for partials.
* Hand-written single-file apps (`examples/hello`, `examples/blog`) build
  with `bin/rusp build app.rb -o out`; the CLI reads the controllers from
  the file and loads the generated dispatch right before `Rusp.run`. A
  plain `spinel app.rb` build of an app with controllers stops at boot with
  a message saying so; apps without controllers (`examples/wsbench`) still
  build with plain Spinel.

`grep -nE "send\(|const_get|method_missing|respond_to_missing|method_defined\?|define_method|to_sym" lib/rusp.rb lib/rusp/{request,response,params,router,app,controller,api,server,native,logging}.rb`
finds nothing on the HTTP path (one hit: `send(2)` inside the C of
`native.rb`).

Not mine and still dynamic: `lib/rusp/cable/cable.rb` (`send(action.to_sym)`
for channel actions, `Object.const_get` for channel classes),
`lib/rusp/record*.rb`, `tokens.rb`, and `helpers.rb`'s `to_sym` for
partial locals. They matter beyond style, see below.

## Part 2: what made the request path faster

In the order they were found. "User µs" is CPU outside the kernel per
request, one event loop (`RUSP_WORKERS=0`), 64 connections, measured as
alternating A/B runs of two builds; pipelined = 16 requests in flight per
connection.

### 1. The single-threaded Spinel runtime (−15–20% CPU, pipelined)

Every Rusp binary linked Spinel's *threaded* runtime: thread-local
runtime state (`_tlv_get_addr` was 10% of the profile), a GC sweep thread.
Nothing in Rusp uses threads. The cause: a program that converts a String
to a Symbol anywhere (`to_sym`, a computed `send`, `const_get`) makes
Spinel treat every String literal as a method name the program may call,
and the literal `"pid"` (a JSON log field) named `Thread#pid` from the
`Process.detach` builtin, which links threads. The literal is now spelled
`["p", "id"].join`; the HTTP path no longer calls `to_sym` at all (route
actions/callbacks are integers). `cable.rb`'s `send(action.to_sym)` keeps
that mode on for every app, so another such literal anywhere would bring
the threaded runtime back: removing it (generated channel dispatch, as for
controllers) is the robust fix.

Pipelined `/`: 1.38 → 1.17 µs CPU/request; `/users/42`: 2.26 → 1.83.

### 2. A boxed request path made typed (−10–15% user)

`spinel --emit-rbs` and `--strict-rbs` showed the hot objects as `untyped`:
`Params` tables (an untyped Hash reaching `Params.wrap` from WebSocket code
widened every request's params), controller ivars (`@request`,
`@performed`), the event loop's `@app` and connection table. Fixes:
`Params.wrap` copies into a typed table; no captured-block writes into
tables; route params are a shared empty table instead of nil; RBS pins on
controller, route and event-loop ivars; `Response.code_for` returns an
Integer. The connection lookup per event is an Array indexed by fd instead
of a boxed Hash.

Pipelined user µs: `/` 0.78 → 0.69, `/users/42` 1.42 → 1.21.

### 3. No copy of the output buffer per write (−13% user, pipelined)

`rusp_write(c.fd, out, c.out_off, len)` passed the output buffer to C as
a *copy* — of up to 16 pipelined responses, on every `write(2)`. Spinel
passes a String's own bytes only when no Ruby can run during the call,
and a Ruby `trap` anywhere in the program voids that; and only when every
argument is a plain local. Signals are now handled in C
(`Native.rusp_signals_install`: TERM/INT stop, HUP reload, PIPE ignored;
the loops read the flags) and `flush` passes locals.

Pipelined user µs: `/` 0.82 → 0.71, `/users/42` 1.45 → 1.29.

### 4. Parsing in one native scan, routing in place (−5–10% user)

* `String#index` counted characters from the start of the read buffer on
  every call (seven calls per request). The parser now uses byte offsets,
  and `Native.rusp_head_scan` finds the head's end, the request line's
  CRLF and spaces, and whether any header line can be a framing field
  (Content-Length, Connection, Transfer-Encoding all start with C or T) in
  one C pass. The Ruby parser still makes every decision; for a request
  with no such header it skips the header loop entirely.
* The dynamic router walks the path by byte offsets and compares static
  segments in place (`memcmp`), instead of `split("/")` and a Hash lookup
  per segment.
* `Params.table` copies an empty typed table instead of building one from
  a literal and deleting its key (two String hashes per table).
* The binary-body check before writing is a flag test
  (`encoding == BINARY`), not boxed Encoding equality.
* `GET` is recognized without walking the verb list.

### 5. Fewer per-request frames and allocations (a few %)

* One `rescue` frame per event-loop wake-up instead of per event, and none
  in `Controller#rusp_process` unless the route has `rescue_from`.
* Content-Length values for bodies under 4 KB come from a table.
* `Controller#params` is built on first use.
* With a shared listener (several workers or loops), a wake-up accepts one
  connection, so connections spread over the workers as they arrive; the
  old loop took the whole burst and left some workers with most of the
  connections (worker CPU ranged 0.2 s–2.4 s in one 5 s run).

### 6. JSON in Ruby at the C generator's speed

`JSON.generate` used to be Spinel's json package (C, `sp_json.c`). Rusp
now generates and parses JSON itself (`lib/rusp/support/json.rb`, see "Rusp
over the OS" in the README). Written plainly, the Ruby generator cost
`/json` about 0.15 µs of user CPU per request more than the C one,
because a value of unknown type is a boxed Hash to Spinel: iterating it
copies its keys into a fresh array first (`sp_hash_snapshot_begin`), looks
each value up again, and wraps each key and value in a String handle.
What brought it back to parity:

* `render json:` walks the top-level Hash in `Controller#rusp_json_body`
  (`Channel#rusp_json_body` for `transmit`). That method's parameter sees
  only what an app passes to `render json:` -- one Hash type in the hello
  app -- so Spinel iterates it directly, without the copy; nested values
  still go through `JSON.generate`'s generic walk.
* The output String is made with room for a small document up front
  (`Escape.rusp_reserve`): `String.new(capacity: n)` is not honoured by
  Spinel (it gives an empty binary String, grown append by append).
* Symbol keys are written from `Symbol#name` (the Symbol's own frozen
  String), not `to_s` (a new String per key).
* Strings and Integers inside containers are written without a call to
  the generic `emit`.

Pipelined, alternating base (C json) and Rusp's, two rounds each on a
busy machine: `/json` 1.66 and 1.72 µs CPU/req (0.86 and 0.90 user) vs
1.72 and 1.70 (0.91 and 0.93); `/users/42` 2.06 and 2.12 (1.31, 1.33) vs
2.21 and 2.04 (1.39, 1.32). The parser is about 2.4x the C one in a
microbenchmark (byte loops with bounds checks, and every value boxed); no
benchmark parses JSON per request, and Action Cable
messages of the common shape skip it (`CableScanner`).

### Tried and dropped

* Event and read buffers owned by C (plain integer FFI calls instead of
  `IO::Buffer#get_value` and `get_string`): no difference measurable in
  five alternating rounds.
* Removing `**rest` from `render` (one Hash allocation per render): kept,
  because helpers can render partials with arbitrary locals through it.

### A Spinel pitfall found on the way

A typed `String => String` Hash assigned to a local that also receives a
value of another type becomes a *converted copy*: writes through the local
are lost. `App#dispatch_cors` lost every CORS header that way once
`Response#headers` became typed (the API test suite caught it). Values
stored into header tables are now Strings by construction. Grepping
`spinel app.rb -S` output for `_from_str_str_hash(` finds such sites; the
HTTP code has none left (checked on all eight example apps; `send_file`'s
and `fresh_when`'s ETag and Last-Modified had the same problem). Where
Spinel can see the conflict it refuses to compile instead: `LiveView.sign`
put the typed mount-params table inside a Hash of mixed values, and now
copies it.

## Part 3: elastic workers (2026-12-23)

### What the profile said

The non-pipelined cells were not limited by Rusp's code: user time was
1.7 µs of 13.5 µs per request. The rest was kernel, and it depended on how
many worker processes shared the work, not on what each did. The hello app
on `/json`, 64 connections, one A/B run per worker count, same session
(`RUSP_WORKERS=n`):

| workers | p=1 req/s | p=1 µs CPU (user) | p=16 req/s | p=16 µs | WS echo msg/s | echo µs | fan-out/s, 1,000 subs |
|--:|--:|--:|--:|--:|--:|--:|--:|
| 1 | **133,573** | **7.08 (1.12)** | 1,153,125 | **0.86** | **124,333** | **7.8** | **764,699** |
| 2 | 128,531 | 9.37 (1.43) | **1,692,965** | 1.12 | 124,172 | 7.8 | 221,870 |
| 4 | 121,110 | 12.44 (1.88) | 1,683,907 | 1.54 | 116,963 | 12.5 | 320,408 |
| 8 (default) | 114,365 | 14.64 (2.19) | 1,691,401 | 1.56 | 115,515 | 12.7 | 392,133 |

One busy loop is twice as cheap per request as eight mostly idle ones,
even in user time: each wake-up from `kevent` costs a syscall and a
context switch that a busy loop spreads over many events, an idle core
drops its clock and its caches (half the M2's cores are efficiency cores),
and concurrent socket syscalls from many cores contend in the kernel. Bun
wins its cells for this reason only: it is one thread. But one loop cannot
use more than a core: pipelined, one worker stops at 1.15M req/s where two
reach 1.69M.

### The design (`lib/rusp/server/elastic.rb`)

The workers share a small board the master maps before it forks (next to
the broadcast hub). Each worker publishes ten times a second its load (the
share of the wall clock it did not spend waiting in `kevent`, so a loop
that is ready but has no core still counts as busy), its HTTP and
WebSocket connection counts and a work counter.

* **K active workers, starting at 1.** The first live worker runs the
  controller: when every active worker has been saturated (>= 85%) for
  0.3 s it activates more and checks 0.6 s later that the work rate rose
  by 15% (or 3% with every active worker still saturated). The first step
  adds one worker; a step that scaled almost linearly (a CPU-bound app)
  doubles the next one, so the page benchmark reaches eight workers in
  about 1.5 s (1 -> 2 -> 4 -> 8) instead of seven steps. If the rate did
  not rise, the limit was elsewhere (the client, the kernel) and it goes
  back, waiting 5 s before the next try, doubling up to 30 s (sooner when
  the work rate stays a third off for 0.3 s, a second after the last change
  of workers: a different load; see Part 11). When the
  active workers could carry their load with one fewer for two seconds,
  one is deactivated.
* **Only active workers accept.** The others take the listener out of
  their poller. A worker whose loop has not turned for 500 ms (one long
  request, a blocking HTTP call) does not count, so the next one accepts
  until it is back: an app that calls itself still works. A worker holding
  16,384 WebSockets is full and the next one accepts instead
  (`RUSP_WORKER_SOCKETS`).
* **HTTP connections move.** An idle keep-alive connection (nothing read
  of a next request, nothing left to write) is passed to another worker
  over a Unix datagram socket (`SCM_RIGHTS`, up to 64 descriptors per
  message) and closed here; whatever the client sends next waits in the
  socket for the new owner. Inactive workers hand their connections to the
  active ones, and active workers even out their counts (which also fixes
  the uneven accept spread of macOS described below). WebSockets stay
  where they are: their channels live in the process.
* **Fault tolerance is unchanged.** Every worker is still a supervised
  process. A dead worker is not alive on the board, so the others take
  its place at once (the master's notice of the death wakes them); a
  stuck one stops counting after 500 ms. Descriptors in flight to a dead
  worker wait in its inbox for its successor. Measured: `kill -9` of the
  only accepting worker, next connection served 15 ms later.
* `RUSP_ELASTIC=0` turns it off (every worker accepts, as before);
  `RUSP_ELASTIC_LOG=1` logs every change.

With the default eight workers, interleaved A/B against the previous tree
(three rounds each, medians; the machine was shared, load average 10-17):

| | p=1 µs/req | p=16 µs/req | WS echo µs/msg | fan-out µs/delivery (100 / 1,000 subs) |
|---|--:|--:|--:|--:|
| before | 14.99 | 1.76 | 13.2 | 1.93 / 2.13 |
| elastic | **9.58** (−36%) | **1.32** (−25%) | **8.95** (−32%) | **1.35 / 1.49** (−30%) |

Throughput in that busy session moved within the noise either way
(p=1 101k vs 111k, p=16 1.44M vs 1.59M, echo 104k vs 105k, fan-out 532k
vs 536k and 582k vs 610k): on a machine whose other work takes most cores,
eight processes simply get more of the CPU than one or two. On a quiet
machine the one-worker figures in the first table are what elastic
workers reach.

### One output buffer per loop

Each connection used to own its output buffer, kept (cleared, at its
grown capacity) between requests: 16 pipelined room pages doubled it up
to 512 KB, and every connection that had ever carried such a burst held
one. The memory work found 22 MB of a page worker's 28.6 MB live peak in
these buffers. Responses are now built in one buffer per event loop, lent
to the connection being answered; when the write completes the connection
goes back to a shared, frozen empty String. Only a partial write (the
socket's send buffer full) copies the rest into a buffer of the
connection's own, which is dropped once drained. A WebSocket's handshake
reply leaves the loop's buffer the same way.

`examples/page`, 64 connections, 16 pipelined `/rooms/1` (tree of 8
workers + master, measured during the load, two runs each): RSS 122.4 /
122.6 MB before, 70.3 / 69.8 MB after; phys_footprint 93.0 / 93.0 MB
before, 40.3 / 39.8 MB after; idle unchanged (34 MB RSS, 18 MB footprint).

### One header without the Hash of all of them

`request["cookie"]` (the session), `request["accept"]` and friends used to
build a Hash of every header on first use. `Request#[]` now asks
`Native.rusp_header_find` for the one line it wants (CRLF-split lines,
name before the first colon matched case-insensitively, last match wins,
as the Hash did) and copies out only that value; `request.headers` still
builds the Hash for code that wants all of them. A browser-like request
with a cookie and two lookups: 2.25 µs -> 0.98 µs (microbenchmark). The
result was checked against the Hash on 2,000 random header blocks
(duplicates, missing colons, padding, non-UTF-8 bytes).

### The event loop and SQLite: tail latency under the CRUD mix

The CRUD benchmark's p99 (16.6 ms at 64 connections, 141 ms at 256, with
connection resets at 256 and 1,024) came from three things:

* **SQLite's busy wait.** A write that finds another process holding the
  WAL write lock waits in SQLite's busy handler -- with the whole event
  loop, so every other connection of that worker waits too. The vendored
  SQLite is built without `HAVE_USLEEP`, and SQLite's default handler then
  sleeps **one second** per retry (with it, 1, 2, 5, 10 ... ms), while the
  lock is typically held for tens of microseconds. `rusp_sq_busy_timeout`
  now installs its own handler: 20 µs, doubling to at most 1 ms, until the
  same total timeout.
* **Garbage collection in the middle of a request.** When the next
  collection is at least half due and no event is ready, the loop runs it
  right there (`Native.rusp_gc_due` / `rusp_gc_collect`), before it
  blocks in `kevent`; under saturation nothing changes (the poll that
  finds events ready is the wait the loop does anyway).
* **Resets** were the load generator's: `bench/crudload` opened all its
  connections at once, and macOS caps a listen backlog at
  `kern.ipc.somaxconn` (128), so a burst of 1,024 SYNs overflowed it. It
  now opens them before the warm-up, 128 at a time (as `bench/loadgen`
  and `bench/wsload` do), and Rusp's elastic accept takes up to 64
  connections per wake-up when one worker is accepting.

`bench/crud_run.rb`, same session, the new crudload for both builds:

| conns | Rusp before | Rusp after | Rust (axum) | Bun |
|--:|--|--|--|--|
| 64 | 30,845 req/s, p50 1.41 ms, p99 9.8 ms | **43,098**, 1.31 ms, **4.2 ms** | 41,665, 1.32 ms, 4.9 ms | 25,452, 2.27 ms, 8.1 ms |
| 256 | 30,395, 7.07 ms, 29.9 ms | 40,123, 5.90 ms, **16.6 ms** | **41,971**, 5.14 ms, 23.6 ms | 16,705, 13.0 ms, 39.1 ms |
| 1,024 | 31,669, 29.2 ms, 89.8 ms | 38,681, 26.0 ms, **40.7 ms** | **39,565**, 20.0 ms, 129.5 ms | 23,360, 43.2 ms, 58.5 ms |

A second round (after, then before, per cell) gave 38,255 vs 24,543 req/s
and p99 4.8 vs 7.9 ms at 64 connections, 37,928 vs 28,028 and 48 vs 85 ms
at 1,024, and at 256 a better p50 (3.6 vs 5.2 ms) but a worse p99 (115 vs
60 ms): the machine was shared, and that cell moved most between rounds.
No errors in any run. CPU per request rose (59.6 -> 71.8 µs at 64
connections): the finer busy wait wakes more often, and more requests
finish per second on more workers. The room page (`bench/page_run.rb`,
reads only, no lock waits) did not change beyond noise: its p99 is the
queue in front of a CPU-bound worker (100 µs of Rusp code per page
against Rust's 72 µs), which only cheaper rendering shortens.

## Part 4: the request path against hand-written C (2026-12-24, round 3)

The reference is `bench/c-kqueue`: it parses the request line with
`memchr`, writes the response with one `sprintf` into a stack buffer and
allocates nothing. Rusp compiles to C too, so the whole gap is the extra
work the generated C does. Two counters measure it: instructions retired
(`proc_pid_rusage`, all of a server's processes, kernel included) and,
for Rusp, objects allocated (a build of the Spinel runtime's `sp_slab.c`
with counters in `sp_gc_alloc*` and the payload allocator, read with
lldb before and after a load; the pinned Spinel is unchanged).

**Per request, `/json`, 16 pipelined, one event loop:**

| | GC objects | payload buffers | instructions |
|---|--:|--:|--:|
| before | 7.07 | 2.00 | 12,508 |
| after | 5.08 | 2.01 | 10,150 |

`/users/42`: 14.09 objects and 18,417 instructions before, 12.10 and
15,887 after the first of the changes below (the route-parameter fixes came later). 8 workers against C (interleaved, medians of 2-3 rounds, all
processes):

| instructions per request | Rusp before | Rusp after | C | Go fasthttp | Rust actix |
|---|--:|--:|--:|--:|--:|
| `/json`, 16 pipelined | 11,758 | 9,536 | 5,320 | -- | -- |
| `/json`, 1 in flight | 50,159 | 46,103 | 45,286 | 64,700 | 59,064 |
| `/json`, 1,000 connections | 49,008 | 47,409 | 41,603 | 63,571 | 56,840 |

One request at a time, Rusp now retires about as many instructions per
request as C (the kernel's `read`, `sendto` and `kevent` are most of
both); pipelined, where those are shared by 16 requests, Rusp's own
work is the remaining 4,200 instructions.

What was allocated per `/json` request, and what became of it:

| allocation | where | now |
|---|---|---|
| the JSON body String (+ its 120-byte buffer) | `Controller#rusp_json_body` (`JSON.buffer`, grown append by append) | gone: `render json:` under the event loop serializes into a per-loop scratch String (`Request#rusp_scratch`) that `write_to` copies into the output buffer; `Response#body` copies it out only for a reader (middleware, tests) |
| the request target String | `Parser#parse` (`byteslice`) | gone for a repeated URL: the last 16 targets are kept frozen and reused (`Parser#intern_target`, one `memcmp`) |
| a key snapshot Array | (a regression in this round: `rusp_json_into` declared `untyped`) | removed again: no signature, so Spinel walks the Hash type the callers pass |
| `Request` | `Parser#parse` | kept (the app's object) |
| the controller | `rusp_build` | kept (the app's object; pooled by Spinel) |
| `Response` | `Controller#rusp_process` | kept |
| the JSON Hash `{ message: ... }` (+ payload) | the action itself | kept (the app's code; the benchmark rules want it serialized per request) |
| `render`'s `**rest` Hash (+ payload) | every `render` call | kept: helpers render partials with arbitrary locals through it; dropping it needs a build-time rewrite of `render json:` calls (not done) |
| the read chunk String | `EventLoop#readable` (`IO::Buffer#get_string`) | kept: one per read (1/16 of a request pipelined, one per request otherwise) |

Work removed besides allocations:

* **One C pass over the head.** `HttpGuard.rusp_head_parse` finds the
  head's end, checks it (bare CR/LF, obs-fold, control bytes, field-line
  syntax, the field count: the checks of `rusp_head_valid`, which stays
  for reference) and notes the request line's CRLF and spaces, where
  three passes did that (`rusp_head_end`, `rusp_head_valid`,
  `rusp_head_scan`). A malformed line is refused as soon as it is
  complete. The security checks are unchanged.
* **No regexp frame per request.** A method that uses a regexp literal
  saves and restores the match registers (a ~400-byte `sp_re_frame`) on
  every call, whether or not the match runs. `Parser#parse` had one
  (`Content-Length` digits) and `intern_verb` another (the token check of
  a rare verb); both are byte loops or methods of their own now, as is
  `Params.unescape`'s hex check (and a path segment with nothing escaped
  is no longer copied twice on its way into the route params).
* **One head block per second.** A 200 with no fields of its own and no
  cookies (`Response#write_common_to`) appends one String the loop
  rebuilds with its Date line (status line, Server/Date, the security
  headers, Content-Type, `Content-Length: `), instead of five appends and
  three content-type comparisons. The security headers are in it.

Where a pipelined `/json` request still goes (one loop, `sample`, share
of the loop's busy time): `sendto` and `read` (one each per 16
requests), the dispatch (route lookup, the controller, `render`, about a
third of Rusp's own time), the read chunk's copy, the GC (allocation
volume: the five objects above), and `write_to`.

### Elastic workers on a crowded machine

The p99 and the 1,000-connection cells lost mostly to the elastic
controller, not to the request path. With other work taking the cores
(load average 60-150 during this round), `RUSP_ELASTIC_LOG=1` showed it
add workers, see the work rate move by less than the 15% it asks for
(a rate over 0.6 s on a crowded machine moves by more than the gain),
take the workers back and every connection with them, and try again a
few seconds later: at 256 and 1,000 connections, hundreds of
connections were passed between workers every second, and every passed
connection waits for its new owner (the tail). Each worker now also
publishes its CPU share next to its load; when the active workers were
*starved* as a probe began (ready to run for a fifth of the wall clock
longer than they ran), the added workers are kept unless the rate fell.
On a quiet machine nothing changes (a loop that gets its core is not
starved, and a probe that does not pay off is still undone).

Interleaved A/B, three rounds, load average 80-136 (medians; p99 of each
round):

| `/json` | before req/s | after req/s | before p99 | after p99 |
|---|--:|--:|---|---|
| 64 connections | 45.0k | 52.6k | 20 / 35 / 38 ms | 52 / 26 / 12 ms |
| 256 connections | 34.4k | 52.0k | 164 / 119 / 82 ms | 97 / 100 / 74 ms |
| 1,000 connections | 49.7k | 47.3k | 194 / 160 / 205 ms | 268 / 169 / 151 ms |

## Part 5: ramp-up, parked writes, the nice trap (2026-12-24, round 4)

### The nice trap

On macOS a process forked without exec runs its main thread at the
scheduler priority the nice value leaves (31 - 5 = 26 under zsh's
background nice), while the process that forked it, every exec'd server
(C, Rust, Go, Bun) and every thread created later stay at 31 (`ps -M`; a
two-line C fork shows it, and so does a CRuby fork's main thread, whose
extra threads hide it in `ps -o pri`). Rusp's workers are forked: on a
busy machine their loops were the first to lose the core. Each worker
now raises its thread's precedence by the nice value
(`Native.rusp_restore_priority`, `THREAD_PRECEDENCE_POLICY`), which
gives it the priority of the process it was forked from and no more.
Interleaved A/B from a niced shell (three rounds, medians):

| | echo msg/s | echo µs/msg | fan-out to 100, µs/delivery |
|---|--:|--:|--:|
| before | 47,388 | 16.06 | 1.74 |
| after | 86,805 | 10.09 | 1.28 |
| Bun (same run) | 91,130 | 9.95 | 1.33 |

### Worker ramp-up

How many workers serve a cell, and when (`RUSP_ELASTIC_LOG=1`, seconds
from the load's start; the load generator measures from +1 s for 5 s).
One run each, quiet machine (load average 6-14), the first ramp-up
version of this round (probes judged at 400 ms, first step to four
workers, on-demand workers forked up to the probe's target):

| cell | on-demand workers | `RUSP_WORKERS=8` | Rust |
|---|---|---|--:|
| page p1, 64 conns | 50.8k, p99 20.4 ms (2 at 0 s, 4-5 at +0.8, 7 at +1.8) | 69.4k, p99 3.3 ms (4-5 at +0.6, 5-6 at +1.6) | 62.9k, p99 2.8 ms |
| CRUD show, 64 | 107.2k (4-5 at +1.7) | 101.0k (2-3) | 107.1k |
| CRUD index, 64 | 63.0k (2-3) | 71.4k (4-5) | 67.8k |
| page p1, 1,024 | 43.8k, p99 58.6 ms (7 at +3.6) | 47.9k, p99 46.2 ms (4-5) | 45.9k, p99 57.4 ms |
| CRUD show, 1,024 | 83.9k (3-5) | 94.0k (5-6) | 99.5k |
| CRUD index, 1,024 | 58.0k (8 at +2.3) | 64.9k (5-6) | 47.9k |

Two things follow. On-demand workers cost the first cell 10-35%: workers
forked inside the cell start cold, and doubling took three rounds of
fork and warm-up to reach eight; the first saturation now forks every
worker at once, and a loop saturated by heavy requests (40 µs or more of
loop time per unit of work) or by 512 connections steps straight from
one active worker to all of them. And even a fixed pool of eight ran
five or six active workers in the page cells (its probes past five did
not raise the rate by 15%, the load generator sharing the cores), and
still beat Rust there. The interleaved A/B of the final version against
Rust is in the results below.

Final version (every worker forked at the first saturation, a heavy or
crowded loop steps straight to all of them, HTTP backpressure), one run
per cell, all under the lock in one session (load average 16-19, this
branch's test suite compiling alongside):

| cell | start of round | after (on-demand) | after, `RUSP_WORKERS=8` | Rust |
|---|--:|--:|--:|--:|
| page p1, 64 conns | 55.0k, p99 8.7 ms | **63.2k**, p99 15.4 ms | 60.9k, p99 15.6 ms | 56.6k, p99 3.4 ms |
| CRUD show, 64 | 71.5k | 83.4k | 95.4k | **111.0k** |
| CRUD index, 64 | 70.6k | 71.3k | **73.0k** | 68.8k |
| page p1, 1,024 | 24.0k, p99 122 ms | 44.4k, p99 117 ms | 39.8k, p99 155 ms | **46.0k**, p99 73 ms |
| CRUD show, 1,024 | 82.1k | 95.2k | **98.0k** | 82.1k |
| CRUD index, 1,024 | 42.6k | 42.2k | 56.2k | **58.1k** |
| page JSON p16, 1,024 | 87.5k, p99 2.34 s | **103.3k**, p99 1.14 s | 93.3k, p99 1.18 s | 71.9k, p99 0.58 s |

HTTP backpressure is what moved the page-JSON cell: before it, a
connection whose responses the socket had not taken went on answering
its pipelined requests into a buffer of its own up to MAX_PENDING_OUT
(1 MB) -- a gigabyte over 1,024 connections -- and every request waited
behind it. Now a connection with output pending makes no new responses
(its input is held, as a paused connection's is) until the write
completes. Its p99 halved (2.34 -> 1.14 s); Rust's is 0.58 s.

### Allocations and instructions per request

Per request, `hello`, one loop, 3,200 requests 16 at a time on one
connection (allocations counted by a build of the runtime with counters,
no load):

| | `/json` objects | buffers | `/users/42` objects | buffers |
|---|--:|--:|--:|--:|
| start of round (aced79f) | 5.07 | 2.00 | 10.07 | 3.00 |
| after | 4.06 | 1.00 | 9.06 | 2.00 |

The object and buffer that went are `render`'s `**rest` Hash: `rusp
build` writes a plain `render json: x` line as `rusp_render_json(x)`,
which does exactly what render's json path does (`render json: nil` and
calls inside a template still go through render). The implicit render's
template name is made once per route (`Route#view_name`), and
`Params.parse_query` walks the query by offset (one slice per name and
value; for `?page=3` three allocations where there were about eight).

A trap found on the way: while write parking (now the data agent's)
was in the event loop, its `Fiber.new do ... end` in a method called
from `process` raised GET requests to 7.13 objects (from 5.07) and
`/json` p16 to 11,430 instructions (from 10,005), though no GET ever ran
in a Fiber; taking it out brought them back (4.06 with this round's
other changes). The likely cause is the block's captured locals; a hook
there should keep its block in a method the common path never enters,
and be checked with the allocation counter.

## Part 6: the tail, the default pool, templates into scratch (2026-12-24, round 4 follow-up)

All numbers here are interleaved A/B runs under the bench lock, three
rounds, every run a freshly started server (load average 14-24 from other
agents' work: single req/s samples move 20-30% between rounds, CPU and
instructions per request much less). C is not in these cells.

### Where page p1's tail comes from

Page p1 at 64 connections: Rusp's p50 is 0.35-0.42 ms against Rust's
0.95-1.0 ms at a higher rate, but its p99 is 12-21 ms against 2.7-4.8 ms.
Eliminated one at a time (`RUSP_WORKERS=8` throughout):

| p99, page p1 64 | round 1 | round 2 | round 3 |
|---|--:|--:|--:|
| elastic controller on (default) | 13.9 ms | 14.0 ms | 12.3 ms |
| `RUSP_ELASTIC=0` (no probes, no moves, kernel accept) | 16.6 ms | 18.6 ms | 13.7 ms |
| `RUSP_ELASTIC_ACTIVE=8` (all active, no probes) | 14.3 ms | 15.3 ms | 11.5 ms |
| Rust | 3.3 ms | 3.4 ms | 2.9 ms |

So not the probes, not connection moves, not accept balance; not the
fork-all moment either (every worker is forked at boot with
`RUSP_WORKERS=8`), and backpressure does not act at one request in
flight. Not GC: `SPINEL_GC_STATS=1` gave 0.03-0.06 ms per collection.

A build that timed every pass of the event loop (from kevent's return to
the next wait; wall clock and the thread's CPU clock) showed it: each
worker had 10-23 passes a second longer than 5 ms, and those passes used
0.3-0.8 ms of CPU each; the longest were 63-155 ms of wall clock with
under 1 ms of CPU. Over a second a worker spent ~950 ms in passes and
~310 ms of it on a core: it was runnable and waiting for one. The
machine was running other agents' work (load average 15-22 on 8 cores);
a descheduled worker holds its 8 connections until it runs again. Rust
holds no connection to a thread: tokio's other workers take the ready
tasks of one that lost its core. Fewer workers, fewer runnable
processes: p99 9.3 / 5.6 / 6.3 ms with `RUSP_WORKERS=4` (at 53-57k req/s
against 57-67k with eight; Rust 52-61k at 3.0 / 4.8 / 2.8 ms).

The fix this needs is work stealing between processes (a stalled
worker's idle connections served by another), which per-process
ownership of descriptors does not allow today: every worker would have
to hold a duplicate of every connection, with ownership in shared memory
and `shutdown()` on close. Not done in this round.

### The default worker pool

The rule: on-demand workers stay the default only if each cell's first
run is within 5% of `RUSP_WORKERS=8`. On-demand (the 20 µs first step)
against `RUSP_WORKERS=8`, per round:

| cell | round 1 | round 2 | round 3 |
|---|--:|--:|--:|
| page p1, 64 | -1% | +5% | +1% |
| page p1, 1,024 | 0% | +4% | +5% |
| page JSON p16, 1,024 | **-30%** (p99 1.28 s vs 0.25 s) | **-14%** (1.44 s vs 0.26 s) | -3% |
| CRUD show, 64 | +15% | +4% | +45% |
| CRUD show, 1,024 | +4% | **-24%** | -2% |
| CRUD index, 64 | **-6%** | -1% | +3% |
| CRUD index, 1,024 | +8% | +4% | **-18%** |

It fails, so with `RUSP_MIN_WORKERS` unset every worker is forked at
boot; the elastic controller still decides how many accept, and
`RUSP_MIN_WORKERS=1` brings on-demand workers back (an idle server then
costs one worker instead of one per core, ~3 MB of RSS each). The page
JSON cell's tail at 1,024 pipelined connections came from the same
place: forked under the first burst, the new workers start with none of
the 1,024 connections, which arrived on worker 0. With the pool forked at
boot that cell's p99 was 0.19-0.26 s in 11 of 12 runs (1.06 s in one)
against Rust's 0.47-0.75 s, p50 87-99 ms against 180-280 ms. (Batches
that hit the load generator's 5 s deadline count as errors, not in the
percentiles: in the single runs of Part 5, 2,184 for Rust and 306 for
Rusp.)

The 20 µs first step (straight from one active worker to all of them
when a unit of work costs 20 µs of loop time or more) against 40 µs,
on-demand: CRUD show at 64 connections 106.4k / 112.6k / 105.2k against
114.7k / 86.3k / 105.5k req/s, at 99.4k against 101.2k instructions per
request: no measurable difference at this noise; kept.

### Templates into the loop's scratch buffers

`SPINEL_GC_STATS=1` on the page app: ~1,000 collections a second per
worker, 4% of the wall clock, with 0.4 MB live. A rendered template and
its layout went into two new Strings grown by doubling, ~130 KB of
garbage per page. The view now writes into a second scratch buffer of the
event loop and the layout into the one `render json:` uses
(`Request#rusp_view_scratch`, `Response#rusp_scratch_body`); the body
is copied into the output buffer before the next request, and
`Response#body` still gives anything that reads it first a String of its
own. `RUSP_WORKERS=8`, medians of three rounds:

| | page p1, 64 | page p1, 1,024 | page JSON p16, 1,024 | GC |
|---|--:|--:|--:|--:|
| before, instructions/req | 374,639 | 375,512 | 351,157 | ~1,000/s, 4.0% |
| after | **360,479** (-3.8%) | **359,880** (-4.2%) | **346,399** (-1.4%) | ~200/s, 1.4% |
| Rust | 461,136 | 488,056 | 426,785 | |

### CRUD show

Per request (m31 medians) Rusp uses about what Rust does: 20.7 µs of
CPU and 99,400 instructions against Rust's 20.2 µs and 90,600, and
served 106k req/s against Rust's 97k in that run. A one-loop profile
(16 connections, `sample`) puts most of the busy time in the kernel:
`sendto` 42%, `read` 22%, and `fcntl` 8.5% -- SQLite's WAL read locks
(`unixShmSystemLock` from `walTryBeginRead` and `pager_unlock`), two per
statement, and the show runs two statements (`Article.find`, then the
author for `include:`) where Rust's single JOIN runs one. Rusp's own
code is the remaining ~28%. Per request it allocates 25 objects: 6 on
the HTTP side (the read chunk, `Request`, the controller, `Response`,
`Params`, the route-parameter table) and 2-3 in routing, the rest in the
record layer (two record lists, the two records and their seven column
Strings, the `include:` option Hashes and Array).

### WebSocket echo: the +3% was noise

aced79f (`ws0`), the parking-era build (`ws3`) and this tree (`ws6`),
interleaved with Bun as first written, three rounds, instructions per
message (medians):

| | echo | fan-out 100 | fan-out 1,000 |
|---|--:|--:|--:|
| aced79f | 53,575 | 7,377 | 6,836 |
| parking era | 53,714 | 7,601 | 6,936 |
| this tree | 53,847 (+0.5%) | 7,366 | 6,922 |
| Bun | 52,642 | 7,402 | 6,718 |

Nothing on the WebSocket path changed between aced79f and this tree
(`readable` returns before the new backpressure line for WebSockets, and
streams only touch HTTP connections); the earlier +3% came from one
noisy round.

### Broadcasts after the response, without a setjmp per request

The Campfire merge made `EventLoop#process` hold broadcasts until the
response is sent: `$rusp_defer_broadcasts = RUSP_WEBSOCKETS; begin
@app.call; ensure ... false end`. In the generated C that `ensure` is a
`setjmp`, an exception-stack push and `sp_unwind_pause`/`restore` on every
request, in apps without WebSockets too (the flag was set to the
constant). The flag is now set and cleared around the call only when
`RUSP_WEBSOCKETS`, with no `ensure`: `App#call` never raises (errors
become responses), and anything that escapes reaches `serve_forever`'s
per-pass `rescue`, which clears it. Counter build of hello with WebSockets
compiled in, `/json` x16 on one connection, 8 alternating runs: 4.07
objects and 1.00 buffers per request before and after (the `ensure`
allocated nothing); instructions per request 14,260 -> 13,460 (medians;
the spread of a run is +-1,500, so this is within the counter's noise).

### `render json:` that continues on the next line

`rusp build` rewrites a one-line `render json: x` into
`rusp_render_json(x)`. It now leaves the line alone when the argument
goes on: the next line that is not blank or a comment starts with `.` or
`&.`, the expression ends in an operator, a backslash or a comma, or it
opens a heredoc. Before, `render json: [3, 1, 2]` followed by `.sort`
compiled and applied `.sort` to render's return value, and a trailing
`+` or `\` became a syntax error at build time. `examples/blog`'s
`JsonFormsController` has each form; `test/integration_test.rb` checks
the responses and that only the plain form is rewritten.

### Elastic at many connections and many workers

* `Elastic::HTTP_FULL` (`RUSP_WORKER_HTTP`, default 2,048): a worker holding
  that many HTTP connections stops accepting (it says so the moment an accept
  burst crosses it) and keeps what it holds; 50,000 connections opened while
  the server is idle no longer all land on worker 0 to be passed on later by
  the tens of thousands. `Elastic::MOVE_MAX`: at most 256 connections passed
  per tick. HTTP keep-alive at 50,000 (scale_run, load average ~50): master
  11,483 req/s, p99 9.4 s; with these 12,407 req/s, p99 10.0 s; both
  connected all 50,000 with no errors (master's own ENOBUFS and refused-
  registration handling already stopped the drops). At 100,000 the machine
  was at load average 170 and neither run completed (97,018 and 98,735
  connected).
* Evening out moves connections only past `share + max(share/4, 4)` (it was
  `share + share/8 + 1`). 24 workers, 64 connections, 3 rounds (load 51):

| CRUD show | req/s | p99 |
|---|--:|--:|
| before | 73.2k | 14.1-17.0 ms |
| before, `RUSP_ELASTIC_ACTIVE=24` | 54.2k | 12.2-27.8 ms |
| `RUSP_ELASTIC=0` (no hand-off) | 65.7k | 9.8-31.5 ms |
| after | **79.8k** | **10.6-11.6 ms** |
| after, `RUSP_ELASTIC_ACTIVE=24` | 76.3k | 11.5-13.1 ms |

  Page p1 in the same session moved 61 connections in 21 datagrams in a run
  (before and after alike), and its p99 was worst with no hand-off at all
  (`RUSP_ELASTIC=0`, 41-73 ms): the hand-off is not what makes the tail; the
  machine's preemption is (see above).

### The write timeout counts from write progress

A connection waiting to write was timed from `last_ms`, which every read
refreshed: a client that pipelines, never reads, and sends a byte every 20 s
kept up to 1 MB of queued output alive forever. `readable` no longer
refreshes it while `write_wait` is set; `flush` does when a blocked write
makes progress or completes. `test/integration_test.rb` SlowReaderTest cuts
such a client off at a 2 s write timeout (it fails without the fix).

### Campfire: elastic placement of WebSockets drops cable sockets

Campfire's cable phase (1,000 clients, 2 rounds each, load 88-124): with
elastic workers on, 52-597 clients per round got a read or protocol error
after confirming their subscriptions, with or without worker recycling; with
`RUSP_ELASTIC=0` every round passed (paced p50 12-14 ms, p99 16-25 ms).
Recycling was not the cause. `bench/campfire/apps/rusp.sh` sets
`RUSP_ELASTIC=0` until WebSocket placement (spreading sockets at upgrade
time) lands; Campfire results taken with it say so.

### GC settings (CRUD, 64 connections, 3 rounds, load ~45; RSS 3 s after the load)

| | show req/s | index req/s | RSS show / index |
|---|--:|--:|--:|
| default | 76.0k | 45.7k | 66 / 74 MB |
| `RUSP_ELASTIC=0` | 71.6k | 41.1k | 61 / 73 MB |
| `SPINEL_GC_FULL_INTERVAL=8` | 74.7k | 46.1k | 66 / 83 MB |
| `SPINEL_GC_THRESHOLD_KB=8192` | 79.8k | 51.1k | 124 / 206 MB |
| `SPINEL_GC_THRESHOLD_KB=65536` | 78.5k | 53.6k | 372 / 625 MB |

A raised floor buys 5-17% at roughly floor x workers of peak memory; peak
memory is a metric too, so the default stays (an adaptive, busy-only floor
is the memory work's). The full-collection interval showed no gain.

### Against Rust, end of this round (3 rounds, load average 44-58)

| cell | Rusp req/s | Rust req/s | Rusp p99 | Rust p99 | Rusp CPU/req | Rust CPU/req |
|---|--:|--:|--:|--:|--:|--:|
| page p1, 64 | **38.9k** | 32.0k | 38-45 ms | **10-12 ms** | **50.3 us** | 64.6 us |
| page p1, 1,024 | **37.2k** | 28.7k | 122-156 ms | 129-137 ms | **48.1 us** | 68.5 us |
| page JSON p16, 1,024 | **56.8k** | 42.5k | 1.7-1.8 s | **0.85-0.9 s** | **38.9 us** | 52.6 us |
| CRUD show, 64 | **78.1k** | 72.7k | 6.5-7.6 ms | **4.5-4.8 ms** | 22.5 us | **21.3 us** |
| CRUD show, 1,024 | **76.8k** | 70.7k | 108-122 ms | **84-86 ms** | **20.3 us** | 22.2 us |
| CRUD index, 64 | **47.8k** | 35.1k | 25-37 ms | **9.5-12 ms** | **38.7 us** | 51.7 us |
| CRUD index, 1,024 | **40.8k** | 32.2k | 121-177 ms | 136-149 ms | **37.0 us** | 54.2 us |

Rusp served more than Rust in 20 of 21 cell-rounds (CRUD show, 64, round 2:
76.4k against 77.0k). Where it loses is p99 at 64 connections and on
pipelined page JSON, which is preemption on a machine running other agents'
work (passes of tens of milliseconds with under a millisecond of CPU), and
memory (Rust 5-33 MB against 51-77 MB).

## Part 7: a starved loop, and what the tail is made of (2026-12-26)

The machine was at load average 300-470 from other agents' builds for the
whole round (8 cores), so no wall-clock final was possible under the
bench lock's quiet rule; everything below is either a counter that load
barely moves (instructions, syscalls and context switches per request,
CPU per pass) or an interleaved A/B in the same minutes. Counters come
from `proc_pid_rusage` (instructions, cycles, CPU) and `proc_pidinfo`
(`PROC_PIDTASKINFO`: Unix syscalls, context switches), summed over every
process of a server, divided by the requests the load generator counted.

### Per request, against the rivals

hello `/`, 64 keep-alive connections, `bench/loadgen`, 5 s after a 2 s
warm-up, two rounds (ranges):

| per request | Rusp, 8 active workers | Rusp, 1 active worker | Go fasthttp | Rust actix | C |
|---|--:|--:|--:|--:|--:|
| instructions | 50,100-51,100 | 24,500 | 50,400-51,100 | 54,500-55,200 | 37,100-37,500 |
| cycles | 32,000-32,700 | 15,100 | 26,500-29,100 | 33,500-36,900 | 20,700-21,500 |
| CPU µs (user) | 11.1-11.4 (2.0-2.2) | 5.2 (1.1) | 8.8-9.9 (1.8-2.1) | 11.6-13.0 (2.5-2.8) | 6.9-7.2 |
| Unix syscalls | 2.44-2.55 | 1.21 | 3.23-3.27 | 2.44-2.55 | 2.17-2.18 |
| context switches | 0.34-0.38 | 0.18 | 0.27-0.33 | 0.41-0.51 | 0.16 |

Rusp does no more work per request than Go fasthttp (instructions within
1%), fewer syscalls (one `read`, one `write` and a share of a `kevent`;
fasthttp's netpoller adds a would-block `read` per request) and fewer
instructions than Rust actix. What it pays more of is cycles in the
kernel per wake-up: eight single-threaded processes each woken for two or
three connections at a time switch more often (0.36 against 0.30 per
request) and between address spaces. The same server with one active
loop does half the work of every rival per request, C included: the
elastic controller's reason to exist. Where the hello cells were lost was
not the request path.

### The first cell after a start: a starved loop that never looked saturated

`RUSP_ELASTIC_LOG=1` on a freshly started hello server under that load:
all 64 connections stayed on worker 0 for 7 s in one run and for the whole
11 s (1 s warm-up and the 10 s cell) in another, at 7.7-11.3k req/s and a
p99 of 125-199 ms, while a server with every worker active served 25k.
The controller adds workers when every active loop has been saturated
(850 permille of the wall clock outside the wait for events) for three
ticks. A loop on a crowded machine is woken with work ready and then
waits for a core -- inside `kevent`, where that time counts as idle.
Sampled with `proc_pid_rusage` every 200 ms, worker 0 was runnable without
a core 900-1,000 permille of the time and ran 0-37%: starved, never
saturated. (The scoreboard's hello cell runs first on a fresh server; the
JSON cell after it, on a server that had scaled, was a win.)

Now every worker publishes on the board, next to its load and CPU, the
share of the wall clock it was runnable with no core (`ri_runnable_time`
from `proc_pid_rusage` on macOS, the run-queue wait in
`/proc/self/schedstat` on Linux, read once per 100 ms tick). Active loops
that have work and waited 300 permille or more for a core
(`Elastic::STARVED`) count as saturated; a single starved loop steps
straight to every worker (each process is one more share of the cores the
other processes are taking), as a loop of heavy requests already did; the
probe keeps the workers unless the rate fell (the existing rule for a
starved probe); and no worker is retired while the active ones are
starved (a loop waiting for a core inside its wait for events looks idle).
On a quiet machine nothing changes: a loop that gets its core is not
runnable without one, and a probe that does not raise the rate is undone
as before.

Fresh server, 10 s cells after a 1 s warm-up (the scoreboard's shape), 64
connections, interleaved, load 330-400:

| hello `/`, 64 clients | req/s (6 runs) | median | p99 median | 8 workers active after |
|---|---|--:|--:|---|
| before | 29.3-59.5k | 37.9k | 43.0 ms | 7 s / not in 11 s (2 logged runs) |
| after | 33.9-60.3k | 49.4k | 35.2 ms | ~1 s (3 of 3) |
| Go fasthttp, same rounds | 45.8-51.3k | 47.9k | 23.4 ms | |
| Rust actix, same rounds | 31.6-45.9k | 41.1k | 44.4 ms | |

### Where the p99 comes from: pass-time and GC histograms

A scratch build that timed every pass of the event loop (from `kevent`'s
return to the next wait; wall clock and the thread's CPU clock), with
`SPINEL_GC_STATS=1`, 64 connections, 2-3 s of boot and warm-up plus a
10 s load, load average 300-330. Passes by length (all workers):

| | passes | wall <64 µs | 64-256 µs | 0.26-1 ms | 1-4 ms | 4-16 ms | 16-64 ms | 64-512 ms |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| hello, 1 worker pinned (`RUSP_ELASTIC_ACTIVE=1`, what the old controller often left) | 23,750 | 20,065 | 2,287 | 1,076 | 216 | 41 | 33 | 32 |
| CPU of the same passes | | 20,232 | 2,295 | 1,100 | 123 | 0 | 0 | 0 |
| hello, default (8 active) | 283,493 | 265,340 | 16,402 | 871 | 239 | 210 | 307 | 124 |
| CPU of the same passes | | 269,526 | 13,770 | 190 | 7 | 0 | 0 | 0 |
| SQLite page `/rooms/1`, default | 57,096 | 12,252 | 29,021 | 14,121 | 644 | 264 | 396 | 398 |
| CPU of the same passes | | 12,716 | 30,370 | 13,918 | 87 | 5 | 0 | 0 |

No pass of hello needed more than 4 ms of CPU and only 7 of 283,493 more
than 1 ms; the passes that took 5 ms or more of wall clock (0.22% of
hello's, 1.8% of the page's) used 168 µs (hello) and 659 µs (page) of CPU
on average: the loop was preempted in the middle of them. GC: 0.12-0.22 ms
per collection on hello and 0.08-0.37 ms on the page (55-130 a second
per worker, 0.4-2.2% of the wall clock); a collection is never the long
pass. With one loop pinned the same load gave 13.0k req/s at a p99 of
145 ms, with eight 47.7k at 34 ms (the scratch build, same minutes).

### Which requests wait together

A second load generator (64 connections, closed loop, every request's
start and latency recorded) counts, for each request at or above the
p99, how many connections were inside a slow request at its midpoint. A
stall of one Rusp worker holds its 8 connections; a stall of the load
generator or of the whole machine holds all 64. Two to four runs each, load
300-470:

| | p50 | p99 | p99.9 | connections stalled together |
|---|--:|--:|--:|--:|
| hello, Rusp (default) | 0.13-0.14 ms | 28-37 ms | 158-187 ms | 50-51 |
| hello, Go fasthttp | 0.37-0.38 ms | 15-17 ms | 98-120 ms | 52-54 |
| hello, Rust actix (one run) | 0.13 ms | 28 ms | 172 ms | 51 |
| page `/rooms/1`, Rusp | 0.30-0.35 ms | 84-109 ms | 250-291 ms | 36-39 |
| page `/rooms/1`, Rust axum | 1.92-2.31 ms | 29-34 ms | 105-115 ms | 45-47 |

On hello the slow requests are machine-wide stalls for every server
alike (the load generator shares the cores): Rusp's p99 there is the
same as Rust actix's, which also pins each connection to one thread, and
Go fasthttp's lower p99 comes with a p50 three times higher. On the page
fewer connections stall together for Rusp (36-39 against 45-47): part of
its tail is one worker losing its core while 8 connections wait on it
-- 50 µs requests keep a worker on the core longer than hello's, so it
is preempted mid-pass more often (1.8% of passes against 0.22%). Tokio
under axum hands a stalled thread's ready tasks to the threads that run
(work stealing); Rust's page p50 is six times Rusp's, its p99 a third.
Per request the page costs Rusp 377,000 instructions and 46-49 µs of CPU
against Rust's 461,000 and 54-56 µs, at 17-23k req/s against 18-21k.

### What would remove the rest: connections another worker can take

Nothing in a pass is long; the tail on pages is a worker that has lost
its core holding the connections it owns. The fix is for a running
worker to serve a stalled worker's idle connections:

* every keep-alive connection that has answered a request is also held,
  as a duplicate descriptor passed over the elastic inbox (batched, 64
  per datagram), by the other active workers, registered in their
  pollers but disabled;
* a slot per connection in the shared board holds its owner and a busy
  bit: the owner sets it with one compare-and-swap before it reads and
  clears it after a complete response with nothing pending; a worker
  that sees another's heartbeat older than a few milliseconds enables
  that worker's duplicates (`EV_ENABLE` with `EV_DISPATCH`, one `kevent`
  call), takes each ready one whose slot is idle with a compare-and-swap,
  and serves it as its own; the old owner, back on its core, finds the
  slot taken before it reads and drops its descriptor;
* closing becomes `shutdown()` plus a closed mark in the slot (every
  holder closes its duplicate at its next tick), and elastic moves become
  owner changes instead of `SCM_RIGHTS` hand-offs.

Cost on the common path: two uncontended atomics per request; per
connection, one descriptor and one disabled registration in each active
worker (capped, e.g. below `Elastic::SPREAD_AT` connections per worker,
since thousands of connections keep every loop busy anyway). WebSockets,
parked requests and streams stay with their worker (busy). Not done in
this round: it changes the ownership rules every connection path relies
on (parking, streams, write batching, timeouts, elastic moves), and needs
its own round with the fault-injection tests.

## Part 8: connections another worker can serve (2026-12-26)

Load average 250-500 from other agents' builds the whole time (8 cores):
no quiet window, so every wall-clock number below is an interleaved A/B
in the same minutes (a fresh server per run; a closed-loop load
generator that records every request and counts a timeout or an EOF as
a failure), and per-request costs are counters (Part 7's method).

### The design, made smaller

Part 7 proposed duplicates of every keep-alive connection in the other
active workers, an owner/busy slot per connection on the board, and
ownership that moves. What was built keeps the first two and drops the
third:

* **Ownership never moves.** A worker that serves a held-up worker's
  request *borrows* the connection: it takes the slot (idle -> busy, one
  compare-and-swap), serves the request through its own duplicate, and
  hands it back (busy -> idle) as soon as nothing of it is left in that
  process; the owner's poller still watches it and the next request goes
  to the owner again. Timeouts, the sweep, write batching, parking and
  streams stay the owner's (or the borrower's while it holds the
  connection busy, exactly as for its own), and an elastic move stays an
  `SCM_RIGHTS` hand-off of a connection first unshared (its slot freed,
  the duplicates stale).
* **The duplicates are never waited on.** Each worker keeps them in a
  second poller that it only asks, without waiting, once it has seen a
  held-up worker; the main poller and the request path do not change.
* **All of it is C** (`lib/rusp/server/elastic.rb`): the slots and their
  compare-and-swap, the duplicate table (indexed by descriptor, bounded),
  the standby poller, the held-up test, the take, the reaping of
  duplicates whose connection closed or whose holder died. Ruby gets the
  (descriptor, slot, generation) triples to serve and serves them as it
  serves its own.
* **Only while short of cores.** A worker shares its connections only
  while it waits for a core (the runnable-without-a-core share the board
  already carries, 5% of its last tick or more), so on a quiet machine
  nothing of this runs and nothing changes. `RUSP_SHARED_CONNECTIONS=1`
  shares always, `=0` never.

The simpler alternatives in the brief do not do it on their own:
stealing only idle connections between requests is what this does (a
busy connection is never taken), and it needs the duplicates anyway,
because a worker that has lost its core cannot hand anything over; a
shared accept-and-hand-off at the request boundary would put an
`SCM_RIGHTS` round trip and two wake-ups on every request.

### How a held-up worker is seen

Every loop stores its clock on the board as it starts waiting for events
and as the wait returns (in `rusp_wait`, which reads that clock anyway),
and counts its socket reads and writes (`rusp_read`, `rusp_write`).
After a pass, at most every 250 µs, a loop reads the others' words:

* inside one pass with no read or write for 2 ms: held up (preempted, or
  in one long request). The first version timed the pass alone, and a
  loop busy serving other workers' requests looked held up in turn: 70%
  of the page's requests went to a worker other than their owner and the
  throughput fell. Counting reads and writes fixed it;
* inside its wait for 2 ms while the kernel kept it from a core, or for
  20 ms after a tick with work (a loop with work comes back from its wait
  every 5 ms when it shares connections, so one that has not is stopped
  or starved): maybe woken with requests ready and left waiting for a
  core. Its readable duplicates are taken only if they are still readable
  a millisecond later and its words did not move.

### What it costs, what it gives

hello, 64 connections, per request (summed over every process),
interleaved, load 440-500:

| | instructions | Unix syscalls | context switches | p50 | p99 | req/s |
|---|--:|--:|--:|--:|--:|--:|
| sharing off (= before) | 50,600-52,900 | 2.46-2.56 | 0.31-0.52 | 0.12-0.20 ms | 21-71 ms | 18-69k |
| sharing on | 50,500-53,300 | 2.28-2.37 | 0.23-0.42 | 0.32-0.48 ms | 14-61 ms | 19-63k |
| Go fasthttp | 52,600-53,700 | 3.30-3.34 | 0.41-0.49 | 0.60-0.71 ms | 39-40 ms | 22-25k |
| Rust actix (one round) | 55,900 | 2.48 | 0.53 | 0.25 ms | 59 ms | 22.5k |

The owner pays two atomic operations per request (take and release); a
connection is shared once, after it has been open for half a second (one
datagram per peer for up to 64); a steal costs the stealer one
non-blocking `kevent` on its standby poller per look. Under this load
the workers that run serve a quarter to a half of all requests, and
wake less: the syscalls and context switches per request fall.

The room page (`/rooms/1`, SQLite), 64 connections, p99 in ms per round
(each round: the servers back to back, each started fresh), load
250-480; these rounds ran the same algorithm with the duplicate table
still in Ruby (rows 4-5: "before" is the same binary with sharing off):

| round | before | sharing | Rust axum |
|---|--:|--:|--:|
| 1 | 95 | 53 | 45 |
| 2 | 139 | 50 | 44 |
| 3 | 90 | 35 | 24 |
| 4 | 134 | 51 | 50 |
| 5 | 97 | 41 | 55 |
| 6 | 101 | 56 | 63 |
| 7 | 101 | 61 | 62 |
| 8 | 129 | 87 | 58 |
| 9 | 142 | 71 | 55 |
| 10 | 127 | 58 | 72 |

req/s in the same rounds: before 13-21k, sharing 8.5-21k, axum 9.5-19.7k
(the medians 18-19k, 13.9-17.4k, 10.3-13.6k).

The C build, three more rounds an hour later, at load average 700-710
(every server down to 2-4k req/s): before 216 / 262 / 229 ms, sharing
235 / 242 / 228 ms, axum 107 / 130 / 177 ms. At that load sharing no
longer helps and axum's p99 is half of Rusp's: with ~90 runnable
threads per core, the workers that would serve a held-up one's
requests are themselves off a core most of the time.

The p99 halves; against axum it is level, ahead in some rounds and
behind in others. The price is p50: requests that waited for their own
worker's next turn now wait the 2-3 ms it takes another to see it held
up and serve them (page 0.3 -> 1.4-1.7 ms, still under axum's 2.1-2.8;
hello 0.12 -> 0.3-0.5 ms). On a quiet machine sharing is off and nothing
of this applies.

### Isolating it

A build that registers the duplicates but never asks the standby poller,
and one that does not register them, behave like sharing off (hello p99
50-78 ms against 63-113 off, in the same minutes); spinning 20-50 µs on
the loop's own poller before blocking, or a 30 µs sleep, does not
reproduce the gain either. (One "no steals" variant measured on the way
was in fact stealing -- its own log counted the borrowed requests; its
knob had been lost from that build's source, not ignored by the
compiler, which compiles `(ENV["X"] || "n").to_i` to a `getenv` at boot.)

### Fault injection

`test/shared_connections_feature_test.rb` (examples/ops, which gained a
streamed endpoint, `/ops/ticks`), with sharing forced on:

* a worker stopped (`SIGSTOP`) between requests: each request on its
  connections is answered by another worker within a second; once it runs
  again every connection answers each request exactly once;
* stopped mid-stream: the stream waits for it and ends whole, in order,
  from the worker that started it, while its other connections are served
  elsewhere;
* stopped with a write parked on the SQLite lock: its other connections
  are served elsewhere; the write is done exactly once (the jobs table's
  sequence moves by one) when it runs again;
* killed (`SIGKILL`) in the middle of a request (its other connections
  served elsewhere meanwhile): that connection and the worker's other
  connections close, as when the dead worker held them alone; the others
  go on; its successor starts empty and the survivors hand it some of
  their shared connections (unshared, then `SCM_RIGHTS`), each of which
  answers every request exactly once;
* after every test, once the clients close, each worker holds no TCP
  socket but the listener.

### A descriptor in flight is not safe on macOS

Counting EOFs showed connections lost while workers passed them to each
other at startup, before any of this: 5 of 12 fresh hello servers lost
5-56 of 64 connections when another process on the machine closed Unix
sockets with descriptors in flight. A 60-line C program shows the
kernel behaviour alone: TCP sockets passed over a Unix datagram socket
and closed by the sender right after `sendmsg` arrived dead (667 of
8,400) while another process closed Unix sockets carrying descriptors,
and never otherwise. The fix (holding a passed descriptor until the
receiver has drained its inbox) came from the WebSocket work on this
branch's base; with it, 0 of 12. A shared connection's owner keeps its
own descriptor, so duplicates never depend on the in-flight copy.

### PostgreSQL

Not measurable in this round: the local PostgreSQL's backends were
starved of a core like everything else, a single `select 1` taking
18-75 ms; Rusp, Go and Rust all fell to 40-85 req/s with requests timing
out at 5 s. The page database is loaded (`bench/page/load_server.rb`)
for a quieter hour.

## Part 9: the tail of shared connections (2026-12-26, evening)

Load average 160-620 from other agents' builds (8 cores), never below 10:
no quiet-machine measurement was possible, and every number below is an
A/B taken in the same minutes, either sequential (`ab.rb`: each server
started fresh, one after the other, a round at a time) or concurrent (each
server started fresh on its own port and loaded at the same time by its
own load generator, so every server meets the same contention; a run
with several Rusp servers compares them with each other, not with a
rival). The load generator records every request and counts an EOF or a
timeout as a failure. 64 keep-alive connections, 3 s of warm-up, 10 s
measured.

### What the board says under load

`RUSP_ELASTIC_LOG=1` on hello at load ~230, with the per-worker numbers
the leader logs once a second:

* **Who serves whose requests:** each of the 8 workers served 12,000-15,000
  requests on other workers' connections in one 10 s run (about half of
  all requests went to a worker that does not own the connection), spread
  evenly: no worker is the designated thief.
* **Starved together:** every active worker was runnable with no core for
  800-1,000 permille of each 100 ms tick, and on nearly every sampled
  tick all 8 at once. A worker does not lose its core while the others
  run; they all wait, and the one that runs next serves for the rest.

### What did not help

| change (hello unless said) | how measured | result |
|---|---|---|
| 8 connections taken per look instead of 32 | sequential, 5-6 rounds; concurrent, 8 | no consistent difference (p99 27 vs 32 ms in one run, 65 vs 65 in the next) |
| 1 ms or 0.5 ms held-up thresholds instead of 2 ms | concurrent, 8 rounds, twice | no consistent difference |
| the longest wait with shared connections at 1 or 2 ms instead of 5 ms (page) | sequential, 6 and 8 rounds | no consistent difference |
| taking every readable duplicate at once (thresholds 0, no second look) (page) | sequential, 6 and 8 rounds | better in one run, worse in the next |
| **fewer active workers while all are starved** (4 of 8, `RUSP_ELASTIC_ACTIVE=4`) | sequential, 5 rounds | worse: p99 43 vs 32 ms, 24k vs 33k req/s |

The last is the idea of running fewer, busier loops when every loop
waits for a core, as a runtime that parks idle threads does. It loses
because the threads such a runtime parks are idle ones; with work for
all of them it keeps them all runnable, and each runnable process is one
more share of the cores the machine's other processes are taking.

### What did: take a connection only when serving it

A worker that saw a held-up peer took up to 32 of its readable
connections at once (each slot idle -> busy) and then served them one by
one. When it lost its own core in the middle of that list -- the usual
case when every worker is starved -- the connections it had taken and not
yet served were busy in its name: no other worker could take them, and
their owner could not serve them either, until the thief ran again. A
look now only offers the readable connections of held-up owners
(`rusp_sh_look`), and each is taken just before it is served
(`rusp_sh_borrow`); one the worker has not reached when it is preempted
stays idle for its owner or another worker.

A second change skips the second look for an owner that is starved
(runnable with no core for `Elastic::STARVED`, 300 permille, of its last
tick). The second look, a millisecond after the first, makes sure an owner
that is merely about to read is not robbed; for a starved owner it only
made the looking worker wait for a core once more before it could serve.

hello, four Rusp servers loaded at the same time (8 rounds, load
207-258), p99 in ms:

| | median | rounds better than before |
|---|--:|--:|
| before | 135.7 | |
| taken when served | 111.1 | 8 of 8 |
| second look skipped for a starved owner | 135.2 | 4 of 8 |
| both | 106.1 | 6 of 8 |

The room page (`/rooms/1`, SQLite), sequential, three runs:

| run | load | | p50 | p99 | req/s |
|---|---|---|--:|--:|--:|
| 1 (6 rounds) | 162-245 | sharing off | 0.56 ms | 186.5 ms | 7,209 |
| | | before | 1.74 ms | 190.6 ms | 7,104 |
| | | after | 2.62 ms | 116.4 ms | 8,125 |
| | | Rust axum | 3.96 ms | 104.4 ms | 7,448 |
| 2 (6 rounds) | 255-315 | before | 1.92 ms | 137.4 ms | 8,046 |
| | | after | 2.62 ms | 90.7 ms | 8,942 |
| | | Rust axum | 5.11 ms | 77.4 ms | 7,847 |
| 3 (8 rounds) | 247-325 | after | 2.80 ms | 85.9 ms | 8,137 |
| | | Rust axum | 5.62 ms | 79.6 ms | 6,052 |

The page's p99 falls by a third against the eager take (in every round
of the two runs that had it), the rate rises by 10-14%, and against axum Rusp is 8-17%
behind on p99 (ahead in 1-2 rounds of each run) with half its p50 and
9-34% more requests a second. On this tree (the WebSocket engine and
the request path in C, merged since Part 8) the eager take was no better
than no sharing at all on the page; Part 8's gain came back only with the
take moved.

hello against the rivals:

| | load | p50 | p99 | req/s |
|---|---|--:|--:|--:|
| sequential, 6 rounds: Rusp | 171-220 | 0.75 ms | 44.8 ms | 20,556 |
| sharing off | | 0.25 ms | 71.0 ms | 20,887 |
| Go fasthttp | | 0.82 ms | 45.1 ms | 21,084 |
| Rust actix | | 0.17 ms | 60.6 ms | 32,074 |
| concurrent with fasthttp, 8 rounds: Rusp | 282-311 | 0.74 ms | 59.8 ms | 18,706 |
| Go fasthttp | | 0.74 ms | 58.8 ms | 17,602 |

Level with fasthttp on p99, rate and p50 (it led Rusp by 25-36% on p99
before these changes in runs of the same kind), ahead of actix on p99,
behind it on p50 and rate.

### A connection closed under a live holder

The load generator counted an EOF in about one run in fifteen with
sharing on (never more than two connections, never in the first
seconds): a request sent, the connection closed with no answer. A build
that logged every close on a shared path showed, in exactly the runs
with an EOF, a worker shutting down a connection because its holder
looked dead while all eight were alive. The slot's word (generation,
owner, holder, state) is taken with one compare-and-swap; the holder's
pid was stored beside it after the swap. A worker reaping the slots of
dead workers ten times a second that read the word in between saw the
new holder with the previous holder's pid, took the live holder for a
dead one, took the slot and shut the connection down. A holder now counts
as dead by its live bit alone (cleared by the supervisor when the
process exits); a successor, at its start, hands the slots it finds held
in its name to the others to shut down.

### api_cable with sharing

`test/api_cable_test.rb` (WebSockets across four workers, 6,000 upgrades
at once, rate limits) failed 2-3 of its 20 tests at load 650-830 in Part
8, with sharing on and off alike. On this tree, at load 128-143, it passes
20 of 20 with sharing at its default, forced on and off. Its HTTP requests
open a connection each and its WebSockets are never shared (an upgrade on
a shared connection frees the connection's slot first), so sharing does not
touch it; the failures at load 650+ (messages not arriving within the
test's 3 s) were most likely the load. That load did not come back while
these runs were made, so they were not repeated at it.

### What the slowest 1% of the page is made of

A scratch build logged every event-loop pass of 2 ms or more (wall time,
the thread's own CPU time, the collections and full collections inside
it and their time, the events it handled, whether the 100 ms tick ran in
it); the load generator dumped every request at or above its p99 with
its wall-clock start, and each slow request was matched with the long
passes it overlapped. One 10 s run of the room page at load 265 (2,514
slow requests, 3,160 long passes over eight workers):

| the long pass a slow request overlapped | share of the slow requests |
|---|--:|
| preempted (wall time 2 ms or more above its CPU time) | 55% |
| more than 2 ms of CPU for about eight requests | 39% |
| more than 1 ms of collection | 6% |
| the tick | 0% |
| none | 0% |

* **Collections** are not the tail: about 19 per thousand requests per
  worker, half of them full (the heap is tiny: 0.3 MB live, a collection
  at 0.6 MB), 0.15-0.4 ms each. The few with 60-115 ms of wall time spent
  under 1 ms on the CPU: the worker lost its core in the middle of one.
  What a collection leaves is larger than the collection: logging each
  pass's own instructions and CPU, the first pass after a collection
  costs its requests three times the CPU of other passes (median 150
  against 50 µs a request, 1.3M against 0.36M instructions), the second
  1.4 times, on whichever core; with ~65 collections a second per worker,
  about one pass in ten. A busy-only floor of 16 MB (`RUSP_GC_BUSY_KB=16384`)
  makes them rarer: in two rounds at load 140-180 it gave p99 21.9 / 20.5
  against 34.0 / 23.4 ms and 5-20% more requests, but in three rounds at
  load 39-70 it was worse (p99 16.4 / 20.6 / 27.3 against 11.7 / 14.1 /
  26.4 ms, 10-20% fewer requests): the work a collection leaves grows
  with the garbage it collects. Not changed.
  Part of the frequency was a bug (fixed since, in native.rb's
  `rusp_gc_due`): the idle collection's "half due" test read the whole
  heap, survivors included, against a threshold of survivors plus room,
  so a worker was half due right after every collection and collected at
  each idle moment. With the fix the page's workers ran 23 collections
  per thousand requests instead of 29 (half of them still full: the
  runtime's own trigger is twice the 0.3 MB that survives), 3-6% fewer
  cycles per request, and in three rounds at load 57-83 a p99 of 35 / 58
  / 64 ms against 138 / 68 / 137 before (Rust axum 62 / 69 / 54).
* **CPU per request is two-humped.** Over every pass, a request costs 25-50
  µs of CPU (median 52) and a second hump runs from 75 to 450 µs (p90 218,
  p99 572). The M2 has four performance and four efficiency cores, and a
  request on an efficiency core takes two to four times as long.
* **The share on efficiency cores sets the tail of every server.**
  `proc_pid_rusage` counts the instructions retired on performance cores;
  the rest ran on efficiency cores. In four runs one after another (load
  ~230), the same two servers:

  | | share on efficiency cores | p99 | req/s |
  |---|--:|--:|--:|
  | Rusp | 18% | 26 ms | 25,241 |
  | Rust axum | 26% | 130 ms | 9,280 |
  | Rusp | 30% | 106 ms | 11,003 |
  | Rust axum | 15% | 15.7 ms | 24,308 |

  The share moves from run to run with the machine's other work and moves
  the p99 by several times, for both. A single sequential comparison (Rusp
  24.6 against axum's 16.1 ms in one run at load 42-60) cannot tell a
  server from its luck: the same load generator against the two back to
  back at load ~140 gave Rusp 24.7 / 19.0 ms and axum 25.3 / 22.2 ms.
  `bench/run.rb` now reports the share beside every p99
  (docs/benchmarks.md).

What a work-stealing runtime does with a thread on a slow core is take its
queue away from it; a Rusp worker on a slow core still owns its
connections, and on a quiet machine sharing is off, so nobody helps.
`RUSP_SHARED_CONNECTIONS=eager` (off by default) shares always and counts
a worker that has been inside one pass for 1 ms as held up even while it
reads and writes, so the others take its ready connections; a loop with
duplicates and work this second waits at most 1 ms for events, to look as
often. Three rounds at load 39-70 (the lowest of the session), each server
fresh, in turn, with its share of instructions on efficiency cores:

| round | Rusp | Rusp, eager | Rust axum |
|---|---|---|---|
| 1 | 11.7 ms, 40.2k/s, 20% | 12.9 ms, 39.3k/s, 20% | 10.2 ms, 32.5k/s, 18% |
| 2 | 14.1 ms, 36.3k/s, 22% | 12.3 ms, 38.9k/s, 21% | 12.2 ms, 26.7k/s, 12% |
| 3 | 26.4 ms, 27.8k/s, 19% | 24.4 ms, 30.1k/s, 19% | 11.1 ms, 28.0k/s, 12% |

(p99, req/s, share on efficiency cores.) Rusp serves up to 36% more
requests (level in round 3) at a 26-37% lower p50 (1.02-1.19 ms against 1.39-1.65) and is 15-140%
behind on p99; `eager` is within the noise of the default. Rusp's
eight processes ran 19-22% of their instructions on efficiency cores in
every round, axum 12-18%.

Fewer workers do not put fewer instructions on efficiency cores. Three
rounds at load 42-107, interleaved (p99, req/s, share on efficiency cores):

| round | 8 workers (default) | 6 | 4 (the M2's performance cores) | Rust axum |
|---|---|---|---|---|
| 1 | 10.6 ms, 37.6k, 18% | 13.7 ms, 34.7k, 18% | 18.1 ms, 28.9k, 20% | 7.9 ms, 36.8k, 17% |
| 2 | 9.1 ms, 41.2k, 20% | 15.4 ms, 34.6k, 20% | 23.9 ms, 24.9k, 20% | 8.6 ms, 35.0k, 17% |
| 3 | 10.8 ms, 38.4k, 18% | 16.9 ms, 32.7k, 19% | 39.3 ms, 18.7k, 17% | 11.2 ms, 27.9k, 12% |

Each worker removed raises the p99 and lowers the rate; the share stays
17-20%. One worker per core stays the default (no performance-core
count from `hw.perflevel0.physicalcpu`).
often. It becomes the default only if a quiet-machine A/B against today's
behaviour and axum, with the efficiency-core share beside each p99, shows
a lower p99 at no cost to p50 or req/s.

### Under heavier load, and against C

Load average 395-679, sequential, the hand-written C servers included
(`bench/c-kqueue`: one kqueue loop per core; `bench/page-c`: the same
with SQLite; neither moves a connection between loops):

| | load | p50 | p99 | req/s |
|---|---|--:|--:|--:|
| hello (6 rounds): Rusp | 395-622 | 1.54 ms | 63.3 ms | 12,850 |
| Go fasthttp | | 1.64 ms | 55.7 ms | 12,442 |
| Rust actix | | 0.46 ms | 79.6 ms | 14,164 |
| C | | 2.84 ms | 151.9 ms | 5,521 |
| page (5-6 rounds): Rusp | ~470 | 3.3 ms | 99 ms | 6,225 |
| Rust axum | | 7.0 ms | 89 ms | 5,368 |
| C | | 2.2 ms | 151 ms | 5,062 |
| page (6 rounds): Rusp | 412-510 | 3.82 ms | 138.5 ms | 5,273 |
| Rusp, 16 workers (`RUSP_WORKERS=16`) | | 1.51 ms | 94.2 ms | 10,867 |
| Rust axum | | 6.08 ms | 93.5 ms | 5,507 |
| page (5 rounds): Rusp | 597-679 | 5.43 ms | 139.3 ms | 4,707 |
| sharing off | | 0.89 ms | 196.2 ms | 4,320 |
| Rust axum | | 9.07 ms | 115.2 ms | 4,020 |
| C | | 3.81 ms | 163.2 ms | 3,881 |

Under this load the C servers have the longest tail of all: a loop that
owns its connections and loses its core holds all of them, which is what
Rusp did before Part 8. Rusp's p99 is a third to a half of C's, and its
rate is higher. Against the rivals that hand ready work to whichever
thread runs, Rusp trails on p99 by 10-20% (fasthttp on hello, axum on the
page) with the higher rate and the lower p50; at load 600-680, where Part
8 measured axum's page p99 at half of Rusp's, it is now 21% behind.

Sixteen workers on eight cores tie axum's p99 at twice its rate and a
quarter of its p50: each process is one more share of cores the machine's
other processes are taking. That is a bigger slice of a shared machine,
not a faster server -- on a machine of its own, or in a container whose
CPU quota is counted per group, the extra workers buy nothing -- so the
default pool stays one worker per core, and the elastic controller never
grows past it: a lead that only comes from a bigger share of a shared
machine is not one.

### PostgreSQL: the database was the starved one

Part 8 could not measure the PostgreSQL page: every server fell to 40-85
req/s with requests timing out. The reason is the database's priority,
not the machine's load alone: the local PostgreSQL, started by launchd,
runs its postmaster and every backend at scheduler priority 20 where
every other process (the servers, the load generator, other agents'
compilers) runs at 31 (`ps -o pri`). At load 300 its backends got almost
no core: the page fell to 85-147 req/s for every server again in this
round. A second cluster on the same machine, started from a shell
(priority 31, `fsync=off`, the campfire database copied over with
`pg_dump`), gives a database that gets its share like everything else.

Room page on PostgreSQL (two queries, 40 rows), 64 connections, 24
database connections per server (Rusp: 3 single-connection workers per
core; Go and Rust: `PAGE_POOL=24`), sequential:

| run | load | | p50 | p99 | req/s |
|---|---|---|--:|--:|--:|
| 1 (5 rounds) | 203-263 | Rusp | 1.08 ms | 282.4 ms | 4,010 |
| | | sharing off | 0.85 ms | 275.7 ms | 4,045 |
| | | Go (pgx) | 12.70 ms | 231.0 ms | 1,670 |
| | | Rust (sqlx) | 16.56 ms | 222.5 ms | 1,738 |
| 2 (4 rounds) | 234-279 | Rusp | 1.06 ms | 329.6 ms | 4,460 |
| | | 24 workers pinned active | 0.97 ms | 281.1 ms | 5,514 |
| | | Go (pgx) | 22.75 ms | 237.6 ms | 1,513 |

Rusp serves 2.3-2.9 times the requests of Go and Rust at a twelfth of
their p50 or less, and is 20-40% behind them on p99. Shared connections do not
change it: a parked request (waiting for its query) holds its connection
in its worker, and its stack cannot move to another process; a request
whose answer has arrived waits for its own worker's next turn, where Go
and Rust resume it on whichever thread runs.

The elastic controller stopped at 13 active workers of 24 in these runs.
Its first step under load goes to every worker, but the on-demand workers
it forks for that step were still booting under load (13 had joined), and
the step stopped at the live ones; the active workers -- waiting on the
database, not saturated -- never asked for another. With every worker
active (pinned, run 2) the p99 fell by 15% and the rate rose by 24% in
every round. The controller now remembers a step cut short and finishes
it once the forked workers have booted, as a probe of its own.

With that fix built, at load 38-104 (sequential, the same cluster): the
step from 17 to 24 workers is finished and then undone by its probe at
this load (the rate did not rise), and pinning 24 no longer changes the
p99. What does is parking itself. With `RUSP_DB_PARK=0` (a query blocks
its worker, which other workers then see held up and serve around,
Part 8) the p99 falls by 30-70% in every round:

| run | load | | p50 | p99 | p99.9 | req/s |
|---|---|---|--:|--:|--:|--:|
| 1 (3 rounds) | 68-104 | Rusp, parking (default) | 0.58 ms | 111.3 ms | 383.6 ms | 16,417 |
| | | Rusp, `RUSP_DB_PARK=0` | 1.86 ms | 33.5 ms | 233.9 ms | 18,219 |
| | | Go (pgx) | 6.54 ms | 65.5 ms | 94.7 ms | 5,749 |
| 2 (4 rounds) | 50-64 | Rusp, parking (default) | 0.61 ms | 116.2 ms | 386.4 ms | 14,603 |
| | | Rusp, `RUSP_DB_PARK=0` | 2.12 ms | 68.3 ms | 243.2 ms | 12,301 |
| | | Go (pgx) | 5.06 ms | 86.8 ms | 148.9 ms | 6,449 |
| | | Rust (sqlx) | 8.84 ms | 77.3 ms | 148.8 ms | 5,296 |

Without parking Rusp leads Go and Rust on p99 at twice their rate and a
quarter of their p50 or less, and trails them on p99.9. With parking the
slow 1% is Rusp's alone: neither the load generator (the same with its
collector off), nor the number of backends (48 single-connection workers
did worse than 24), nor the rate (8 workers at Go's rate kept a p99 of
165 ms) explains it; a parked request cannot be served by another worker,
and its worker, waiting on the database, does not look held up. The
default is left as it is while parking moves to C coroutines; the next
measurement is that branch, with and without pipelined queries per
backend, against `RUSP_DB_PARK=0`.

A trace of the parked requests (the coroutine work's) found the other
half: at accept time one worker took all 64 connections and held up to 64
requests parked behind its single backend (median 43) while the other
backends idled, and a parking worker never looks held up, so nobody took
its ready connections. Each worker now publishes how many requests it
has parked (`parked` on the board); one with two or more parked, and two
more than the looking worker, counts as held up without the second look,
and a worker with two or more parked shares its connections whatever the
machine's load. The others then serve its ready requests on their own
backends. In the elastic log the connections spread (worker 0 from 58 to
7 within five seconds) and about 9% of requests went to another worker.
Four rounds at load 36-87, each server fresh, in turn:

| | p50 | p99 | p99.9 | req/s |
|---|--:|--:|--:|--:|
| Rusp, parking (with the parked count) | 0.56 ms | 79.2 ms | 312.8 ms | 20,713 |
| Rusp, parking, nothing shared (as before) | 0.52 ms | 92.4 ms | 328.4 ms | 20,834 |
| Rusp, `RUSP_DB_PARK=0` | 1.78 ms | 18.8 ms | 201.7 ms | 20,807 |
| Go (pgx) | 3.56 ms | 26.9 ms | 59.2 ms | 12,456 |

The parked count takes 15% off parking's p99; blocking queries take 76%,
and lead Go on p99 by 30% (in every round: 18.6-18.8 against 25.2-28.2 ms)
at 1.7 times its rate and half its p50, behind it on p99.9.

Blocking is now the default for server databases (`RUSP_DB_PARK=1` parks).
The same page built from that tree, three rounds at load 22-35 (the
quietest of the session):

| | p50 | p99 | p99.9 | req/s |
|---|--:|--:|--:|--:|
| Rusp (default: queries block) | 1.81 ms | 17.7 ms | 187.6 ms | 21,078 |
| Rusp, `RUSP_DB_PARK=1` | 0.60 ms | 71.5 ms | 269.7 ms | 21,114 |
| Go (pgx) | 3.62 ms | 21.9 ms | 60.2 ms | 13,021 |
| Rust (sqlx) | 5.35 ms | 17.7 ms | 47.6 ms | 10,498 |

Ahead of Go and level with Rust on p99, at 1.6-2.0 times their rate and a
half to a third of their p50; behind both on p99.9.

**The slowest 0.1%.** A scratch build logged every pass with the time its
worker spent blocked on its database connection, and every connection's
owner (and every borrow) by client port; the load generator dumped every
request at or above its p99.9 with its port. Matched to its owner's passes
(load ~20, 203 requests at 180 ms or more): 85% spent most of their time
waiting on the database (89% of their time in all), 14% in a pass the
worker was preempted in, GC under 1%. The waits are not one backend: 725
passes waited 100 ms or more, and in a single 200 ms window up to 21 of
the 24 workers waited 50 ms or more at once -- the machine's 8 cores held
24 backends and 24 workers. With fewer active workers, the backends
compete less (load 22-60, 2-3 rounds):

| | p50 | p99 | p99.9 | req/s |
|---|--:|--:|--:|--:|
| 24 workers (3 a core, all active) | 1.82 ms | 25.7 ms | 255.8 ms (253-258) | 18,498 |
| 16 workers (2 a core) | 2.63 ms | 23.2 ms | 161.9 ms | 16,841 |
| 8 workers (1 a core) | 2.89 ms | 22.8 ms | 101.6 ms (84-132) | 15,684 |
| 24 workers, 8 active (`RUSP_ELASTIC_ACTIVE=8`) | 3.02 ms | 26.9 ms | 106.3 ms (97-127) | 14,162 |
| Go (pgx, 24 connections) | 3.93 ms | 25.3 ms | 44.1 ms | 11,955 |
| Rust (sqlx, 24 connections) | 5.66 ms | 23.8 ms | 90.6 ms | 9,517 |

Eight workers cut p99.9 by 2.5 times for 15% of the rate and 60% more
p50, and leave it twice Go's. Nothing is changed yet: with a database on
another machine the extra workers are what overlaps the network's round
trips, so the count wants the controller (stop adding database workers
once the rate stops rising), not a fixed default.

**Now the default.** A database on this machine (a Unix socket, localhost,
a loopback address, or a name that resolves to one of its interfaces;
`RUSP_DB_LOCAL` overrides the guess) gets one worker per core. A remote
one gets up to `RUSP_DB_WORKERS_PER_CORE` (3) per core, which the elastic
controller starts at one per core and grows a core's worth at a time,
keeping a step only if the rate rose by 10% and the p99 of the loops'
passes did not get worse (a pass-time histogram per worker on the board,
counted in `rusp_wait`, only for such an app). An explicit
`RUSP_DB_WORKERS_PER_CORE` or `RUSP_WORKERS` is taken as it is. The boot
log says which: `database on this machine: 8 workers`, `remote database:
elastic 8-24 workers`. Two more changes came with it: workers that wait
on a server database in place share their connections whatever the
machine's load (a worker inside a query has the others serve its ready
ones), and they even out their connections from one over an equal share
(it took four, so 64 connections stayed 8 to a worker after a step to 16).

Local cluster, three rounds at load 25-32:

| | p50 | p99 | p99.9 | req/s |
|---|--:|--:|--:|--:|
| Rusp, default (8 workers) | 2.60 ms | 17.8 ms | 58.2 ms (48-62) | 17,819 |
| Rusp, `RUSP_DB_WORKERS_PER_CORE=3` (24, the old default) | 1.87 ms | 19.8 ms | 177.6 ms | 20,296 |
| Go (pgx, 24 connections) | 3.56 ms | 20.7 ms | 41.6 ms | 14,081 |
| Rust (sqlx, 24 connections) | 5.52 ms | 16.6 ms | 37.1 ms | 10,058 |

The p99.9 falls to a third for 12% of the rate; Rusp leads Go on p50, p99
and rate and Rust on p50 and rate, is within 7% of Rust's p99, and is
behind both on p99.9 (58 against 42 and 37 ms).

A remote database, simulated by a proxy on loopback that delays every
chunk by 1 ms each way (`select 1` 4.4 ms through it), `RUSP_DB_LOCAL=0`:
the controller went 8 -> 16 (rate 822 -> 1,540/s, pass p99 better: kept)
-> 24 (1,717 -> 2,400/s: kept). Two rounds with 8 s of warm-up: elastic
2,171 req/s, p99 137 ms; fixed at 8 workers 938 and 203 ms; fixed at 24
2,920 and 102 ms; Go 3,419 and 87 ms (its goroutines overlap 64 requests
on 24 connections; Rusp's ceiling is 24 requests in flight).

That ceiling is what parking removes: a parked request lets its worker
read the next, and one connection pipelines the queries of many. Through
the same proxy, two rounds after 15 s of warm-up (p50, p99, p99.9, req/s):

| | p50 | p99 | p99.9 | req/s |
|---|--:|--:|--:|--:|
| Rusp, parking, 8 workers | 5.30-5.38 ms | 20.2-20.9 ms | 29.2-39.1 ms | 10,642-10,756 |
| Rusp, parking, elastic | 5.31-5.38 ms | 21.3-22.2 ms | 33.2-35.9 ms | 10,543-10,782 |
| Rusp, blocking, elastic | 22.4-24.1 ms | 57.4-63.6 ms | 63.1-96.6 ms | 2,258-2,326 |
| Rusp, blocking, 24 workers | 18.2-19.7 ms | 54.2-64.8 ms | 93.0-104.5 ms | 3,011-3,469 |
| Go (pgx, 24 connections) | 16.7-17.1 ms | 52.7-72.0 ms | 112.1-112.4 ms | 3,126-3,378 |

Parking serves 3.2-3.4 times Go's requests at a third of its p50 and p99
and a quarter to a third of its p99.9. So the mode follows the database
too: on this machine queries block (one worker per core); on another
they park and pipeline (elastic from one worker per core). `RUSP_DB_PARK`
decides instead when set, and the boot log says which mode
(`... workers, queries block` / `... queries parked and pipelined`).

With both defaults built (two rounds each, load 25-47; remote through the
proxy after 15 s of warm-up, `RUSP_DB_LOCAL=0` since the proxy is on
loopback):

| | p50 | p99 | p99.9 | req/s |
|---|--:|--:|--:|--:|
| remote: Rusp (parks, elastic) | 6.13 ms | 19.0 ms | 56.2 ms | 9,615 |
| remote: Go (pgx) | 16.42 ms | 62.7 ms | 109.6 ms | 3,852 |
| remote: Rust (sqlx) | 53.96 ms | 166.5 ms | 253.4 ms | 1,110 |
| local: Rusp (blocks, 8 workers) | 2.91 ms | 23.8 ms | 80.6 ms | 19,064 |
| local: Go (pgx) | 4.02 ms | 33.4 ms | 74.3 ms | 11,641 |
| local: Rust (sqlx) | 6.27 ms | 32.2 ms | 107.8 ms | 9,371 |

## Part 10: a long request, PostgreSQL with the collection fix, the production mix (2026-12-27)

All with the idle-collection fix (Part 9) and the database defaults
(queries block on a database on this machine, one worker per core).
Interleaved rounds, one server at a time, load average and the share of
the server's instructions retired on efficiency cores with each number.
The machine was never quiet: load 60-470.

### A long request holds up its loop's other connections

`bench/sup_run.rb`'s "cpu hog 1%": 64 keep-alive connections, 1% of the
requests spin 50 ms of wall time in the handler, the p99 of the rest. A
loop inside such a request answers none of its other connections, and
on a machine with cores to spare nothing was shared (Part 8: only while
a worker waits for a core). Now a pass of 10 ms or more has its worker
share its connections for the next 5 s, and for that long the others
count it as held up after a millisecond inside one pass (its slow word
on the board, as `RUSP_SHARED_CONNECTIONS=eager` does for every worker)
and look at it every millisecond.

Load 99-102, five rounds (ok requests; E-core share 25-26% for all):

| | ok req/s | p50 | p99 |
|---|--:|--:|--:|
| before (default) | 8,125 | 2.32 ms | 53.9 ms |
| `RUSP_SHARED_CONNECTIONS=eager` | 8,641 | 2.67 ms | 54.1 ms |
| after (default) | 7,932 | 2.94 ms | 51.7 ms |
| Rust (axum, tokio) | 7,037 | 4.11 ms | 45.0 ms |

With 64 connections Rusp answers 13-23% more requests than Rust, so it
also runs 13-23% more hogs a second: more of its loops are inside one at
any moment. At the same rate (Rusp with 52 connections, Rust with 64,
three pairs, load 86-104):

| | ok req/s | p99 |
|---|--:|--:|
| before | 7,388 / 7,118 / 5,421 | 48.9 / 52.0 / 62.6 ms |
| after | 7,630 / 7,302 / 6,259 | 39.2 / 45.2 / 52.5 ms |
| Rust | 7,242 / 6,612 / 5,934 | 40.4 / 44.4 / 50.8 ms |

Level with Rust at the same rate, 7-10 ms better than before, and the
eager setting alone did not do it at load 100 (at load 200 it gave 51
against 59 ms; Rust 43). With no long requests (load 85-88, four rounds)
nothing changes: 43,879 and 43,787 req/s, p50 0.62 and 0.58 ms, p99 18.7
and 17.9 ms.

### PostgreSQL, the room page, with the collection fix

Five rounds, load 173-350 (Go and Rust with 24 connections each):

| | req/s | p50 | p99 | p99.9 |
|---|--:|--:|--:|--:|
| Rusp (blocks, 8 workers) | 5,758 | 5.61 ms | 125.0 ms | 249.9 ms |
| Go (pgx) | 2,986 | 10.10 ms | 131.6 ms | 195.7 ms |
| Rust (sqlx) | 2,988 | 14.05 ms | 133.4 ms | 207.5 ms |

Two more rounds at load 114-166 with the E-core probe: Rusp 8,559-9,240
req/s, p99 72.5-83.2, p99.9 207-237 ms, 7-8% of its instructions on
efficiency cores; Go 4,207-4,930, 86.7-98.5 and 133-154 ms, 22%; Rust
3,898-4,289, 78.5-106.8 and 159-172 ms, 23-24%.

Rusp leads p50, p99 and rate (twice either) and trails p99.9 by a
quarter. The slowest 0.1% stall together (30 connections at a time, Go
and Rust 38-42: the machine stops everyone), and Rusp's 8 database
backends each run three times the queries of the others' 24, at twice
the rate in all; likely cause (not proven): the busier a thread, the lower the priority the
scheduler leaves it, and the longer it waits for a core once the machine
is full.

Whether the p99.9 follows the backends or the workers: the same build
with 8 workers and one backend each, 8 workers whose reads take three
connections in turn (24 backends, `RUSP_DB_POOL=3`), and 24 workers with
one each (`RUSP_WORKERS=24`). Five rounds at load 217-441, then six more
without the 24 workers at load 135-215 (medians):

| | req/s | p50 | p99 | p99.9 |
|---|--:|--:|--:|--:|
| 8 workers, 8 backends | 6,795 / 7,351 | 5.60 / 5.82 ms | 107.4 / 127.6 ms | 220.2 / 245.5 ms |
| 8 workers, 24 backends | 7,076 / 7,247 | 5.22 / 5.44 ms | 97.8 / 89.9 ms | 194.0 / 198.0 ms |
| 24 workers, 24 backends | 9,113 / - | 2.82 / - ms | 101.7 / - ms | 287.5 / - ms |
| Go (pgx, 24 connections) | 3,945 / 3,968 | 7.87 / 7.44 ms | 113.0 / 123.6 ms | 181.8 / 199.1 ms |
| Rust (sqlx, 24 connections) | 4,431 / 3,877 | 10.53 / 12.23 ms | 93.5 / 155.8 ms | 173.4 / 275.4 ms |

It follows the backends, as long as the workers stay at one per core:
three connections per worker took 12-19% off the p99.9 and 9-30% off the
p99, and the worst round's p99.9 from 379 to 262 ms over the eleven; 24
workers were worse. So that is the default on this machine: while
queries block, a worker's model loads outside a transaction take its
three connections in turn (`DB.remote_turn`; writes, transactions,
counts and raw SQL stay on the first, and raw SQL that changes the
session, such as `SET search_path`, keeps every read there from then on;
`RUSP_DB_POOL` decides when set). Rusp's p99.9 is then
within 7% of Go's and 12% of Rust's in one run, level with Go's and
ahead of Rust's in the other, at about twice their rate.

### The production mix

`bench/prod_run.rb`'s cell without its harness (the mix of page, JSON,
write and health check, 64 connections, 10 s after 2 s of warm-up,
PostgreSQL 24 connections for the others). The server TLS of that
benchmark is not in this tree: Rusp runs without TLS, Go and Rust with
it. Three rounds, load 60-150:

| | req/s | p50 | p99 | p99.9 | E-core |
|---|--:|--:|--:|--:|--:|
| Rusp, JSON logs and metrics | 8,921 | 4.63 ms | 65.0 ms | 171.9 ms | 11% |
| Rusp, no logs or metrics | 8,380 | 4.54 ms | 76.0 ms | 205.5 ms | 11% |
| Rust (axum, sqlx, rustls) | 5,283 | 9.82 ms | 61.1 ms | 186.0 ms | 24% |
| Go (net/http, pgx, crypto/tls) | 5,594 | 5.65 ms | 91.7 ms | 158.5 ms | 21% |

Within the noise of Rust's p99 and between Go and Rust on p99.9, at 1.6
times their rate and half Rust's p50 (before the collection fix and the
database defaults, at load 25-80: p99 100-177 ms against Rust's 20-26).

## Part 11: the controller judged its own moves (2026-12-30)

`RUSP_ELASTIC_LOG=1` on the scoreboard's HTTP cells (hello, a fresh
server, 64 then 1,024 clients) showed the elastic controller changing the
active workers five times in two seconds, 8 -> 1 -> 8 -> 1 -> 8, at the
start of the 64-client cell (load 34-126) and of a cold 1,024-client cell
(load 78), every change passing the connections there and back (about 900
per change at 1,024: "elastic: worker 0 passed 64 connection(s) to ...").
Two things in `ElasticControl#tick` read the stall of a move as a fact
about the load:

* A probe was judged 400 ms after its step on the work rate of the last
  three ticks, so its window began 100 ms after the move, while the moved
  connections still waited for their new owners: the first probe after a
  start fell from 81.6k to 69.7k/s that way and was undone. It is now
  judged after 600 ms (`ElasticControl::PROBE_MS`, as Part 3 first had
  it): the rate's window no longer holds the move.
* An undone probe takes its connections back, and for a tick or two the
  rate falls below two thirds of the failed probe's: the "different load"
  rule cleared the 5 s back-off at once and the next probe came 300 ms
  later. The rule now waits `SETTLE_MS` (1 s) after any change of the
  active workers and needs the rate a third off for `SETTLE_TICKS` (3)
  ticks in a row; a load that really changed still gets its fresh probe
  (half the rate for good: a probe 1.3 s after the undo, not after the
  5 s back-off).

`test/unit/elastic_control_test.rb` drives the controller on a board of
its own, tick by tick, through the three cases. Interleaved A/B of the
cells above (3 rounds, load 250-450: wall clock is noise there), base
against the fix: 64 clients `/` 16.9k/31.2k/33.8k against 19.1k/48.0k/28.3k
req/s, `/json` 19.0k/24.9k/36.3k against 23.6k/44.6k/20.2k, cold 1,024
28.6k/59.5k/39.7k against 48.7k/67.3k/32.7k (p99 197/137/216 against
159/110/241 ms); instructions per request unchanged (43-52k). Neither
build thrashed in those rounds (at that load the first probe goes
straight to every worker and is kept); the thrash needs the moderate load
where a probe's gain is near the noise.

### What the HTTP rows are made of (same round)

Counters per request summed over the server's processes (instructions and
cycles from `proc_pid_rusage`, Unix syscalls and context switches from
`proc_pidinfo`), hello, interleaved runs in the same minutes:

* **The request path is not the gap.** Rusp on one loop (`RUSP_WORKERS=1`)
  costs what the hand-written C costs at 64 clients: 42-47k instructions,
  24-27k cycles, 1.9-2.1 syscalls, 0.11-0.16 context switches per request
  against C's 40-41.5k, 22-24k, 2.1-2.2, 0.09-0.11 (load 250-490). The C
  rival's eight threads are one loop on macOS: `SO_REUSEPORT` does not
  balance there, and `ps -M` showed one thread with all the CPU time. Eight
  Rusp workers cost 28-31k cycles (twice the context switches: fewer events
  per wake-up); Go fasthttp 29-38k, Rust actix 31-35k.
* **p50 at 64 clients is shared connections' price.** Closed loop, the
  mean latency is the client count over the rate (Little's law), the same
  for any server at the same rate. With sharing (on by default whenever a
  worker waits for a core), the waits of a worker that lost its core are
  spread over every connection: p50 0.30-0.49 ms, p99 4.9-8 ms. Without it
  (`RUSP_SHARED_CONNECTIONS=0`) they stay on that worker's connections: p50
  0.10-0.21 ms, p99 7-24 ms. Rust actix (no stealing) has the same shape,
  p50 0.11-0.14 ms and p99 14-21 ms; Go fasthttp (work-conserving) the
  first, 0.38-0.43 and 6.4-16 ms (load 27-150, req/s within 10% of each
  other). The thresholds of sharing (2 to 8 ms) do not move the p50; a
  worker that has had a pass of 10 ms of wall clock is "slow" for 5 s and
  has its requests taken after 1 ms, and under machine load a preempted
  pass is that long, so every worker is "slow" all the time. Whether that
  is the p50 was not measurable: above load ~150 every server's p50 is
  1-3 ms.
* **10,000 connections favour few loops.** One cell put all 10,000 on
  worker 0 (the others booted after it had accepted the burst, and a
  worker past `RUSP_WORKER_HTTP` keeps what it holds): 53.5k req/s, p99
  344 ms, against 40.1k and 996 ms with the connections spread over eight
  workers (`RUSP_MIN_WORKERS=8`, load 33-66); Bun (one thread) 58.1k and
  289 ms, C (one loop) 46.4k and 584 ms. The server used under half a core;
  the load generator is the limit, and its own cycles per request depend on
  the server: 43.0k against one Rusp loop, 42.7k Bun, 48.9k C, 51.7k eight
  Rusp workers (bigger bursts, fewer wake-ups on its side). One loop also
  serves its connections in one queue: p99/p50 2.0 against 5.4. Under heavy
  load the order turns (load 270-300: one loop 16.5k, eight 32k): one
  loop's share of the cores is what it gets.

## Results, 2026-12-24 (elastic workers and the rest of Part 3)

Two full `bench/run.rb` runs, both under the lock on a shared machine
(load average 19-28). Run A: the tree before the back-off fix and before
master's security merge (CSP and Permissions-Policy headers add 123 bytes
to every response; +5% CPU per pipelined request, measured A/B). Run B:
the final tree ([bench/results.md](../bench/results.md)); every server's
numbers in it are low (Bun's non-pipelined `/` at 57.5k against 128.5k in
run A). µs = CPU per request, all processes (user).

| Cell | Rusp A | Rusp B | C (A / B) | Rust actix (A / B) | Bun (A / B) |
|---|--:|--:|--:|--:|--:|
| p=1 `/` req/s | **129,996** | 90,203 | 117,155 / 130,051 | 104,598 / 107,936 | 128,512 / 57,549 |
| p=1 `/json` req/s | 125,176 | 112,934 | 114,881 / 118,814 | 105,002 / 104,795 | **127,645** / 49,294 |
| p=1 `/users/42` req/s | 117,437 | 109,046 | 113,535 / 100,042 | 91,561 / 107,851 | **128,115** / 71,314 |
| p=1 `/json` µs | 7.75 (1.21) | 13.44 (2.60) | 13.17 / 12.11 | 21.36 / 19.47 | 7.76 / 12.41 |
| p=16 `/json` req/s | 1,099,227 | 1,590,546 | **1,720,136 / 1,705,603** | 1,587,741 / 1,410,449 | 226,769 / 50,950 |
| p=16 `/json` µs | 0.91 (0.62) | 1.84 (1.03) | 1.19 / 1.17 | 2.98 / 2.75 | 4.37 / 6.93 |
| 1,000 conns req/s | 113,967 | 88,215 | 107,604 / 73,661 | 99,713 / 83,339 | **123,941** / 70,748 |
| 1,000 conns µs | 12.02 | 17.48 | 10.86 / 16.18 | 18.20 / 20.02 | 7.92 / 10.95 |
| 10,000 conns req/s | **47,272** | 20,351 | 34,384 / 20,446 | 35,280 / 30,930 | 39,091 / 36,277 |

Against the start of this round (`/json`, p=1: 117.7k req/s at 13.8 µs;
p=16: 1.69M at 1.55 µs): with one active worker the non-pipelined cells
cost 7.6-8.8 µs per request, level with Bun (7.6-7.8) and 35-45% below C,
Rust and Go. Run A's pipelined cells ran on too few workers (the back-off
fix above); run B's reached 1.59M on `/json` (beating Rust, Go and Bun,
below C's 1.71M) but its non-pipelined cells probed more workers under
that load and paid 13.4 µs.

## Results

Final tree, `bench/lock.sh run ruby bench/run.rb` (`bench/results.md`),
2026-12-22 23:08 UTC, every server in its default configuration: Rusp one
worker process per core (8), C/Go/Rust one process using all cores, Bun one
process (it has no multi-core server). µs = CPU per request, total (user).

**No pipelining**

| Server | `/` req/s | `/json` | `/users/42` | `/` µs | `/json` µs | `/users/42` µs | p99 `/json` |
|---|--:|--:|--:|--:|--:|--:|--:|
| Rusp, before | 95,728 | 97,376 | 99,571 | 16.66 (3.80) | 17.01 (4.12) | 19.73 (5.81) | 18.9 ms |
| **Rusp, after** | 103,322 | 100,697 | 105,935 | **14.87 (2.11)** | **15.34 (2.33)** | **17.09 (3.29)** | 10.4 ms |
| C (kqueue) | 112,351 | 109,356 | 110,263 | 13.69 (0.77) | 13.76 (0.76) | 14.16 (1.01) | 4.5 ms |
| Go fasthttp | 107,003 | 106,841 | 106,368 | 18.99 (3.13) | 19.55 (4.13) | 19.95 (4.50) | 1.5 ms |
| Rust actix-web | 108,866 | 105,925 | 105,616 | 18.14 (3.98) | 19.26 (4.61) | 20.14 (5.57) | 4.7 ms |
| Go net/http | 97,069 | 95,370 | 93,193 | 24.00 (8.83) | 25.51 (9.93) | 25.93 (10.52) | 2.9 ms |
| Bun (1 process) | 63,087 | 76,799 | 71,822 | 11.20 (2.14) | 11.96 (2.52) | 12.28 (2.83) | 2.3 ms |

**Pipelined, 16 in flight**

| Server | `/` req/s | `/json` | `/users/42` | `/` µs | `/json` µs | `/users/42` µs | p99 `/json` |
|---|--:|--:|--:|--:|--:|--:|--:|
| Rusp, before | 1,089,619 | 1,111,792 | 891,386 | 2.37 (1.59) | 2.63 (1.83) | 3.80 (2.98) | 15.4 ms |
| **Rusp, after** | 1,450,533 | 1,354,032 | 1,231,301 | **1.68 (0.80)** | **1.80 (0.94)** | **2.22 (1.40)** | 15.3 ms |
| C (kqueue) | 1,636,252 | 1,617,713 | 1,445,838 | 1.19 (0.30) | 1.21 (0.32) | 1.44 (0.54) | 9.5 ms |
| Go fasthttp | 1,648,511 | 1,105,403 | 995,928 | 1.47 (0.57) | 2.65 (1.64) | 2.92 (1.93) | 7.5 ms |
| Rust actix-web | 1,362,849 | 1,235,797 | 992,240 | 2.10 (1.25) | 2.52 (1.74) | 3.47 (2.65) | 11.4 ms |
| Go net/http | 191,420 | 177,874 | 160,898 | 14.41 (6.97) | 15.15 (7.88) | 16.96 (9.02) | 28.7 ms |
| Bun (1 process) | 86,995 | 84,775 | 86,527 | 5.94 (1.51) | 6.19 (1.65) | 6.06 (1.81) | 72.6 ms |

("Before" is the master build this work started from, measured right after,
under the same load, with `RUSP_HELLO_BIN`.)

**One core** (`RUSP_WORKERS=0`, alternating A/B, best of 3 rounds;
`tmp/ab.rb`-style harness, user µs in brackets):

| | `/` p=1 | `/json` p=1 | `/users/42` p=1 | `/` p=16 | `/json` p=16 | `/users/42` p=16 |
|---|--:|--:|--:|--:|--:|--:|
| before, req/s | 79,643 | 79,453 | 70,034 | 404,914 | 368,378 | 254,742 |
| after, req/s | 91,227 | 88,106 | 81,556 | 711,573 | 635,070 | 478,598 |
| before, µs | 11.49 (2.76) | 11.58 (2.99) | 13.06 (4.50) | 2.17 (1.48) | 2.43 (1.72) | 3.50 (2.72) |
| after, µs | 10.11 (1.42) | 10.44 (1.62) | 10.75 (2.24) | 1.13 (0.62) | 1.20 (0.70) | 1.76 (1.17) |

Against Bun, both on one core (a separate A/B): Rusp used less CPU per
request on every cell (unpipelined 10.2–11.4 µs vs 11.0–11.5 µs at the same
~80–90k req/s; pipelined 1.1–1.8 µs vs 5.8–6.4 µs, at 490–800k req/s vs
85–91k: Bun does not overlap pipelined requests).

In short: Rusp's own work per request was nearly halved (user µs −43%
unpipelined, −50% pipelined); total CPU per request fell 10–13% unpipelined (the rest is
the kernel's `read`/`sendto`/`kevent`, the same for every server) and
29–42% pipelined; pipelined throughput rose 22–38% with 8 workers and
72–88% on one core.

## Where Rusp still loses, and why

As of 2026-12-26, evening (Part 9, load average 160-620, A/B in the same
minutes only): against hand-written C (one loop per core, connections
that never move) Rusp leads on p99 and req/s in every cell under
contention, its p99 a third to a half of C's at load 400-600 (C keeps the
lower p50 on the page). On hello Rusp is level with Go fasthttp
on p99, rate and p50 at load 170-310 and 14% behind its p99 at 400-600,
ahead of Rust actix on p99; on the SQLite room
page it is 8-17% behind Rust axum on p99 with half axum's p50 and 9-34%
more requests a second; on the PostgreSQL page (a database that gets its
share of the cores) it serves 2.3-2.9 times Go's and Rust's requests at a
twelfth of their p50 or less and is 20-40% behind them on p99. What is
left of the tail is work that cannot change process: the request a
worker was inside when it lost its core, and a parked request whose
answer has arrived while its worker waits for a core. No quiet-machine
measurement was possible (the load never fell below 10); with no
worker short of a core none of Part 8's or Part 9's machinery runs.

As of 2026-12-26 (Part 8, load average 250-500, interleaved A/B only):
the page's p99 halved with shared connections and is level with Rust
axum's -- ahead in some rounds, behind in others -- at a higher rate; the
price is p50 under contention (0.3 -> 1.4-1.7 ms on the page, still under
axum's; 0.12 -> 0.3-0.5 ms on hello, behind Rust actix's 0.25 ms). On
hello under the heaviest load Go fasthttp's p99 (39-40 ms) stayed below
Rusp's (40-61 ms) in the last rounds, and at load 700 axum's page p99
was half of Rusp's with or without sharing. What remains of the tail is the
request a worker was inside when it lost its core: nothing can take a
request half done. PostgreSQL could not be measured (Part 8).

As of 2026-12-26 (Part 7, load average 300-470, counters and interleaved
A/B only): per request Rusp does no more work than Go fasthttp on hello
and less than Rust on the page; the first hello cell after a start lost
to a starved loop the controller did not see (fixed); what remains is the
p99 -- machine-wide stalls on hello, the same for every server, and on
the page a worker that loses its core holding its connections, which
only connections another worker can take would remove (the design is in
Part 7).

As of 2026-12-24, round 3 (Part 4; two full runs: one before the merge
of on-demand workers, from a foreground shell, load average 20-24; one
after it, with three test suites compiling on the machine):

* **C, pipelined** (`/json` 1.11-1.47M vs 1.51-1.75M req/s; 1.44-1.66 vs
  0.84-0.99 µs). Rusp's own work is now 4,200 instructions per request
  above C's (9,536 vs 5,320): the five objects a request allocates
  (`Request`, the controller, `Response`, the action's Hash and
  `render`'s keyword Hash) and the collections they cause, the dispatch
  (route lookup, `render`'s fourteen keyword parameters), and the read
  chunk's copy. Go fasthttp still wins pipelined `/` (1.58-1.71M).
* **Pipelined cells that start on one worker**: the elastic controller
  reaches the cores it needs in 2-4 s; a 5 s cell that starts on one
  worker (1.15M req/s) averages below what eight reach (1.5-1.6M).
* **1,000 connections** (61-75k vs 73-85k for C, Go, Rust, Bun and
  Phoenix; p99 63-125 ms vs 19-72 ms). One busy loop carries 1,000
  connections and the controller's probes to add a second moved every
  connection there and back each back-off period (the logs show 512-1,000
  descriptors passed per probe). Keeping a probe that would move 128 or
  more connections unless the rate fell was tried: one interleaved round
  gave 81k/71.6k req/s at 256/1,000 connections against 80k/80.7k, p99
  11/19 ms against 8/25 ms, at 16.5-18.0 µs per request against 12.6-12.8
  (it keeps two workers busy): not kept.
* **On-demand workers (merged from master) and the first cell**: the
  first p=1 cell of a run starts on one forked worker: `/` 70.4k req/s
  with p99 10-21 ms after the merge, 99.9k and 2.0 ms before it, in runs
  an hour apart.
* **Unpipelined `/` and `/users/42`** (C, Go and Rust reach 104-121k
  where Rusp reaches 100-110k in the quieter run): the load generator
  shares the 8 cores; Rusp's CPU per request is the lowest after Bun's
  (10.3-13.0 µs vs C's 11.6-12.9, Rust's 16.9-18.3, Go's 17.1-25.9).

Earlier, as of Part 3:

* **C, pipelined** (1.59M vs 1.71M req/s on `/json`; 1.84 vs 1.17 µs):
  Rusp's user time per request (Request, controller, Response, the JSON
  Hash) is 2-3x C's. The JSON body path (`Controller#rusp_json_body`,
  13% of a pipelined worker: a fresh buffer grown per render) is outside
  the server code and the obvious next step.
* **Bun at 1,000 connections** (124k vs 114k req/s, 7.9 vs 12.0 µs in run
  A): one Rusp loop holding 1,000 connections costs ~30% more per request
  than with 64 (cache misses over the connection table and kernel socket
  state); the controller then adds workers, which costs more per request.
* **The elastic controller under a noisy machine**: when other work takes
  the cores, a saturated single loop cannot be told from a client-bound
  one quickly; run B's non-pipelined cells paid for probes.
* **Startup, idle memory, binary size** (docs/performance-memory.md,
  "Results, round 2"): with on-demand workers an idle hello server is two
  processes, 5.7 MB RSS / 4.2 MB footprint (was nine, 26-35 / 23 MB),
  against Rust's 4.4 / 2.7 and C's 1.0-1.7 / 1.3-1.5; Go and Bun are
  behind. Startup measured warm to the first response is 6-12 ms, C's and
  Rust's 4-10 ms, Go's 10-32 ms. The earlier 108-122 ms included macOS's
  first-exec code-signature check of a freshly built binary and a 20-50 ms
  poll. Binary: 2.2 MB (2,343,416 bytes) since an app without a `cable`
  route is built without the WebSocket paths, Rust actix's 2.58 MB.

Earlier notes:

* **C, everywhere.** Kernel time per request is now the same as C's
  (unpipelined ~12.8 µs for both); the difference is user time: 2.1–3.3 µs
  vs 0.8–1.0 µs unpipelined, 0.8–1.4 vs 0.3–0.5 pipelined. C does no
  framework work: no Request, controller, Params or Response object, no
  routing table, no JSON hash (`sprintf` into a stack buffer). Rusp still
  allocates ~12–17 objects per request (the request and its target, the
  controller, the response, the `render` keyword hash, the route params
  table and its value, the JSON hash and string, the read String); Spinel's
  GC costs <1% of wall time but each allocation and initialization costs
  user time.
* **Go fasthttp on pipelined `/`** (1.65M vs 1.45M req/s, 1.47 vs 1.68 µs):
  fasthttp's static-response path reuses everything per connection; on
  `/json` and `/users/42`, where the framework work starts, Rusp is ahead.
* **Unpipelined req/s:** every server sits at ~95–112k because the load
  generator on the same 8 cores is the ceiling; Rusp's 101–106k is within
  the noise of Go/Rust (106–109k) and below C (109–112k). CPU per request is
  the meaningful comparison there, and Rusp beats Go and Rust on it (by
  14–22%).
* **p99 latency** (10 ms vs 1.5–4.7 ms unpipelined under this load; it was
  19 ms before). Rusp runs one single-threaded process per core, and the
  connections do not spread evenly across them on macOS: in repeated
  runs 0–4 of the 8 workers stayed idle while others carried 2× the
  average (the kernel wakes every worker's kqueue for a new connection
  and the fastest one wins the accept, often the same ones; efficiency
  cores lose). A busy worker's connections wait for it, a Go/Rust runtime
  would move them. Accepting one connection per wake-up (done) did not fix
  it. What would: workers publishing their connection counts in shared
  memory (as the rate limiter does) and declining a connection while
  above the minimum, or the supervisor handing out accepted sockets
  (SCM_RIGHTS). Not done here: it touches the supervisor.
* **Memory:** 26 MB idle for 8 workers + supervisor vs 4.4 MB for Rust.
* **Bun** uses fewer µs per request than 8-worker Rusp unpipelined
  (11–12 vs 15–17) only because it is one process: one event loop batches
  many sockets per `kevent`. Rusp on one core uses less than Bun on every
  cell (above); with 8 workers Rusp serves 1.3–1.6× Bun's unpipelined
  throughput and 14–17× its pipelined throughput.
