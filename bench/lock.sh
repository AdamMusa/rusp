#!/bin/sh
# Machine-wide benchmark lock: only one benchmark runs at a time, so two
# agents (or an agent and a human) never measure each other's load.
#
#   bench/lock.sh run ruby bench/run.rb      # wait for the lock, run, release
#   bench/lock.sh status                     # who holds it
#   bench/lock.sh break                      # remove a lock by hand (careful)
#
# The lock is a directory (mkdir is atomic; macOS has no flock(1)):
# /tmp/facet-bench.lock, holding `owner` = "<pid> <process start time>"
# and `cmd` = what is running. A lock whose PID is gone (or was reused by
# another process, detected through the start time) is stale and is taken
# over. While the command runs, FACET_BENCH_LOCK=<pid> is exported; the
# harnesses (bench/run.rb, bench/ws_run.rb, bench/page_run.rb) refuse to
# start unless it names the current holder.
#
# Environment:
#   FACET_BENCH_LOCK_DIR   lock directory (default /tmp/facet-bench.lock)
#   LOCK_WAIT              seconds to wait for the lock (default 7200; 0 = fail at once)
#
# Humans who know the machine is quiet can skip the lock entirely:
#   FACET_BENCH_NOLOCK=1 ruby bench/run.rb
set -u
LOCK=${FACET_BENCH_LOCK_DIR:-/tmp/facet-bench.lock}
WAIT=${LOCK_WAIT:-7200}

started() { ps -o lstart= -p "$1" 2>/dev/null | tr -s ' ' | sed 's/^ //; s/ $//'; }

# Prints the holder's PID if the lock is held by a live process.
holder() {
  [ -d "$LOCK" ] || return 1
  owner=$(cat "$LOCK/owner" 2>/dev/null) || owner=""
  pid=${owner%% *}
  when=${owner#* }
  if [ -z "$owner" ]; then
    # Being created right now (mkdir done, owner not yet written): treat as
    # held unless it stays empty for a while.
    age=$(( $(date +%s) - $(stat -f %m "$LOCK" 2>/dev/null || stat -c %Y "$LOCK" 2>/dev/null || echo 0) ))
    [ "$age" -lt 10 ] && { echo "?"; return 0; }
    return 1
  fi
  kill -0 "$pid" 2>/dev/null || return 1
  [ "$(started "$pid")" = "$when" ] || return 1
  echo "$pid"
}

acquire() {
  waited=0
  while ! mkdir "$LOCK" 2>/dev/null; do
    if h=$(holder); then
      if [ "$waited" -ge "$WAIT" ]; then
        echo "lock.sh: benchmark lock held by pid $h ($(cat "$LOCK/cmd" 2>/dev/null)); gave up after ${WAIT}s" >&2
        exit 75
      fi
      [ $((waited % 60)) -eq 0 ] && echo "lock.sh: waiting for benchmark lock (pid $h: $(cat "$LOCK/cmd" 2>/dev/null))" >&2
      sleep 2
      waited=$((waited + 2))
    else
      echo "lock.sh: removing stale lock ($(cat "$LOCK/owner" 2>/dev/null))" >&2
      # Rename first so two waiters cannot both delete a lock the other just took.
      mv "$LOCK" "$LOCK.stale.$$" 2>/dev/null && rm -rf "$LOCK.stale.$$"
    fi
  done
  echo "$$ $(started $$)" > "$LOCK/owner"
  printf '%s\n' "$*" > "$LOCK/cmd"
}

release() {
  owner=$(cat "$LOCK/owner" 2>/dev/null) || return 0
  [ "${owner%% *}" = "$$" ] && rm -rf "$LOCK"
}

case "${1:-}" in
  run)
    shift
    [ $# -gt 0 ] || { echo "usage: $0 run <command...>" >&2; exit 2; }
    acquire "$@"
    trap 'release' EXIT
    trap 'release; exit 130' INT
    trap 'release; exit 143' TERM
    FACET_BENCH_LOCK=$$ FACET_BENCH_LOCK_DIR=$LOCK "$@"
    status=$?
    exit $status
    ;;
  status)
    if h=$(holder); then
      echo "held by pid $h since $(cat "$LOCK/owner" | cut -d' ' -f2-): $(cat "$LOCK/cmd" 2>/dev/null)"
    elif [ -d "$LOCK" ]; then
      echo "stale lock: $(cat "$LOCK/owner" 2>/dev/null) (will be taken over)"
    else
      echo "free"
    fi
    ;;
  break)
    rm -rf "$LOCK" && echo "removed $LOCK"
    ;;
  *)
    echo "usage: $0 run <command...> | status | break" >&2
    exit 2
    ;;
esac
