#!/usr/bin/env bash
# once-campfire-elixir: mix release (Bandit/Plug on OTP 29) behind Thruster, with Redis and the
# native Resque-compatible job worker in the same BEAM (CAMPFIRE_WORKER=1).
# Dockerfile CMD bin/container-start: starts redis-server (appendonly yes, everysec) when REDIS_URL
# is unset, then `exec thrust /campfire/bin/campfire start` with CAMPFIRE_BIND=loopback.
#
# Ports: PORT (thrust, public), PORT+1 (app, TARGET_PORT, loopback), PORT+2 (private redis).
# Build: see ports.md (reference assets + mix release; var/bin holds thrust 0.1.23 from the
# reference Gemfile.lock and the campfire-vips helper from native/vips.c).
source "$(dirname "$0")/common.sh"
APP="$CAMPFIRE_PORTS/elixir"
REL="$APP/_build/prod/rel/campfire"

export PATH="$APP/var/bin:$PATH"   # campfire-vips, thrust
export RAILS_ENV=production
export DATABASE_PATH="$DATA/db/production.sqlite3" STORAGE_PATH="$DATA/files"
export HTTP_IDLE_TIMEOUT="${HTTP_IDLE_TIMEOUT:-60}" HTTP_READ_TIMEOUT="${HTTP_READ_TIMEOUT:-300}" \
  HTTP_WRITE_TIMEOUT="${HTTP_WRITE_TIMEOUT:-300}"
export THRUSTER_STORAGE_PATH="$DATA/thruster" CAMPFIRE_BIND=loopback
export ERL_FLAGS="${ERL_FLAGS:-+S $BENCH_CPUS:$BENCH_CPUS}"   # the image's VM saw a 4-CPU cpuset
# No Erlang distribution: avoids a node-name clash and an epmd daemon that would outlive the
# process group (compare.rb sets RELEASE_NODE for the same clash).
export RELEASE_DISTRIBUTION=none RELEASE_NODE="campfire_$PORT"

if [ -z "${REDIS_URL:-}" ]; then
  start_private_redis "$((PORT + 2))" --appendonly yes --appendfsync everysec
  export REDIS_URL="redis://127.0.0.1:$((PORT + 2))/0"
fi
if [ "${CAMPFIRE_JOBS_ADAPTER:-}" != disabled ]; then
  export CAMPFIRE_WORKER="${CAMPFIRE_WORKER:-1}"
fi

cd "$DATA"
exec thrust "$REL/bin/campfire" start
