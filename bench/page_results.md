# Room page benchmark results

Apple M2, 8 cores. `GET /rooms/1` (two SQLite queries, 40 rows, 22,557-byte HTML page) and `GET /rooms/1/messages.json` (same rows, 12,249-byte JSON); see bench/page/SPEC.md. Load generator `bench/loadgen` on the same machine, 64 keep-alive connections, 5s per cell after a 1s warm-up. Every server's output was checked byte for byte before timing. Generated 2026-12-24 01:56 UTC.

## One request in flight per connection

| Server | HTML req/s | HTML µs CPU/req | HTML p50 | HTML p99 | JSON req/s | JSON µs CPU/req | JSON p50 | JSON p99 |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 37,411 | 71.0 | 451.667µs | 38.050208ms | 37,496 | 67.8 | 558.333µs | 32.833833ms |
| C (kqueue + sqlite3, hand-written) | 63,749 | 49.1 | 622.334µs | 3.981125ms | 85,367 | 45.6 | 410µs | 10.529333ms |
| Go (net/http + go-sqlite3) | 29,567 | 144.6 | 859.125µs | 12.292083ms | 31,472 | 130.5 | 790.625µs | 12.340416ms |
| Rust (axum + rusqlite) | 44,193 | 62.5 | 1.123542ms | 6.906834ms | 47,280 | 54.7 | 1.000583ms | 5.980041ms |
| Bun (Bun.serve + bun:sqlite, 1 process) | 4,023 | 161.9 | 12.344208ms | 56.577666ms | 9,111 | 77.9 | 5.105209ms | 35.804209ms |
| Phoenix (Bandit + Ecto/ecto_sqlite3) | 3,453 | 1417.3 | 17.52925ms | 29.880084ms | 3,816 | 1371.4 | 16.297458ms | 28.476375ms |

## 16 requests pipelined per connection

| Server | HTML req/s | HTML µs CPU/req | HTML p50 | HTML p99 | JSON req/s | JSON µs CPU/req | JSON p50 | JSON p99 |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 79,010 | 56.2 | 8.028459ms | 59.077958ms | 85,275 | 53.2 | 8.003625ms | 53.220375ms |
| C (kqueue + sqlite3, hand-written) | 127,484 | 38.4 | 5.068917ms | 34.960625ms | 146,120 | 35.1 | 4.970875ms | 27.378792ms |
| Go (net/http + go-sqlite3) | 30,942 | 143.2 | 32.303208ms | 51.404291ms | 22,799 | 139.2 | 38.475958ms | 115.062458ms |
| Rust (axum + rusqlite) | 43,459 | 48.8 | 20.469834ms | 89.3615ms | 58,076 | 46.4 | 15.771667ms | 55.299709ms |
| Bun (Bun.serve + bun:sqlite, 1 process) | 11,043 | 89.9 | 87.242708ms | 160.047375ms | 18,915 | 51.8 | 53.285ms | 66.400792ms |
| Phoenix (Bandit + Ecto/ecto_sqlite3) | 3,686 | 1441.8 | 273.74825ms | 326.157417ms | 602 | 1764.7 | 2.070636666s | 2.433165625s |

## Footprint

RSS sums every process of the server (shared pages once per process); footprint is macOS phys_footprint, the private dirty + compressed memory each process is charged for (bench/mem.rb).

| Server | Startup to first accept | RSS idle | RSS after load | Footprint idle | Footprint after load |
|---|--:|--:|--:|--:|--:|
| Facet (Spinel) | 28 ms | 47.6 MB | 157.8 MB | 21.6 MB | 119.6 MB |
| C (kqueue + sqlite3, hand-written) | 30 ms | 4.6 MB | 8.8 MB | 3.8 MB | 7.8 MB |
| Go (net/http + go-sqlite3) | 33 ms | 12.2 MB | 30.2 MB | 4.2 MB | 20.7 MB |
| Rust (axum + rusqlite) | 36 ms | 3.9 MB | 7.1 MB | 2.6 MB | 5.9 MB |
| Bun (Bun.serve + bun:sqlite, 1 process) | 81 ms | 20.4 MB | 50.4 MB | 6.5 MB | 18.5 MB |
| Phoenix (Bandit + Ecto/ecto_sqlite3) | 791 ms | 175.3 MB | 207.8 MB | 164.2 MB | 196.7 MB |

## Not ranked

* Bun (8 processes, reusePort): skipped (SO_REUSEPORT does not balance on macOS)

Errors across all runs: 0.


## 256 connections

The same run with CONNS=256 (Generated 2026-12-24 02:00 UTC.).

### One request in flight per connection

| Server | HTML req/s | HTML µs CPU/req | HTML p50 | HTML p99 | JSON req/s | JSON µs CPU/req | JSON p50 | JSON p99 |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 34,231 | 84.3 | 2.783834ms | 77.049125ms | 40,636 | 66.3 | 2.291917ms | 69.957209ms |
| C (kqueue + sqlite3, hand-written) | 58,517 | 49.5 | 1.471583ms | 58.024959ms | 80,184 | 45.5 | 1.3905ms | 38.643167ms |
| Go (net/http + go-sqlite3) | 34,151 | 137.3 | 6.495584ms | 23.163417ms | 38,366 | 121.9 | 5.768667ms | 20.971959ms |
| Rust (axum + rusqlite) | 64,191 | 68.6 | 3.626042ms | 11.807125ms | 73,075 | 60.7 | 3.157917ms | 10.235958ms |
| Bun (Bun.serve + bun:sqlite, 1 process) | 10,250 | 95.3 | 24.689417ms | 35.02275ms | 15,225 | 58.6 | 14.874292ms | 56.913375ms |
| Phoenix (Bandit + Ecto/ecto_sqlite3) | 2,079 | 1643.4 | 122.424ms | 156.211583ms | 2,254 | 1547.0 | 110.557833ms | 171.882667ms |

### 16 requests pipelined per connection

| Server | HTML req/s | HTML µs CPU/req | HTML p50 | HTML p99 | JSON req/s | JSON µs CPU/req | JSON p50 | JSON p99 |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 50,957 | 56.7 | 78.29575ms | 193.641375ms | 59,369 | 50.8 | 65.758917ms | 184.948083ms |
| C (kqueue + sqlite3, hand-written) | 114,232 | 44.9 | 32.365583ms | 87.136541ms | 144,527 | 36.2 | 25.783583ms | 67.772792ms |
| Go (net/http + go-sqlite3) | 37,078 | 130.1 | 108.7735ms | 161.89425ms | 43,008 | 113.7 | 93.532125ms | 141.140334ms |
| Rust (axum + rusqlite) | 77,148 | 58.9 | 51.32025ms | 121.231209ms | 89,263 | 50.6 | 43.928125ms | 106.734125ms |
| Bun (Bun.serve + bun:sqlite, 1 process) | 4,018 | 192.3 | 1.015552667s | 1.180732084s | 17,497 | 53.1 | 231.381167ms | 348.745875ms |
| Phoenix (Bandit + Ecto/ecto_sqlite3) | 1,638 | 1978.6 | 2.297492792s | 2.600392459s | 0 | Inf | 0s | 0s |

### Footprint

RSS sums every process of the server (shared pages once per process); footprint is macOS phys_footprint, the private dirty + compressed memory each process is charged for (bench/mem.rb).

| Server | Startup to first accept | RSS idle | RSS after load | Footprint idle | Footprint after load |
|---|--:|--:|--:|--:|--:|
| Facet (Spinel) | 25 ms | 47.7 MB | 201.3 MB | 21.8 MB | 160.6 MB |
| C (kqueue + sqlite3, hand-written) | 34 ms | 4.6 MB | 12.0 MB | 3.8 MB | 11.0 MB |
| Go (net/http + go-sqlite3) | 26 ms | 12.1 MB | 36.2 MB | 4.1 MB | 24.2 MB |
| Rust (axum + rusqlite) | 33 ms | 3.9 MB | 12.2 MB | 2.6 MB | 10.7 MB |
| Bun (Bun.serve + bun:sqlite, 1 process) | 90 ms | 20.4 MB | 48.9 MB | 6.5 MB | 18.3 MB |
| Phoenix (Bandit + Ecto/ecto_sqlite3) | 774 ms | 174.5 MB | 192.8 MB | 163.4 MB | 292.2 MB |

## 1024 connections

The same run with CONNS=1024 (Generated 2026-12-24 02:04 UTC.).

### One request in flight per connection

| Server | HTML req/s | HTML µs CPU/req | HTML p50 | HTML p99 | JSON req/s | JSON µs CPU/req | JSON p50 | JSON p99 |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 42,879 | 81.8 | 21.361292ms | 63.971542ms | 48,466 | 74.6 | 17.595292ms | 65.430125ms |
| C (kqueue + sqlite3, hand-written) | 48,351 | 67.0 | 20.728417ms | 54.331375ms | 76,754 | 46.1 | 8.477584ms | 57.674375ms |
| Go (net/http + go-sqlite3) | 27,260 | 133.9 | 31.6225ms | 126.39025ms | 30,368 | 115.4 | 28.272917ms | 113.289833ms |
| Rust (axum + rusqlite) | 43,601 | 76.0 | 19.905666ms | 76.076958ms | 56,548 | 63.3 | 13.152833ms | 65.492583ms |
| Bun (Bun.serve + bun:sqlite, 1 process) | 4,228 | 152.9 | 243.928958ms | 321.449583ms | 11,144 | 64.0 | 87.748583ms | 156.518208ms |
| Phoenix (Bandit + Ecto/ecto_sqlite3) | 3,017 | 1860.9 | 343.08275ms | 424.644042ms | 2,647 | 2259.9 | 391.269791ms | 444.873167ms |

### 16 requests pipelined per connection

| Server | HTML req/s | HTML µs CPU/req | HTML p50 | HTML p99 | JSON req/s | JSON µs CPU/req | JSON p50 | JSON p99 |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| Facet (Spinel) | 41,261 | 63.2 | 164.193833ms | 1.726729875s | 41,986 | 58.4 | 170.969125ms | 1.297745042s |
| C (kqueue + sqlite3, hand-written) | 81,110 | 40.5 | 136.681542ms | 541.048833ms | 107,084 | 35.1 | 113.361125ms | 576.26675ms |
| Go (net/http + go-sqlite3) | 29,743 | 130.4 | 542.279875ms | 807.314667ms | 33,257 | 110.7 | 495.9625ms | 733.679083ms |
| Rust (axum + rusqlite) | 70,104 | 61.1 | 217.270709ms | 564.019083ms | 82,632 | 51.5 | 187.067875ms | 484.613625ms |
| Bun (Bun.serve + bun:sqlite, 1 process) | 8,435 | 133.4 | 1.236890333s | 3.688447167s | 17,270 | 59.6 | 925.512542ms | 2.284432583s |
| Phoenix (Bandit + Ecto/ecto_sqlite3) | 0 | Inf | 0s | 0s | 0 | Inf | 0s | 0s |

### Footprint

RSS sums every process of the server (shared pages once per process); footprint is macOS phys_footprint, the private dirty + compressed memory each process is charged for (bench/mem.rb).

| Server | Startup to first accept | RSS idle | RSS after load | Footprint idle | Footprint after load |
|---|--:|--:|--:|--:|--:|
| Facet (Spinel) | 33 ms | 43.6 MB | 472.5 MB | 21.2 MB | 429.1 MB |
| C (kqueue + sqlite3, hand-written) | 30 ms | 4.4 MB | 25.5 MB | 3.6 MB | 24.5 MB |
| Go (net/http + go-sqlite3) | 70 ms | 11.9 MB | 70.0 MB | 3.9 MB | 56.4 MB |
| Rust (axum + rusqlite) | 34 ms | 3.9 MB | 34.7 MB | 2.6 MB | 33.2 MB |
| Bun (Bun.serve + bun:sqlite, 1 process) | 128 ms | 20.4 MB | 61.6 MB | 6.5 MB | 17.8 MB |
| Phoenix (Bandit + Ecto/ecto_sqlite3) | 677 ms | 173.7 MB | 314.3 MB | 162.6 MB | 473.1 MB |
