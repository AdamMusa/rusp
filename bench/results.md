# Benchmark results

Apple M2, 8 cores, 27.0.1. Load generator `bench/loadgen` on the same machine, 64 keep-alive connections, 5s per cell after a 1s warm-up. Generated 2026-12-24 05:43 UTC. CPU is all of the server's processes (user + system), per request; (user) is the part spent outside the kernel.

## No pipelining (one request in flight per connection)

| Server | `/` req/s | `/json` req/s | `/users/42` req/s | `/` µs CPU/req (user) | `/json` µs CPU/req (user) | `/users/42` µs CPU/req (user) | p99 `/json` |
|---|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 90,203 | 112,934 | 109,046 | 13.52 (2.11) | 13.44 (2.60) | 17.90 (4.33) | 3.902625ms |
| C (kqueue, hand-written) | 130,051 | 118,814 | 100,042 | 11.47 (0.69) | 12.11 (0.72) | 15.44 (1.08) | 1.460583ms |
| Go fasthttp | 93,204 | 91,447 | 96,307 | 21.82 (3.84) | 23.36 (5.16) | 21.87 (5.07) | 1.379667ms |
| Rust actix-web | 107,936 | 104,795 | 107,851 | 18.00 (3.86) | 19.47 (4.56) | 19.52 (5.13) | 1.66025ms |
| Go net/http | 77,355 | 73,360 | 78,974 | 20.62 (7.97) | 22.15 (9.04) | 21.79 (9.15) | 8.926334ms |
| Bun (1 process) | 57,549 | 49,294 | 71,314 | 10.69 (2.14) | 12.41 (2.57) | 11.26 (2.57) | 18.010625ms |
| Phoenix (Bandit) | 55,624 | 61,259 | 72,624 | 31.76 (20.28) | 34.88 (22.53) | 36.05 (23.36) | 12.224ms |

## Pipelined, 16 requests in flight per connection

| Server | `/` req/s | `/json` req/s | `/users/42` req/s | `/` µs CPU/req (user) | `/json` µs CPU/req (user) | `/users/42` µs CPU/req (user) | p99 `/json` |
|---|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 1,631,618 | 1,590,546 | 1,346,303 | 1.70 (0.81) | 1.84 (1.03) | 2.01 (1.36) | 6.502542ms |
| C (kqueue, hand-written) | 1,869,232 | 1,705,603 | 1,657,408 | 1.09 (0.28) | 1.17 (0.32) | 1.45 (0.55) | 3.32475ms |
| Go fasthttp | 1,738,081 | 1,365,018 | 1,205,306 | 1.50 (0.57) | 2.52 (1.54) | 2.81 (1.85) | 5.333416ms |
| Rust actix-web | 1,606,353 | 1,410,449 | 1,143,415 | 2.01 (1.20) | 2.75 (1.94) | 3.57 (2.77) | 11.256584ms |
| Go net/http | 144,604 | 160,566 | 153,158 | 14.05 (6.92) | 15.03 (7.82) | 15.35 (8.27) | 33.442083ms |
| Bun (1 process) | 103,752 | 50,950 | 102,009 | 6.67 (1.78) | 6.93 (1.90) | 6.58 (1.96) | 104.947875ms |
| Phoenix (Bandit) | 121,529 | 114,239 | 116,461 | 24.70 (17.38) | 26.16 (18.70) | 27.09 (19.51) | 114.891541ms |

## High concurrency (`/json`, one request in flight per connection)

| Server | 1,000 conns req/s | µs CPU/req (user) | p99 | 10,000 conns req/s | µs CPU/req (user) | p99 |
|---|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 88,215 | 17.48 (3.74) | 16.058917ms | 20,351 | 34.48 (8.76) | 2.232784s |
| C (kqueue, hand-written) | 73,661 | 16.18 (1.13) | 18.229917ms | 20,446 | 25.11 (1.79) | 2.227333833s |
| Go fasthttp | 93,401 | 21.98 (5.44) | 14.36475ms | 23,495 | 42.63 (10.78) | 2.307322583s |
| Rust actix-web | 83,339 | 20.02 (4.70) | 34.915583ms | 30,930 | 24.63 (5.12) | 1.960789333s |
| Go net/http | 86,261 | 28.19 (11.69) | 26.327708ms | 29,586 | 48.33 (14.03) | 1.989100208s |
| Bun (1 process) | 70,748 | 10.95 (2.57) | 44.466291ms | 36,277 | 10.47 (2.80) | 1.0349675s |
| Phoenix (Bandit) | 82,296 | 39.11 (24.38) | 76.376458ms | 11,925 | 85.51 (52.59) | 2.004609709s |

## Footprint

RSS sums every process of the server (shared pages once per process); footprint is macOS phys_footprint, the private dirty + compressed memory each process is charged for (bench/mem.rb).

| Server | Binary | Startup to first response | RSS idle | RSS under load (64 conns) | Footprint idle | Footprint under load (64 conns) |
|---|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 2.6 MB | 116 ms | 36.2 MB | 42.3 MB | 23.4 MB | 33.9 MB |
| C (kqueue, hand-written) | 0.0 MB | 23 ms | 2.0 MB | 3.0 MB | 1.5 MB | 3.2 MB |
| Go fasthttp | 7.9 MB | 23 ms | 10.2 MB | 24.7 MB | 4.0 MB | 15.1 MB |
| Rust actix-web | 2.6 MB | 11 ms | 4.4 MB | 8.7 MB | 2.8 MB | 8.2 MB |
| Go net/http | 7.6 MB | 25 ms | 10.0 MB | 22.7 MB | 3.7 MB | 16.2 MB |
| Bun (1 process) | 132.3 MB | 59 ms | 13.1 MB | 30.1 MB | 4.8 MB | 10.2 MB |
| Phoenix (Bandit) | 22.7 MB | 1065 ms | 12.7 MB | 44.1 MB | 97.5 MB | 117.9 MB |

Errors across all runs: 22975.
