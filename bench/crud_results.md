# CRUD benchmark results

Apple M2, 8 cores. JSON API over SQLite (bench/crud/SPEC.md): 60% `GET /articles?page=N` (20 articles + authors), 25% `GET /articles/:id`, 10% `POST /articles`, 4% `PATCH /articles/:id`, 1% `DELETE /articles/:id`, all writing to one WAL-mode SQLite file (a fresh copy of the seed per server). Load generator `bench/crudload` on the same machine, 64 keep-alive connections, one request in flight each, 5s after a 1s warm-up. Every server passed the scripted validation first. Generated 2026-12-23 08:47 UTC; load average { 9.24 9.43 8.73 } at the start, { 7.98 9.03 8.64 } at the end.

| Server | req/s | p50 | p99 | writes p50 | writes p99 | µs CPU/req | RSS idle | RSS after load | Footprint idle | Footprint after load | Startup | Errors |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 44,596 | 495.375µs | 19.187042ms | 693.416µs | 21.373458ms | 60.8 | 31.1 MB | 105.6 MB | 20.8 MB | 67.2 MB | 28 ms | 0 |
| C (kqueue/epoll + sqlite3, hand-written) | 49,434 | 268.958µs | 19.414916ms | 474.042µs | 24.365958ms | 36.3 | 4.3 MB | 8.7 MB | 3.5 MB | 4.5 MB | 38 ms | 0 |
| Go (net/http + go-sqlite3) | 33,287 | 1.362375ms | 8.237291ms | 3.042375ms | 37.247458ms | 151.0 | 11.7 MB | 30.9 MB | 3.7 MB | 19.3 MB | 31 ms | 0 |
| Rust (axum + rusqlite) | 47,017 | 1.16775ms | 4.336917ms | 1.3855ms | 10.841084ms | 46.1 | 2.4 MB | 9.6 MB | 1.4 MB | 6.4 MB | 31 ms | 0 |
| Bun (Bun.serve + bun:sqlite, 1 process) | 26,842 | 2.23325ms | 7.583125ms | 2.233208ms | 7.657916ms | 36.4 | 13.7 MB | 46.6 MB | 5.2 MB | 17.7 MB | 59 ms | 0 |
| Phoenix (Bandit + Ecto/ecto_sqlite3) | 9,948 | 6.062334ms | 14.181958ms | 8.647541ms | 15.969667ms | 700.3 | 89.9 MB | 68.7 MB | 153.6 MB | 192.1 MB | 421 ms | 0 |

Memory columns (RSS, footprint) re-measured 2026-12-23 23:52 UTC with the current build, load average { 76.46 46.30 49.30 } (the other columns are from the run above; RSS sums every process, footprint is macOS phys_footprint, see bench/mem.rb).

Article count after the run matched creates − deletes for every server.
