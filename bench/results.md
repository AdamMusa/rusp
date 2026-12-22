# Benchmark results

Apple M2, 8 cores, 27.0.1. Load generator `bench/loadgen` on the same machine, 64 keep-alive connections, 5s per cell after a 1s warm-up. Generated 2026-12-22 14:54 UTC.

## No pipelining (one request in flight per connection)

| Server | `/` req/s | `/json` req/s | `/users/42` req/s | `/` µs CPU/req | `/json` µs CPU/req | `/users/42` µs CPU/req | p99 `/json` |
|---|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 100,210 | 101,059 | 102,960 | 16.86 | 17.73 | 19.44 | 1.439ms |
| C (kqueue, hand-written) | 116,602 | 110,579 | 116,618 | 7.62 | 7.99 | 7.66 | 1.259708ms |
| Go fasthttp | 102,369 | 100,070 | 100,577 | 21.82 | 23.78 | 23.76 | 1.295375ms |
| Rust actix-web | 98,541 | 98,030 | 99,545 | 20.50 | 21.05 | 21.92 | 1.246167ms |
| Go net/http | 95,802 | 95,655 | 96,471 | 28.01 | 27.49 | 28.23 | 2.551375ms |

## Pipelined, 16 requests in flight per connection

| Server | `/` req/s | `/json` req/s | `/users/42` req/s | `/` µs CPU/req | `/json` µs CPU/req | `/users/42` µs CPU/req | p99 `/json` |
|---|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 1,336,530 | 1,358,734 | 1,261,249 | 2.08 | 2.16 | 3.24 | 7.361875ms |
| C (kqueue, hand-written) | 1,427,748 | 1,399,256 | 1,246,170 | 0.63 | 0.65 | 0.73 | 1.476375ms |
| Go fasthttp | 1,593,906 | 1,184,623 | 1,067,319 | 1.65 | 2.84 | 3.29 | 5.821917ms |
| Rust actix-web | 1,597,080 | 1,427,399 | 1,177,363 | 2.26 | 2.75 | 3.65 | 8.288167ms |
| Go net/http | 218,452 | 180,510 | 196,665 | 15.71 | 18.49 | 18.74 | 30.740834ms |

## Footprint

| Server | Binary | Startup to first accept | RSS idle | RSS under load |
|---|--:|--:|--:|--:|
| Facet (Spinel) | 2.0 MB | 59 ms | 124.2 MB | 66.7 MB |
| C (kqueue, hand-written) | 0.0 MB | 63 ms | 1.7 MB | 3.3 MB |
| Go fasthttp | 7.9 MB | 65 ms | 10.0 MB | 33.0 MB |
| Rust actix-web | 2.6 MB | 59 ms | 4.4 MB | 9.7 MB |
| Go net/http | 7.6 MB | 65 ms | 9.7 MB | 24.8 MB |

Errors across all runs: 0.
