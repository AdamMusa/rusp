#!/usr/bin/env bash
# Rusp's Campfire (examples/campfire): one binary, bin/campfire (`rusp build`
# in examples/campfire, after script/build_assets.rb). Its supervisor forks the
# HTTP/WebSocket workers and the job runner; the database and files live
# where the original Campfire app keeps them (CAMPFIRE_STORAGE_PATH: db/ and files/).
# Workers: BENCH_CPUS (default 4, the containers' cpuset in the published runs).
source "$(dirname "$0")/common.sh"
ROOT="$(cd "$APPS_DIR/../../.." && pwd)"
BIN="${RUSP_CAMPFIRE_BIN:-$ROOT/examples/campfire/bin/campfire}"
[ -x "$BIN" ] || { echo "$0: $BIN missing; run ../../bin/rusp build in examples/campfire" >&2; exit 1; }

export CAMPFIRE_STORAGE_PATH="$DATA"
export RUSP_ENV=production
export RUSP_WORKERS="${RUSP_WORKERS:-$BENCH_CPUS}"
# Worker recycling (RUSP_RECYCLE_MB, docs/performance-memory.md) replaces workers that
# grew past 4 MB after 10 s "idle" -- here while under load, and the fresh forks leave
# requests waiting 0.5-70 s with every worker in kevent (browser page loads time out).
# Elastic handoff was off in the same investigation. Both off until that is fixed;
# RUSP_RECYCLE_MB=4 RUSP_ELASTIC=1 to measure with them.
export RUSP_RECYCLE_MB="${RUSP_RECYCLE_MB:-0}"
export RUSP_ELASTIC="${RUSP_ELASTIC:-0}"
export PORT="$PORT"
export HOST="${RUSP_HOST:-127.0.0.1}"
cd "$DATA"
exec "$BIN"
