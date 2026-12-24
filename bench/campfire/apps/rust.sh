#!/usr/bin/env bash
# once-campfire-rust: one process (tokio); the binary is its own Thruster (public listener on
# HTTP_PORT, app listener on TARGET_PORT, loopback). Dockerfile CMD: bin/boot -> `campfire server`.
# RAILS_MAX_THREADS = SQLite reader threads, JOB_CONCURRENCY = in-process job workers.
# Build: see ports.md (cargo build --release --locked -p campfire).
source "$(dirname "$0")/common.sh"
APP="$CAMPFIRE_PORTS/rust"

export CAMPFIRE_STORAGE_PATH="$DATA"          # db/production.sqlite3, files/, backups/
export HTTP_IDLE_TIMEOUT="${HTTP_IDLE_TIMEOUT:-60}"   # Dockerfile ENV
export HTTP_READ_TIMEOUT="${HTTP_READ_TIMEOUT:-300}"
export HTTP_WRITE_TIMEOUT="${HTTP_WRITE_TIMEOUT:-300}"
# tokio::runtime::Runtime::new() sizes its workers by CPU count (4 in the published cpuset).
export TOKIO_WORKER_THREADS="${TOKIO_WORKER_THREADS:-$BENCH_CPUS}"

cd "$DATA"
exec "$APP/target/release/campfire" server
