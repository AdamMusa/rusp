#!/bin/sh
# What a tester does, on a clean machine: the gem installed, then nothing
# downloaded or built but by `rusp check --fix`:
#   rusp --version                        nothing
#   rusp new pgapp --database postgresql  nothing
#   rusp new myapp --database mysql       nothing
#   rusp new demo                         nothing (no auth routes listed)
#   rusp generate scaffold Post title:string   nothing
#   rusp generate scaffold Account (has_secure_password; rusp new has a User)
#   rusp db:migrate                       stops: run `rusp check --fix`
#   rusp check --fix                      Spinel with Fluxpinel, SQLite, Rusp's C for Fluxpinel
#   rusp db:migrate                       nothing downloaded or compiled
# then rusp console (expressions, a query, bcrypt), rusp server (on PORT + 1: / and /posts fetched, a view edited and the
# edit served), rusp build (no SQLite compiled), the binary started, /up and
# /posts fetched (/ is a 404: no root route); the demo rebuilt with a
# controller using Thread, Mutex and Queue (Spinel's threaded runtime),
# served alone and 16 requests at once; and the PostgreSQL app scaffolded
# and built after its `rusp check --fix` (the rusp_pg gem and Rusp's SQLite
# stand-in; no SQLite downloaded).
# In a scratch HOME and GEM_HOME, with no SPINEL and no Rusp checkout on PATH.
#
#   sh script/install_test.sh rusp-0.1.0.gem [ASSETS_DIR] [PORT] [APP_PARENT]
#
# ASSETS_DIR: the release's assets and gems (RUSP_TOOLCHAIN_URL=file://DIR:
# rusp_pg and rusp_mysql are installed from the .gem files there, before
# they are on RubyGems); without it they are downloaded from the URLs in the
# gem's toolchain.json (or RUSP_TOOLCHAIN_URL) and from RubyGems. Release CI
# runs it on each platform before the draft release exists.
# APP_PARENT: where `rusp new demo` runs (default: the scratch directory);
# windows.yml points it at a Windows drive under WSL2 (/mnt/c/...).
# INSTALL_TEST_CRLF=1 rewrites the app's sources with CRLF line ends after
# the scaffold, as a Windows editor saves them.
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
unset SPINEL RUSP_CACHE_DIR RUSP_SPINEL_CACHE XDG_CACHE_HOME RUBYOPT RUBYLIB BUNDLE_GEMFILE RUSP_GEM_PATH 2>/dev/null || true
# (MSYS2: a Windows Ruby reads the directory by its Windows name, C:/...)
case "$(uname -s)" in MINGW*|MSYS*) [ -n "$ASSETS" ] && ASSETS="$(cygpath -m "$ASSETS")" ;; esac
[ -n "$ASSETS" ] && export RUSP_TOOLCHAIN_URL="file://$ASSETS"
mkdir -p "$HOME"
step() { printf '\n== %s\n' "$*"; }
PID=""
DEV=""
# stop PID: the process and, on Windows (MSYS2), the processes it started
# (the interpreter rusp server runs, the server under a supervisor), which
# a kill there leaves running with the scratch directory's files open
stop() {
  case "$(uname -s)" in
    MINGW*|MSYS*) [ -r "/proc/$1/winpid" ] && { taskkill //F //T //PID "$(cat "/proc/$1/winpid")" > /dev/null 2>&1 || true; } ;;
  esac
  kill "$1" 2>/dev/null || true
}
cleanup() { [ -n "$PID" ] && stop "$PID"; [ -n "$DEV" ] && stop "$DEV"; true; }
elapsed() { echo "($1 in $(( $(date +%s) - $2 ))s)"; }
fail() { echo "FAIL: $*"; exit 1; }
trap cleanup EXIT

step "gem install $(basename "$GEM") (scratch HOME $HOME)"
# Into GEM_HOME, under the name rusp, whatever the system's gemrc says: Arch's
# installs into ~/.local/share/gem (--user-install), openSUSE's names the
# command after the Ruby (rusp.ruby4.0; docs/installation.md)
gem install --local --no-document --no-user-install --no-format-executable "$GEM"
command -v rusp >/dev/null || { ls -la "$WORK/gems/bin" || true; fail "gem install made no rusp command"; }
ls -la "$GEM"

# What is downloaded where: Spinel, SQLite, the adapter gems.
V="$(rusp --version 2>/dev/null | sed -n 's/^Rusp \([^ ]*\) .*/\1/p')"
[ -n "$V" ] || fail "rusp --version printed no version"
CACHE="$HOME/.cache/rusp"
spinel_there() { [ -n "$(ls -d "$CACHE"/spinel/*/spinel 2>/dev/null)" ]; }
sqlite_there() { [ -f "$CACHE/$V/sqlite/librusp_sqlite3.a" ]; }
gem_there() { [ -d "$GEM_HOME/gems/$1-$V" ]; }
expect() { # expect WHAT yes|no
  case "$1" in
    spinel) if spinel_there; then got=yes; else got=no; fi ;;
    sqlite) if sqlite_there; then got=yes; else got=no; fi ;;
    *) if gem_there "$1"; then got=yes; else got=no; fi ;;
  esac
  [ "$got" = "$2" ] || { ls -laR "$CACHE" 2>/dev/null | head -40; ls "$GEM_HOME/gems"; fail "$1 downloaded: $got, expected $2 ($STEP)"; }
  echo "  ok: $1 $( [ "$2" = yes ] && echo installed || echo "not downloaded")"
}

STEP="rusp --version"
step "$STEP: downloads nothing"
START=$(date +%s)
rusp --version
elapsed "--version" "$START"
expect spinel no; expect sqlite no; expect rusp_pg no; expect rusp_mysql no

cd "$WORK"
STEP="rusp new pgapp --database postgresql"
step "$STEP: downloads nothing"
rusp new pgapp --database postgresql > "$WORK/new-pg.log" 2>&1 || { cat "$WORK/new-pg.log"; fail "$STEP"; }
grep -v '^ *create ' "$WORK/new-pg.log"
expect rusp_pg no; expect sqlite no; expect spinel no; expect rusp_mysql no

STEP="rusp new myapp --database mysql"
step "$STEP: downloads nothing"
rusp new myapp --database mysql > "$WORK/new-my.log" 2>&1 || { cat "$WORK/new-my.log"; fail "$STEP"; }
grep -v '^ *create ' "$WORK/new-my.log"
expect rusp_mysql no; expect sqlite no; expect spinel no

cd "$APPS"
rm -rf demo
STEP="rusp new demo"
step "$STEP: downloads nothing (in $APPS)"
rusp new demo > "$WORK/new.log" 2>&1 || { cat "$WORK/new.log"; fail "$STEP"; }
grep -v '^ *create ' "$WORK/new.log"
if grep -q "Downloading\|sign_up\|sign_in\|sign_out\|bin/setup" "$WORK/new.log"; then fail "rusp new downloaded, or listed the auth routes or bin/setup"; fi
grep -q "rusp check --fix" "$WORK/new.log" || fail "rusp new's next steps do not say rusp check --fix"
expect sqlite no; expect spinel no

cd demo
STEP="rusp generate scaffold Post title:string"
step "$STEP: downloads nothing"
rusp generate scaffold Post title:string
expect spinel no
if [ "${INSTALL_TEST_CRLF:-}" = "1" ]; then
  step "the app's sources with CRLF line ends"
  find app config db -type f \( -name '*.rb' -o -name '*.erb' -o -name '*.yml' \) | while read -r f; do
    sed 's/\r*$/\r/' "$f" > "$f.crlf" && mv "$f.crlf" "$f"
  done
  grep -c "$(printf '\r')$" config/routes.rb
fi
# (not User: rusp new's authentication has it, and a second create_users
# migration stops the generator)
step "rusp generate scaffold Account email:string password_digest:string, with has_secure_password (bcrypt)"
rusp generate scaffold Account email:string password_digest:string
# (plain sh: a stock container image may have no awk)
while IFS= read -r line; do
  printf '%s\n' "$line"
  case "$line" in "class Account < ApplicationRecord"*) echo "  has_secure_password" ;; esac
done < app/models/account.rb > app/models/account.rb.new
mv app/models/account.rb.new app/models/account.rb
grep -q has_secure_password app/models/account.rb || { cat app/models/account.rb; fail "could not add has_secure_password"; }
STEP="rusp db:migrate, before rusp check --fix"
step "$STEP: stops, says to run rusp check --fix"
if rusp db:migrate > "$WORK/migrate0.log" 2>&1; then cat "$WORK/migrate0.log"; fail "rusp db:migrate ran without the toolchain"; fi
cat "$WORK/migrate0.log"
grep -q "is not installed: run \`rusp check --fix\`" "$WORK/migrate0.log" || fail "rusp db:migrate did not say to run rusp check --fix"
expect spinel no; expect sqlite no
STEP="rusp check --fix"
step "$STEP: Spinel with Fluxpinel, SQLite, Rusp's C for Fluxpinel"
rusp check --fix 2>&1 | tee "$WORK/fix.log"
grep -q "Downloading Spinel" "$WORK/fix.log" || fail "rusp check --fix did not say it downloads Spinel"
grep -q "Downloading SQLite" "$WORK/fix.log" || fail "rusp check --fix did not say it downloads SQLite"
expect spinel yes; expect sqlite yes
STEP="rusp db:migrate"
step "$STEP: nothing downloaded or compiled"
rusp db:migrate 2>&1 | tee "$WORK/migrate.log"
if grep -q "Downloading\|compiling" "$WORK/migrate.log"; then fail "rusp db:migrate downloaded or compiled"; fi
grep -q "^done in " "$WORK/migrate.log" || fail "rusp db:migrate did not say how long it took"

step "rusp console (IRB on Fluxpinel: the toolchain's own irb, reline and prism, not the host Ruby's gems)"
START=$(date +%s)
printf '%s\n' '21 * 2' '"posts=#{Post.count}"' \
  'u = Account.create!(email: "a@example.com", password: "s3cret-pass", password_confirmation: "s3cret-pass")' \
  '"auth=#{!!u.authenticate("s3cret-pass")} wrong=#{!!u.authenticate("nope")}"' | rusp console > "$WORK/console.log" 2>&1 \
  || { cat "$WORK/console.log"; fail "rusp console exited with an error"; }
cat "$WORK/console.log"
grep -q '^Loading development environment' "$WORK/console.log" || fail "rusp console did not load the app"
grep -qx '42' "$WORK/console.log" || fail "rusp console did not evaluate 21 * 2"
grep -qx '"posts=0"' "$WORK/console.log" || fail "rusp console did not query the database (Post.count)"
grep -qx '"auth=true wrong=false"' "$WORK/console.log" || fail "rusp console: has_secure_password (bcrypt) did not authenticate"
grep -q '^ready in ' "$WORK/console.log" || fail "rusp console did not say when it was ready"
elapsed "rusp console: 21 * 2, Post.count, a has_secure_password user" "$START"
# No program of the toolchain, nor one Rusp compiles here, may need libcrypt,
# libffi or OpenSSL as shared libraries: distributions ship different
# versions of them (libcrypt.so.1 or .2), or none
if [ "$(uname -s)" = Linux ]; then
  for b in "$HOME"/.cache/rusp/spinel/*/bin/fluxpinel "$HOME"/.cache/rusp/spinel/*/spinel; do
    [ -f "$b" ] || continue
    if ldd "$b" 2>&1 | grep -E 'libcrypt|libffi|libssl|libcrypto|not found'; then fail "$b needs a shared library above"; fi
  done
fi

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
    tail -100 "$WORK/dev.log"; fail "rusp server did not answer"
  fi
  sleep 1
done
curl -fsS -o /dev/null "http://127.0.0.1:$DEV_PORT/" || { tail -100 "$WORK/dev.log"; fail "rusp server: GET /"; }
curl -fsS "http://127.0.0.1:$DEV_PORT/accounts" | grep -q a@example.com || { tail -100 "$WORK/dev.log"; fail "rusp server: GET /accounts (the has_secure_password model)"; }
elapsed "GET / and GET /posts from rusp server: 200" "$START"
grep -q "^ready in " "$WORK/dev.log" || { tail -40 "$WORK/dev.log"; fail "rusp server did not say when it was ready"; }
START=$(date +%s)
printf '<p>edited-while-serving</p>\n' >> app/views/posts/index.html.erb
i=0
until curl -fsS "http://127.0.0.1:$DEV_PORT/posts" 2>/dev/null | grep -q edited-while-serving; do
  i=$((i + 1))
  if [ "$i" -gt 120 ]; then tail -100 "$WORK/dev.log"; fail "rusp server did not serve the edited view"; fi
  sleep 1
done
elapsed "the edited view served" "$START"
stop "$DEV"
wait "$DEV" 2>/dev/null || true
DEV=""
tail -20 "$WORK/dev.log"

step "rusp build"
START=$(date +%s)
rusp build > "$WORK/build.log" 2>&1 || { cat "$WORK/build.log"; fail "rusp build"; }
cat "$WORK/build.log"
if grep -q "compiling SQLite" "$WORK/build.log"; then fail "rusp build compiled SQLite (the prebuilt one was not used)"; fi
if [ "$(uname -s)" = Linux ] && ldd bin/demo 2>&1 | grep -E 'libcrypt|not found'; then fail "bin/demo needs the shared library above"; fi
echo "(built in $(( $(date +%s) - START ))s)"

step "bin/demo on port $PORT"
PORT="$PORT" RUSP_WORKERS=1 RUSP_ENV=production SECRET_KEY_BASE="$(printf '%064d' 0)" \
  DATABASE_PATH="$WORK/demo.sqlite3" bin/demo > "$WORK/server.log" 2>&1 &
PID=$!
# (/up, the health check: a release build has no welcome page, so / is a
# 404 until config/routes.rb has a root route)
code() { curl -sS -m 30 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT$1" 2>/dev/null || true; }
i=0
until [ "$(code /up)" = 200 ]; do
  i=$((i + 1))
  if [ "$i" -gt 120 ]; then cat "$WORK/server.log"; fail "the app did not answer GET /up (last answer: $(code /up))"; fi
  sleep 1
done
c="$(code /)"; [ "$c" = 404 ] || { cat "$WORK/server.log"; fail "GET / answered $c: without a root route a release build answers 404"; }
curl -fsS -m 30 "http://127.0.0.1:$PORT/posts" | grep -q Posts || { cat "$WORK/server.log"; fail "GET /posts (answered $(code /posts))"; }
echo "GET /up and GET /posts: 200, GET / (no root route): 404"
stop "$PID"
wait "$PID" 2>/dev/null || true
PID=""

cd "$APPS/demo"
step "a controller that uses Thread, Mutex and Queue (the demo app rebuilt: the build links Spinel's threaded runtime, which the toolchain ships)"
rusp generate controller Threads show many > /dev/null
cat > app/controllers/threads_controller.rb <<'RUBY'
class ThreadsController < ApplicationController
  def show
    lock = Mutex.new
    n = 0
    t = Thread.new { lock.synchronize { n += 21 } }
    t.join
    lock.synchronize { n += 21 }
    render plain: "threads=#{n}"
  end

  def many
    lock = Mutex.new
    q = Queue.new
    n = 0
    ts = Array.new(4) { |i| Thread.new(i) { |k| lock.synchronize { n += k + 1 }; q << k } }
    ts.each(&:join)
    got = 0
    4.times { got += q.pop }
    render plain: "sum=#{n} queued=#{got}"
  end
end
RUBY
START=$(date +%s)
rusp build > "$WORK/build-threads.log" 2>&1 || { cat "$WORK/build-threads.log"; fail "rusp build (Thread and Mutex)"; }
tail -3 "$WORK/build-threads.log"
echo "(built in $(( $(date +%s) - START ))s)"
PORT="$PORT" RUSP_WORKERS=1 RUSP_ENV=production SECRET_KEY_BASE="$(printf '%064d' 0)" \
  DATABASE_PATH="$WORK/demo.sqlite3" bin/demo > "$WORK/threads.log" 2>&1 &
PID=$!
i=0
until curl -fsS -m 30 "http://127.0.0.1:$PORT/threads/show" 2>/dev/null | grep -qx "threads=42"; do
  i=$((i + 1))
  if [ "$i" -gt 60 ]; then
    cat "$WORK/threads.log"
    fail "GET /threads/show (Thread and Mutex) did not answer threads=42 (last answer: $(code /threads/show) $(curl -sS -m 30 "http://127.0.0.1:$PORT/threads/show" 2>&1 | head -c 200))"
  fi
  sleep 1
done
echo "GET /threads/show: threads=42"
# Concurrent requests, each spawning threads, on the one worker
j=0
PIDS=""
while [ "$j" -lt 16 ]; do
  curl -fsS -m 60 "http://127.0.0.1:$PORT/threads/many" > "$WORK/many.$j" 2>&1 &
  PIDS="$PIDS $!"
  j=$((j + 1))
done
for p in $PIDS; do wait "$p" || true; done
j=0
while [ "$j" -lt 16 ]; do
  grep -qx "sum=10 queued=6" "$WORK/many.$j" || { cat "$WORK/many.$j" "$WORK/threads.log"; fail "GET /threads/many, 16 at once: request $j did not answer sum=10 queued=6"; }
  j=$((j + 1))
done
curl -fsS -m 30 "http://127.0.0.1:$PORT/posts" | grep -q Posts || { cat "$WORK/threads.log"; fail "GET /posts (the threaded build)"; }
echo "GET /threads/many, 16 at once: sum=10 queued=6; GET /posts: 200"
stop "$PID"
wait "$PID" 2>/dev/null || true
PID=""

step "the PostgreSQL app: scaffolded and built, with Rusp's SQLite stand-in"
cd "$WORK/pgapp"
rm -rf "$CACHE/$V/sqlite"
rusp generate scaffold Post title:string > /dev/null
rusp check --fix > "$WORK/fix-pg.log" 2>&1 || true # (its checks may report; the install is what matters here)
cat "$WORK/fix-pg.log"
expect rusp_pg yes
START=$(date +%s)
rusp build > "$WORK/build-pg.log" 2>&1 || { cat "$WORK/build-pg.log"; fail "rusp build (PostgreSQL)"; }
cat "$WORK/build-pg.log"
if grep -q "Downloading SQLite\|compiling SQLite" "$WORK/build-pg.log"; then fail "the PostgreSQL app downloaded or compiled SQLite"; fi
[ -f "$CACHE/$V/sqlite/stub/librusp_sqlite3.a" ] || fail "the PostgreSQL app did not link the SQLite stand-in"
sqlite_there && fail "the PostgreSQL app installed SQLite"
[ -x bin/pgapp ] || fail "no bin/pgapp"
echo "(built in $(( $(date +%s) - START ))s)"

step "ok: gem install, new (sqlite, postgresql, mysql: nothing downloaded), scaffold, check --fix (Spinel, SQLite), db:migrate, rusp console, rusp server, build, serve, threads, the PostgreSQL build"
cd /
[ "$APPS" = "$WORK" ] || rm -rf "$APPS/demo"
rm -rf "$WORK"
