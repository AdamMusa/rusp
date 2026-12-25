# Extreme concurrency: 10,000 to 500,000 connections

How Facet holds and serves hundreds of thousands of WebSockets and HTTP
keep-alive connections on one machine, what broke on the way, and how it
compares with hand-written C, Rust (tokio-tungstenite, actix-web), Go
(gorilla/websocket, fasthttp), Bun (uWebSockets), Node (ws, http) and
Phoenix (Bandit + PubSub).

## The harness

`bench/scale_run.rb` drives one *step* -- one scenario at one N -- for each
server, under `bench/lock.sh`; results go to `bench/scale_results.jsonl`
(every run) and `bench/scale_results.md` (the latest per cell).

```sh
cc -O2 -o bench/bin/scaleload bench/scaleload/scaleload.c
ruby bench/scale_run.rb plan 500000                  # dry run: limits, tuples, memory
bench/lock.sh run ruby bench/scale_run.rb fanout 100000 -rates 1,10
bench/lock.sh run ruby bench/scale_run.rb idle 250000 -hold 60
bench/lock.sh run ruby bench/scale_run.rb channels 100000 -channels 1000 -rates 1000
bench/lock.sh run ruby bench/scale_run.rb http 50000
```

* **Client.** `bench/scaleload` is C on kqueue, one loop per process,
  about 100 bytes of user memory per connection; the harness runs one
  process per 25,000 connections and drives them over stdin (`go`,
  `stats`, `pub RATE SECS`, `quit`). It speaks the Action Cable protocol of
  bench/ws_run.rb (welcome, subscribe, confirm, `broadcast` actions with an
  id and a send timestamp in the data) and plain HTTP/1.1 keep-alive.
  Sockets close with RST (SO_LINGER 0), so a step leaves no TIME_WAIT.
* **Addressing.** A TCP connection is a 4-tuple; with one server port and
  one client address, the ephemeral port range caps the count (16,384 by
  default on macOS). Connection g goes to server port `ports[g % P]`, from
  source address `src[(g / P) % S]` (lo0 aliases), and binds local port
  `lports[(g / (P*S)) % L]` with SO_REUSEPORT, so one local port serves
  every (server port, source) pair: P x S x L tuples. The servers run
  **as written**, each on its own single port (P = 1; bench/ws_run.rb's
  and bench/run.rb's ports, PORT where a server reads it; Facet on 44100),
  so the clients spread over the 8 lo0 aliases: 8 x 24,000 = 192,000
  tuples. (Facet can also listen on a range, `FACET_PORTS`, below; the
  comparison does not use it.)
* **Rivals as written.** No rival's code is edited. A scenario a rival
  cannot run as written is recorded "not supported as written": the
  many-channel scenario for all six WebSocket rivals, which keep one fixed
  stream (a room's broadcast would reach every subscriber).
* **Fan-out.** N subscribers on one channel; one publisher sends M
  broadcasts per second for 10 s (open loop). Measured: deliveries per
  second, the share delivered, delivery latency (receive time minus the
  timestamp in the payload) p50/p99/max, and the time from a broadcast's
  send to its delivery to the *last* of the N subscribers (median and max
  over the window's messages).
* **Idle.** N subscribed sockets held for 60 s: RSS and phys_footprint per
  socket (held minus idle, over N), CPU of the server while idle, pings
  received, sockets dropped.
* **Channels.** N subscribers over K rooms (identifier
  `{"channel":"BenchChannel","room":"r<g % K>"}`), the publisher cycling
  through the rooms.
* **HTTP.** N keep-alive connections, each sending `GET /` as soon as the
  previous response arrived (closed loop), against the hello-world servers
  of bench/run.rb.
* **Watchdog.** Every second the harness samples the server's RSS and
  footprint, the clients' RSS, the kernel's memory pressure and swap. A
  step stops when pressure turns critical or swap grows by more than
  3 GB; the server is recorded as failed at that N with the reason.

## System settings

What a run of N connections needs on macOS (both ends on one machine: 2N
descriptors). `ruby bench/scale_run.rb plan N` checks them.

| | default | 500,000 connections | why |
|---|--:|--:|---|
| `kern.maxfiles` | 184,320 | 1,500,000 | 2 descriptors per loopback connection, plus everything else running |
| `kern.maxfilesperproc` | 92,160 | 1,200,000 | single-process servers (C, Rust, Go, Bun, Node, the BEAM) hold every socket |
| `kern.ipc.somaxconn` | 128 | 8,192 | accept backlog per port while 1,000+ handshakes are in flight |
| `net.inet.ip.portrange.first` | 49152 | 10240 | 55k ephemeral ports per (source, destination) pair (with explicit binding, optional) |
| lo0 aliases | 127.0.0.1 | 127.0.0.2-9 | source addresses: `-src 127.0.0.2-9` |
| `ulimit -n` | 256 (shell) | 1,048,576+ | the harness raises it for itself and every server it starts |
| BEAM ports | 65,536 | `+Q 4194304` | `ELIXIR_ERL_OPTIONS` (the harness sets it) |

```sh
sudo sysctl kern.maxfiles=1500000 kern.maxfilesperproc=1200000 kern.ipc.somaxconn=8192
sudo sysctl net.inet.ip.portrange.first=10240
for i in 2 3 4 5 6 7 8 9; do sudo ifconfig lo0 alias 127.0.0.$i up; done
```

(All reset on reboot.)

## Results measured with edited rivals (withdrawn)

**Every cell in this section is withdrawn.** It was measured while the
rival servers carried bench-side edits (a `PORTS` range of listeners,
subscribers keyed by identifier) and Facet listened on 8 ports
(`FACET_PORTS`). The rivals have since been reverted to their code as
written; the rerun (single port each, clients over the lo0 aliases,
many-channel "not supported as written" for the rivals) is in
bench/scale_results.md as it completes. The rows stay in
bench/scale_results.jsonl marked `withdrawn`. Changed by the revert:
every rival cell below; the many-channel rows of all six rivals become
"not supported as written".

Full tables, every row with its load average and build: bench/scale_results.md
and bench/scale_results.jsonl. The machine was shared with other agents'
benchmarks and builds the whole day (load average 6-95); latency at this
scale moves with it. "Facet" is the default (Action Cable's ping every
3 s); "Facet-noping" the same build with `FACET_CABLE_PING_MS=0` -- the
rivals send no heartbeat.

**Idle: 100,000 subscribed sockets held 60 s** (eight workers for Facet)

| | connect/s (99%) | footprint / socket | RSS peak | idle CPU (% of a core) | pings/s |
|---|--:|--:|--:|--:|--:|
| Facet | 14,500 | 0.85 KB | 115 MB | 25.2 | 29,984 |
| Facet-noping | **19,269** | 0.86 KB | 117 MB | 0.95 | 0 |
| C | 9,477 | **0.20 KB** | **21 MB** | **0.0** | 0 |
| Bun | 12,657 | 0.85 KB | 97 MB | 0.08 | 0 |
| Node | 6,718 | 3.99 KB | 404 MB | 1.42 | 0 |
| Phoenix | 3,086 | 20.9 KB | 1,595 MB | 3.2 | 0 |
| Go | 8,518 | 56.2 KB | 2,263 MB | 0.0 | 0 |
| Rust | 7,515 | 132 KB (12 GB) | 3,172 MB | -- | 0 (93,712 connected) |

**Fan-out: 10,000 subscribers, one channel** (delivered, p50 / p99 delivery
latency, median time until the last subscriber has a broadcast, server CPU)

| msg/s | Facet | Facet-noping | C | Bun | Node | Go | Rust | Phoenix |
|--:|---|---|---|---|---|---|---|---|
| 1 | 100%, 47/168 ms, all 153 ms | 100%, 43/184, 172 | 100%, 46/184, 183 | 100%, 48/164, **87** | 100%, 44/**76**, 73 | 100%, 48/209, 180 | 100%, 53/201, 188 | 100%, 52/197, 186 |
| 10 (100k deliveries/s) | **100%, 26/57 ms, all 46 ms**, CPU 33% | 100%, 27/58, 47 | 100%, 40/287, 203, CPU 64% | 100%, 46/311, 76, CPU 46% | 100%, 25/56, 46, CPU 41% | 100%, 0.8/8.1 s | 99.99%, 0.9/9.7 s | 100%, 37/164, 58, CPU 145% |
| 100 (1M deliveries/s) | 99.99%, 0.28/3.3 s, 26 dropped | 99.77%, 0.34/2.9 s | 73.8%, 1.0/12.1 s, 4,948 dropped | **100%**, 0.39/4.7 s | 69.2%, 37/62 s | 25.8%, 9,974 dropped | 99.6%, 32/62 s | 31.9%, 24/69 s |

**Many channels: 50,000 subscribers in 500 rooms, 100 broadcasts/s**
(10,000 deliveries/s)

| | p50 | p99 | to all (median) | CPU | footprint |
|---|--:|--:|--:|--:|--:|
| Facet | **0.9 ms** | **21.5 ms** | **1.4 ms** | 21.5% | 74 MB |
| Facet-noping | 1.3 ms | 31.2 ms | 2.1 ms | 12.2% | 69 MB |
| C | 1.3 ms | 33.8 ms | 2.2 ms | 11.1% | **14 MB** |
| Bun | 1.5 ms | 35.8 ms | 2.4 ms | **8.8%** | 45 MB |
| Go | 1.3 ms | 31.2 ms | 2.1 ms | 19.5% | 2,753 MB |
| Node | 1.5 ms | 33.8 ms | 2.5 ms | 13.6% | 277 MB |
| Phoenix | 1.4 ms | 31.2 ms | 2.1 ms | 46.6% | 2,276 MB |
| Rust | 1.6 ms | 33.8 ms | 2.4 ms | 21.9% | 6,798 MB |

**HTTP keep-alive** (closed loop: each connection sends `GET /` when the
previous response arrives; all connections open before the loop starts)

| | 10,000: req/s, p50, CPU | 50,000 | 100,000 |
|---|---|---|---|
| Facet | 46,051, 80 ms, 42% | 13,736, 1.1 s, 8,780 connections dropped | **1,391**, fails |
| C | **47,157**, 76 ms, 45% | 14,941, 1.0 s | 14,228, 1.5 s |
| Go fasthttp | 42,691, 84 ms, 87% | 13,014, 1.2 s | 14,064, 1.7 s |
| Rust actix | 42,632, 84 ms, 66% | 19,948 connected | 22,566 connected |
| Bun | | | 13,883, 2.0 s |
| Node | | | 13,628, 1.7 s |
| Phoenix | | | **15,396**, 1.7 s (CPU 183%) |
| Go net/http | | | 11,788, 1.9 s |

From 50,000 connections every server is capped at 13-15k req/s with
second-long latencies by the same machine limit (one client, loopback).
Facet loses here: at 50,000 it dropped 8,780 connections and at 100,000
it served a tenth of the others -- the elastic controller keeps idle
HTTP connections on as few workers as the load needs and passes them
between workers (SCM_RIGHTS) as it grows; a Facet-static row (FACET_ELASTIC=0)
is in bench/scale_results.md when its run completes.

## What this machine allows (2026-12-24)

With the settings above (maxfiles 1.5M, maxfilesperproc 1.2M, somaxconn
8192, ephemeral ports 10240-65535, lo0 aliases 127.0.0.2-9), every server
stops at the same place, and it is the kernel, not the descriptors:

* **About 112,000 connections (224,000 sockets).** At 250,000 requested,
  C held 111,349, Bun 111,805, Node 112,618, Go 112,120, Rust 113,232,
  Facet 111,575; then `socket(2)` and `connect(2)` fail with ENOBUFS for
  every process on the machine (other agents' test suites failed with it
  while a step held the sockets). The kernel's network memory is
  `kern.ipc.nmbclusters` = 131,072 (256 MB), fixed at boot; `netstat -m`
  counts the refusals ("requests for memory denied").
* **Traffic to 100,000 sockets at once.** A broadcast to every subscriber
  is 100,000 segments queued on loopback at once. In the 100k fan-out
  step the denied count rose by 27,000 (and by 320,000 over the first
  100k runs); dropped segments wait for TCP's retransmission timer
  (`net.inet.tcp.rtt_min` 100 ms + `rexmt_slop` 200 ms, doubling on
  every retry), so every server delivered only 7-35% of 1 broadcast/s
  within the window, with p50 latencies of 0.8-12 s, and several dropped
  sockets. That is the loopback's limit, not a server's: compare the
  servers at 10k-50k, where it does not bind.

**For 500,000** the kernel needs more network memory: the boot argument
`ncl=` sets nmbclusters (`sudo nvram boot-args="ncl=1048576"` and a
reboot: 2 GB of mbuf clusters; on Apple silicon boot-args need Reduced
Security in recovery mode -- not verified here), together with the
sysctls above. Expected memory for 500,000 idle connections: kernel ~2 KB
per socket pair end (PCB, socket, TCP control block; ~2 GB for 1M
sockets) plus socket buffers only while data is in flight; client
(scaleload) ~0.1 KB per connection (50 MB); server per socket as in the
idle table (Facet 0.75-0.9 KB, C 0.2 KB, Bun 0.85 KB: 0.1-0.45 GB; Node
2 GB; Phoenix 11 GB; Go 28 GB and Rust 66 GB would not fit in 24 GB).

## What broke in Facet, and the fixes

1. **The connect run stalled at 57,000-70,000 sockets** (8 workers;
   reproduced six times, elastic on and off): the clients' last few
   hundred handshakes and subscriptions were never answered. The
   housekeeping pass ran over every connection once a second and queued
   Action Cable's ping to every WebSocket at once every 3 s (a pooled or
   fresh buffer per socket, then a write per socket in the same pass).
   A variant with only the old ping pass restored the stall; the same
   pass through shared frames (no allocation) stalled too. Now each 100 ms
   tick walks a slice of the fd table: a tenth for the sweep (every
   connection still checked once a second), a thirtieth for the ping (every
   WebSocket still pinged every 3 s; `FACET_CABLE_PING_MS`, 0 = off). Same
   harness: 0 of 100,000 ready in 200 s before, 100,000 in 9.8 s (10,256/s)
   after, held 30 s, 0.90 KB footprint per socket. (Tick k of a round of T covers
   slots [slots*k/T, slots*(k+1)/T); the first version advanced a cursor
   by slots/T + 1, which on a small table went round in fewer ticks -- with
   one socket it pinged every 100 ms -- and hung the security suite's
   WebSocket test, which reads until 1.5 s of quiet.)
2. **Fan-out allocated a buffer per subscriber.** A broadcast built its
   frame once but copied it into every socket's output buffer, from a pool
   of 64 (60,000 subscribers per worker: 60,000 buffers and copies per
   message). A frame many sockets get (a broadcast frame, the ping) is now
   frozen and shared: a socket with nothing else queued points at it;
   appending more copies what is left of it first, from the offset a
   partial write left (master's version of the same idea, merged here,
   with one batched native call writing a frame to a run of sockets,
   copied the whole frame: the client would have seen its head twice).
3. **Leaving a stream was O(n)** (Array#index + three delete_at): a mass
   disconnect of 62,500 subscribers per worker was ~2 x 10^9 element moves.
   Swap-remove with the slot kept in the channel: O(1).
4. **ENOBUFS closed the connection.** At this scale send() fails with
   ENOBUFS when the kernel is out of mbufs; Facet treated it as a dead
   socket. Now the bytes stay queued and the write is retried from the
   next tick (no readiness event announces free buffers). A poller
   registration the kernel refuses closes a new connection (it would
   never be read) or retries a write registration from the tick.
5. **One server port.** `FACET_PORTS=a-b` listens on every port of the
   range, each socket shared by the workers like the main one (inherited
   across SIGHUP re-exec): past one source address's ephemeral range
   without lo0 aliases. (Not used in the comparison: every server there
   has one port.)

## Still open

* **Action Cable's heartbeat during a connect storm.** With pings on,
  100,000 clients connecting at once (8 client processes, 2,048
  handshakes in flight) do not all get through: before the last fixes
  the run stalled at 22,000-87,000; with them (sliced ping, shared
  frames, checked poller registrations) 3 recent runs connected
  100,000 (7.7 s), 96,278 and 88,734 (the rest timed out after 20 s).
  With `FACET_CABLE_PING_MS=0` every run since the fixes connected all
  100,000 (5.5 s, 18,153/s, the fastest of all servers). Pacing the pings
  in 10 ms slices or sparing sockets younger than 3 s did not cure it. At
  a stalled connection the server's kernel send queue held only ping
  frames (38 bytes each, `lsof -T qs`), the client's receive queue was
  empty and the client still waited for the 101. The rivals send no
  heartbeat at all; the results list Facet both ways. The next step is a
  C server that pings like Facet in the same harness (written, not run:
  the benchmark lock was not available long enough).
* **Connect rate.** Bun connects 11-13k sockets/s; Facet 10k/s in the
  good runs but 2-3k/s in others, where a few connections that lost a
  segment wait out TCP's retransmission timer (the 99% column).
* **Memory per socket.** Facet 0.75-0.9 KB of footprint per idle socket
  (with eight workers) against C's 0.2 KB and Bun's 0.85 KB: about 350 B
  of objects (Connection 88 B, CableConnection 104 B, Channel 72 B, stream
  slots and fd tables 40 B, plus headers) and the collector's headroom.
