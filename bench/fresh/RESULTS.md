# bench/fresh results

A brand-new Rusp app (`rusp new`, one scaffolded SQLite resource, one Action Cable channel: bench/fresh/app) against the same app in C, Rust, Go, Bun, Node and Elixir/Phoenix (bench/fresh/SPEC.md), every server alone, the same load generator (bench/fresh/loadgen/fload.c, 4 threads, closed loop, 5 s per cell after a 1 s warm-up) on the same machine, under the shared build lock (no build or test suite running). Median of each server's last 3 rounds; rounds interleave the servers in rotating order.

Machine: Apple M2, 8 cores, macOS 27.0.1. Rusp commit measured: `c2061b0b`. Generated 2027-01-02 10:15 UTC.

Memory is macOS phys_footprint summed over the server's whole process tree (bench/mem.rb); peak = highest 0.25 s sample during the cell. Cold start: spawn to the first answered `GET /items/1.json`, second exec of the binary (the first pays the code-signature check). Deploy size: the binary, or what a deploy needs (runtime binary + app + runtime dependencies; a Phoenix release directory).

| Row | Rusp | C | Rust | Go | Bun | Node | Phoenix | Hanami | Rage | Rails-Falcon | Rails-Puma | Roda | Winner | Rusp | Rusp/C |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|---|---|--:|
| JSON read `GET /items/:id.json`, 64 clients: req/s | 97,472 | **127,096** | 117,470 | 62,413 | 68,114 | 77,156 | 26,050 | 2,147 | 41,636 | 9,995 | 10,421 | 29,744 | C | #3 of 12 (C +30%) | 1.30x |
| JSON read `GET /items/:id.json`, 64 clients: p50 ms | 0.50 | 0.43 | 0.50 | 0.39 | 0.75 | **0.29** | 2.32 | 21.8 | 0.65 | 3.43 | 4.17 | 1.48 | Node | #5 of 12 (Node +72%) | 1.17x |
| JSON read `GET /items/:id.json`, 64 clients: p99 ms | 5.65 | 2.30 | **1.44** | 10.5 | 3.10 | 11.4 | 5.36 | 189 | 15.3 | 83.1 | 47.1 | 11.4 | Rust | #5 of 12 (Rust +293%) | 2.46x |
| JSON read `GET /items/:id.json`, 64 clients: p99.9 ms | 27.1 | 7.32 | **4.06** | 27.1 | 6.21 | 84.1 | 9.27 | 454 | 67.0 | 180 | 98.8 | 56.5 | Rust | #5 of 12 (Rust +567%) | 3.70x |
| JSON read `GET /items/:id.json`, 1,024 clients: req/s | 99,653 | **119,921** | 111,193 | 71,170 | 53,654 | 76,530 | 18,445 | 1,447 | 39,640 | 9,672 | 9,074 | 32,604 | C | #3 of 12 (C +20%) | 1.20x |
| JSON read `GET /items/:id.json`, 1,024 clients: p50 ms | 9.01 | 7.09 | 8.14 | 8.11 | 16.0 | **4.83** | 54.7 | 682 | 16.6 | 93.1 | 102 | 23.5 | Node | #5 of 12 (Node +86%) | 1.27x |
| JSON read `GET /items/:id.json`, 1,024 clients: p99 ms | 48.9 | 49.2 | **29.8** | 90.4 | 47.6 | 118 | 92.5 | 1598 | 112 | 301 | 267 | 136 | Rust | #3 of 12 (Rust +64%) | 0.99x |
| JSON read `GET /items/:id.json`, 1,024 clients: p99.9 ms | 78.9 | 104 | **48.9** | 131 | 77.3 | 181 | 102 | 1690 | 176 | 391 | 326 | 161 | Rust | #3 of 12 (Rust +61%) | 0.76x |
| HTML read `GET /items/:id`, 64 clients: req/s | 85,133 | 100,543 | **105,007** | 75,813 | 63,961 | 66,496 | 23,313 | 1,135 | 30,965 | 8,305 | 7,115 | 28,816 | Rust | #3 of 12 (Rust +23%) | 1.18x |
| HTML read `GET /items/:id`, 64 clients: p50 ms | 0.46 | 0.43 | 0.51 | 0.35 | 0.79 | **0.21** | 2.50 | 52.3 | 0.88 | 4.47 | 6.05 | 1.49 | Node | #4 of 12 (Node +119%) | 1.06x |
| HTML read `GET /items/:id`, 64 clients: p99 ms | 4.64 | 3.51 | **2.22** | 7.65 | 3.06 | 19.2 | 6.21 | 166 | 26.5 | 97.3 | 56.8 | 11.8 | Rust | #4 of 12 (Rust +109%) | 1.32x |
| HTML read `GET /items/:id`, 64 clients: p99.9 ms | 34.7 | 19.3 | 7.68 | 21.2 | **5.68** | 101 | 13.7 | 224 | 75.8 | 163 | 132 | 40.8 | Bun | #6 of 12 (Bun +511%) | 1.80x |
| JSON write `POST /items.json`, 64 clients: req/s | 19,314 | 27,692 | **32,894** | 31,483 | 29,474 | 19,560 | 8,799 | 12 | 8,321 | 3,652 | 4,513 | 8,427 | Rust | #6 of 12 (Rust +70%) | 1.43x |
| JSON write `POST /items.json`, 64 clients: p50 ms | 2.35 | 0.77 | 1.48 | 1.32 | 1.53 | **0.30** | 6.44 | 5855 | 5.98 | 8.14 | 11.0 | 0.96 | Node | #7 of 12 (Node +678%) | 3.06x |
| JSON write `POST /items.json`, 64 clients: p99 ms | 17.8 | 22.5 | 8.68 | 10.3 | **6.67** | 68.4 | 19.3 | 5989 | 35.0 | 121 | 67.9 | 109 | Bun | #4 of 12 (Bun +166%) | 0.79x |
| JSON write `POST /items.json`, 64 clients: p99.9 ms | 33.7 | 53.9 | 14.6 | 27.3 | **9.80** | 276 | 127 | 5989 | 59.1 | 201 | 121 | 414 | Bun | #4 of 12 (Bun +244%) | 0.63x |
| Form write `POST /items` (303), 64 clients: req/s | 17,031 | 30,646 | **34,009** | 31,161 | 31,315 | 21,195 | 8,259 | 671 | 7,250 | 4,231 | 4,333 | 8,632 | Rust | #6 of 12 (Rust +100%) | 1.80x |
| Form write `POST /items` (303), 64 clients: p50 ms | 2.47 | 0.55 | 1.51 | 1.32 | 1.50 | **0.28** | 6.73 | 72.1 | 7.06 | 6.28 | 12.0 | 1.24 | Node | #7 of 12 (Node +774%) | 4.48x |
| Form write `POST /items` (303), 64 clients: p99 ms | 19.9 | 21.7 | 8.21 | 10.4 | **6.31** | 68.9 | 22.1 | 351 | 39.2 | 107 | 60.2 | 108 | Bun | #4 of 12 (Bun +215%) | 0.92x |
| Form write `POST /items` (303), 64 clients: p99.9 ms | 36.8 | 84.7 | 15.6 | 17.5 | **10.2** | 265 | 109 | 1170 | 80.5 | 177 | 99.4 | 293 | Bun | #4 of 12 (Bun +261%) | 0.43x |
| WebSocket echo, 1,000 clients: msg/s | 107,900 | 106,762 | 118,933 | 100,855 | **132,221** | 87,100 | 79,171 | 0 | 74,129 | 24,709 | 25,334 | 0 | Bun | #3 of 12 (Bun +23%) | 0.99x |
| WebSocket echo, 1,000 clients: p50 ms | 8.49 | 6.86 | 6.77 | 8.18 | 6.77 | 5.23 | 6.86 | - | **4.93** | 30.2 | 27.3 | - | Rage | #8 of 10 (Rage +72%) | 1.24x |
| WebSocket echo, 1,000 clients: p99 ms | 28.5 | 32.7 | 44.4 | 57.5 | **16.1** | 115 | 81.5 | - | 109 | 149 | 170 | - | Bun | #2 of 10 (Bun +77%) | 0.87x |
| WebSocket echo, 1,000 clients: p99.9 ms | 62.3 | 95.7 | 75.8 | 95.2 | **36.8** | 202 | 139 | - | 155 | 202 | 217 | - | Bun | #2 of 10 (Bun +69%) | 0.65x |
| WebSocket echo, 10,000 clients: msg/s | 30,927 | 28,214 | 32,965 | 27,691 | **37,933** | 27,954 | 33,155 | 0 | 33,061 | 17,039 | 22,457 | 0 | Bun | #5 of 12 (Bun +23%) | 0.91x |
| WebSocket echo, 10,000 clients: p50 ms | 175 | 137 | 109 | 215 | **92.0** | 253 | 214 | - | 226 | 539 | 446 | - | Bun | #4 of 10 (Bun +90%) | 1.28x |
| WebSocket echo, 10,000 clients: p99 ms | 1674 | 1766 | 1699 | 1866 | 1397 | 1472 | 1195 | - | **963** | 1078 | 1078 | - | Rage | #7 of 10 (Rage +74%) | 0.95x |
| WebSocket echo, 10,000 clients: p99.9 ms | 2928 | 3112 | 3498 | 3163 | 3112 | 2995 | 1976 | - | 3230 | **1288** | 1288 | - | Rails-Falcon | #4 of 10 (Rails-Falcon +127%) | 0.94x |
| Broadcast fan-out, 1,000 subscribers: deliveries/s | 594,641 | 594,856 | **1,195,891** | 427,746 | 1,050,841 | 646,097 | 159,956 | 0 | 210,123 | 41,018 | 44,582 | 0 | Rust | #5 of 12 (Rust +101%) | 1.00x |
| Broadcast fan-out, 1,000 subscribers: p50 ms | 7.75 | 6.60 | **3.61** | 9.86 | 5.32 | 6.47 | 30.6 | - | 30.2 | 118 | 107 | - | Rust | #5 of 10 (Rust +115%) | 1.17x |
| Broadcast fan-out, 1,000 subscribers: p99 ms | 27.9 | 28.1 | 13.5 | 41.8 | **12.6** | 27.9 | 89.4 | - | 70.5 | 293 | 243 | - | Bun | #3 of 10 (Bun +122%) | 0.99x |
| Broadcast fan-out, 1,000 subscribers: p99.9 ms | 35.8 | 38.9 | **19.6** | 57.0 | 21.6 | 37.4 | 128 | - | 100 | 341 | 293 | - | Rust | #3 of 10 (Rust +83%) | 0.92x |
| Broadcast fan-out, 10,000 subscribers: deliveries/s | 752,032 | 350,646 | **916,838** | 60,182 | 15,556 | 571,137 | 80,211 | 0 | 14,030 | 42,744 | 40,188 | 0 | Rust | #2 of 12 (Rust +22%) | 0.47x |
| Broadcast fan-out, 10,000 subscribers: p50 ms | **46.8** | 54.4 | 50.2 | 410 | 72.6 | 55.2 | 416 | - | 454 | 1120 | 1179 | - | Rusp | wins | 0.86x |
| Broadcast fan-out, 10,000 subscribers: p99 ms | **201** | 286 | 201 | 958 | 201 | 230 | 1128 | - | 2156 | 2017 | 2017 | - | Rusp | wins | 0.70x |
| Broadcast fan-out, 10,000 subscribers: p99.9 ms | **235** | 318 | 288 | 1086 | 3129 | 416 | 1279 | - | 2173 | 2206 | 2324 | - | Rusp | wins | 0.74x |
| Idle memory (footprint, whole process tree) MB | 4.13 | **2.95** | 7.28 | 4.03 | 5.42 | 161 | 137 | 246 | 328 | 876 | 268 | 151 | C | #3 of 12 (C +40%) | 1.40x |
| Peak memory under JSON read, 64 clients MB | 37.44 | **3.44** | 13.17 | 14.70 | 15.41 | 276 | 153 | 856 | 586 | 957 | 740 | 321 | C | #5 of 12 (C +989%) | 10.89x |
| Peak memory under JSON read, 1,024 clients MB | 38.39 | **4.42** | 36.13 | 57.94 | 15.06 | 325 | 260 | 1116 | 638 | 1063 | 749 | 339 | C | #4 of 12 (C +768%) | 8.68x |
| Peak memory under HTML read, 64 clients MB | 38.74 | **4.42** | 36.30 | 57.42 | 15.48 | 333 | 239 | 1382 | 660 | 1041 | 884 | 356 | C | #4 of 12 (C +776%) | 8.76x |
| Peak memory under JSON write, 64 clients MB | 48.97 | **4.61** | 25.86 | 44.38 | 15.22 | 340 | 176 | 1462 | 689 | 1079 | 912 | 364 | C | #5 of 12 (C +962%) | 10.62x |
| Peak memory under Form write (303), 64 clients MB | 49.30 | **4.61** | 26.30 | 44.28 | 17.38 | 351 | 170 | 1525 | 693 | 1083 | 929 | 370 | C | #5 of 12 (C +969%) | 10.69x |
| Peak memory under WebSocket echo, 1,000 clients MB | 51.82 | **4.70** | 30.27 | 86.28 | 29.94 | 373 | 268 | 2577 | 756 | 1184 | 1076 | 579 | C | #4 of 12 (C +1002%) | 11.02x |
| Peak memory under WebSocket echo, 10,000 clients MB | 45.46 | **11.02** | 85.08 | 624 | 31.20 | 604 | 681 | 2740 | 1524 | 1505 | 1380 | 591 | C | #3 of 12 (C +313%) | 4.13x |
| Peak memory under Broadcast fan-out, 1,000 subscribers MB | 31.99 | **12.05** | 69.08 | 626 | 19.34 | 636 | 637 | 2773 | 1216 | 1542 | 1418 | 609 | C | #3 of 12 (C +166%) | 2.66x |
| Peak memory under Broadcast fan-out, 10,000 subscribers MB | 40.72 | **20.91** | 94.50 | 563 | 24.55 | 795 | 637 | 2703 | 1556 | 1533 | 1429 | 621 | C | #3 of 12 (C +95%) | 1.95x |
| Cold start to first answer ms | 15.9 | **13.2** | 14.9 | 19.8 | 22.9 | 185.0 | 538.8 | 980.4 | 714.4 | 2567.9 | 1461.3 | 336.3 | C | #3 of 12 (C +20%) | 1.20x |
| Cold build of the app s (2 jobs) | 94.2 | 0.51 | 10.3 | 0.51 | **0.00** | 0.00 | 1.64 | 0.17 | 0.20 | 0.27 | 0.22 | 0.16 | Bun | #12 of 12 (Bun +4711000%) | 186.21x |
| Rebuild after a one-line change s (2 jobs) | 94.6 | 0.50 | 10.2 | 0.57 | **0.00** | 0.00 | 1.39 | 0.17 | 0.17 | 0.26 | 0.27 | 0.16 | Bun | #12 of 12 (Bun +4728750%) | 187.65x |
| Binary / deploy size MB | 8.28 | **1.28** | 3.00 | 7.12 | 132 | 135 | 30.94 | 119 | 117 | 136 | 131 | 78.42 | C | #4 of 12 (C +544%) | 6.44x |

**Winner** in bold. Rusp column: `wins`, or its rank and the leader's margin over it.

Load average (1 min) before -> after each server's run, per round:

- Rusp: 17.38->16.33, 14.94->14.03, 10.09->9.44
- C: 14.06->16.45, 9.07->8.69, 13.06->18.83
- Rust: 12.34->13.95, 7.9->15.89, 7.53->10.09
- Go: 15.69->17.42, 8.69->10.03, 18.83->30.56
- Bun: 16.33->14.06, 13.95->9.07, 9.44->7.97
- Node: 12.98->14.47, 11.55->15.53, 15.59->17.8
- Phoenix: 14.47->14.16, 14.45->13.24, 17.8->15.12
- Hanami: 17.42->12.98, 10.03->11.55, 30.56->15.59
- Rage: 14.16->18.37, 13.24->12.14, 15.12->13.53
- Rails-Falcon: 18.37->16.8, 12.14->20.34, 13.53->17.31
- Rails-Puma: 15.78->23.55, 20.34->20.41, 17.31->19.65
- Roda: 23.55->13.07, 19.17->8.5, 19.65->7.53

Errors + failed connects over the rounds kept: Rusp 0, C 0, Rust 0, Go 2275, Bun 4593, Node 0, Phoenix 0, Hanami 66017, Rage 25296, Rails-Falcon 0, Rails-Puma 0, Roda 66006.

Rows Rusp loses: 47 of 50.

## The servers

Every server implements SPEC.md and is started with its production settings; the rival code is not in the repository.

- **Rusp**: `rusp new` + `rusp build` (release, whole program, Spinel 49eda357), defaults only (a worker per core, on-demand; WebSocket placement on 4 workers). One app setting beyond the generator's: `protect_from_forgery using: :header_only` (the generated token check would refuse a load generator's POSTs).
- **C**: hand-written, one kqueue event loop per core sharing one listening socket, a SQLite connection per thread, broadcasts handed between threads through lock-free queues; SQLite 3.55 linked statically; clang -O3.
- **Rust**: tokio (multi-thread) + axum 0.8 + rusqlite 0.38 (bundled SQLite), mimalloc, fat LTO; reads on a per-thread connection, writes through one writer connection (the fastest of three measured layouts); tokio broadcast channel for the room.
- **Go**: net/http + database/sql with mattn/go-sqlite3 (one writer, NumCPU readers) + gorilla/websocket with a per-connection writer goroutine and batched frame writes.
- **Bun**: Bun 1.5.0, `Bun.serve` routes, `bun:sqlite`, native pub/sub; one process (Bun's `reusePort` balancing is Linux-only).
- **Node**: Node 26, `node:http` + `ws` 8 (+bufferutil) + better-sqlite3 (faster than `node:sqlite` here), `node:cluster` with a worker per core, broadcasts relayed through the primary over IPC.
- **Phoenix**: Phoenix 1.8.19 on Bandit 1.16, Ecto + ecto_sqlite3 (pool = schedulers), a WebSock handler speaking Action Cable with Phoenix.PubSub (frame encoded once), `MIX_ENV=prod` release with ERTS, `RELEASE_DISTRIBUTION=none`.
- **Blood** (anomalyco/blood v0.0.30, pre-alpha): not yet built: building its toolchain from source waits for the user's approval.
- **Rattle** (anthropics/rattle 3237c149, research preview): no row. Its compiler is itself an x86-64 Linux executable (the Cargo-built stage is only the AnTT proof assistant; stages 2-5 produce `build/rattle`, an x86-64 ELF), and its bootstrap needs x86-64 Linux with AVX2, 4-6 hours on 12 cores and 32 GB. Nothing it builds runs natively on this arm64 Mac, and numbers under Rosetta or QEMU would not compare. Capability today: TCP sockets, threads, C FFI, environment and clock; no HTTP, JSON, WebSocket, SHA-1/base64 or SQLite binding (C FFI only), no I/O event loop. The SPEC app was written in its Rust dialect (thread per connection, SQLite through FFI) but never compiled by Rattle.

Deploy size counts what a server needs beyond the operating system: the binary (C, Rust, Go, Rusp: no libraries outside the OS), the runtime binary with the shared libraries it loads plus the app and its `node_modules` (Node: Homebrew's libnode and ICU), Bun's single binary plus the app, and the Phoenix release directory (with ERTS) plus the Homebrew libcrypto its crypto NIF loads.

## Rows by Rusp/C, worst first

Bar: every other runtime beaten on every row, and Rusp within about 1.2x of C (memory rows within about 1.5x).

- 187.65x Rebuild after a one-line change s (2 jobs) (over the bar)
- 186.21x Cold build of the app s (2 jobs) (over the bar)
- 11.02x Peak memory under WebSocket echo, 1,000 clients MB (over the bar)
- 10.89x Peak memory under JSON read, 64 clients MB (over the bar)
- 10.69x Peak memory under Form write (303), 64 clients MB (over the bar)
- 10.62x Peak memory under JSON write, 64 clients MB (over the bar)
- 8.76x Peak memory under HTML read, 64 clients MB (over the bar)
- 8.68x Peak memory under JSON read, 1,024 clients MB (over the bar)
- 6.44x Binary / deploy size MB (over the bar)
- 4.48x Form write `POST /items` (303), 64 clients: p50 ms (over the bar)
- 4.13x Peak memory under WebSocket echo, 10,000 clients MB (over the bar)
- 3.70x JSON read `GET /items/:id.json`, 64 clients: p99.9 ms (over the bar)
- 3.06x JSON write `POST /items.json`, 64 clients: p50 ms (over the bar)
- 2.66x Peak memory under Broadcast fan-out, 1,000 subscribers MB (over the bar)
- 2.46x JSON read `GET /items/:id.json`, 64 clients: p99 ms (over the bar)
- 1.95x Peak memory under Broadcast fan-out, 10,000 subscribers MB (over the bar)
- 1.80x Form write `POST /items` (303), 64 clients: req/s (over the bar)
- 1.80x HTML read `GET /items/:id`, 64 clients: p99.9 ms (over the bar)
- 1.43x JSON write `POST /items.json`, 64 clients: req/s (over the bar)
- 1.40x Idle memory (footprint, whole process tree) MB
- 1.32x HTML read `GET /items/:id`, 64 clients: p99 ms (over the bar)
- 1.30x JSON read `GET /items/:id.json`, 64 clients: req/s (over the bar)
- 1.28x WebSocket echo, 10,000 clients: p50 ms (over the bar)
- 1.27x JSON read `GET /items/:id.json`, 1,024 clients: p50 ms (over the bar)
- 1.24x WebSocket echo, 1,000 clients: p50 ms (over the bar)
- 1.20x Cold start to first answer ms (over the bar)
- 1.20x JSON read `GET /items/:id.json`, 1,024 clients: req/s (over the bar)
- 1.18x HTML read `GET /items/:id`, 64 clients: req/s
- 1.17x Broadcast fan-out, 1,000 subscribers: p50 ms
- 1.17x JSON read `GET /items/:id.json`, 64 clients: p50 ms
- 1.06x HTML read `GET /items/:id`, 64 clients: p50 ms
- 1.00x Broadcast fan-out, 1,000 subscribers: deliveries/s
- 0.99x JSON read `GET /items/:id.json`, 1,024 clients: p99 ms
- 0.99x Broadcast fan-out, 1,000 subscribers: p99 ms
- 0.99x WebSocket echo, 1,000 clients: msg/s
- 0.95x WebSocket echo, 10,000 clients: p99 ms
- 0.94x WebSocket echo, 10,000 clients: p99.9 ms
- 0.92x Broadcast fan-out, 1,000 subscribers: p99.9 ms
- 0.92x Form write `POST /items` (303), 64 clients: p99 ms
- 0.91x WebSocket echo, 10,000 clients: msg/s
- 0.87x WebSocket echo, 1,000 clients: p99 ms
- 0.86x Broadcast fan-out, 10,000 subscribers: p50 ms
- 0.79x JSON write `POST /items.json`, 64 clients: p99 ms
- 0.76x JSON read `GET /items/:id.json`, 1,024 clients: p99.9 ms
- 0.74x Broadcast fan-out, 10,000 subscribers: p99.9 ms
- 0.70x Broadcast fan-out, 10,000 subscribers: p99 ms
- 0.65x WebSocket echo, 1,000 clients: p99.9 ms
- 0.63x JSON write `POST /items.json`, 64 clients: p99.9 ms
- 0.47x Broadcast fan-out, 10,000 subscribers: deliveries/s
- 0.43x Form write `POST /items` (303), 64 clients: p99.9 ms
