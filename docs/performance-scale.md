# Extreme concurrency: 10,000 to 500,000 connections

How Rusp holds and serves hundreds of thousands of WebSockets and HTTP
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
  and bench/run.rb's ports, PORT where a server reads it; Rusp on 44100),
  so the clients spread over the 8 lo0 aliases: 8 x 24,000 = 192,000
  tuples. (Rusp can also listen on a range, `RUSP_PORTS`, below; the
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

## Results, rivals as written (2026-12-25)

Every server runs its own code as committed, on one port; the clients
spread over the lo0 aliases; 8 client processes (more made every server
slower on this machine: with 32, Rusp-noping took 88 s for 100,000).
**The machine was overloaded the whole day** -- load average 60-330
from other agents' suites and builds, 7.7 GB of swap, memory pressure
level 2, the kernel refusing mbufs (`netstat -m` "requests for memory
denied" 12.35M to 12.40M during the day). Latency at this scale moves
with that load by up to 10x between back-to-back runs, so read the
latency cells as one sample each; every row with its load average and
build is in bench/scale_results.jsonl. One lock run measures every
server back to back in the order listed. "Rusp" is the default (the
Action Cable ping every 3 s); "Rusp-noping" the same build with
`RUSP_CABLE_PING_MS=0`; the rivals send no heartbeat. "Rusp-static" is
the hello app with elastic workers off (`RUSP_ELASTIC=0`).

<<TABLES>>

**Which cells changed after the revert.** All rival cells: the earlier
tables (rivals with bench-side edits: a `PORTS` range of listeners and
subscribers keyed by identifier) are withdrawn and stay in the JSONL
marked `withdrawn`. As written, Rust, Bun, Node and Phoenix refuse
connections once ~2,000 handshakes are in flight (default backlogs), so
the client now retries a refused or reset connection 50 ms later, up to
20 times, as a real client reconnects; the many-channel scenario is
"not supported as written" for all six rivals (one fixed stream: a
room's broadcast would reach every subscriber).

## What this machine allows (2026-12-24)

**About 112,000 connections is this machine's ceiling** for every
server; nothing below was changed to raise it (no `nvram` boot-args, no
Reduced Security). With the settings above (maxfiles 1.5M, maxfilesperproc 1.2M, somaxconn
8192, ephemeral ports 10240-65535, lo0 aliases 127.0.0.2-9), every server
stops at the same place, and it is the kernel, not the descriptors:

* **About 112,000 connections (224,000 sockets).** At 250,000 requested,
  C held 111,349, Bun 111,805, Node 112,618, Go 112,120, Rust 113,232,
  Rusp 111,575; then `socket(2)` and `connect(2)` fail with ENOBUFS for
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
idle table (Rusp 0.75-0.9 KB, C 0.2 KB, Bun 0.85 KB: 0.1-0.45 GB; Node
2 GB; Phoenix 11 GB; Go 28 GB and Rust 66 GB would not fit in 24 GB).

## What broke in Rusp, and the fixes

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
   WebSocket still pinged every 3 s; `RUSP_CABLE_PING_MS`, 0 = off). Same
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
   ENOBUFS when the kernel is out of mbufs; Rusp treated it as a dead
   socket. Now the bytes stay queued and the write is retried from the
   next tick (no readiness event announces free buffers). A poller
   registration the kernel refuses closes a new connection (it would
   never be read) or retries a write registration from the tick.
5. **One server port.** `RUSP_PORTS=a-b` listens on every port of the
   range, each socket shared by the workers like the main one (inherited
   across SIGHUP re-exec): past one source address's ephemeral range
   without lo0 aliases. (Not used in the comparison: every server there
   has one port.)

6. **A quiet subscriber was cut as a slow consumer.** The write timeout
   counted from the client's last message: a WebSocket that only
   listens and met one full buffer (or ENOBUFS) more than 30 s after it
   subscribed was closed at the next sweep. It now counts from the moment
   the write blocked. 100,000 subscribers held 40 s under mbuf pressure:
   3,348 connections lost before, 0 after.
7. **The heartbeat starved a connect storm.** Sampled during a 100,000
   connect run, every worker sat in `sendto` under the batched writes of
   the pings: on loopback a send runs the receiver's TCP input too, and
   under this load one took up to a millisecond. The ping round now has a
   time budget per tick (`RUSP_CABLE_PING_BUDGET_MS`, 10 ms; batches of
   16, the clock read every 16 pings or 64 slots), carries what it could
   not send to the next ticks (at most one round), and owes each tick
   exactly slots/pticks sockets (one socket is still pinged every 3 s --
   1.22, 4.28, 7.33 s on an idle socket). A socket is pinged only with
   nothing in flight to it, the kernel's send queue included (SO_NWRITE,
   TIOCOUTQ on Linux), so never before its handshake response has left.
   100,000 with pings on: 60,500 subscribed after 40 s before, 86,500
   after; five harness runs 99,948 / 99,954 / 99,994 / 100,000 / 99,983
   (load 200-250).
8. **Connect path.** A batch of up to 64 connections is accepted and
   registered with one `kevent` (EV_RECEIPT: a refused registration
   closes that fd) in one native call; a subscription with an identifier
   the loop already knows skips the JSON parse; `confirm_subscription`
   is one frozen frame per identifier, shared like a broadcast. Rusp-noping
   connects 100,000 in 8.9-12.4 s (the fastest of all servers at 100k in
   the same lock run: C 10.4 s, Bun 24.5 s).
9. **Idle wake-ups.** A loop idle for a second, with nothing needing the
   tick sooner, sleeps a second instead of 100 ms (the late tick runs the
   sweep slices it skipped); a loop holding only WebSockets sweeps the
   list of sockets that blocked on a write instead of its table.

## Still open

Where Rusp still loses (rivals as written, same harness, same day):

| | best | Rusp | why |
|---|---|---|---|
| Memory per idle socket | C 0.24 KB | 0.79-0.92 KB (Bun 0.87) | ~350 B of objects per subscriber (Connection 88 B, CableConnection 104 B, Channel 72 B, stream slots and fd tables) plus the collector's headroom; C keeps a 0.2 KB struct |
| Idle CPU, 100k / 50k sockets | C 0.00% | 1.42% / 0.69% (pings off; Bun 0.39% / 0.23%) | 8 workers and the supervisor wake on timers (fixes 9 landed after these rows); C and Bun block in the poller |
| Connect, 50k | C 6.4 s | 9.6-10.4 s (Bun 7.7, Go 8.7) | one run each; at 100k Rusp-noping was fastest |
| 100k connect with pings on | (rivals send no heartbeat) | 99.95-100% in 47-84 s; pings off 100% in 9 s | stuck connections sit in TCP retransmission: the server holds unacked bytes (Send-Q 79) while the client's Recv-Q is empty -- loopback segments dropped under mbuf pressure; the pings add ~20,000 segments/s at the end of the storm. Under the same load Node held 96,599, Phoenix 88,163, Rust 99,857 |
| Fan-out 50k, p99 | Bun 2.0 s @1/s, 2.9 s @10/s | 11.8 s / 27.8 s (pings), 17.3 s / 23.6 s (noping) | server CPU only 8-28%: the time goes to sends from 8 workers into one loopback under contention (Bun and C send from one thread); not yet profiled |
| HTTP keep-alive 50k, p99 | Go fasthttp 7.2 s | 23.6 s (Rusp-static 19.4 s) | not elastic (static is as slow): connections land unevenly on the workers (452-1,464 per worker at 10k, static), so the busiest worker's connections wait. Balancing needs per-worker counts shared between processes |
| Fan-out 10k @100/s with pings on | Rusp-noping, Bun | p50 28 s in one run (noping 1.4 s) | one sample at load ~300; repeat before reading anything into it |

* **The client is not the limit at 100k** in this harness with 8
  processes: 4, 16 and 32 client processes were tried (results in the
  JSONL); 32 made every server slower on 8 cores.
