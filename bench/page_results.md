# Room page benchmark results

Apple M2, 8 cores. `GET /rooms/1` (two SQLite queries, 40 rows, 22,557-byte HTML page) and `GET /rooms/1/messages.json` (same rows, 12,249-byte JSON); see bench/page/SPEC.md. Load generator `bench/loadgen` on the same machine, 64 keep-alive connections, 5s per cell after a 1s warm-up. Every server's output was checked byte for byte before timing. Generated 2026-12-22 23:39 UTC.

## One request in flight per connection

| Server | HTML req/s | HTML µs CPU/req | HTML p50 | HTML p99 | JSON req/s | JSON µs CPU/req | JSON p50 | JSON p99 |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 26,107 | 115.9 | 1.103417ms | 35.873792ms | 23,845 | 117.4 | 1.3495ms | 31.350792ms |
| C (kqueue + sqlite3, hand-written) | 39,717 | 45.7 | 373.375µs | 44.328709ms | 46,704 | 42.9 | 283.167µs | 32.236167ms |
| Go (net/http + go-sqlite3) | 21,641 | 144.6 | 926.209µs | 17.540166ms | 23,996 | 134.5 | 1.001125ms | 14.708958ms |
| Rust (axum + rusqlite) | 40,903 | 67.7 | 1.278959ms | 6.09825ms | 39,469 | 57.1 | 1.255333ms | 6.202042ms |
| Bun (Bun.serve + bun:sqlite, 1 process) | 3,395 | 134.5 | 8.836917ms | 181.072625ms | 5,726 | 71.9 | 4.506125ms | 115.550625ms |

## 16 requests pipelined per connection

| Server | HTML req/s | HTML µs CPU/req | HTML p50 | HTML p99 | JSON req/s | JSON µs CPU/req | JSON p50 | JSON p99 |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 23,927 | 103.6 | 33.004917ms | 184.202083ms | 23,840 | 100.9 | 37.294042ms | 137.6875ms |
| C (kqueue + sqlite3, hand-written) | 71,442 | 36.3 | 4.834375ms | 131.561ms | 103,110 | 33.0 | 5.103167ms | 71.112041ms |
| Go (net/http + go-sqlite3) | 23,763 | 136.1 | 41.564292ms | 70.78575ms | 25,984 | 130.5 | 38.747584ms | 59.105666ms |
| Rust (axum + rusqlite) | 42,758 | 56.7 | 20.7865ms | 86.715042ms | 47,129 | 48.7 | 18.698833ms | 81.336333ms |
| Bun (Bun.serve + bun:sqlite, 1 process) | 2,908 | 144.4 | 367.92225ms | 507.246333ms | 5,776 | 72.7 | 183.35025ms | 432.322875ms |

## Footprint

| Server | Startup to first accept | RSS idle | RSS after load |
|---|--:|--:|--:|
| Facet (Spinel) | 27 ms | 33.8 MB | 188.3 MB |
| C (kqueue + sqlite3, hand-written) | 28 ms | 4.4 MB | 6.9 MB |
| Go (net/http + go-sqlite3) | 53 ms | 12.1 MB | 28.5 MB |
| Rust (axum + rusqlite) | 31 ms | 3.8 MB | 6.4 MB |
| Bun (Bun.serve + bun:sqlite, 1 process) | 99 ms | 20.5 MB | 40.6 MB |

## Not ranked

* Bun (8 processes, reusePort): skipped (SO_REUSEPORT does not balance on macOS)

Errors across all runs: 0.
