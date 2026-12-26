# Room page benchmark results

Apple M2, 8 cores. `GET /rooms/1` (two PostgreSQL queries, 40 rows, 22,557-byte HTML page) and `GET /rooms/1/messages.json` (same rows, 12,249-byte JSON); see bench/page/SPEC.md. Load generator `bench/loadgen` on the same machine, 64 keep-alive connections, 5s per cell after a 1s warm-up. Every server's output was checked byte for byte before timing. Generated 2026-12-25 15:15 UTC. Every server had 24 database connections (PAGE_POOL; Rusp: as many single-connection workers). The database ran on the same machine; the machine was shared with other agents' jobs (load average 48-62, twice the previous run's 22-25: every server's CPU per request and p99 rose with it), so see docs/performance-data.md for interleaved runs.

## One request in flight per connection

| Server | HTML req/s | HTML µs CPU/req | HTML DB µs/req | HTML p50 | HTML p99 | JSON req/s | JSON µs CPU/req | JSON DB µs/req | JSON p50 | JSON p99 |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| Rusp (Spinel, own PostgreSQL client) | 14,935 | 94.6 | 92.7 | 543µs | 126.896458ms | 16,645 | 95.4 | 98.9 | 590.333µs | 103.658709ms |
| Go (net/http + pgx) | 9,478 | 129.6 | 102.2 | 3.998791ms | 41.277417ms | 10,005 | 132.3 | 107.6 | 3.847416ms | 37.574833ms |
| Rust (axum + sqlx) | 7,572 | 151.7 | 149.5 | 6.284666ms | 34.246583ms | 7,681 | 145.8 | 149.9 | 6.072166ms | 30.837833ms |
| Bun (Bun.serve + Bun.sql, 1 process) | 1,629 | 267.1 | 188.3 | 18.322834ms | 186.691083ms | 3,263 | 112.9 | 153.2 | 8.34425ms | 137.931708ms |

## 16 requests pipelined per connection

| Server | HTML req/s | HTML µs CPU/req | HTML DB µs/req | HTML p50 | HTML p99 | JSON req/s | JSON µs CPU/req | JSON DB µs/req | JSON p50 | JSON p99 |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| Rusp (Spinel, own PostgreSQL client) | 15,917 | 92.0 | 68.9 | 8.930084ms | 507.284959ms | 13,597 | 86.7 | 65.2 | 7.863084ms | 639.721833ms |
| Go (net/http + pgx) | 10,371 | 135.3 | 109.6 | 96.597708ms | 172.173833ms | 10,727 | 124.0 | 105.3 | 93.109667ms | 159.714916ms |
| Rust (axum + sqlx) | 7,526 | 149.0 | 151.5 | 126.101875ms | 295.678084ms | 7,926 | 147.2 | 147.8 | 122.925583ms | 225.488541ms |
| Bun (Bun.serve + Bun.sql, 1 process) | 1,581 | 258.3 | 195.0 | 677.062667ms | 824.075458ms | 3,507 | 104.1 | 155.9 | 291.817709ms | 431.950041ms |

## Footprint

RSS sums every process of the server (shared pages once per process); footprint is macOS phys_footprint, the private dirty + compressed memory each process is charged for (bench/mem.rb).

Startup: spawn to the first HTTP response, the second start of the binary (the first, untimed, pays macOS's code-signature check), polled every 0.2 ms. "3 s later": 3 s after the last cell.

| Server | Startup to first response | RSS idle | RSS after load | RSS 3 s later | Footprint idle | Footprint after load | Footprint 3 s later |
|---|--:|--:|--:|--:|--:|--:|--:|
| Rusp (Spinel, own PostgreSQL client) | 14.2 ms | 13.6 MB | 141.6 MB | 86.4 MB | 5.3 MB | 128.9 MB | 63.7 MB |
| Go (net/http + pgx) | 28.1 ms | 13.5 MB | 30.2 MB | 29.8 MB | 5.2 MB | 21.8 MB | 21.8 MB |
| Rust (axum + sqlx) | 236.4 ms | 7.7 MB | 10.0 MB | 10.0 MB | 3.1 MB | 6.3 MB | 6.3 MB |
| Bun (Bun.serve + Bun.sql, 1 process) | 27.1 ms | 23.7 MB | 60.6 MB | 50.9 MB | 8.0 MB | 13.2 MB | 13.4 MB |

Errors across all runs: 0.
