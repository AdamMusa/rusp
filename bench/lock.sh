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
# over. While the command runs, RUSP_BENCH_LOCK=<pid> is exported; the
# harnesses (bench/run.rb, bench/ws_run.rb, bench/page_run.rb) refuse to
# start unless it names the current holder.
#
# Waiters are served in arrival order: each takes a ticket in $LOCK.queue
# (a file named by its arrival time and PID, holding "<pid> <start time>"),
# and only the oldest live ticket may take the lock. A script that runs
# several locked steps in a row therefore queues behind everyone who was
# already waiting, instead of taking the lock again the moment it frees it.
# Tickets of waiters that died are removed.
#
# Environment:
#   RUSP_BENCH_LOCK_DIR   lock directory (default /tmp/facet-bench.lock)
#   LOCK_WAIT              seconds to wait for the lock (default 7200; 0 = fail at once)
#
# Humans who know the machine is quiet can skip the lock entirely:
#   RUSP_BENCH_NOLOCK=1 ruby bench/run.rb
set -u
LOCK=${RUSP_BENCH_LOCK_DIR:-/tmp/facet-bench.lock}
WAIT=${LOCK_WAIT:-7200}
QUEUE="$LOCK.queue"
TICKET=""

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

live() { o=$(cat "$1" 2>/dev/null) || return 1; p=${o%% *}; w=${o#* }
  kill -0 "$p" 2>/dev/null && [ "$(started "$p")" = "$w" ]; }

# The oldest live ticket in the queue (dead ones are removed on the way).
head_ticket() {
  for t in $(ls "$QUEUE" 2>/dev/null | sort); do
    if live "$QUEUE/$t"; then echo "$QUEUE/$t"; return 0; fi
    rm -f "$QUEUE/$t"
  done
  return 1
}

drop_ticket() { [ -n "$TICKET" ] && rm -f "$TICKET"; TICKET=""; }

acquire() {
  waited=0
  mkdir -p "$QUEUE"
  TICKET="$QUEUE/$(perl -MTime::HiRes=time -e 'printf "%017.6f", time' 2>/dev/null || date +%s)-$(printf %08d $$)"
  echo "$$ $(started $$)" > "$TICKET"
  trap 'drop_ticket; exit 130' INT
  trap 'drop_ticket; exit 143' TERM
  trap 'drop_ticket' EXIT
  while :; do
    first=$(head_ticket) || first=""
    if [ "$first" = "$TICKET" ]; then
      mkdir "$LOCK" 2>/dev/null && break
      if ! holder >/dev/null; then
        echo "lock.sh: removing stale lock ($(cat "$LOCK/owner" 2>/dev/null))" >&2
        # Rename first so two waiters cannot both delete a lock the other just took.
        mv "$LOCK" "$LOCK.stale.$$" 2>/dev/null && rm -rf "$LOCK.stale.$$"
        continue
      fi
    fi
    if [ "$waited" -ge "$((WAIT * 2))" ]; then
      echo "lock.sh: benchmark lock held by pid $(holder || echo '?') ($(cat "$LOCK/cmd" 2>/dev/null)); gave up after ${WAIT}s" >&2
      drop_ticket
      exit 75
    fi
    if [ $((waited % 120)) -eq 0 ]; then
      ahead=$(ls "$QUEUE" 2>/dev/null | sort | awk -v me="$(basename "$TICKET")" '$0 < me' | wc -l | tr -d ' ')
      echo "lock.sh: waiting for benchmark lock (pid $(holder || echo '?'): $(cat "$LOCK/cmd" 2>/dev/null)); $ahead ahead in the queue" >&2
    fi
    sleep 0.5
    waited=$((waited + 1))
  done
  drop_ticket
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
    RUSP_BENCH_LOCK=$$ RUSP_BENCH_LOCK_DIR=$LOCK "$@"
    status=$?
    exit $status
    ;;
  status)
    n=0; for t in $(ls "$QUEUE" 2>/dev/null | sort); do live "$QUEUE/$t" && n=$((n + 1)); done
    if h=$(holder); then
      echo "held by pid $h since $(cat "$LOCK/owner" | cut -d' ' -f2-): $(cat "$LOCK/cmd" 2>/dev/null); $n waiting in the queue"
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
