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

Idle 100k runs, in order: one lock run of all servers (19:25 UTC, before
the idle fixes of item 9), five Rusp runs with pings on (20:18), two more
lock runs of all servers (20:32, 20:48, with them), then C and
Rusp-noping with 4 and with 16 client processes (21:14, 21:16) -- the
client's own ceiling: about 10,000 connections/s with 8 processes,
reached by C (9.8-10.4 s) and Rusp-noping (9.1 s); 4 processes 10.3 s
(C) / 12.3 s (Rusp-noping), 16 processes slower for both (23 s / 55 s).
Idle CPU of Rusp-noping by run: 1.42% before item 9, then 0.36%, 0.20%,
0.10%.

**Idle, 100,000 subscribed sockets held 10 s** (every run; connect time to all, footprint per socket, idle CPU in % of one core)

| | connect, each run | footprint / socket | idle CPU |
|---|---|--:|--:|
| Rusp | 95,066 in 153 s; 99,948 in 84 s; 99,954 in 80 s; 99,994 in 82 s; 46.8 s; 99,983 in 82 s; 99,217 in 127 s; 99,867 in 61 s | 0.81-0.92 KB | 12.30%, 10.15%, 12.15%, 11.99%, 12.04% |
| Rusp-noping | 9.1 s; 23.1 s; 19.8 s; 12.3 s; 99,643 in 55 s | 0.71-0.94 KB | 1.42%, 0.36%, 0.20%, 0.10% |
| C | 10.4 s; 9.8 s; 99,876 in 30 s; 10.3 s; 23.3 s | 0.23-0.24 KB | 0.00%, 0.00%, 0.00%, 0.00% |
| Rust | 99,857 in 40 s; 99,984 in 47 s; 99,992 in 84 s | 132.43 KB | 0.00%, 0.00% |
| Go | 30.6 s; 49.4 s; 74.7 s | 53.70-57.07 KB | 0.00%, 0.00%, 0.00% |
| Bun | 24.5 s; 99,998 in 56 s; 99,996 in 55 s | 0.86-0.87 KB | 0.39%, 0.19%, 0.39% |
| Node | 96,599 in 57 s; 91,294 in 125 s; 98,976 in 132 s | - | - |
| Phoenix | 88,163 in 72 s; 96,909 in 124 s; 97,157 in 121 s | - | - |

**Idle, 50,000 subscribed sockets held 10 s** (every run; connect time to all, footprint per socket, idle CPU in % of one core)

| | connect, each run | footprint / socket | idle CPU |
|---|---|--:|--:|
| Rusp | 10.4 s | 0.88 KB | 10.69% |
| Rusp-noping | 9.6 s | 0.86 KB | 0.69% |
| C | 6.4 s | 0.25 KB | 0.00% |
| Rust | 24.8 s | 132.46 KB | 0.00% |
| Go | 8.7 s | 54.84 KB | 0.00% |
| Bun | 7.7 s | 0.88 KB | 0.23% |
| Node | 48,638 in 16 s | - | - |
| Phoenix | 13.6 s | 23.48 KB | 11.91% |

**Fan-out, 10,000 subscribers on one channel** (delivered, p50 / p99 delivery latency, server CPU)

| | 1/s (10,000 deliveries/s) | 10/s (100,000 deliveries/s) | 100/s (1,000,000 deliveries/s) |
|---|---|---|---|
| Rusp | 100.0%, 49 ms / 168 ms, 7% | 100.0%, 246 ms / 786 ms, 22% | 100.0%, 28.31 s / 38.80 s, 17% |
| Rusp-noping | 100.0%, 52 ms / 655 ms, 5% | 100.0%, 90 ms / 672 ms, 44% | 100.0%, 1.38 s / 18.87 s, 52% |
| C | 100.0%, 44 ms / 180 ms, 7% | 100.0%, 76 ms / 1.25 s, 56% | 87.87%, 1.03 s / 7.21 s, 19% |
| Rust | 100.0%, 74 ms / 344 ms, 20% | 100.0%, 557 ms / 1.70 s, 76% | 100.0%, 28.84 s / 52.43 s, 102% |
| Go | 100.0%, 49 ms / 197 ms, 11% | 100.0%, 721 ms / 5.51 s, 50% | 10.91%, 18.87 s / 24.64 s, -16% |
| Bun | 100.0%, 49 ms / 147 ms, 5% | 100.0%, 258 ms / 557 ms, 20% | 100.0%, 1.77 s / 3.34 s, 19% |
| Node | 100.0%, 51 ms / 139 ms, 7% | 100.0%, 7.86 s / 15.20 s, 32% | 21.48%, 37.75 s / 73.40 s, 26% |
| Phoenix | 100.0%, 62 ms / 287 ms, 16% | 100.0%, 1.93 s / 6.29 s, 77% | 85.08%, 71.30 s / 142.61 s, 83% |

**Fan-out, 50,000 subscribers on one channel** (delivered, p50 / p99 delivery latency, server CPU)

| | 1/s (50,000 deliveries/s) | 10/s (500,000 deliveries/s) |
|---|---|---|
| Rusp | 100.0%, 6.16 s / 11.80 s, 15% | 100.0%, 19.92 s / 27.79 s, 28% |
| Rusp-noping | 100.0%, 4.85 s / 17.30 s, 8% | 100.0%, 7.21 s / 23.59 s, 8% |
| C | 100.0%, 4.72 s / 10.49 s, 19% | 99.87%, 8.39 s / 12.32 s, 13% |
| Rust | 100.0%, 2.00 s / 4.72 s, 51% | 100.0%, 25.69 s / 56.62 s, 47% |
| Go | 100.0%, 27.79 s / 33.03 s, 26% | 81.74%, 142.61 s / 285.21 s, -6% |
| Bun | 100.0%, 852 ms / 2.00 s, 18% | 100.0%, 1.57 s / 2.88 s, 19% |
| Phoenix | 100.0%, 4.46 s / 7.60 s, 49% | 100.0%, 69.21 s / 142.61 s, 55% |

**Many channels, 50,000 subscribers in 500 rooms, 100 broadcasts/s** (10,000 deliveries/s)

| | p50 | p99 | to all (median) | CPU |
|---|--:|--:|--:|--:|
| Rusp | 1.6 ms | 26 ms | 2.5 ms | 19% |
| Rusp-noping | 1.6 ms | 18 ms | 2.1 ms | 10% |
| C | not supported as written (one fixed stream) | | | |
| Rust | not supported as written (one fixed stream) | | | |
| Go | not supported as written (one fixed stream) | | | |
| Bun | not supported as written (one fixed stream) | | | |
| Node | not supported as written (one fixed stream) | | | |
| Phoenix | not supported as written (one fixed stream) | | | |

**HTTP keep-alive, 10,000 connections** (closed loop, 10 s)

| | connected | req/s | p50 | p99 | CPU |
|---|--:|--:|--:|--:|--:|
| Rusp | 10,000 | 41,120 | 270 ms | 655 ms | 49% |
| Rusp-static | 10,000 | 46,099 | 233 ms | 655 ms | 55% |
| C | 10,000 | 26,207 | 360 ms | 819 ms | 18% |
| Rust | 10,000 | 39,002 | 250 ms | 983 ms | 51% |
| Go | 10,000 | 40,591 | 242 ms | 688 ms | 57% |
| Go net/http | 10,000 | 35,487 | 279 ms | 705 ms | 71% |
| Bun | 9,975 | - | - | - | - |
| Phoenix | 9,521 | - | - | - | - |

**HTTP keep-alive, 50,000 connections** (closed loop, 10 s)

| | connected | req/s | p50 | p99 | CPU |
|---|--:|--:|--:|--:|--:|
| Rusp | 49,991 | 19,234 | 7.73 s | 23.59 s | 45% |
| Rusp-static | 50,000 | 17,445 | 7.73 s | 19.40 s | 44% |
| C | 49,970 | 8,124 | 4.33 s | 7.47 s | 9% |
| Rust | 48,873 | - | - | - | - |
| Go | 49,967 | 24,325 | 2.16 s | 7.21 s | 70% |
| Go net/http | 49,078 | - | - | - | - |
| Bun | 48,664 | - | - | - | - |
| Phoenix | 37,834 | - | - | - | - |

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
   sweep slices it skipped); with `RUSP_WS_IDLE_TIMEOUT_MS=0` a loop
   holding only WebSockets sweeps the list of sockets that blocked on a
   write instead of its table (with the idle timeout on -- the default
   since master's WebSocket idle timeout, 60 s -- every socket is still
   looked at once a second). The idle-CPU rows above were measured before
   that merge, with the shortcut active.

10. **Fan-out lost in the kernel, not the server.** Fan-out to 50,000
   subscribers had p99 6-35 s at 1 broadcast/s with the server at 26-29%
   CPU. `RUSP_IO_STATS=1` (once a second per loop: shared writes,
   EAGAIN, ENOBUFS, retries) showed every write succeeding at once; the
   harness's new loopback counter (lo0 Opkts - Ipkts per publishing
   window) showed 922-1,660 packets dropped per run against Bun's 16: the
   active workers wrote 50,000 one-packet frames at the same moment and
   overran loopback's input queue (`net.link.generic.system.rcvq_maxlen`
   256); each dropped socket waited out TCP's retransmission timer. Each
   loop now sends a shared frame to `RUSP_FANOUT_BURST` (512) sockets per
   pass and keeps the rest corked for a pass 1 ms later (frames that
   queue meanwhile leave together). Same lock run, as written, 22:26 UTC+1:

   | 50k subscribers | @1/s delivered, p50 / p99 | @10/s delivered, p50 / p99 | lo0 drops |
   |---|---|---|--:|
   | Rusp | 100%, 0.80 s / 2.69 s | 100%, 1.00 s / 3.15 s | 26 |
   | Rusp-noping | 100%, 0.87 s / 2.88 s | 100%, 1.11 s / 3.21 s | 5 |
   | Bun | 91.2%, 2.49 s / 12.58 s | 92.9%, 1.25 s / 2.75 s | 189 |
   | C | 100%, 1.84 s / 5.90 s | 45.8%, 12.6 s / 24.1 s | 222 |
   | Go | 100%, 11.3 s / 15.5 s | 8.2%, 6.7 s / 19.9 s | 425 |

   Burst sweep (Rusp-noping): 512 -> p99 1.25 s @1/s, 6.16 s @10/s;
   128 -> 4.98 s / 14.9 s; 32 -> 7.60 s / 16.0 s (no drops, but too slow);
   unpaced -> 6.0-35.7 s / 47-73 s.

   Smaller fan-outs and echo, pacing off (`RUSP_FANOUT_BURST=0`) against
   on (512), alternating in one lock run (load average ~300, so single
   cells move a lot): bench/ws_run.rb echo 26,694 / 25,591 msg/s off,
   34,242 / 18,975 on (p99 55-81 ms either way); fan-out to 100 and
   1,000 subscribers 87-260k deliveries/s both ways; scale_run fan-out to
   1,000 at 10/s p99 234 ms off, 25 ms on; to 10,000 at 1, 10, 100/s p99
   188 ms / 721 ms / 6.03 s off, 180 ms / 541 ms / 4.33 s on (and 100% of
   the 100/s messages delivered on, 99.99% off). Subscriptions that the
   10,000-client cells of ws_run lost (close 1006) happened with pacing
   off and on alike at that load.

## Still open

Where Rusp still loses (rivals as written, same harness, same day):

| | best | Rusp | why |
|---|---|---|---|
| Memory per idle socket | C 0.24-0.29 KB | 0.65 KB since round 5 of performance-websockets.md (was 0.79-0.92; Bun 0.87) | ~380 B of objects per subscriber (Connection 144 B, CableConnection 112 B, Channel 128 B, collector headers included) plus stream slots, fd tables and the collector's headroom; C keeps a 0.2 KB struct |
| Idle CPU, 100k sockets | C 0.00% | 0.10-0.36% after item 9 (1.42% before; pings off), Bun 0.19-0.39% | the supervisor polls 20 times a second and each worker still wakes once a second; C blocks in the poller |
| Connect, 100k | fastest in 2 of 3 all-server runs (9.1 s, 19.8 s) | C took the other (9.8 s against 23.1 s) | both top servers sit at the client's ceiling, ~10,000/s with 8 processes |
| Connect, 50k | C 6.4 s | 9.6-10.4 s (Bun 7.7, Go 8.7) | one run |
| 100k connect with pings on | (rivals send no heartbeat) | 99.95-100% in 47-84 s; pings off 100% in 9 s | stuck connections sit in TCP retransmission: the server holds unacked bytes (Send-Q 79) while the client's Recv-Q is empty -- loopback segments dropped under mbuf pressure; the pings add ~20,000 segments/s at the end of the storm. Under the same load Node held 96,599, Phoenix 88,163, Rust 99,857 |
| Fan-out 50k, p99 | fixed (item 10): Rusp 2.69 s / 3.15 s, all delivered | Bun 12.6 s / 2.75 s with 91-93% delivered in the same run | loopback input-queue drops from simultaneous bursts; paced now |
| HTTP keep-alive 50k, p99 | Go fasthttp 7.2 s | 23.6 s (Rusp-static 19.4 s) | not elastic (static is as slow): connections land unevenly on the workers (452-1,464 per worker at 10k, static), so the busiest worker's connections wait. Balancing needs per-worker counts shared between processes |
| Fan-out 10k @100/s with pings on | Rusp-noping, Bun | p50 28 s in one run (noping 1.4 s) | one sample at load ~300; repeat before reading anything into it |

* **The client is not the limit at 100k** in this harness with 8
  processes: 4, 16 and 32 client processes were tried (results in the
  JSONL); 32 made every server slower on 8 cores.
