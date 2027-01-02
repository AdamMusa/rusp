# The servers

Every server implements SPEC.md and is started with its production settings; the rival code is not in the repository.

- **Rusp**: `rusp new` + `rusp build` (release, whole program, Spinel 49eda357), defaults only (a worker per core, on-demand; WebSocket placement on 4 workers). One app setting beyond the generator's: `protect_from_forgery using: :header_only` (the generated token check would refuse a load generator's POSTs).
- **C**: hand-written, one kqueue event loop per core sharing one listening socket, a SQLite connection per thread, broadcasts handed between threads through lock-free queues; SQLite 3.55 linked statically; clang -O3.
- **Rust**: tokio (multi-thread) + axum 0.8 + rusqlite 0.38 (bundled SQLite), mimalloc, fat LTO; reads on a per-thread connection, writes through one writer connection (the fastest of three measured layouts); tokio broadcast channel for the room.
- **Go**: net/http + database/sql with mattn/go-sqlite3 (one writer, NumCPU readers) + gorilla/websocket with a per-connection writer goroutine and batched frame writes.
- **Bun**: Bun 1.5.0, `Bun.serve` routes, `bun:sqlite`, native pub/sub; one process (Bun's `reusePort` balancing is Linux-only).
- **Node**: Node 26, `node:http` + `ws` 8 (+bufferutil) + better-sqlite3 (faster than `node:sqlite` here), `node:cluster` with a worker per core, broadcasts relayed through the primary over IPC.
- **Phoenix**: Phoenix 1.8.19 on Bandit 1.16, Ecto + ecto_sqlite3 (pool = schedulers), a WebSock handler speaking Action Cable with Phoenix.PubSub (frame encoded once), `MIX_ENV=prod` release with ERTS, `RELEASE_DISTRIBUTION=none`.
- **Rails-Puma**: Rails 8.1.4.1, production, Puma 8.2.1 clustered (8 workers x 3 threads, Rails 8's default), Ruby 4.0.5 with YJIT, Active Record on the SQLite file, the Rusp app's own ERB layout and template, Action Cable at /cable with Solid Cable 4.1 on its own SQLite file (broadcasts across workers; it polls every 0.1 s). Rails 8.1 cannot check `Sec-Fetch-Site` yet, so the ApplicationController accepts `same-origin` before the token check.
- **Rails-Falcon**: the same app on Falcon 0.57 (`falcon host`, 8 processes, requests as fibers), Action Cable through `rack.hijack`, the same Solid Cable.
- **Rage**: rage-rb 1.29.1 on its own server (8 processes, fibers), Active Record 8.1, its Action Cable-compatible layer with Iodine's pub/sub across workers.
- **Roda**: Roda 3.111 + Sequel 5.112 (prepared lookup, BEGIN IMMEDIATE writes), Puma clustered 8 x 3; HTTP only (no Action Cable, and cross-process broadcast outside Rails needs Redis or PostgreSQL).
- **Hanami**: Hanami 2.3.2 (ROM/Sequel; 2.3 is the newest set that resolves), Puma clustered 8 x 5; HTTP only, as Roda.
- **Blood** (anomalyco/blood v0.0.30, pre-alpha): not yet built: building its toolchain from source waits for the user's approval.
- **Rattle** (anthropics/rattle 3237c149, research preview): no row. Its compiler is itself an x86-64 Linux executable (the Cargo-built stage is only the AnTT proof assistant; stages 2-5 produce `build/rattle`, an x86-64 ELF), and its bootstrap needs x86-64 Linux with AVX2, 4-6 hours on 12 cores and 32 GB. Nothing it builds runs natively on this arm64 Mac, and numbers under Rosetta or QEMU would not compare. Capability today: TCP sockets, threads, C FFI, environment and clock; no HTTP, JSON, WebSocket, SHA-1/base64 or SQLite binding (C FFI only), no I/O event loop. The SPEC app was written in its Rust dialect (thread per connection, SQLite through FFI) but never compiled by Rattle.

Deploy size counts what a server needs beyond the operating system: the binary (C, Rust, Go, Rusp: no libraries outside the OS), the runtime binary with the shared libraries it loads plus the app and its `node_modules` (Node: Homebrew's libnode and ICU), Bun's single binary plus the app, and the Phoenix release directory (with ERTS) plus the Homebrew libcrypto its crypto NIF loads.
