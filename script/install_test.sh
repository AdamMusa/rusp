#!/bin/sh
# What a tester does, on a clean machine: the gem installed, then
#   rusp check --fix, rusp new demo, rusp generate scaffold Post title:string,
#   rusp db:migrate, rusp build, the binary started, / and /posts fetched.
# In a scratch HOME and GEM_HOME, with no SPINEL and no Rusp checkout on PATH.
#
#   sh script/install_test.sh rusp-0.1.0.gem [ASSETS_DIR] [PORT]
#
# ASSETS_DIR: the release assets (rusp check --fix --from DIR); without it
# they are downloaded from the URLs in the gem's toolchain.json (or
# RUSP_TOOLCHAIN_URL). Release CI runs it on each platform before the draft
# release exists; script/release_gem.rb's dry run runs it on this machine.
set -eu
GEM="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
ASSETS="${2:-}"
PORT="${3:-3999}"
[ -n "$ASSETS" ] && ASSETS="$(cd "$ASSETS" && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/rusp-install.XXXXXX")"
RUBY_BIN="$(dirname "$(command -v ruby)")"
export HOME="$WORK/home" GEM_HOME="$WORK/gems" GEM_PATH="$WORK/gems"
export PATH="$WORK/gems/bin:$RUBY_BIN:/usr/bin:/bin:/usr/sbin:/sbin"
unset SPINEL RUSP_CACHE_DIR RUSP_SPINEL_CACHE XDG_CACHE_HOME RUBYOPT RUBYLIB BUNDLE_GEMFILE 2>/dev/null || true
mkdir -p "$HOME"
step() { printf '\n== %s\n' "$*"; }
PID=""
cleanup() { [ -n "$PID" ] && kill "$PID" 2>/dev/null; true; }
trap cleanup EXIT

step "gem install $(basename "$GEM") (scratch HOME $HOME)"
gem install --local --no-document "$GEM"
rusp --version

step "rusp check --fix${ASSETS:+ --from $ASSETS}"
START=$(date +%s)
if [ -n "$ASSETS" ]; then rusp check --fix --from "$ASSETS"; else rusp check --fix; fi
echo "(set up in $(( $(date +%s) - START ))s)"

cd "$WORK"
step "rusp new demo"
rusp new demo
cd demo
step "rusp generate scaffold Post title:string"
rusp generate scaffold Post title:string
step "rusp db:migrate"
rusp db:migrate
step "rusp build"
START=$(date +%s)
rusp build > "$WORK/build.log" 2>&1 || { cat "$WORK/build.log"; echo "FAIL: rusp build"; exit 1; }
cat "$WORK/build.log"
if grep -q "compiling SQLite" "$WORK/build.log"; then echo "FAIL: rusp build compiled SQLite (the prebuilt one was not used)"; exit 1; fi
echo "(built in $(( $(date +%s) - START ))s)"

step "bin/demo on port $PORT"
PORT="$PORT" RUSP_WORKERS=1 RUSP_ENV=production SECRET_KEY_BASE="$(printf '%064d' 0)" \
  DATABASE_PATH="$WORK/demo.sqlite3" bin/demo > "$WORK/server.log" 2>&1 &
PID=$!
i=0
until curl -fsS -o /dev/null "http://127.0.0.1:$PORT/" 2>/dev/null; do
  i=$((i + 1))
  if [ "$i" -gt 120 ]; then cat "$WORK/server.log"; echo "FAIL: the app did not answer"; exit 1; fi
  sleep 1
done
curl -fsS "http://127.0.0.1:$PORT/" > /dev/null
curl -fsS "http://127.0.0.1:$PORT/posts" | grep -q Posts
echo "GET / and GET /posts: 200"
kill "$PID"
wait "$PID" 2>/dev/null || true
PID=""
step "ok: gem install, rusp check --fix, new, scaffold, db:migrate, build, serve"
rm -rf "$WORK"
