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
export PORT="$PORT"
export HOST="${FACET_HOST:-127.0.0.1}"
cd "$DATA"
exec "$BIN"
