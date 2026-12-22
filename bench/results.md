# Benchmark results

Apple M2, 8 cores, 27.0.1. Load generator `bench/loadgen` on the same machine, 64 keep-alive connections, 5s per cell after a 1s warm-up. Generated 2026-12-22 15:37 UTC.

## No pipelining (one request in flight per connection)

| Server | `/` req/s | `/json` req/s | `/users/42` req/s | `/` µs CPU/req | `/json` µs CPU/req | `/users/42` µs CPU/req | p99 `/json` |
|---|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 105,474 | 102,754 | 103,014 | 15.86 | 15.88 | 17.51 | 1.096667ms |
| C (kqueue, hand-written) | 114,473 | 115,149 | 111,186 | 7.72 | 7.73 | 8.00 | 947.167µs |
| Go fasthttp | 101,354 | 101,921 | 98,880 | 22.43 | 22.60 | 23.78 | 1.45375ms |
| Rust actix-web | 100,257 | 97,537 | 98,828 | 19.96 | 21.77 | 22.13 | 1.24925ms |
| Go net/http | 96,978 | 95,239 | 95,316 | 26.59 | 27.88 | 28.03 | 2.422125ms |

## Pipelined, 16 requests in flight per connection

| Server | `/` req/s | `/json` req/s | `/users/42` req/s | `/` µs CPU/req | `/json` µs CPU/req | `/users/42` µs CPU/req | p99 `/json` |
|---|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 1,612,334 | 1,500,951 | 1,328,523 | 1.75 | 2.02 | 2.73 | 6.431583ms |
| C (kqueue, hand-written) | 1,428,133 | 1,391,973 | 1,247,825 | 0.63 | 0.65 | 0.72 | 1.484791ms |
| Go fasthttp | 1,589,745 | 1,170,830 | 1,055,171 | 1.66 | 2.89 | 3.28 | 5.8755ms |
| Rust actix-web | 1,562,038 | 1,352,967 | 1,167,970 | 2.24 | 2.97 | 3.61 | 8.587875ms |
| Go net/http | 223,933 | 202,892 | 194,850 | 15.49 | 17.77 | 17.91 | 25.747791ms |

## Footprint

| Server | Binary | Startup to first accept | RSS idle | RSS under load |
|---|--:|--:|--:|--:|
| Facet (Spinel) | 2.5 MB | 53 ms | 22.2 MB | 38.0 MB |
| C (kqueue, hand-written) | 0.0 MB | 60 ms | 1.7 MB | 3.9 MB |
| Go fasthttp | 7.9 MB | 60 ms | 10.3 MB | 23.8 MB |
| Rust actix-web | 2.6 MB | 57 ms | 4.4 MB | 9.8 MB |
| Go net/http | 7.6 MB | 60 ms | 9.7 MB | 26.0 MB |

Errors across all runs: 0.
