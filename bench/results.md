# Benchmark results

Apple M2, 8 cores, 27.0.1. Load generator `bench/loadgen` on the same machine, 64 keep-alive connections, 5s per cell after a 1s warm-up. Generated 2026-12-24 11:38 UTC. CPU is all of the server's processes (user + system), per request; (user) is the part spent outside the kernel.

## No pipelining (one request in flight per connection)

| Server | `/` req/s | `/json` req/s | `/users/42` req/s | `/` µs CPU/req (user) | `/json` µs CPU/req (user) | `/users/42` µs CPU/req (user) | p99 `/json` |
|---|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 70,399 | 91,370 | 95,242 | 11.27 (1.63) | 12.60 (2.06) | 12.91 (2.62) | 10.082708ms |
| C (kqueue, hand-written) | 119,918 | 102,033 | 107,903 | 10.56 (0.68) | 11.56 (0.69) | 12.02 (0.91) | 5.786833ms |
| Go fasthttp | 95,921 | 107,227 | 82,611 | 13.80 (2.29) | 14.96 (3.45) | 18.08 (4.80) | 3.06425ms |
| Rust actix-web | 92,593 | 95,732 | 111,906 | 20.18 (4.07) | 21.05 (5.05) | 18.38 (4.93) | 2.569708ms |
| Go net/http | 101,381 | 78,676 | 75,932 | 24.38 (8.66) | 22.79 (9.09) | 21.33 (9.11) | 8.512583ms |
| Bun (1 process) | 39,043 | 34,885 | 31,184 | 11.87 (2.30) | 12.71 (2.63) | 13.41 (3.10) | 26.105209ms |
| Phoenix (Bandit) | 88,612 | 83,331 | 83,754 | 37.64 (22.63) | 38.96 (24.18) | 39.02 (24.72) | 10.677292ms |

## Pipelined, 16 requests in flight per connection

| Server | `/` req/s | `/json` req/s | `/users/42` req/s | `/` µs CPU/req (user) | `/json` µs CPU/req (user) | `/users/42` µs CPU/req (user) | p99 `/json` |
|---|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 1,316,287 | 1,466,583 | 1,311,002 | 1.27 (0.58) | 1.66 (0.83) | 2.06 (1.25) | 7.573583ms |
| C (kqueue, hand-written) | 1,700,974 | 1,513,049 | 1,240,101 | 0.87 (0.25) | 0.84 (0.25) | 1.19 (0.47) | 8.372166ms |
| Go fasthttp | 1,579,420 | 1,182,472 | 1,142,335 | 1.38 (0.54) | 2.32 (1.45) | 2.62 (1.72) | 7.747ms |
| Rust actix-web | 1,441,490 | 1,196,890 | 921,794 | 2.07 (1.24) | 2.60 (1.81) | 3.46 (2.66) | 19.903083ms |
| Go net/http | 152,293 | 136,909 | 134,370 | 13.09 (6.46) | 14.27 (7.60) | 15.26 (8.22) | 45.011625ms |
| Bun (1 process) | 48,286 | 51,397 | 48,372 | 6.86 (1.79) | 6.81 (1.85) | 7.23 (2.14) | 92.355125ms |
| Phoenix (Bandit) | 135,292 | 135,382 | 132,595 | 25.00 (17.36) | 26.14 (18.56) | 27.07 (19.43) | 75.01625ms |

## High concurrency (`/json`, one request in flight per connection)

| Server | 1,000 conns req/s | µs CPU/req (user) | p99 | 10,000 conns req/s | µs CPU/req (user) | p99 |
|---|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 61,267 | 11.56 (2.07) | 124.661292ms | 25,006 | 17.00 (3.40) | 2.185309791s |
| C (kqueue, hand-written) | 73,920 | 16.17 (1.10) | 69.486667ms | 26,358 | 14.73 (1.07) | 2.26315075s |
| Go fasthttp | 75,348 | 23.97 (5.98) | 18.866625ms | 20,706 | 33.87 (7.24) | 2.418521958s |
| Rust actix-web | 72,952 | 21.70 (5.19) | 20.620584ms | 21,391 | 19.17 (4.75) | 2.013375917s |
| Go net/http | 80,883 | 29.26 (12.13) | 31.8275ms | 28,976 | 43.71 (12.25) | 1.820745792s |
| Bun (1 process) | 80,822 | 11.38 (2.64) | 28.701459ms | 23,567 | 12.80 (3.61) | 1.798382291s |
| Phoenix (Bandit) | 84,542 | 38.60 (24.25) | 72.125542ms | 23,402 | 58.32 (36.96) | 1.830052125s |

## Footprint

RSS sums every process of the server (shared pages once per process); footprint is macOS phys_footprint, the private dirty + compressed memory each process is charged for (bench/mem.rb).

Startup: from spawn to the first answered request, the second start of the binary (the first one, untimed, pays macOS's code-signature check), polled every 0.2 ms. RSS / footprint 15 s after load: once the 64-connection cells are over.

| Server | Binary | Startup to first response | RSS idle | RSS under load (64 conns) | RSS 15 s after load | Footprint idle | Footprint under load (64 conns) | Footprint 15 s after load |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 2.3 MB | 13.1 ms | 7.8 MB | 35.7 MB | 6.1 MB | 4.2 MB | 24.1 MB | 5.3 MB |
| C (kqueue, hand-written) | 0.0 MB | 9.6 ms | 1.9 MB | 3.4 MB | 3.2 MB | 1.5 MB | 3.0 MB | 3.0 MB |
| Go fasthttp | 7.9 MB | 9.1 ms | 10.2 MB | 58.9 MB | 34.7 MB | 4.0 MB | 31.6 MB | 31.6 MB |
| Rust actix-web | 2.6 MB | 23.7 ms | 4.4 MB | 8.1 MB | 5.4 MB | 2.8 MB | 7.6 MB | 7.6 MB |
| Go net/http | 7.6 MB | 46.2 ms | 10.0 MB | 23.8 MB | 15.0 MB | 3.7 MB | 19.1 MB | 19.1 MB |
| Bun (1 process) | 132.3 MB | 28.4 ms | 13.1 MB | 28.3 MB | 28.3 MB | 4.8 MB | 8.1 MB | 5.9 MB |
| Phoenix (Bandit) | 22.7 MB | 980.7 ms | 85.8 MB | 50.3 MB | 13.1 MB | 132.9 MB | 159.4 MB | 135.7 MB |

Errors across all runs: 12074.
