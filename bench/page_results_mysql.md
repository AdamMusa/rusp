# Room page benchmark results

Apple M2, 8 cores. `GET /rooms/1` (two MySQL queries, 40 rows, 22,557-byte HTML page) and `GET /rooms/1/messages.json` (same rows, 12,249-byte JSON); see bench/page/SPEC.md. Load generator `bench/loadgen` on the same machine, 64 keep-alive connections, 5s per cell after a 1s warm-up. Every server's output was checked byte for byte before timing. Generated 2026-12-24 22:56 UTC. Every server had 24 database connections (PAGE_POOL; Facet: as many single-connection workers). The database ran on the same machine; the machine was shared with other agents' jobs (load average 22-25), so see docs/performance-data.md for interleaved runs.

## One request in flight per connection

| Server | HTML req/s | HTML µs CPU/req | HTML DB µs/req | HTML p50 | HTML p99 | JSON req/s | JSON µs CPU/req | JSON DB µs/req | JSON p50 | JSON p99 |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel, own MySQL client) | 10,950 | 63.3 | 118.7 | 2.991333ms | 84.839958ms | 14,264 | 77.6 | 168.1 | 2.4695ms | 66.230625ms |
| Go (net/http + go-sql-driver/mysql) | 13,544 | 121.2 | 198.6 | 3.970792ms | 16.603708ms | 12,792 | 111.8 | 201.3 | 3.87725ms | 21.08625ms |
| Rust (axum + sqlx) | 8,012 | 155.8 | 219.7 | 6.029416ms | 26.885541ms | 7,583 | 160.7 | 217.1 | 6.115958ms | 35.379625ms |
| Bun (Bun.serve + Bun.sql, 1 process) | 4,791 | 186.4 | 150.6 | 12.13575ms | 29.97675ms | 8,173 | 96.7 | 170.3 | 7.429167ms | 19.133ms |

## 16 requests pipelined per connection

| Server | HTML req/s | HTML µs CPU/req | HTML DB µs/req | HTML p50 | HTML p99 | JSON req/s | JSON µs CPU/req | JSON DB µs/req | JSON p50 | JSON p99 |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel, own MySQL client) | 14,550 | 73.2 | 196.6 | 55.006ms | 200.708334ms | 15,097 | 70.2 | 173.0 | 54.541166ms | 199.070583ms |
| Go (net/http + go-sql-driver/mysql) | 13,562 | 115.3 | 200.3 | 70.725125ms | 179.644625ms | 13,036 | 112.9 | 211.8 | 71.230625ms | 183.058833ms |
| Rust (axum + sqlx) | 10,006 | 159.2 | 214.0 | 99.34ms | 156.447042ms | 10,298 | 159.1 | 211.5 | 95.608292ms | 195.113417ms |
| Bun (Bun.serve + Bun.sql, 1 process) | 4,909 | 183.0 | 147.7 | 209.0895ms | 344.304125ms | 7,619 | 93.2 | 170.4 | 126.708334ms | 415.168916ms |

## Footprint

RSS sums every process of the server (shared pages once per process); footprint is macOS phys_footprint, the private dirty + compressed memory each process is charged for (bench/mem.rb).

Startup: spawn to the first HTTP response, the second start of the binary (the first, untimed, pays macOS's code-signature check), polled every 0.2 ms. "15 s later": 15 s after the last cell.

| Server | Startup to first response | RSS idle | RSS after load | RSS 15 s later | Footprint idle | Footprint after load | Footprint 15 s later |
|---|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel, own MySQL client) | 16.7 ms | 15.3 MB | 98.2 MB | 15.2 MB | 6.4 MB | 56.4 MB | 9.4 MB |
| Go (net/http + go-sql-driver/mysql) | 15.3 ms | 12.4 MB | 22.2 MB | 9.1 MB | 4.9 MB | 13.9 MB | 13.9 MB |
| Rust (axum + sqlx) | 124.5 ms | 7.9 MB | 9.9 MB | 9.8 MB | 3.2 MB | 6.6 MB | 6.6 MB |
| Bun (Bun.serve + Bun.sql, 1 process) | 34.9 ms | 23.1 MB | 54.8 MB | 27.3 MB | 7.5 MB | 17.8 MB | 11.7 MB |

Errors across all runs: 0.
