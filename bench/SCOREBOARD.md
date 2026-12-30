# Scoreboard

Baseline of 2026-12-29 on main 4885c2f5 (0.1.0.alpha5) plus the harness fix d50306c0 (`SECRET_KEY_BASE_DUMMY=1`: without it no Rusp server starts in production mode). Apple M2, 8 cores, macOS 27.0.1. The machine was heavily loaded by other agents (load average 11-240): every wall-clock row is **noisy**; instruction counts, cycles and footprints are what to trust. Rivals as written (copies of the competitor workspace, Bun 1.5.0 pinned, Phoenix releases built offline).

Marks: **LOSS** = a rival beats Rusp; **C+10%** = Rusp more than ~10% off hand-written C.

## Startup, idle memory, supervision and concurrency (load-independent counters)

| Metric | Rusp | Leader | Gap | Mark |
|---|--:|---|--:|---|
| Instructions to the first answer (hello, `bench/startup_run.rb`, median of 9) | 23.8 M | Rust 25.0 M (floor 22.0 M); C 15.4 M | +55% vs C | C+10% |
| Idle footprint (hello: solo + its watchdog) | 3.16-3.27 MB | Rust 2.50-2.78 MB; C 1.44 MB | +18-31% vs Rust | LOSS |
| Idle footprint (CRUD, SQLite: lean master + worker 0) | 3.92 MB | Rust 1.48 MB | +165% | LOSS |
| Startup to first response (CRUD) | 54.7 ms | Rust 15.7 ms | +248% | LOSS |
| Binary size (hello) | 2.50 MiB | C 0.05 MiB; Rust 2.58 MiB | Rusp beats Rust | C+10% |
| SIGKILL mid-load (`sup_run.rb` recover, 16 clients) | 6,491 failed, 3.2 s gap | Phoenix 0 failed; C 13 | | LOSS: **fixed** in abe9c0c6 (0-1 failed, 7-35 ms) |
| 20,000 held long-polls | 17,132 held | C, Go, Rust: 20,000 | | LOSS: **fixed** in abe9c0c6 (20,000) |
| Memory per held long-poll | 11.1 KB | C 5.2 KB; Phoenix 9.3 KB | +19% vs Phoenix | LOSS |
| Spawn, memory per parked task (100k / 1M) | 1,871 / 827 B | Rust 327 B; C 48 B | +153% | LOSS (stackless is opt-in) |
| Spawn, instructions (100k) | 561 M | Rust 366 M | +53% | LOSS |
| Ring 1000 x 1M, instructions | 1.84 G | Rust 1.23 G; Go 1.73 G | +49% | LOSS |
| Ping-pong 1M, instructions | 2.29 G | Rust 2.28 G | +0.6% | LOSS (level) |
| Fan-out 10k x 20, instructions | 698 M | Rusp leads (Rust 1.03 G) | | |
| Fan-out 10k x 20, peak footprint | 54.8 MB | Rust 10.2 MB | +437% | LOSS |
| Restart one_for_all 1000, instructions | 234 M | Rust 205 M | +14% | LOSS |
| Restart storm, restarts/s | 3.2 M | Rusp leads (Go 0.75 M) | | |
| Good requests/s while 1% hit a 50 ms CPU hog | 11.9 k | Phoenix 28.0 k | +136% | LOSS |
| Footprint under the crash mix (64 clients) | 34.6 MB | Rust 4.1 MB | +744% | LOSS |

Not yet measured in this baseline: `bench/live_run.rb` (Live vs LiveView), `prod_run.rb` (TLS + PostgreSQL), the Campfire comparison, page_run on PostgreSQL and MySQL, scale (10k-100k sockets).

## HTTP, WebSocket, page and CRUD (`bench/scoreboard.rb`, 3 interleaved rounds)

## HTTP

| Metric | Winner | Margin | Rusp rank | Rusp | Rusp's gap | Load | |
|---|---|--:|--:|--:|--:|--:|---|
| hello, 64 clients: req/s | (Go fasthttp) 124,309 | +14.8% | 4 of 7 | 96,142 | 29.3% | 127.4 | noisy |
| hello, 64 clients: p50 | (Rust) 0.227 ms | +80.7% | 4 of 7 | 0.444 ms | 96.1% | 127.4 | noisy |
| hello, 64 clients: p99 | (Go fasthttp) 1.76 ms | +29.0% | 3 of 7 | 3.00 ms | 70.2% | 127.4 | noisy |
| hello, 1024 clients: req/s | (Rust) 97,875 | +12.6% | 2 of 7 | 86,919 | 12.6% | 122.8 | noisy |
| hello, 1024 clients: p50 | (Phoenix) 5.47 ms | +72.9% | 4 of 7 | 10.3 ms | 88.3% | 122.8 | noisy |
| hello, 1024 clients: p99 | (Go fasthttp) 17.4 ms | +48.4% | 4 of 7 | 56.3 ms | 223.2% | 122.8 | noisy |
| hello, 10k keep-alive: req/s | (Phoenix) 38,340 | +26.9% | 3 of 7 | 25,042 | 53.1% | 140.1 | noisy |
| hello, 10k keep-alive: p50 | (Phoenix) 251.6 ms | +19.6% | 3 of 7 | 326.4 ms | 29.7% | 140.1 | noisy |
| hello, 10k keep-alive: p99 | (Phoenix) 929.4 ms | +59.9% | 2 of 7 | 1485.7 ms | 59.9% | 140.1 | noisy |
| JSON, 64 clients: req/s | (Go fasthttp) 121,391 | +16.9% | 2 of 7 | 103,876 | 16.9% | 128.6 | noisy |
| JSON, 64 clients: p50 | (Rust) 0.195 ms | +120.8% | 4 of 7 | 0.455 ms | 133.4% | 128.6 | noisy |
| JSON, 64 clients: p99 | (Go fasthttp) 1.80 ms | +38.3% | 3 of 7 | 2.79 ms | 55.0% | 128.6 | noisy |
| JSON, 1024 clients: req/s | (Rusp) 94,656 | +4.1% | 1 of 7 | 94,656 | wins | 132.1 | noisy |
| JSON, 1024 clients: p50 | (Phoenix) 5.85 ms | +40.4% | 4 of 7 | 10.2 ms | 74.8% | 132.1 | noisy |
| JSON, 1024 clients: p99 | (C) 39.3 ms | +4.6% | 3 of 7 | 46.0 ms | 17.1% | 132.1 | noisy |
| JSON, 10k keep-alive: req/s | (Bun) 31,360 | +12.1% | 3 of 7 | 23,791 | 31.8% | 131.5 | noisy |
| JSON, 10k keep-alive: p50 | (Bun) 271.4 ms | +11.1% | 3 of 7 | 313.9 ms | 15.6% | 131.5 | noisy |
| JSON, 10k keep-alive: p99 | (Bun) 1163.9 ms | +17.1% | 4 of 7 | 1745.1 ms | 49.9% | 131.5 | noisy |

## Page and CRUD

| Metric | Winner | Margin | Rusp rank | Rusp | Rusp's gap | Load | |
|---|---|--:|--:|--:|--:|--:|---|
| Page HTML, 64 clients: req/s | (Rust) 44,829 | +1.8% | 3 of 6 | 41,762 | 7.3% | 121.2 | noisy |
| Page HTML, 64 clients: p99 | (Rust) 5.46 ms | +75.1% | 2 of 6 | 9.57 ms | 75.1% | 121.2 | noisy |
| Page JSON, 64 clients: req/s | (C) 48,935 | +7.9% | 3 of 6 | 40,031 | 22.2% | 125.9 | noisy |
| Page JSON, 64 clients: p99 | (Rust) 6.20 ms | +35.4% | 2 of 6 | 8.40 ms | 35.4% | 125.9 | noisy |
| CRUD mix, 64 clients: req/s | (Rusp) 31,818 | +36.6% | 1 of 6 | 31,818 | wins | 151.9 | noisy |
| CRUD mix, 64 clients: p99 | (Rust) 12.2 ms | +35.7% | 2 of 6 | 16.6 ms | 35.7% | 151.9 | noisy |

## WebSocket

| Metric | Winner | Margin | Rusp rank | Rusp | Rusp's gap | Load | |
|---|---|--:|--:|--:|--:|--:|---|
| WebSocket echo, 64 clients: msg/s | (C) 91,005 | +0.9% | 4 of 6 | 78,951 | 15.3% | 73.2 | noisy |
| WebSocket echo, 64 clients: p99 | (Rust) 2.47 ms | +46.9% | 2 of 6 | 3.63 ms | 46.9% | 73.2 | noisy |
| WebSocket echo, 1,000 clients: msg/s | (C) 88,311 | +4.0% | 4 of 6 | 81,008 | 9.0% | 76.0 | noisy |
| WebSocket echo, 1,000 clients: p99 | (Rusp) 41.2 ms | +14.6% | 1 of 6 | 41.2 ms | wins | 76.0 | noisy |
| WebSocket echo, 10,000 clients: msg/s | (Phoenix) 51,544 | +7.4% | 6 of 6 | 21,068 | 144.7% | 62.1 | noisy |
| WebSocket echo, 10,000 clients: p99 | (Phoenix) 410.3 ms | +60.9% | 6 of 6 | 1939.5 ms | 372.7% | 62.1 | noisy |
| Fan-out, 1,000 subscribers: deliveries/s | (Rusp) 480,492 | +4.0% | 1 of 6 | 480,492 | wins | 42.2 | noisy |
| Fan-out, 1,000 subscribers: p99 | (C) 33.0 ms | +3.6% | 2 of 6 | 34.2 ms | 3.6% | 42.2 | noisy |

## Memory

| Metric | Winner | Margin | Rusp rank | Rusp | Rusp's gap | Load | |
|---|---|--:|--:|--:|--:|--:|---|
| Idle footprint (hello) | (C) 1.45 MB | +91.7% | 3 of 7 | 3.20 MB | 120.7% | 131.5 | noisy |
| Idle RSS (hello) | (C) 1.91 MB | +129.3% | 3 of 7 | 4.50 MB | 135.6% | 131.5 | noisy |
| Peak footprint under load (hello, 64 clients) | (C) 2.84 MB | +63.4% | 6 of 7 | 33.14 MB | 1066.9% | 131.5 | noisy |
| Peak RSS under load (hello, 64 clients) | (C) 2.94 MB | +83.3% | 6 of 7 | 46.61 MB | 1485.4% | 131.5 | noisy |
| Footprint after load (hello) | (Rusp) 1.33 MB | +86.5% | 1 of 7 | 1.33 MB | wins | 131.5 | noisy |
| RSS after load (hello) | (C) 0.80 MB | +15.0% | 2 of 7 | 0.92 MB | 15.0% | 131.5 | noisy |
| Peak footprint under load (page) | (Rust) 7.16 MB | +8.4% | 5 of 6 | 79.08 MB | 1004.5% | 122.5 | noisy |
| Peak footprint under load (CRUD) | (C) 4.53 MB | +73.1% | 5 of 6 | 81.14 MB | 1691.2% | 151.9 | noisy |

## Footprint

| Metric | Winner | Margin | Rusp rank | Rusp | Rusp's gap | Load | |
|---|---|--:|--:|--:|--:|--:|---|
| Binary size (hello) | (C) 0.05 MB | +4900.0% | 2 of 7 | 2.50 MB | 4900.0% | 131.5 | noisy |
| Startup to first response (hello) | (C) 6.80 ms | +67.6% | 5 of 7 | 15.0 ms | 120.6% | 131.5 | noisy |
| Idle CPU (hello, % of a core) | (Rusp = C = Go fasthttp = Rust = Go net/http) 0.00% | tie | 1 of 7 | 0.00% | ties | 131.5 | noisy |

## Where Rusp loses, by size

| # | Metric | Winner | Rusp's gap | |
|--:|---|---|--:|---|
| 1 | Footprint: Binary size (hello) | C | 4900.0% | noisy |
| 2 | Memory: Peak footprint under load (CRUD) | C | 1691.2% | noisy |
| 3 | Memory: Peak RSS under load (hello, 64 clients) | C | 1485.4% | noisy |
| 4 | Memory: Peak footprint under load (hello, 64 clients) | C | 1066.9% | noisy |
| 5 | Memory: Peak footprint under load (page) | Rust | 1004.5% | noisy |
| 6 | WebSocket: WebSocket echo, 10,000 clients: p99 | Phoenix | 372.7% | noisy |
| 7 | HTTP: hello, 1024 clients: p99 | Go fasthttp | 223.2% | noisy |
| 8 | WebSocket: WebSocket echo, 10,000 clients: msg/s | Phoenix | 144.7% | noisy |
| 9 | Memory: Idle RSS (hello) | C | 135.6% | noisy |
| 10 | HTTP: JSON, 64 clients: p50 | Rust | 133.4% | noisy |
| 11 | Memory: Idle footprint (hello) | C | 120.7% | noisy |
| 12 | Footprint: Startup to first response (hello) | C | 120.6% | noisy |
| 13 | HTTP: hello, 64 clients: p50 | Rust | 96.1% | noisy |
| 14 | HTTP: hello, 1024 clients: p50 | Phoenix | 88.3% | noisy |
| 15 | Page and CRUD: Page HTML, 64 clients: p99 | Rust | 75.1% | noisy |
| 16 | HTTP: JSON, 1024 clients: p50 | Phoenix | 74.8% | noisy |
| 17 | HTTP: hello, 64 clients: p99 | Go fasthttp | 70.2% | noisy |
| 18 | HTTP: hello, 10k keep-alive: p99 | Phoenix | 59.9% | noisy |
| 19 | HTTP: JSON, 64 clients: p99 | Go fasthttp | 55.0% | noisy |
| 20 | HTTP: hello, 10k keep-alive: req/s | Phoenix | 53.1% | noisy |
| 21 | HTTP: JSON, 10k keep-alive: p99 | Bun | 49.9% | noisy |
| 22 | WebSocket: WebSocket echo, 64 clients: p99 | Rust | 46.9% | noisy |
| 23 | Page and CRUD: CRUD mix, 64 clients: p99 | Rust | 35.7% | noisy |
| 24 | Page and CRUD: Page JSON, 64 clients: p99 | Rust | 35.4% | noisy |
| 25 | HTTP: JSON, 10k keep-alive: req/s | Bun | 31.8% | noisy |
| 26 | HTTP: hello, 10k keep-alive: p50 | Phoenix | 29.7% | noisy |
| 27 | HTTP: hello, 64 clients: req/s | Go fasthttp | 29.3% | noisy |
| 28 | Page and CRUD: Page JSON, 64 clients: req/s | C | 22.2% | noisy |
| 29 | HTTP: JSON, 1024 clients: p99 | C | 17.1% | noisy |
| 30 | HTTP: JSON, 64 clients: req/s | Go fasthttp | 16.9% | noisy |
| 31 | HTTP: JSON, 10k keep-alive: p50 | Bun | 15.6% | noisy |
| 32 | WebSocket: WebSocket echo, 64 clients: msg/s | C | 15.3% | noisy |
| 33 | Memory: RSS after load (hello) | C | 15.0% | noisy |
| 34 | HTTP: hello, 1024 clients: req/s | Rust | 12.6% | noisy |
| 35 | WebSocket: WebSocket echo, 1,000 clients: msg/s | C | 9.0% | noisy |
| 36 | Page and CRUD: Page HTML, 64 clients: req/s | Rust | 7.3% | noisy |
| 37 | WebSocket: Fan-out, 1,000 subscribers: p99 | C | 3.6% | noisy |

## Every server, medians

**HTTP**

| Metric | Rusp | Bun | C | Go fasthttp | Go net/http | Phoenix | Rust |
|---|--:|--:|--:|--:|--:|--:|--:|
| hello, 64 clients: req/s | 96,142 | 82,264 | 91,107 | 124,309 | 108,299 | 54,176 | 104,477 |
| hello, 64 clients: p50 | 0.444 ms | 0.548 ms | 0.559 ms | 0.479 ms | 0.441 ms | 0.410 ms | 0.227 ms |
| hello, 64 clients: p99 | 3.00 ms | 3.01 ms | 2.28 ms | 1.76 ms | 3.41 ms | 14.7 ms | 7.63 ms |
| hello, 1024 clients: req/s | 86,919 | 54,207 | 83,116 | 86,165 | 73,728 | 61,287 | 97,875 |
| hello, 1024 clients: p50 | 10.3 ms | 16.2 ms | 11.7 ms | 12.2 ms | 9.62 ms | 5.47 ms | 9.46 ms |
| hello, 1024 clients: p99 | 56.3 ms | 61.7 ms | 25.8 ms | 17.4 ms | 78.4 ms | 132.4 ms | 50.9 ms |
| hello, 10k keep-alive: req/s | 25,042 | 30,221 | 14,847 | 22,735 | 22,076 | 38,340 | 21,594 |
| hello, 10k keep-alive: p50 | 326.4 ms | 361.1 ms | 465.7 ms | 301.0 ms | 357.2 ms | 251.6 ms | 356.3 ms |
| hello, 10k keep-alive: p99 | 1485.7 ms | 1636.2 ms | 2733.2 ms | 1932.3 ms | 1933.9 ms | 929.4 ms | 2094.1 ms |
| JSON, 64 clients: req/s | 103,876 | 65,264 | 92,644 | 121,391 | 103,101 | 56,438 | 102,167 |
| JSON, 64 clients: p50 | 0.455 ms | 0.611 ms | 0.553 ms | 0.468 ms | 0.430 ms | 0.443 ms | 0.195 ms |
| JSON, 64 clients: p99 | 2.79 ms | 5.85 ms | 2.49 ms | 1.80 ms | 3.93 ms | 13.1 ms | 7.50 ms |
| JSON, 1024 clients: req/s | 94,656 | 61,266 | 76,542 | 87,976 | 90,951 | 65,533 | 90,260 |
| JSON, 1024 clients: p50 | 10.2 ms | 14.9 ms | 11.7 ms | 10.4 ms | 9.67 ms | 5.85 ms | 8.21 ms |
| JSON, 1024 clients: p99 | 46.0 ms | 51.1 ms | 39.3 ms | 41.1 ms | 53.4 ms | 127.7 ms | 84.0 ms |
| JSON, 10k keep-alive: req/s | 23,791 | 31,360 | 22,638 | 23,541 | 27,967 | 5,599 | 22,429 |
| JSON, 10k keep-alive: p50 | 313.9 ms | 271.4 ms | 345.3 ms | 327.1 ms | 301.7 ms | 1133.9 ms | 351.9 ms |
| JSON, 10k keep-alive: p99 | 1745.1 ms | 1163.9 ms | 1476.6 ms | 2165.2 ms | 1363.4 ms | 2287.5 ms | 1924.8 ms |

**Page and CRUD**

| Metric | Rusp | Bun | C | Go | Phoenix | Rust |
|---|--:|--:|--:|--:|--:|--:|
| Page HTML, 64 clients: req/s | 41,762 | 4,963 | 44,048 | 19,463 | 1,061 | 44,829 |
| Page HTML, 64 clients: p99 | 9.57 ms | 59.3 ms | 12.7 ms | 22.8 ms | 199.9 ms | 5.46 ms |
| Page JSON, 64 clients: req/s | 40,031 | 8,075 | 48,935 | 20,624 | 1,082 | 45,352 |
| Page JSON, 64 clients: p99 | 8.40 ms | 41.9 ms | 15.0 ms | 19.2 ms | 300.3 ms | 6.20 ms |
| CRUD mix, 64 clients: req/s | 31,818 | 11,099 | 22,998 | 16,340 | 1,569 | 23,295 |
| CRUD mix, 64 clients: p99 | 16.6 ms | 31.4 ms | 30.5 ms | 25.3 ms | 222.7 ms | 12.2 ms |

**WebSocket**

| Metric | Rusp | Bun | C | Go | Phoenix | Rust |
|---|--:|--:|--:|--:|--:|--:|
| WebSocket echo, 64 clients: msg/s | 78,951 | 74,939 | 91,005 | 90,209 | 71,576 | 89,643 |
| WebSocket echo, 64 clients: p99 | 3.63 ms | 4.37 ms | 9.56 ms | 10.5 ms | 9.91 ms | 2.47 ms |
| WebSocket echo, 1,000 clients: msg/s | 81,008 | 63,511 | 88,311 | 82,963 | 65,267 | 84,934 |
| WebSocket echo, 1,000 clients: p99 | 41.2 ms | 47.2 ms | 122.9 ms | 157.6 ms | 110.1 ms | 74.2 ms |
| WebSocket echo, 10,000 clients: msg/s | 21,068 | 44,153 | 35,269 | 36,054 | 51,544 | 47,991 |
| WebSocket echo, 10,000 clients: p99 | 1939.5 ms | 660.0 ms | 1111.0 ms | 1552.0 ms | 410.3 ms | 689.1 ms |
| Fan-out, 1,000 subscribers: deliveries/s | 480,492 | 435,550 | 461,987 | 247,813 | 180,100 | 244,009 |
| Fan-out, 1,000 subscribers: p99 | 34.2 ms | 34.2 ms | 33.0 ms | 53.4 ms | 75.8 ms | 54.9 ms |

**Memory**

| Metric | Rusp | Bun | C | Go | Go fasthttp | Go net/http | Phoenix | Rust |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| Idle footprint (hello) | 3.20 MB | 4.88 MB | 1.45 MB | -- | 4.17 MB | 3.56 MB | 91.29 MB | 2.78 MB |
| Idle RSS (hello) | 4.50 MB | 13.16 MB | 1.91 MB | -- | 10.36 MB | 9.86 MB | 12.49 MB | 4.38 MB |
| Peak footprint under load (hello, 64 clients) | 33.14 MB | 13.59 MB | 2.84 MB | -- | 12.97 MB | 13.08 MB | 133.94 MB | 4.64 MB |
| Peak RSS under load (hello, 64 clients) | 46.61 MB | 26.68 MB | 2.94 MB | -- | 18.48 MB | 20.31 MB | 62.21 MB | 5.39 MB |
| Footprint after load (hello) | 1.33 MB | 5.94 MB | 2.48 MB | -- | 12.97 MB | 13.06 MB | 105.16 MB | 4.64 MB |
| RSS after load (hello) | 0.92 MB | 14.87 MB | 0.80 MB | -- | 8.64 MB | 8.20 MB | 12.46 MB | 1.98 MB |
| Peak footprint under load (page) | 79.08 MB | 29.99 MB | 7.76 MB | 17.38 MB | -- | -- | 231.30 MB | 7.16 MB |
| Peak footprint under load (CRUD) | 81.14 MB | 22.88 MB | 4.53 MB | 17.80 MB | -- | -- | 190.33 MB | 7.84 MB |

**Footprint**

| Metric | Rusp | Bun | C | Go fasthttp | Go net/http | Phoenix | Rust |
|---|--:|--:|--:|--:|--:|--:|--:|
| Binary size (hello) | 2.50 MB | 132.28 MB | 0.05 MB | 7.95 MB | 7.62 MB | 22.63 MB | 2.58 MB |
| Startup to first response (hello) | 15.0 ms | 21.5 ms | 6.80 ms | 14.0 ms | 13.8 ms | 1361.3 ms | 11.4 ms |
| Idle CPU (hello, % of a core) | 0.00% | 0.10% | 0.00% | 0.00% | 0.00% | 0.05% | 0.00% |

## Steps that failed or were skipped

- http round 1 Bun: failed (/Users/macbookpro/Documents/Izeesoft/RubyApp/Rusp/.claude/worktrees/bench-lead-3f0991/tmp/scoreboard/logs/http-r1-Bun.log)
- http round 1 Phoenix: failed (/Users/macbookpro/Documents/Izeesoft/RubyApp/Rusp/.claude/worktrees/bench-lead-3f0991/tmp/scoreboard/logs/http-r1-Phoenix.log)
- ws round 1 Node: failed (/Users/macbookpro/Documents/Izeesoft/RubyApp/Rusp/.claude/worktrees/bench-lead-3f0991/tmp/scoreboard/logs/ws-r1-Node.log)
- ws round 2 Node: failed (/Users/macbookpro/Documents/Izeesoft/RubyApp/Rusp/.claude/worktrees/bench-lead-3f0991/tmp/scoreboard/logs/ws-r2-Node.log)
- ws round 3 Node: failed (/Users/macbookpro/Documents/Izeesoft/RubyApp/Rusp/.claude/worktrees/bench-lead-3f0991/tmp/scoreboard/logs/ws-r3-Node.log)
- page round 3 C (kqueue: failed (/Users/macbookpro/Documents/Izeesoft/RubyApp/Rusp/.claude/worktrees/bench-lead-3f0991/tmp/scoreboard/logs/page-r3-C__kqueue.log)
