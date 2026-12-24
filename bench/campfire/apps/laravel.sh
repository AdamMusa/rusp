#!/usr/bin/env bash
# once-campfire-laravel. The image's bin/start runs, under one supervisor:
#   web    frankenphp run (deploy/Caddyfile): Caddy + PHP 8.4 ZTS threads, Laravel Octane worker
#          mode, PHP_WORKERS = 2 x CPUs
#   cable  php bin/cable start (Workerman Action Cable on 127.0.0.1:CABLE_PORT = TARGET_PORT)
#   queue  php artisan queue:work --sleep=1 --tries=3 --timeout=30 (leased SQLite jobs db)
#
# DEVIATION (see ports.md): FrankenPHP is not installable here without Docker or untrusted third-party
# Homebrew taps (dunglas/frankenphp needs shivammathur/php/php-zts), so web is the same
# deploy/Caddyfile served by Homebrew Caddy, with PHP from Homebrew php-fpm (PHP 8.5, NTS) in
# FRANKENPHP_MODE=classic semantics: public/index.php per request, OPcache on, no Octane worker.
# pm=static with PHP_WORKERS children (2 x BENCH_CPUS = 8, the worker count the 4-CPU image used).
#
# Ports: PORT (Caddy, public), PORT+1 (bin/cable), PORT+2 (php-fpm FastCGI, loopback).
# Per-instance Laravel storage (sessions, cache, compiled views, logs, jobs.sqlite3, vapid.json,
# cached config) lives in DATA_DIR/laravel via LARAVEL_STORAGE_PATH / APP_CONFIG_CACHE.
source "$(dirname "$0")/common.sh"
APP="$CAMPFIRE_PORTS/laravel"
L="$DATA/laravel"
FPM_PORT="$((PORT + 2))"
mkdir -p "$L"/{framework/cache/data,framework/sessions,framework/views,logs,bootstrap,php,caddy/config,caddy/data}

: "${SECRET_KEY_BASE:?SECRET_KEY_BASE is required}"
export CABLE_PORT="$TARGET"
export PHP_WORKERS="${BENCH_PHP_WORKERS:-$((BENCH_CPUS * 2))}"
export APP_ENV=production APP_DEBUG=false DB_CONNECTION=sqlite \
  DB_DATABASE="$DATA/db/production.sqlite3" \
  SESSION_DRIVER=file CACHE_STORE=file QUEUE_CONNECTION=database
export APP_KEY="${APP_KEY:-$(php -r 'echo "base64:".base64_encode(hash_hmac("sha256","laravel-framework",getenv("SECRET_KEY_BASE"),true));')}"
export CAMPFIRE_STORAGE_PATH="$DATA"     # Caddy's X-Accel root: $CAMPFIRE_STORAGE_PATH/files
export STORAGE_PATH="$DATA/files"        # config('campfire.files')
export LARAVEL_STORAGE_PATH="$L"
export APP_CONFIG_CACHE="$L/bootstrap/config.php"
export APP_PUBLIC="$APP/public" FPM_PORT
export XDG_CONFIG_HOME="$L/caddy/config" XDG_DATA_HOME="$L/caddy/data"

# php.ini: Homebrew's, plus the image's deploy/php.ini (OPcache, limits) appended.
cat "$(php -r 'echo php_ini_loaded_file();')" "$APP/deploy/php.ini" > "$L/php/php.ini"
export PHPRC="$L/php"
cat > "$L/php/php-fpm.conf" <<EOF
[global]
pid = $L/php-fpm.pid
error_log = $L/logs/php-fpm.log
daemonize = no
[www]
listen = 127.0.0.1:$FPM_PORT
pm = static
pm.max_children = $PHP_WORKERS
pm.max_requests = 0
clear_env = no
catch_workers_output = yes
EOF

# deploy/Caddyfile with FrankenPHP's php_server swapped for php_fastcgi to php-fpm.
python3 - "$APP/deploy/Caddyfile" "$L/Caddyfile" <<'PY'
import re, sys
src = open(sys.argv[1]).read()
src = re.sub(r"\n\tfrankenphp \{.*?\n\t\}\n", "\n", src, flags=re.S)
# Paths may contain spaces: quote every env-substituted path.
src = src.replace("root * /rails/public", 'root * "{$APP_PUBLIC}"')
src = src.replace("root * {$CAMPFIRE_STORAGE_PATH:/rails/storage}/files", 'root * "{$CAMPFIRE_STORAGE_PATH:/rails/storage}/files"')
src = src.replace("X-Accel-Mapping {$CAMPFIRE_STORAGE_PATH:/rails/storage}/files/=/", 'X-Accel-Mapping "{$CAMPFIRE_STORAGE_PATH:/rails/storage}/files/=/"')
src = src.replace("http://:{$HTTP_PORT:80} {", "http://:{$HTTP_PORT:80} {\n\tbind 127.0.0.1\n")
fpm = """respond /frankenphp-worker.php 404
		php_fastcgi 127.0.0.1:{$FPM_PORT} {
			root "{$APP_PUBLIC}"
			env LARAVEL_STORAGE_PATH "{$LARAVEL_STORAGE_PATH}"
			env APP_CONFIG_CACHE "{$APP_CONFIG_CACHE}"
		}"""
assert "import php-{$FRANKENPHP_MODE:worker}.caddy" in src
src = src.replace("import php-{$FRANKENPHP_MODE:worker}.caddy", fpm)
open(sys.argv[2], "w").write(src)
PY

cd "$APP"
php artisan campfire:install --no-interaction   # creates/updates the schema (db:prepare)
php artisan config:cache
php artisan view:cache

app=$$
pids=()
php-fpm -F -y "$L/php/php-fpm.conf" -c "$L/php" >> "$L/logs/php-fpm.out" 2>&1 &
fpm=$!
# php-fpm's master moves itself into a process group of its own, so a group kill of this app
# misses it. A watchdog in yet another group (set -m) outlives that kill and stops php-fpm's group
# once the exec'd web process is gone.
set -m
( trap '' TERM INT HUP
  while kill -0 "$app" 2>/dev/null; do sleep 0.5; done
  kill -TERM -- "-$fpm" 2>/dev/null; sleep 2; kill -KILL -- "-$fpm" 2>/dev/null ) </dev/null >/dev/null 2>&1 &
set +m
( while :; do php artisan queue:work --sleep=1 --tries=3 --timeout=30 >> "$L/logs/queue.log" 2>&1; sleep 1; done ) &
pids+=($!)
( while :; do rm -f "$L/cable.pid"; php bin/cable start >> "$L/logs/cable.log" 2>&1; sleep 1; done ) &
pids+=($!)
# Siblings die with the exec'd web process (the caller normally kills the whole group anyway).
( while kill -0 "$app" 2>/dev/null; do sleep 1; done
  for p in "${pids[@]}"; do pkill -TERM -P "$p"; kill -TERM "$p"; done 2>/dev/null ) &
exec caddy run --config "$L/Caddyfile" --adapter caddyfile
