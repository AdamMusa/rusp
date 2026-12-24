#!/usr/bin/env bash
# once-campfire-django: Uvicorn (ASGI) serving Django; Dockerfile ENTRYPOINT bin/server ->
# `python -m campfire.server`, which runs `manage.py prepare` (creates/migrates the SQLite
# schema) and then uvicorn.run(workers=WEB_WORKERS). Jobs: leased auxiliary SQLite queue.
#
# Topology: the published headline (verification docs/performance-review.md, "For the current
# Django topology") runs DJANGO_BENCH_ENV='{"WEB_WORKERS":"4","REDIS_URL":...}' with an isolated
# Redis. That is the default here, with a private redis-server on PORT+1.
# BENCH_DJANGO_SINGLE=1 gives the image's no-Redis default instead (one worker).
source "$(dirname "$0")/common.sh"
APP="$CAMPFIRE_PORTS/django"

export CAMPFIRE_STORAGE_PATH="$DATA"   # db/production.sqlite3 (+ job queue db), files/
export BIND=127.0.0.1
export PYTHONUNBUFFERED=1
if [ "${BENCH_DJANGO_SINGLE:-0}" = 1 ]; then
  export WEB_WORKERS=1
  unset REDIS_URL
else
  export WEB_WORKERS="${BENCH_WEB_WORKERS:-$BENCH_CPUS}"
  start_private_redis "$TARGET"
  export REDIS_URL="redis://127.0.0.1:$TARGET/0"
fi

cd "$APP"
export PATH="$APP/.venv/bin:$PATH"
exec "$APP/.venv/bin/python" -m campfire.server
