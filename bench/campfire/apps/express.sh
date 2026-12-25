#!/usr/bin/env bash
# once-campfire-express: Node 24 cluster (primary runs the leased SQLite job queue and the WAL
# checkpointer; WEB_WORKERS HTTP workers). Dockerfile: node:24.21.0, NODE_ENV=production,
# CMD `node src/server.js`. Build: `npm ci --omit=dev && npm run build:assets`.
source "$(dirname "$0")/common.sh"
APP="$CAMPFIRE_PORTS/express"
NODE24="${NODE24:-/opt/homebrew/opt/node@24/bin}"   # brew node@24 (keg-only)

export NODE_ENV=production
export CAMPFIRE_STORAGE_PATH="$DATA"   # db/production.sqlite3, db/jobs.sqlite3, files/
export BIND=127.0.0.1
# compare.rb: WEB_WORKERS defaults to "auto (cpuset)" = 4 in the published 4-CPU containers;
# "auto" here would be 8, so pin it to BENCH_CPUS.
export WEB_WORKERS="${BENCH_WEB_WORKERS:-$BENCH_CPUS}"
# The schema is created on first start (src/db.js applies schema.sql to an empty database).

cd "$APP"
exec "$NODE24/node" src/server.js
