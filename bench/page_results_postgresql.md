# Room page benchmark results

Apple M2, 8 cores. `GET /rooms/1` (two PostgreSQL queries, 40 rows, 22,557-byte HTML page) and `GET /rooms/1/messages.json` (same rows, 12,249-byte JSON); see bench/page/SPEC.md. Load generator `bench/loadgen` on the same machine, 64 keep-alive connections, 5s per cell after a 1s warm-up. Every server's output was checked byte for byte before timing. Generated 2026-12-24 22:53 UTC. Every server had 24 database connections (PAGE_POOL; Facet: as many single-connection workers). The database ran on the same machine; the machine was shared with other agents' jobs (load average 22-25), so see docs/performance-data.md for interleaved runs.

## One request in flight per connection

| Server | HTML req/s | HTML µs CPU/req | HTML DB µs/req | HTML p50 | HTML p99 | JSON req/s | JSON µs CPU/req | JSON DB µs/req | JSON p50 | JSON p99 |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel, own PostgreSQL client) | 18,943 | 63.3 | 85.8 | 2.4955ms | 14.018458ms | 21,478 | 72.2 | 101.9 | 2.048625ms | 15.836291ms |
| Go (net/http + pgx) | 11,361 | 136.6 | 106.4 | 3.39375ms | 38.981417ms | 12,379 | 130.3 | 108.4 | 3.43875ms | 28.279375ms |
| Rust (axum + sqlx) | 12,656 | 181.9 | 146.4 | 4.844667ms | 8.750958ms | 11,088 | 174.4 | 144.4 | 4.995958ms | 14.101666ms |
| Bun (Bun.serve + Bun.sql, 1 process) | 4,116 | 196.0 | 116.2 | 12.349ms | 46.51975ms | 6,255 | 103.9 | 104.2 | 7.66475ms | 52.235583ms |

## 16 requests pipelined per connection

| Server | HTML req/s | HTML µs CPU/req | HTML DB µs/req | HTML p50 | HTML p99 | JSON req/s | JSON µs CPU/req | JSON DB µs/req | JSON p50 | JSON p99 |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel, own PostgreSQL client) | 23,811 | 59.4 | 99.1 | 34.417041ms | 135.634417ms | 24,172 | 64.7 | 100.1 | 31.490292ms | 143.862ms |
| Go (net/http + pgx) | 11,072 | 144.4 | 112.9 | 87.941959ms | 169.323958ms | 12,141 | 131.4 | 111.7 | 77.408208ms | 171.983834ms |
| Rust (axum + sqlx) | 11,894 | 161.0 | 139.4 | 82.692584ms | 155.745834ms | 12,227 | 158.7 | 140.1 | 81.88425ms | 112.735041ms |
| Bun (Bun.serve + Bun.sql, 1 process) | 4,307 | 191.5 | 113.0 | 213.827833ms | 318.333583ms | 6,986 | 95.4 | 100.9 | 139.14225ms | 244.370917ms |

## Footprint

RSS sums every process of the server (shared pages once per process); footprint is macOS phys_footprint, the private dirty + compressed memory each process is charged for (bench/mem.rb).

Startup: spawn to the first HTTP response, the second start of the binary (the first, untimed, pays macOS's code-signature check), polled every 0.2 ms. "15 s later": 15 s after the last cell.

| Server | Startup to first response | RSS idle | RSS after load | RSS 15 s later | Footprint idle | Footprint after load | Footprint 15 s later |
|---|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel, own PostgreSQL client) | 15.4 ms | 15.1 MB | 85.8 MB | 8.9 MB | 6.3 MB | 52.6 MB | 5.6 MB |
| Go (net/http + pgx) | 30.2 ms | 13.8 MB | 29.8 MB | 11.7 MB | 5.4 MB | 22.0 MB | 22.0 MB |
| Rust (axum + sqlx) | 200.2 ms | 7.7 MB | 9.5 MB | 9.3 MB | 3.1 MB | 6.2 MB | 6.2 MB |
| Bun (Bun.serve + Bun.sql, 1 process) | 39.2 ms | 23.3 MB | 53.8 MB | 27.5 MB | 7.7 MB | 12.1 MB | 12.5 MB |

Errors across all runs: 0.
