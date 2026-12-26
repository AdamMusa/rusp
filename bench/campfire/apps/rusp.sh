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
# Temporary: elastic WebSocket placement concentrates the cable clients on
# one or two workers and drops sockets under the 1,000-client cable phase
# (ready 1000, failed 52-597 per round with elastic on; 0 with it off, with
# or without worker recycling). Remove this line when WebSocket placement
# lands. Results taken with it are labelled "RUSP_ELASTIC=0".
export RUSP_ELASTIC="${RUSP_ELASTIC:-0}"
export PORT="$PORT"
export HOST="${RUSP_HOST:-127.0.0.1}"
cd "$DATA"
exec "$BIN"
