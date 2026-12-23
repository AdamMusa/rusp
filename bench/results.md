# Benchmark results

Apple M2, 8 cores, 27.0.1. Load generator `bench/loadgen` on the same machine, 64 keep-alive connections, 5s per cell after a 1s warm-up. Generated 2026-12-23 04:03 UTC. CPU is all of the server's processes (user + system), per request; (user) is the part spent outside the kernel.

## No pipelining (one request in flight per connection)

| Server | `/` req/s | `/json` req/s | `/users/42` req/s | `/` µs CPU/req (user) | `/json` µs CPU/req (user) | `/users/42` µs CPU/req (user) | p99 `/json` |
|---|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 112,661 | 114,076 | 114,411 | 14.38 (1.97) | 14.45 (2.15) | 14.76 (2.83) | 795.417µs |
| C (kqueue, hand-written) | 133,866 | 133,964 | 133,340 | 6.50 (0.46) | 6.52 (0.47) | 6.64 (0.60) | 582.458µs |
| Go fasthttp | 105,524 | 104,001 | 105,237 | 26.04 (4.44) | 27.45 (5.54) | 27.11 (5.83) | 831.459µs |
| Rust actix-web | 106,962 | 106,760 | 105,632 | 20.01 (4.32) | 21.11 (5.34) | 22.33 (6.23) | 746.125µs |
| Go net/http | 121,489 | 124,107 | 112,475 | 21.29 (7.37) | 20.76 (7.79) | 25.18 (9.26) | 1.66525ms |
| Bun (1 process) | 121,568 | 126,143 | 128,264 | 7.98 (1.55) | 7.73 (1.60) | 7.72 (1.64) | 972.584µs |

## Pipelined, 16 requests in flight per connection

| Server | `/` req/s | `/json` req/s | `/users/42` req/s | `/` µs CPU/req (user) | `/json` µs CPU/req (user) | `/users/42` µs CPU/req (user) | p99 `/json` |
|---|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 1,683,813 | 1,664,162 | 1,624,203 | 1.53 (0.68) | 1.66 (0.81) | 2.15 (1.28) | 1.728292ms |
| C (kqueue, hand-written) | 1,937,005 | 1,913,185 | 1,550,017 | 0.51 (0.19) | 0.51 (0.21) | 0.64 (0.36) | 1.041958ms |
| Go fasthttp | 1,628,479 | 1,516,351 | 1,419,289 | 1.94 (0.68) | 2.70 (1.52) | 3.07 (1.89) | 2.966667ms |
| Rust actix-web | 1,664,435 | 1,668,553 | 1,257,767 | 2.39 (1.37) | 2.96 (2.06) | 3.77 (2.95) | 5.902958ms |
| Go net/http | 266,440 | 242,117 | 229,560 | 13.49 (6.04) | 14.74 (7.17) | 15.11 (7.63) | 20.699917ms |
| Bun (1 process) | 269,948 | 260,901 | 249,414 | 3.73 (1.18) | 3.86 (1.28) | 4.04 (1.38) | 7.638583ms |

## Footprint

| Server | Binary | Startup to first accept | RSS idle | RSS under load |
|---|--:|--:|--:|--:|
| Facet (Spinel) | 2.7 MB | 157 ms | 28.8 MB | 56.9 MB |
| C (kqueue, hand-written) | 0.0 MB | 62 ms | 1.7 MB | 3.3 MB |
| Go fasthttp | 7.9 MB | 62 ms | 10.4 MB | 25.1 MB |
| Rust actix-web | 2.6 MB | 63 ms | 4.4 MB | 9.3 MB |
| Go net/http | 7.6 MB | 67 ms | 9.8 MB | 26.2 MB |
| Bun (1 process) | 132.3 MB | 118 ms | 12.4 MB | 27.8 MB |

Errors across all runs: 0.
