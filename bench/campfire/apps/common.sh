# Sourced by apps/<name>.sh. Contract: apps/<name>.sh DATA_DIR PORT
#
#   - runs the port in the foreground (the last step is `exec`), production mode
#   - SQLite at DATA_DIR/db/production.sqlite3, Active Storage files at DATA_DIR/files
#   - plain HTTP on 127.0.0.1:PORT (some ports can only bind all interfaces; see ports.md)
#   - the caller exports the seed's env file first (RAILS_ENV, DISABLE_SSL, SECRET_KEY_BASE,
#     VAPID_*, APP_VERSION, ...); the bench topology values below default to the ones
#     verification/bench/compare.rb passes to every container.
#
# Environment knobs (all optional):
#   CAMPFIRE_PORTS   the clone directory (default: <repo>/bench/campfire-ports)
#   BENCH_WEB_CONCURRENCY / BENCH_JOB_CONCURRENCY / BENCH_RAILS_MAX_THREADS / BENCH_RAILS_LOG_LEVEL
#                    override compare.rb's 3 / 3 / 5 / warn
#   BENCH_CPUS       CPUs to size "auto" runtimes for (default 4: compare.rb gives each container
#                    `--cpuset-cpus` of four cores; macOS cannot pin, so we size thread/worker
#                    pools to 4 instead)

set -euo pipefail

if [ $# -lt 2 ]; then
  echo "usage: $0 DATA_DIR PORT" >&2
  exit 2
fi

APPS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -z "${CAMPFIRE_PORTS:-}" ]; then
  CAMPFIRE_PORTS="$APPS_DIR/../../campfire-ports"
fi
if [ ! -d "$CAMPFIRE_PORTS" ]; then
  echo "$0: clone directory not found: $CAMPFIRE_PORTS (set CAMPFIRE_PORTS)" >&2
  exit 2
fi
CAMPFIRE_PORTS="$(cd "$CAMPFIRE_PORTS" && pwd)"

mkdir -p "$1/db" "$1/files" "$1/logs"
DATA="$(cd "$1" && pwd)"
PORT="$2"
TARGET="$((PORT + 1))"
BENCH_CPUS="${BENCH_CPUS:-4}"

# compare.rb's fixed topology, which overrides the seed env file's 1/1/5 (same values on this
# 8-core machine). BENCH_* overrides them for ablations.
export WEB_CONCURRENCY="${BENCH_WEB_CONCURRENCY:-3}"
export JOB_CONCURRENCY="${BENCH_JOB_CONCURRENCY:-3}"
export RAILS_MAX_THREADS="${BENCH_RAILS_MAX_THREADS:-5}"
export RAILS_LOG_LEVEL="${BENCH_RAILS_LOG_LEVEL:-warn}"
export RAILS_ENV="${RAILS_ENV:-production}"
export HTTP_PORT="$PORT"
export TARGET_PORT="$TARGET"

export PATH="/opt/homebrew/bin:/opt/homebrew/sbin:$PATH"

# Starts a private redis-server on $1 in this process group; it dies with the app
# (the app is exec'd into this shell's PID, and redis exits when its parent goes away via
# the watchdog below).
# Extra arguments replace the default persistence flags (--save "" --appendonly no).
start_private_redis() {
  local rport="$1" rdir="$DATA/redis"
  shift
  mkdir -p "$rdir"
  if [ $# -eq 0 ]; then set -- --save "" --appendonly no; fi
  redis-server --port "$rport" --bind 127.0.0.1 "$@" \
    --dir "$rdir" --daemonize no --loglevel warning >"$DATA/logs/redis.log" 2>&1 &
  local rpid=$! app=$$
  # Watchdog: when the exec'd app (PID $app) exits, stop redis.
  ( while kill -0 "$app" 2>/dev/null; do sleep 1; done; kill "$rpid" 2>/dev/null ) &
  for _ in $(seq 1 100); do
    redis-cli -p "$rport" ping >/dev/null 2>&1 && return 0
    sleep 0.1
  done
  echo "$0: redis-server on $rport did not start" >&2
  exit 1
}
