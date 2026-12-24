#!/usr/bin/env bash
# once-campfire at the seed's pinned revision 90b3300 (CAMPFIRE_PORTS/rails-90b3300, set up by
# bench/campfire/seed.sh), run as its Docker image does: bin/boot's Procfile = Thruster in front of
# bin/start-app (db:prepare, then Puma per config/puma.rb), a Redis, and resque-pool workers.
# Dockerfile ENV: HTTP_*_TIMEOUT and LD_PRELOAD=libjemalloc (here DYLD_INSERT_LIBRARIES; set
# RAILS_JEMALLOC=0 to run without it).
#
# The app finds its storage at Rails.root/storage/{db,files} (config/database.yml, storage.yml);
# those become symlinks to DATA_DIR/db and DATA_DIR/files, so only one instance runs at a time.
source "$(dirname "$0")/common.sh"
APP="$CAMPFIRE_PORTS/rails-90b3300"
RUBY_BIN="$HOME/.rbenv/versions/3.4.10/bin"
[ -x "$RUBY_BIN/ruby" ] || { echo "$0: ruby 3.4.10 missing; run bench/campfire/seed.sh" >&2; exit 1; }
[ -d "$APP/vendor/bundle" ] || { echo "$0: $APP is not bundled; run bench/campfire/seed.sh" >&2; exit 1; }
export PATH="$RUBY_BIN:$PATH"
unset RUBYOPT RUBYLIB GEM_HOME GEM_PATH BUNDLE_GEMFILE BUNDLE_BIN_PATH RBENV_VERSION
export BUNDLE_DEPLOYMENT=1 BUNDLE_PATH="$APP/vendor/bundle" BUNDLE_WITHOUT=development

owner="$APP/storage/.owner"
mkdir -p "$APP/storage"
if [ -f "$owner" ] && kill -0 "$(cat "$owner")" 2>/dev/null; then
  echo "$0: another instance (pid $(cat "$owner")) is using $APP/storage" >&2
  exit 1
fi
for link in db files; do
  # config/initializers/storage_paths.rb creates empty real directories (e.g. during assets:precompile).
  [ -d "$APP/storage/$link" ] && [ ! -L "$APP/storage/$link" ] && rmdir "$APP/storage/$link" 2>/dev/null || true
  if [ -e "$APP/storage/$link" ] && [ ! -L "$APP/storage/$link" ]; then
    echo "$0: $APP/storage/$link is a real directory; refusing to replace it" >&2
    exit 1
  fi
  ln -sfn "$DATA/$link" "$APP/storage/$link"
done
echo $$ > "$owner"

start_private_redis "$((PORT + 2))"
export REDIS_URL="redis://127.0.0.1:$((PORT + 2))/0"
export HTTP_IDLE_TIMEOUT="${HTTP_IDLE_TIMEOUT:-60}" HTTP_READ_TIMEOUT="${HTTP_READ_TIMEOUT:-300}" HTTP_WRITE_TIMEOUT="${HTTP_WRITE_TIMEOUT:-300}"
# Thruster serves HTTP_PORT and starts Puma with PORT=TARGET_PORT.
export PIDFILE="$DATA/puma.pid"
# Forking (Puma workers, resque-pool) after Objective-C initialization aborts on macOS (.pumaenv).
export OBJC_DISABLE_INITIALIZE_FORK_SAFETY=YES
if [ "${RAILS_JEMALLOC:-1}" = 1 ] && [ -f /opt/homebrew/opt/jemalloc/lib/libjemalloc.2.dylib ]; then
  export DYLD_INSERT_LIBRARIES=/opt/homebrew/opt/jemalloc/lib/libjemalloc.2.dylib
fi

cd "$APP"
FORK_PER_JOB=false INTERVAL=0.1 bundle exec resque-pool >"$DATA/logs/resque-pool.log" 2>&1 &
exec bundle exec thrust bin/start-app
