#!/bin/sh
# What a tester does, on a clean machine: the gem installed, then
#   rusp check --fix, rusp new demo, rusp generate scaffold Post title:string,
#   rusp db:migrate, rusp console (two expressions piped in), rusp server (on PORT + 1: / and /posts fetched, a view
#   edited and the edit served), rusp build, the binary started, / and
#   /posts fetched.
# In a scratch HOME and GEM_HOME, with no SPINEL and no Rusp checkout on PATH.
#
#   sh script/install_test.sh rusp-0.1.0.gem [ASSETS_DIR] [PORT] [APP_PARENT]
#
# ASSETS_DIR: the release assets (rusp check --fix --from DIR); without it
# they are downloaded from the URLs in the gem's toolchain.json (or
# RUSP_TOOLCHAIN_URL). Release CI runs it on each platform before the draft
# release exists; script/release_gem.rb's dry run runs it on this machine.
# APP_PARENT: where `rusp new demo` runs (default: the scratch directory);
# windows.yml points it at a Windows drive under WSL2 (/mnt/c/...).
# INSTALL_TEST_CRLF=1 rewrites the app's sources with CRLF line ends after
# the scaffold, as a Windows editor saves them. INSTALL_TEST_DEV=1 also
# starts `rusp server` (on PORT + 1), fetches /posts, edits the view and
# waits for the edit to be served.
set -eu
GEM="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
ASSETS="${2:-}"
PORT="${3:-3999}"
[ -n "$ASSETS" ] && ASSETS="$(cd "$ASSETS" && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/rusp-install.XXXXXX")"
APPS="${4:-$WORK}"
mkdir -p "$APPS"
APPS="$(cd "$APPS" && pwd)"
RUBY_BIN="$(dirname "$(command -v ruby)")"
export HOME="$WORK/home" GEM_HOME="$WORK/gems" GEM_PATH="$WORK/gems"
export PATH="$WORK/gems/bin:$RUBY_BIN:/usr/bin:/bin:/usr/sbin:/sbin"
unset SPINEL RUSP_CACHE_DIR RUSP_SPINEL_CACHE XDG_CACHE_HOME RUBYOPT RUBYLIB BUNDLE_GEMFILE 2>/dev/null || true
mkdir -p "$HOME"
step() { printf '\n== %s\n' "$*"; }
PID=""
DEV=""
cleanup() { [ -n "$PID" ] && kill "$PID" 2>/dev/null; [ -n "$DEV" ] && kill "$DEV" 2>/dev/null; true; }
elapsed() { echo "($1 in $(( $(date +%s) - $2 ))s)"; }
trap cleanup EXIT

step "gem install $(basename "$GEM") (scratch HOME $HOME)"
# Into GEM_HOME, under the name rusp, whatever the system's gemrc says: Arch's
# installs into ~/.local/share/gem (--user-install), openSUSE's names the
# command after the Ruby (rusp.ruby4.0; docs/installation.md)
gem install --local --no-document --no-user-install --no-format-executable "$GEM"
command -v rusp >/dev/null || { ls -la "$WORK/gems/bin" || true; echo "FAIL: gem install made no rusp command"; exit 1; }
rusp --version

step "rusp check --fix${ASSETS:+ --from $ASSETS}"
START=$(date +%s)
if [ -n "$ASSETS" ]; then rusp check --fix --from "$ASSETS"; else rusp check --fix; fi
echo "(set up in $(( $(date +%s) - START ))s)"

cd "$APPS"
rm -rf demo
step "rusp new demo (in $APPS)"
START=$(date +%s)
rusp new demo
elapsed "created" "$START"
cd demo
step "rusp generate scaffold Post title:string"
rusp generate scaffold Post title:string
if [ "${INSTALL_TEST_CRLF:-}" = "1" ]; then
  step "the app's sources with CRLF line ends"
  find app config db -type f \( -name '*.rb' -o -name '*.erb' -o -name '*.yml' \) | while read -r f; do
    sed 's/\r*$/\r/' "$f" > "$f.crlf" && mv "$f.crlf" "$f"
  done
  grep -c "$(printf '\r')$" config/routes.rb
fi
step "rusp db:migrate"
rusp db:migrate

step "rusp console (IRB on Fluxpinel: the toolchain's own irb, reline and prism, not the host Ruby's gems)"
START=$(date +%s)
printf '21 * 2\n"posts=#{Post.count}"\n' | rusp console > "$WORK/console.log" 2>&1 \
  || { cat "$WORK/console.log"; echo "FAIL: rusp console exited with an error"; exit 1; }
cat "$WORK/console.log"
grep -q '^Loading development environment' "$WORK/console.log" || { echo "FAIL: rusp console did not load the app"; exit 1; }
grep -qx '42' "$WORK/console.log" || { echo "FAIL: rusp console did not evaluate 21 * 2"; exit 1; }
grep -qx '"posts=0"' "$WORK/console.log" || { echo "FAIL: rusp console did not query the database (Post.count)"; exit 1; }
elapsed "rusp console: 21 * 2 and Post.count" "$START"

DEV_PORT=$((PORT + 1))
step "rusp server -p $DEV_PORT"
START=$(date +%s)
rusp server -p "$DEV_PORT" > "$WORK/dev.log" 2>&1 &
DEV=$!
i=0
until curl -fsS "http://127.0.0.1:$DEV_PORT/posts" 2>/dev/null | grep -q Posts; do
  i=$((i + 1))
  if [ "$i" -gt 300 ] || ! kill -0 "$DEV" 2>/dev/null; then
    curl -sS -o /dev/null -w 'GET /posts: %{http_code}\n' "http://127.0.0.1:$DEV_PORT/posts" || true
    tail -100 "$WORK/dev.log"; echo "FAIL: rusp server did not answer"; exit 1
  fi
  sleep 1
done
curl -fsS -o /dev/null "http://127.0.0.1:$DEV_PORT/" || { tail -100 "$WORK/dev.log"; echo "FAIL: rusp server: GET /"; exit 1; }
elapsed "GET / and GET /posts from rusp server: 200" "$START"
START=$(date +%s)
printf '<p>edited-while-serving</p>\n' >> app/views/posts/index.html.erb
i=0
until curl -fsS "http://127.0.0.1:$DEV_PORT/posts" 2>/dev/null | grep -q edited-while-serving; do
  i=$((i + 1))
  if [ "$i" -gt 120 ]; then tail -100 "$WORK/dev.log"; echo "FAIL: rusp server did not serve the edited view"; exit 1; fi
  sleep 1
done
elapsed "the edited view served" "$START"
kill "$DEV"
wait "$DEV" 2>/dev/null || true
DEV=""
tail -20 "$WORK/dev.log"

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
step "ok: gem install, rusp check --fix, new, scaffold, db:migrate, rusp console, rusp server, build, serve"
cd /
[ "$APPS" = "$WORK" ] || rm -rf "$APPS/demo"
rm -rf "$WORK"
