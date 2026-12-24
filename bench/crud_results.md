# CRUD benchmark results

Apple M2, 8 cores. JSON API over SQLite (bench/crud/SPEC.md): 60% `GET /articles?page=N` (20 articles + authors), 25% `GET /articles/:id`, 10% `POST /articles`, 4% `PATCH /articles/:id`, 1% `DELETE /articles/:id`, all writing to one WAL-mode SQLite file (a fresh copy of the seed per server). Load generator `bench/crudload` on the same machine, 64 keep-alive connections, one request in flight each, 5s after a 1s warm-up. Every server passed the scripted validation first. Generated 2026-12-24 01:57 UTC; load average { 20.95 25.62 27.43 } at the start, { 16.85 23.71 26.59 } at the end.

| Server | req/s | p50 | p99 | writes p50 | writes p99 | µs CPU/req | RSS idle | RSS after load | Footprint idle | Footprint after load | Startup | Errors |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 38,600 | 628.75µs | 16.55925ms | 795.416µs | 28.126833ms | 71.6 | 33.7 MB | 99.8 MB | 18.6 MB | 66.3 MB | 29 ms | 0 |
| C (kqueue/epoll + sqlite3, hand-written) | 52,101 | 250.625µs | 19.122708ms | 375.958µs | 26.509125ms | 33.0 | 4.3 MB | 8.3 MB | 3.5 MB | 4.5 MB | 29 ms | 0 |
| Go (net/http + go-sqlite3) | 25,472 | 1.664417ms | 12.260583ms | 3.325541ms | 22.969209ms | 115.7 | 11.7 MB | 29.5 MB | 3.7 MB | 17.6 MB | 31 ms | 0 |
| Rust (axum + rusqlite) | 40,913 | 1.269833ms | 5.758667ms | 1.501958ms | 19.122375ms | 49.2 | 2.4 MB | 8.8 MB | 1.4 MB | 6.6 MB | 35 ms | 0 |
| Bun (Bun.serve + bun:sqlite, 1 process) | 20,432 | 2.596375ms | 11.199792ms | 2.598125ms | 11.45675ms | 43.5 | 13.8 MB | 49.7 MB | 5.3 MB | 21.9 MB | 55 ms | 0 |
| Phoenix (Bandit + Ecto/ecto_sqlite3) | 8,803 | 6.666333ms | 17.190458ms | 10.073875ms | 21.363334ms | 535.1 | 166.9 MB | 211.4 MB | 155.8 MB | 194.2 MB | 522 ms | 0 |

Article count after the run matched creates − deletes for every server.


## 256 connections

The same run with CONNS=256 (Generated 2026-12-24 02:01 UTC; load average { 40.).

| Server | req/s | p50 | p99 | writes p50 | writes p99 | µs CPU/req | RSS idle | RSS after load | Footprint idle | Footprint after load | Startup | Errors |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 32,881 | 2.926958ms | 141.084709ms | 3.113333ms | 150.728208ms | 67.2 | 33.7 MB | 115.8 MB | 18.6 MB | 74.0 MB | 36 ms | 607 (article count off) |
| C (kqueue/epoll + sqlite3, hand-written) | 50,962 | 2.114209ms | 61.932042ms | 2.470667ms | 66.9385ms | 34.1 | 4.3 MB | 8.3 MB | 3.5 MB | 4.6 MB | 36 ms | 0 |
| Go (net/http + go-sqlite3) | 34,016 | 5.294208ms | 34.853042ms | 11.824166ms | 59.462625ms | 106.5 | 11.5 MB | 36.2 MB | 3.5 MB | 25.6 MB | 34 ms | 0 |
| Rust (axum + rusqlite) | 43,257 | 5.008209ms | 22.562042ms | 5.379083ms | 26.917042ms | 48.4 | 2.4 MB | 13.9 MB | 1.5 MB | 10.7 MB | 33 ms | 193 |
| Bun (Bun.serve + bun:sqlite, 1 process) | 11,149 | 18.197458ms | 67.9785ms | 18.295917ms | 69.178125ms | 55.0 | 14.0 MB | 42.9 MB | 5.3 MB | 19.3 MB | 33 ms | 0 |
| Phoenix (Bandit + Ecto/ecto_sqlite3) | 4,241 | 53.32175ms | 156.615708ms | 86.928375ms | 220.291ms | 818.5 | 120.3 MB | 170.6 MB | 157.7 MB | 220.4 MB | 4021 ms | 0 |

## 1024 connections

The same run with CONNS=1024 (Generated 2026-12-24 02:05 UTC; load average { 21.).

| Server | req/s | p50 | p99 | writes p50 | writes p99 | µs CPU/req | RSS idle | RSS after load | Footprint idle | Footprint after load | Startup | Errors |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 28,182 | 22.368791ms | 172.680625ms | 22.382041ms | 174.654625ms | 55.2 | 34.1 MB | 146.9 MB | 19.0 MB | 108.3 MB | 31 ms | 14532 (article count off) |
| C (kqueue/epoll + sqlite3, hand-written) | 43,457 | 15.983541ms | 118.63625ms | 16.542958ms | 118.916875ms | 36.8 | 4.3 MB | 8.1 MB | 3.5 MB | 4.8 MB | 29 ms | 171 (article count off) |
| Go (net/http + go-sqlite3) | 35,177 | 20.147125ms | 133.926291ms | 46.320792ms | 181.946583ms | 98.5 | 11.7 MB | 70.7 MB | 3.7 MB | 61.8 MB | 33 ms | 37 |
| Rust (axum + rusqlite) | 37,959 | 19.981917ms | 137.305541ms | 20.663333ms | 136.923375ms | 57.0 | 2.4 MB | 31.3 MB | 1.5 MB | 27.4 MB | 34 ms | 2372 |
| Bun (Bun.serve + bun:sqlite, 1 process) | 23,350 | 43.384583ms | 56.962292ms | 43.361333ms | 57.0975ms | 39.8 | 14.0 MB | 50.3 MB | 5.3 MB | 20.6 MB | 33 ms | 3698 (article count off) |
| Phoenix (Bandit + Ecto/ecto_sqlite3) | 4,865 | 191.41ms | 477.482958ms | 287.655541ms | 487.66575ms | 1294.5 | 167.7 MB | 327.7 MB | 156.6 MB | 316.6 MB | 501 ms | 1030 (article count off) |
