# Room page benchmark results

Apple M2, 8 cores. `GET /rooms/1` (two PostgreSQL queries, 40 rows, 22,557-byte HTML page) and `GET /rooms/1/messages.json` (same rows, 12,249-byte JSON); see bench/page/SPEC.md. Load generator `bench/loadgen` on the same machine, 64 keep-alive connections, 5s per cell after a 1s warm-up. Every server's output was checked byte for byte before timing. Generated 2026-12-23 06:43 UTC.

## One request in flight per connection

| Server | HTML req/s | HTML µs CPU/req | HTML DB µs/req | HTML p50 | HTML p99 | JSON req/s | JSON µs CPU/req | JSON DB µs/req | JSON p50 | JSON p99 |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel, own PostgreSQL client) | 13,283 | 175.8 | 118.7 | 2.837833ms | 47.879417ms | 14,383 | 173.7 | 116.8 | 2.913667ms | 38.61325ms |
| Go (net/http + pgx) | 17,393 | 144.9 | 103.2 | 3.174209ms | 11.007584ms | 18,541 | 148.7 | 105.6 | 2.986375ms | 10.439ms |
| Rust (axum + sqlx) | 11,089 | 167.4 | 133.3 | 5.106625ms | 14.704583ms | 12,003 | 167.3 | 143.3 | 5.08825ms | 8.472125ms |
| Bun (Bun.serve + Bun.sql, 1 process) | 7,242 | 144.3 | 92.7 | 8.733ms | 13.151375ms | 17,344 | 58.0 | 98.4 | 3.605208ms | 6.175833ms |

## 16 requests pipelined per connection

| Server | HTML req/s | HTML µs CPU/req | HTML DB µs/req | HTML p50 | HTML p99 | JSON req/s | JSON µs CPU/req | JSON DB µs/req | JSON p50 | JSON p99 |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel, own PostgreSQL client) | 15,375 | 169.6 | 111.5 | 47.228042ms | 194.381209ms | 12,029 | 173.9 | 115.6 | 65.285625ms | 274.624917ms |
| Go (net/http + pgx) | 13,584 | 155.0 | 107.1 | 71.102208ms | 171.53425ms | 15,187 | 129.3 | 105.7 | 66.059625ms | 107.596709ms |
| Rust (axum + sqlx) | 12,451 | 173.5 | 147.1 | 81.571458ms | 95.002125ms | 12,697 | 173.7 | 143.6 | 79.007375ms | 112.228292ms |
| Bun (Bun.serve + Bun.sql, 1 process) | 7,248 | 142.8 | 94.0 | 141.115167ms | 158.268708ms | 12,774 | 66.8 | 107.0 | 60.073042ms | 324.036875ms |

## Footprint

| Server | Startup to first accept | RSS idle | RSS after load |
|---|--:|--:|--:|
| Facet (Spinel, own PostgreSQL client) | 381 ms | 40.2 MB | 180.7 MB |
| Go (net/http + pgx) | 61 ms | 13.8 MB | 25.2 MB |
| Rust (axum + sqlx) | 109 ms | 7.2 MB | 9.5 MB |
| Bun (Bun.serve + Bun.sql, 1 process) | 116 ms | 23.2 MB | 52.6 MB |

Errors across all runs: 0.
