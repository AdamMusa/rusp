# Benchmark results

Apple M2, 8 cores, 27.0.1. Load generator `bench/loadgen` on the same machine, 64 keep-alive connections, 5s per cell after a 1s warm-up. Generated 2026-12-23 08:38 UTC. CPU is all of the server's processes (user + system), per request; (user) is the part spent outside the kernel.

## No pipelining (one request in flight per connection)

| Server | `/` req/s | `/json` req/s | `/users/42` req/s | `/` µs CPU/req (user) | `/json` µs CPU/req (user) | `/users/42` µs CPU/req (user) | p99 `/json` |
|---|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 117,258 | 117,680 | 121,079 | 13.49 (1.69) | 13.79 (2.07) | 12.65 (2.38) | 670.25µs |
| C (kqueue, hand-written) | 117,939 | 111,833 | 116,509 | 11.74 (0.71) | 13.58 (0.80) | 13.32 (0.99) | 697.208µs |
| Go fasthttp | 107,320 | 108,536 | 105,130 | 25.07 (4.24) | 25.18 (5.16) | 26.74 (5.72) | 841.875µs |
| Rust actix-web | 107,418 | 106,742 | 105,549 | 19.95 (4.34) | 21.23 (5.32) | 22.42 (6.28) | 727.792µs |
| Go net/http | 97,368 | 98,306 | 96,348 | 33.00 (10.00) | 33.62 (10.83) | 34.32 (11.47) | 1.517709ms |
| Bun (1 process) | 132,701 | 132,711 | 132,202 | 7.44 (1.49) | 7.50 (1.56) | 7.54 (1.63) | 751.334µs |
| Phoenix (Bandit) | 104,310 | 102,968 | 103,333 | 47.05 (26.30) | 48.28 (27.76) | 46.40 (27.34) | 1.87875ms |

## Pipelined, 16 requests in flight per connection

| Server | `/` req/s | `/json` req/s | `/users/42` req/s | `/` µs CPU/req (user) | `/json` µs CPU/req (user) | `/users/42` µs CPU/req (user) | p99 `/json` |
|---|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 1,704,077 | 1,687,726 | 1,611,777 | 1.37 (0.56) | 1.55 (0.76) | 2.16 (1.30) | 1.686667ms |
| C (kqueue, hand-written) | 1,773,680 | 1,743,026 | 1,710,425 | 1.13 (0.28) | 1.20 (0.31) | 1.42 (0.51) | 754.792µs |
| Go fasthttp | 1,663,433 | 1,502,850 | 1,393,941 | 1.85 (0.66) | 2.65 (1.52) | 3.15 (1.95) | 3.320333ms |
| Rust actix-web | 1,711,372 | 1,603,306 | 1,356,268 | 2.36 (1.37) | 2.90 (2.04) | 4.03 (3.18) | 6.572667ms |
| Go net/http | 231,176 | 234,403 | 229,830 | 16.79 (7.14) | 17.35 (8.03) | 18.32 (8.70) | 13.844292ms |
| Bun (1 process) | 267,574 | 262,601 | 251,943 | 3.75 (1.19) | 3.84 (1.27) | 4.00 (1.38) | 7.580292ms |
| Phoenix (Bandit) | 185,516 | 178,824 | 175,468 | 26.26 (17.84) | 27.36 (19.09) | 28.41 (20.02) | 30.589708ms |

## Footprint

Memory re-measured 2026-12-23 23:57 UTC with the current build (the throughput tables above are from the earlier run; the machine was shared, load average 20–80, so this run's own throughput was not kept).

RSS sums every process of the server (shared pages once per process); footprint is macOS phys_footprint, the private dirty + compressed memory each process is charged for (bench/mem.rb).

| Server | Binary | Startup to first accept | RSS idle | RSS under load | Footprint idle | Footprint under load |
|---|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 2.2 MB | 122 ms | 27.7 MB | 41.7 MB | 17.6 MB | 36.3 MB |
| C (kqueue, hand-written) | 0.0 MB | 58 ms | 1.7 MB | 3.4 MB | 1.3 MB | 3.6 MB |
| Go fasthttp | 7.9 MB | 59 ms | 10.4 MB | 71.7 MB | 4.3 MB | 18.1 MB |
| Rust actix-web | 2.6 MB | 56 ms | 4.4 MB | 8.5 MB | 2.7 MB | 7.5 MB |
| Go net/http | 7.6 MB | 63 ms | 9.6 MB | 28.7 MB | 3.5 MB | 14.8 MB |
| Bun (1 process) | 132.3 MB | 119 ms | 12.3 MB | 28.5 MB | 4.5 MB | 11.0 MB |
| Phoenix (Bandit) | 22.7 MB | 1493 ms | 160.5 MB | 94.9 MB | 150.4 MB | 177.1 MB |

Errors across all runs: 0.
