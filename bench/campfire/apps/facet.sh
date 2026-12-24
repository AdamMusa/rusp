#!/usr/bin/env bash
# Facet's Campfire (examples/campfire): one binary, bin/campfire (`facet build`
# in examples/campfire, after script/build_assets.rb). Its supervisor forks the
# HTTP/WebSocket workers and the job runner; the database and files live
# where the Rails app keeps them (CAMPFIRE_STORAGE_PATH: db/ and files/).
# Workers: BENCH_CPUS (default 4, the containers' cpuset in the published runs).
source "$(dirname "$0")/common.sh"
ROOT="$(cd "$APPS_DIR/../../.." && pwd)"
BIN="${FACET_CAMPFIRE_BIN:-$ROOT/examples/campfire/bin/campfire}"
[ -x "$BIN" ] || { echo "$0: $BIN missing; run ../../bin/facet build in examples/campfire" >&2; exit 1; }

export CAMPFIRE_STORAGE_PATH="$DATA"
export FACET_ENV=production
export FACET_WORKERS="${FACET_WORKERS:-$BENCH_CPUS}"
# Worker recycling (FACET_RECYCLE_MB, docs/performance-memory.md) replaces workers that
# grew past 4 MB after 10 s "idle" -- here while under load, and the fresh forks leave
# requests waiting 0.5-70 s with every worker in kevent (browser page loads time out).
# Elastic handoff was off in the same investigation. Both off until that is fixed;
# FACET_RECYCLE_MB=4 FACET_ELASTIC=1 to measure with them.
export FACET_RECYCLE_MB="${FACET_RECYCLE_MB:-0}"
export FACET_ELASTIC="${FACET_ELASTIC:-0}"
# SQLite pages through a memory map and a 32 MB page cache per connection.
export FACET_SQLITE_MMAP_MB="${FACET_SQLITE_MMAP_MB:-256}"
export FACET_SQLITE_CACHE_MB="${FACET_SQLITE_CACHE_MB:-32}"
export PORT="$PORT"
export HOST="${FACET_HOST:-127.0.0.1}"
cd "$DATA"
exec "$BIN"
