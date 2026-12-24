# Room page benchmark results

Apple M2, 8 cores. `GET /rooms/1` (two SQLite queries, 40 rows, 22,557-byte HTML page) and `GET /rooms/1/messages.json` (same rows, 12,249-byte JSON); see bench/page/SPEC.md. Load generator `bench/loadgen` on the same machine, 64 keep-alive connections, 5s per cell after a 1s warm-up. Every server's output was checked byte for byte before timing. Generated 2026-12-23 08:41 UTC.

## One request in flight per connection

| Server | HTML req/s | HTML µs CPU/req | HTML p50 | HTML p99 | JSON req/s | JSON µs CPU/req | JSON p50 | JSON p99 |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 49,470 | 116.9 | 1.176084ms | 4.800375ms | 52,655 | 119.4 | 845.708µs | 5.210583ms |
| C (kqueue + sqlite3, hand-written) | 71,914 | 50.1 | 847.458µs | 3.041041ms | 98,186 | 51.3 | 360µs | 4.404666ms |
| Go (net/http + go-sqlite3) | 29,494 | 160.5 | 1.182791ms | 11.784625ms | 36,665 | 144.5 | 1.29525ms | 7.64525ms |
| Rust (axum + rusqlite) | 74,424 | 72.1 | 822.458µs | 2.02575ms | 85,148 | 64.3 | 719.208µs | 1.756541ms |
| Bun (Bun.serve + bun:sqlite, 1 process) | 12,242 | 84.5 | 5.123208ms | 10.221458ms | 20,868 | 49.3 | 3.021083ms | 5.991792ms |
| Phoenix (Bandit + Ecto/ecto_sqlite3) | 4,392 | 1573.8 | 14.543ms | 18.507208ms | 4,376 | 1561.5 | 14.610917ms | 17.874541ms |

## 16 requests pipelined per connection

| Server | HTML req/s | HTML µs CPU/req | HTML p50 | HTML p99 | JSON req/s | JSON µs CPU/req | JSON p50 | JSON p99 |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 68,647 | 95.3 | 12.887583ms | 41.373667ms | 71,185 | 96.4 | 12.6275ms | 39.286709ms |
| C (kqueue + sqlite3, hand-written) | 155,720 | 42.6 | 5.438792ms | 22.082542ms | 178,449 | 37.9 | 4.917167ms | 18.902041ms |
| Go (net/http + go-sqlite3) | 36,336 | 136.0 | 27.149375ms | 48.541542ms | 41,154 | 128.7 | 24.65175ms | 35.290625ms |
| Rust (axum + rusqlite) | 95,881 | 62.9 | 10.587333ms | 21.242875ms | 110,934 | 54.5 | 9.044208ms | 19.382209ms |
| Bun (Bun.serve + bun:sqlite, 1 process) | 12,045 | 86.3 | 84.677875ms | 89.172875ms | 20,995 | 49.1 | 48.1305ms | 95.21025ms |
| Phoenix (Bandit + Ecto/ecto_sqlite3) | 4,384 | 1699.7 | 230.688583ms | 245.366792ms | 4,393 | 1635.3 | 228.978292ms | 250.034042ms |

## Footprint

Memory re-measured 2026-12-23 23:51 UTC with the current build (the throughput tables above are from the earlier run; the machine was shared, load average 20–80, so this run's own throughput was not kept).

RSS sums every process of the server (shared pages once per process); footprint is macOS phys_footprint, the private dirty + compressed memory each process is charged for (bench/mem.rb).

| Server | Startup to first accept | RSS idle | RSS after load | Footprint idle | Footprint after load |
|---|--:|--:|--:|--:|--:|
| Facet (Spinel) | 180 ms | 49.6 MB | 112.9 MB | 24.0 MB | 91.6 MB |
| C (kqueue + sqlite3, hand-written) | 24 ms | 4.6 MB | 9.8 MB | 3.8 MB | 8.7 MB |
| Go (net/http + go-sqlite3) | 44 ms | 12.3 MB | 30.2 MB | 4.3 MB | 21.2 MB |
| Rust (axum + rusqlite) | 27 ms | 3.9 MB | 7.5 MB | 2.6 MB | 6.0 MB |
| Bun (Bun.serve + bun:sqlite, 1 process) | 1805 ms | 20.1 MB | 55.6 MB | 6.3 MB | 25.9 MB |
| Phoenix (Bandit + Ecto/ecto_sqlite3) | 4779 ms | 19.5 MB | 63.3 MB | 155.5 MB | 187.8 MB |

## Not ranked

* Bun (8 processes, reusePort): skipped (SO_REUSEPORT does not balance on macOS)

Errors across all runs: 0.
