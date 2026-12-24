#!/usr/bin/env bash
# once-campfire-c: one process (HTTP loops, SQLite readers/writer, jobs and Action Cable all
# in-process), listening directly on HTTP_PORT; TARGET_PORT is unused. Mirrors the port's
# production entrypoint (bench/image/entrypoint.sh) with HOST pinned to loopback.
# Build: `make bench` (clang -O3 + LTO) against epoll-shim plus bench/campfire/c-macos/macos_compat.h;
# see c-macos/README.md and ports.md.
# The database must carry PRAGMA user_version=1 (compare.rb sets it on the seed copy for "c";
# a fresh DATA_DIR is initialised by the app itself).
source "$(dirname "$0")/common.sh"
APP="$CAMPFIRE_PORTS/c"
BIN="${CAMPFIRE_C_BIN:-$APP/build/bench/campfire}"

export HOST=127.0.0.1
export PORT="$HTTP_PORT"
export PUBLIC_ORIGIN="${PUBLIC_ORIGIN:-http://127.0.0.1:$PORT}"
export DATABASE_PATH="$DATA/db/production.sqlite3"
export STORAGE_PATH="$DATA/files"
# reference.env carries the Rails value DISABLE_SSL=true, which the C config parser rejects;
# the entrypoint forces the C port's "1" (plain HTTP, no TLS) the same way.
export DISABLE_SSL=1

# compare.rb topology: CF_LOOPS = assigned CPUs capped at 4 (the container saw a 4-CPU cpuset;
# macOS has no affinity, where the binary would default to 1), CF_CACHE_BYTES = the native
# 64 MiB default unless set.
if [ -z "${CF_LOOPS:-}" ]; then
  CF_LOOPS=$(( BENCH_CPUS < 4 ? BENCH_CPUS : 4 ))
fi
export CF_LOOPS
# Admission: the default 256 request slots (running + queued) answer 503 to the
# excess at the benchmark's 256 and 1024 connections (every round failed
# validation with ~40 503s); room for 4096 so C is measured serving them.
export CF_REQUEST_SLOTS="${CF_REQUEST_SLOTS:-4096}"

# The binary reads only its own setting names (src/config.c), so the rest of reference.env
# (RAILS_ENV, VAPID_*, ...) is ignored. VAPID_PUBLIC_KEY/VAPID_PRIVATE_KEY are among them and
# pass through as in the container.
cd "$APP"   # static assets resolve from tests/fixtures/assets relative to the cwd (WORKDIR /app)
exec "$BIN"
