#!/usr/bin/env bash
# once-campfire (Rails HEAD). Image: ruby:4.0.10-slim, CMD bin/boot = Procfile supervisor:
#   web:   bundle exec thrust bin/start-app   (bin/start-app: db:prepare, then `rails server` = Puma;
#          config/puma.rb forks WEB_CONCURRENCY workers x RAILS_MAX_THREADS threads, plus the
#          BackgroundJobs (Resque / resque-pool, JOB_CONCURRENCY workers) forked from the master)
#   redis: redis-server config/redis.conf     (port 6379, appendonly no, save "")
# Env from the Dockerfile: LD_PRELOAD jemalloc + MALLOC_CONF, RUBY_GC_* tuning, BUNDLE_DEPLOYMENT,
# BUNDLE_WITHOUT=development, HTTP_*_TIMEOUT.
#
# Here: the same commands, without bin/boot (it puts each process in its own process group, so a
# group kill would miss them): a private redis (config/redis.conf flags) on PORT+2, db:prepare,
# then `thrust ruby bin/rails server` (the gem's native thrust binary) exec'd as the foreground process. jemalloc is injected with
# DYLD_INSERT_LIBRARIES (macOS's LD_PRELOAD; ruby is exec'd by absolute path so SIP-protected
# /usr/bin/env or /bin/bash never strips it).
#
# Rails.root/storage is hard-coded (database.yml, storage.yml), so <rails>/storage becomes a
# symlink to DATA_DIR (the image bind-mounts storage/db and storage/files the same way). Only one
# Rails instance can therefore run at a time.
#
# Topology: compare.rb's WEB_CONCURRENCY=3 / RAILS_MAX_THREADS=5 / JOB_CONCURRENCY=3 by default.
# The published headline used RAILS_BENCH_ENV {"WEB_CONCURRENCY":"4","RAILS_MAX_THREADS":"1",
# "RAILS_MIN_THREADS":"1"}: BENCH_WEB_CONCURRENCY=4 BENCH_RAILS_MAX_THREADS=1 BENCH_RAILS_MIN_THREADS=1.
#
# Ports: PORT (thrust, public), PORT+1 (Puma, TARGET_PORT), PORT+2 (private redis).
source "$(dirname "$0")/common.sh"
APP="$CAMPFIRE_PORTS/rails"
RUBY_HOME="${RAILS_RUBY_HOME:-$HOME/.rbenv/versions/4.0.10}"
RUBY="$RUBY_HOME/bin/ruby"

if [ -n "${BENCH_RAILS_MIN_THREADS:-}" ]; then export RAILS_MIN_THREADS="$BENCH_RAILS_MIN_THREADS"; fi
export RAILS_ENV=production BUNDLE_DEPLOYMENT=1 BUNDLE_PATH=vendor/bundle BUNDLE_WITHOUT=development \
  BUNDLE_IGNORE_CONFIG=1 BUNDLE_GEMFILE="$APP/Gemfile"
export HTTP_IDLE_TIMEOUT="${HTTP_IDLE_TIMEOUT:-60}" HTTP_READ_TIMEOUT="${HTTP_READ_TIMEOUT:-300}" \
  HTTP_WRITE_TIMEOUT="${HTTP_WRITE_TIMEOUT:-300}"
export RUBY_GC_HEAP_GROWTH_FACTOR=1.1 RUBY_GC_HEAP_OLDOBJECT_LIMIT_FACTOR=1.2
# The image's MALLOC_CONF minus background_thread:true (jemalloc supports it on pthreads/Linux only).
export MALLOC_CONF="narenas:2,dirty_decay_ms:1000,muzzy_decay_ms:0"
if [ -e /opt/homebrew/opt/jemalloc/lib/libjemalloc.2.dylib ]; then
  export DYLD_INSERT_LIBRARIES=/opt/homebrew/opt/jemalloc/lib/libjemalloc.2.dylib
fi
export PATH="$RUBY_HOME/bin:$PATH"
unset RUBYOPT RUBYLIB GEM_HOME GEM_PATH BUNDLE_BIN_PATH RBENV_VERSION
# Forking (Puma workers, BackgroundJobs/resque-pool) after Objective-C initialization aborts the
# child on macOS unless this is set; Linux has no such check.
export OBJC_DISABLE_INITIALIZE_FORK_SAFETY=YES
mkdir -p "$DATA/tmp" "$DATA/thruster"
export PIDFILE="$DATA/tmp/server.pid" THRUSTER_STORAGE_PATH="$DATA/thruster"

# storage -> DATA_DIR (keep the clone's original storage/ as storage.dist).
if [ -d "$APP/storage" ] && [ ! -L "$APP/storage" ]; then mv "$APP/storage" "$APP/storage.dist"; fi
ln -sfn "$DATA" "$APP/storage"

start_private_redis "$((PORT + 2))"     # config/redis.conf: appendonly no, save ""
export REDIS_URL="redis://127.0.0.1:$((PORT + 2))"

cd "$APP"
rm -f "$PIDFILE"
"$RUBY" bin/rails db:prepare
# The Procfile's `bundle exec thrust ...`, minus `bundle exec`: it puts the locked bundler's path
# (under vendor/bundle, which may contain spaces) into RUBYOPT, which Ruby then fails to parse.
# bin/rails sets up Bundler itself (config/boot.rb).
THRUST=$(ls "$APP"/vendor/bundle/ruby/*/gems/thruster-*-arm64-darwin/exe/arm64-darwin/thrust | head -1)
exec "$THRUST" "$RUBY" bin/rails server
