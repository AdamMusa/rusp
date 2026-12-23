# Room page benchmark results

Apple M2, 8 cores. `GET /rooms/1` (two MySQL queries, 40 rows, 22,557-byte HTML page) and `GET /rooms/1/messages.json` (same rows, 12,249-byte JSON); see bench/page/SPEC.md. Load generator `bench/loadgen` on the same machine, 64 keep-alive connections, 5s per cell after a 1s warm-up. Every server's output was checked byte for byte before timing. Generated 2026-12-23 06:45 UTC.

## One request in flight per connection

| Server | HTML req/s | HTML µs CPU/req | HTML DB µs/req | HTML p50 | HTML p99 | JSON req/s | JSON µs CPU/req | JSON DB µs/req | JSON p50 | JSON p99 |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel, own MySQL client) | 8,546 | 204.4 | 197.9 | 2.904834ms | 85.708459ms | 8,921 | 197.1 | 192.1 | 3.520125ms | 81.305042ms |
| Go (net/http + go-sql-driver/mysql) | 15,113 | 150.2 | 218.7 | 3.662417ms | 12.608917ms | 14,791 | 133.8 | 219.8 | 3.696875ms | 13.422709ms |
| Rust (axum + sqlx) | 10,621 | 204.8 | 270.5 | 5.961875ms | 7.24475ms | 10,588 | 200.2 | 270.0 | 5.92425ms | 7.321875ms |
| Bun (Bun.serve + Bun.sql, 1 process) | 4,073 | 199.3 | 174.3 | 11.570209ms | 66.483875ms | 16,295 | 52.6 | 206.5 | 3.654292ms | 8.931458ms |

## 16 requests pipelined per connection

| Server | HTML req/s | HTML µs CPU/req | HTML DB µs/req | HTML p50 | HTML p99 | JSON req/s | JSON µs CPU/req | JSON DB µs/req | JSON p50 | JSON p99 |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel, own MySQL client) | 9,942 | 181.0 | 186.9 | 79.206583ms | 330.927416ms | 12,169 | 202.6 | 215.3 | 66.911916ms | 230.878583ms |
| Go (net/http + go-sql-driver/mysql) | 15,795 | 138.5 | 227.2 | 64.038167ms | 92.427666ms | 16,301 | 130.3 | 240.8 | 62.015958ms | 89.416166ms |
| Rust (axum + sqlx) | 10,650 | 200.5 | 265.7 | 96.161459ms | 107.756333ms | 10,694 | 190.0 | 254.2 | 94.830542ms | 112.294708ms |
| Bun (Bun.serve + Bun.sql, 1 process) | 8,051 | 130.4 | 133.7 | 127.150208ms | 152.031167ms | 8,759 | 78.0 | 242.1 | 110.743292ms | 240.051333ms |

## Footprint

| Server | Startup to first accept | RSS idle | RSS after load |
|---|--:|--:|--:|
| Facet (Spinel, own MySQL client) | 29 ms | 48.8 MB | 169.8 MB |
| Go (net/http + go-sql-driver/mysql) | 48 ms | 12.4 MB | 22.5 MB |
| Rust (axum + sqlx) | 60 ms | 7.4 MB | 10.5 MB |
| Bun (Bun.serve + Bun.sql, 1 process) | 78 ms | 22.9 MB | 53.9 MB |

Errors across all runs: 0.
