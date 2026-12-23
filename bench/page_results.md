# Room page benchmark results

Apple M2, 8 cores. `GET /rooms/1` (two SQLite queries, 40 rows, 22,557-byte HTML page) and `GET /rooms/1/messages.json` (same rows, 12,249-byte JSON); see bench/page/SPEC.md. Load generator `bench/loadgen` on the same machine, 64 keep-alive connections, 5s per cell after a 1s warm-up. Every server's output was checked byte for byte before timing. Generated 2026-12-23 04:21 UTC.

## One request in flight per connection

| Server | HTML req/s | HTML µs CPU/req | HTML p50 | HTML p99 | JSON req/s | JSON µs CPU/req | JSON p50 | JSON p99 |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 48,784 | 117.0 | 678.125µs | 7.541042ms | 51,279 | 117.7 | 754.833µs | 6.121333ms |
| C (kqueue + sqlite3, hand-written) | 77,754 | 54.5 | 866.375µs | 4.404125ms | 97,889 | 47.9 | 377.042µs | 6.678416ms |
| Go (net/http + go-sqlite3) | 34,833 | 137.2 | 941.333µs | 9.970084ms | 36,940 | 127.1 | 1.118584ms | 8.946125ms |
| Rust (axum + rusqlite) | 72,238 | 68.4 | 851.833µs | 2.019417ms | 81,706 | 61.2 | 757.084µs | 1.745083ms |
| Bun (Bun.serve + bun:sqlite, 1 process) | 12,240 | 85.1 | 5.143458ms | 10.25475ms | 20,842 | 49.6 | 3.038125ms | 6.013209ms |

## 16 requests pipelined per connection

| Server | HTML req/s | HTML µs CPU/req | HTML p50 | HTML p99 | JSON req/s | JSON µs CPU/req | JSON p50 | JSON p99 |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 68,991 | 96.4 | 10.501333ms | 58.816375ms | 70,939 | 97.1 | 8.103458ms | 62.684458ms |
| C (kqueue + sqlite3, hand-written) | 147,261 | 41.3 | 5.828958ms | 23.779125ms | 176,431 | 37.1 | 5.197ms | 16.55475ms |
| Go (net/http + go-sqlite3) | 38,890 | 127.4 | 26.071375ms | 36.95175ms | 41,529 | 119.0 | 24.431333ms | 34.54725ms |
| Rust (axum + rusqlite) | 92,634 | 61.0 | 10.929583ms | 21.799667ms | 106,783 | 52.8 | 9.440084ms | 19.23725ms |
| Bun (Bun.serve + bun:sqlite, 1 process) | 12,070 | 85.9 | 84.882875ms | 94.520208ms | 21,001 | 49.3 | 48.431625ms | 49.666208ms |

## Footprint

| Server | Startup to first accept | RSS idle | RSS after load |
|---|--:|--:|--:|
| Facet (Spinel) | 32 ms | 39.5 MB | 261.5 MB |
| C (kqueue + sqlite3, hand-written) | 32 ms | 4.6 MB | 9.1 MB |
| Go (net/http + go-sqlite3) | 60 ms | 12.0 MB | 28.6 MB |
| Rust (axum + rusqlite) | 34 ms | 3.9 MB | 7.5 MB |
| Bun (Bun.serve + bun:sqlite, 1 process) | 79 ms | 20.3 MB | 50.5 MB |

## Not ranked

* Bun (8 processes, reusePort): skipped (SO_REUSEPORT does not balance on macOS)

Errors across all runs: 0.
