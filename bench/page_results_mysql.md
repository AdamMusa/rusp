# Room page benchmark results

Apple M2, 8 cores. `GET /rooms/1` (two MySQL queries, 40 rows, 22,557-byte HTML page) and `GET /rooms/1/messages.json` (same rows, 12,249-byte JSON); see bench/page/SPEC.md. Load generator `bench/loadgen` on the same machine, 64 keep-alive connections, 5s per cell after a 1s warm-up. Every server's output was checked byte for byte before timing. Generated 2026-12-25 15:17 UTC. Every server had 24 database connections (PAGE_POOL; Rusp: as many single-connection workers). The database ran on the same machine; the machine was shared with other agents' jobs (load average 48-62, twice the previous run's 22-25: every server's CPU per request and p99 rose with it), so see docs/performance-data.md for interleaved runs.

## One request in flight per connection

| Server | HTML req/s | HTML µs CPU/req | HTML DB µs/req | HTML p50 | HTML p99 | JSON req/s | JSON µs CPU/req | JSON DB µs/req | JSON p50 | JSON p99 |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| Rusp (Spinel, own MySQL client) | 8,020 | 92.9 | 143.6 | 616.084µs | 162.405333ms | 9,607 | 92.5 | 185.6 | 1.1225ms | 126.368792ms |
| Go (net/http + go-sql-driver/mysql) | 7,506 | 121.5 | 182.5 | 4.586125ms | 61.785125ms | 8,050 | 111.1 | 184.6 | 4.326958ms | 50.381625ms |
| Rust (axum + sqlx) | 5,513 | 160.5 | 221.3 | 8.40325ms | 62.463083ms | 5,702 | 153.7 | 218.3 | 8.263625ms | 49.591916ms |
| Bun (Bun.serve + Bun.sql, 1 process) | 1,712 | 249.1 | 238.4 | 17.93175ms | 171.208375ms | 3,616 | 96.3 | 223.9 | 6.926708ms | 120.564667ms |

## 16 requests pipelined per connection

| Server | HTML req/s | HTML µs CPU/req | HTML DB µs/req | HTML p50 | HTML p99 | JSON req/s | JSON µs CPU/req | JSON DB µs/req | JSON p50 | JSON p99 |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| Rusp (Spinel, own MySQL client) | 9,606 | 93.5 | 173.8 | 18.256875ms | 589.395166ms | 9,939 | 86.9 | 176.4 | 24.388042ms | 592.987041ms |
| Go (net/http + go-sql-driver/mysql) | 8,418 | 115.0 | 178.8 | 119.45075ms | 219.18825ms | 8,450 | 107.9 | 189.7 | 118.703417ms | 238.193417ms |
| Rust (axum + sqlx) | 6,288 | 150.8 | 213.9 | 159.8365ms | 279.742917ms | 6,243 | 155.4 | 215.4 | 157.315291ms | 267.059708ms |
| Bun (Bun.serve + Bun.sql, 1 process) | 1,773 | 239.7 | 257.6 | 591.689791ms | 768.13575ms | 4,157 | 87.4 | 223.7 | 250.538708ms | 406.710583ms |

## Footprint

RSS sums every process of the server (shared pages once per process); footprint is macOS phys_footprint, the private dirty + compressed memory each process is charged for (bench/mem.rb).

Startup: spawn to the first HTTP response, the second start of the binary (the first, untimed, pays macOS's code-signature check), polled every 0.2 ms. "3 s later": 3 s after the last cell.

| Server | Startup to first response | RSS idle | RSS after load | RSS 3 s later | Footprint idle | Footprint after load | Footprint 3 s later |
|---|--:|--:|--:|--:|--:|--:|--:|
| Rusp (Spinel, own MySQL client) | 10.2 ms | 13.6 MB | 164.8 MB | 134.1 MB | 5.3 MB | 129.1 MB | 43.3 MB |
| Go (net/http + go-sql-driver/mysql) | 12.5 ms | 12.3 MB | 21.0 MB | 20.8 MB | 4.7 MB | 13.8 MB | 13.8 MB |
| Rust (axum + sqlx) | 112.3 ms | 7.8 MB | 10.2 MB | 10.2 MB | 3.1 MB | 6.4 MB | 6.4 MB |
| Bun (Bun.serve + Bun.sql, 1 process) | 28.9 ms | 23.2 MB | 55.2 MB | 50.2 MB | 7.7 MB | 14.0 MB | 12.8 MB |

Errors across all runs: 0.
