# Benchmark results

Apple M2, 8 cores, 27.0.1. Load generator `bench/loadgen` on the same machine, 64 keep-alive connections, 5s per cell after a 1s warm-up. Generated 2026-12-22 23:08 UTC. CPU is all of the server's processes (user + system), per request; (user) is the part spent outside the kernel.

## No pipelining (one request in flight per connection)

| Server | `/` req/s | `/json` req/s | `/users/42` req/s | `/` µs CPU/req (user) | `/json` µs CPU/req (user) | `/users/42` µs CPU/req (user) | p99 `/json` |
|---|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 103,322 | 100,697 | 105,935 | 14.87 (2.11) | 15.34 (2.33) | 17.09 (3.29) | 10.368792ms |
| C (kqueue, hand-written) | 112,351 | 109,356 | 110,263 | 13.69 (0.77) | 13.76 (0.76) | 14.16 (1.01) | 4.474875ms |
| Go fasthttp | 107,003 | 106,841 | 106,368 | 18.99 (3.13) | 19.55 (4.13) | 19.95 (4.50) | 1.5ms |
| Rust actix-web | 108,866 | 105,925 | 105,616 | 18.14 (3.98) | 19.26 (4.61) | 20.14 (5.57) | 4.708416ms |
| Go net/http | 97,069 | 95,370 | 93,193 | 24.00 (8.83) | 25.51 (9.93) | 25.93 (10.52) | 2.942208ms |
| Bun (1 process) | 63,087 | 76,799 | 71,822 | 11.20 (2.14) | 11.96 (2.52) | 12.28 (2.83) | 2.298833ms |

## Pipelined, 16 requests in flight per connection

| Server | `/` req/s | `/json` req/s | `/users/42` req/s | `/` µs CPU/req (user) | `/json` µs CPU/req (user) | `/users/42` µs CPU/req (user) | p99 `/json` |
|---|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 1,450,533 | 1,354,032 | 1,231,301 | 1.68 (0.80) | 1.80 (0.94) | 2.22 (1.40) | 15.314ms |
| C (kqueue, hand-written) | 1,636,252 | 1,617,713 | 1,445,838 | 1.19 (0.30) | 1.21 (0.32) | 1.44 (0.54) | 9.514792ms |
| Go fasthttp | 1,648,511 | 1,105,403 | 995,928 | 1.47 (0.57) | 2.65 (1.64) | 2.92 (1.93) | 7.502709ms |
| Rust actix-web | 1,362,849 | 1,235,797 | 992,240 | 2.10 (1.25) | 2.52 (1.74) | 3.47 (2.65) | 11.41775ms |
| Go net/http | 191,420 | 177,874 | 160,898 | 14.41 (6.97) | 15.15 (7.88) | 16.96 (9.02) | 28.687209ms |
| Bun (1 process) | 86,995 | 84,775 | 86,527 | 5.94 (1.51) | 6.19 (1.65) | 6.06 (1.81) | 72.643416ms |

## Footprint

| Server | Binary | Startup to first accept | RSS idle | RSS under load |
|---|--:|--:|--:|--:|
| Facet (Spinel) | 2.6 MB | 82 ms | 26.2 MB | 58.2 MB |
| C (kqueue, hand-written) | 0.0 MB | 56 ms | 1.7 MB | 3.5 MB |
| Go fasthttp | 7.9 MB | 217 ms | 10.3 MB | 30.0 MB |
| Rust actix-web | 2.6 MB | 111 ms | 4.4 MB | 9.6 MB |
| Go net/http | 7.6 MB | 215 ms | 9.7 MB | 23.7 MB |
| Bun (1 process) | 132.3 MB | 115 ms | 12.4 MB | 27.6 MB |

Errors across all runs: 0.
