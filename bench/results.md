# Benchmark results

Apple M2, 8 cores, 27.0.1. Load generator `bench/loadgen` on the same machine, 64 keep-alive connections, 5s per cell after a 1s warm-up. Generated 2026-12-22 15:22 UTC.

## No pipelining (one request in flight per connection)

| Server | `/` req/s | `/json` req/s | `/users/42` req/s | `/` µs CPU/req | `/json` µs CPU/req | `/users/42` µs CPU/req | p99 `/json` |
|---|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 113,454 | 111,847 | 111,704 | 14.76 | 15.56 | 17.38 | 1.114292ms |
| C (kqueue, hand-written) | 123,379 | 118,257 | 118,965 | 7.06 | 7.37 | 7.50 | 1.039667ms |
| Go fasthttp | 112,011 | 123,349 | 120,070 | 19.80 | 18.23 | 18.71 | 1.127542ms |
| Rust actix-web | 99,411 | 98,484 | 99,923 | 20.32 | 21.20 | 21.13 | 1.512375ms |
| Go net/http | 101,582 | 98,707 | 96,497 | 25.17 | 26.63 | 28.45 | 2.482417ms |

## Pipelined, 16 requests in flight per connection

| Server | `/` req/s | `/json` req/s | `/users/42` req/s | `/` µs CPU/req | `/json` µs CPU/req | `/users/42` µs CPU/req | p99 `/json` |
|---|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 1,575,455 | 1,455,113 | 1,164,818 | 2.04 | 2.22 | 3.20 | 5.811958ms |
| C (kqueue, hand-written) | 1,478,102 | 1,458,577 | 1,244,786 | 0.62 | 0.63 | 0.73 | 1.425833ms |
| Go fasthttp | 1,803,129 | 1,253,844 | 1,060,337 | 1.40 | 2.53 | 3.19 | 5.803458ms |
| Rust actix-web | 1,425,096 | 1,406,532 | 1,185,404 | 2.24 | 2.72 | 3.53 | 8.353875ms |
| Go net/http | 210,017 | 198,191 | 190,195 | 16.56 | 17.85 | 18.87 | 26.602083ms |

## Footprint

| Server | Binary | Startup to first accept | RSS idle | RSS under load |
|---|--:|--:|--:|--:|
| Facet (Spinel) | 2.7 MB | 110 ms | 52.2 MB | 41.7 MB |
| C (kqueue, hand-written) | 0.0 MB | 59 ms | 1.7 MB | 3.1 MB |
| Go fasthttp | 7.9 MB | 60 ms | 10.4 MB | 23.9 MB |
| Rust actix-web | 2.6 MB | 61 ms | 4.4 MB | 9.1 MB |
| Go net/http | 7.6 MB | 58 ms | 9.8 MB | 27.0 MB |

Errors across all runs: 0.
