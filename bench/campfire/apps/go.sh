#!/usr/bin/env bash
# once-campfire-go: one process; the binary is its own Thruster (public listener on HTTP_PORT,
# app listener on TARGET_PORT, loopback). Dockerfile CMD: bin/boot -> `campfire server`.
# Build: see ports.md (go build -tags sqlite_fts5 -trimpath -ldflags='-s -w').
source "$(dirname "$0")/common.sh"
APP="$CAMPFIRE_PORTS/go"

export CAMPFIRE_STORAGE_PATH="$DATA"          # db/production.sqlite3, files/, backups/
export STORAGE_PATH="$DATA/thruster"          # front's ACME cache (unused without TLS_DOMAIN)
export HTTP_IDLE_TIMEOUT="${HTTP_IDLE_TIMEOUT:-60}"   # Dockerfile ENV
export HTTP_READ_TIMEOUT="${HTTP_READ_TIMEOUT:-300}"
export HTTP_WRITE_TIMEOUT="${HTTP_WRITE_TIMEOUT:-300}"
export GOMAXPROCS="${GOMAXPROCS:-$BENCH_CPUS}"   # the container saw a 4-CPU cpuset

cd "$DATA"
exec "$APP/campfire" server
