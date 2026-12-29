#!/bin/bash
# Rusp alpha5 (and alpha5.1) release-gate QA: every command of the installed gem, end to end,
# on a clean HOME/GEM_HOME. Usage: bash qa.sh RELEASE_DIR [PORT] [CONVERT_SRC]
# RELEASE_DIR: the dry run's `release` artifact (gems, toolchain.json, assets).
# Prints one "RESULT|name|PASS/FAIL|seconds|detail" line per check, and a table.
set -u
REL="$(cd "$1" && pwd)"
PORT="${2:-4900}"
CONVERT_SRC="${3:-}"
HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/rusp-qa.XXXXXX")"
RUBY_BIN="$(dirname "$(command -v ruby)")"
export HOME="$WORK/home" GEM_HOME="$WORK/gems" GEM_PATH="$WORK/gems"
export PATH="$WORK/gems/bin:$RUBY_BIN:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
unset SPINEL RUSP_CACHE_DIR RUSP_SPINEL_CACHE XDG_CACHE_HOME RUBYOPT RUBYLIB BUNDLE_GEMFILE RUSP_GEM_PATH 2>/dev/null || true
export RUSP_TOOLCHAIN_URL="file://$REL" LANG=C.UTF-8
mkdir -p "$HOME" "$WORK/logs"
L="$WORK/logs"
RES="$WORK/results.txt"
: > "$RES"
PIDS=""
cleanup() { for p in $PIDS; do kill "$p" 2>/dev/null; done; true; }
trap cleanup EXIT
now() { ruby -e 'print (Time.now.to_f * 1000).round'; }
T0=0
start() { T0=$(now); }
res() { # res NAME PASS|FAIL DETAIL
  local dt; dt=$(ruby -e "print format('%.1f', ($(now) - $T0) / 1000.0)")
  echo "RESULT|$1|$2|${dt}s|$3" | tee -a "$RES"
}
check() { # check NAME DETAIL CONDITION-COMMAND...
  local name="$1" detail="$2"; shift 2
  if "$@"; then res "$name" PASS "$detail"; else res "$name" FAIL "$detail"; fi
}
show() { echo "---- $1"; grep -v -E '^ *(create|route) |^  (get|post|patch|delete) |SQL \(' "$2" | tail -"${3:-25}"; }
V=""
CACHE="$HOME/.cache/rusp"
spinel_there() { ls -d "$CACHE"/spinel/*/spinel >/dev/null 2>&1; }
sqlite_there() { ls "$CACHE"/*/sqlite/librusp_sqlite3.a >/dev/null 2>&1; }
gem_there() { [ -d "$GEM_HOME/gems/$1-$V" ]; }
code() { curl -sS -m 30 -o /dev/null -w '%{http_code}' -H "Accept: ${2:-*/*}" "http://127.0.0.1:$P$1" 2>/dev/null || true; }
body() { curl -sS -m 30 -H "Accept: ${2:-*/*}" "http://127.0.0.1:$P$1" 2>/dev/null || true; }
wait_for() { # wait_for SECONDS CMD...
  local n=$(( $1 * 5 )); shift
  while [ "$n" -gt 0 ]; do "$@" && return 0; sleep 0.2; n=$((n - 1)); done; return 1
}
HTML="text/html,application/xhtml+xml"
export HTML
export -f code body

echo "== uname: $(uname -a)"; ruby -v; (cc --version 2>/dev/null || true) | head -1

# 1. install, --version, help, check, check --fix
start; gem install --local --no-document --no-user-install --no-format-executable "$REL"/rusp-0.*.gem > "$L/install.log" 2>&1
check "gem install rusp" "$(tail -1 "$L/install.log")" command -v rusp
start; rusp --version > "$L/version.log" 2>&1; V="$(sed -n 's/^Rusp \([^ ]*\) .*/\1/p' "$L/version.log")"
check "rusp --version" "$(head -1 "$L/version.log")" test -n "$V"
start; rusp help > "$L/help.log" 2>&1
check "rusp help" "$(grep -c . "$L/help.log") lines" grep -q "rusp COMMAND" "$L/help.log"
start; rusp check > "$L/check.log" 2>&1; e=$?; show "rusp check" "$L/check.log"
check "rusp check (clean cache: reports Spinel missing, exit 1)" "exit $e" test "$e" -ne 0 -a "$(grep -c 'rusp check --fix' "$L/check.log")" -gt 0
start
if command -v script >/dev/null 2>&1 && script -qec true /dev/null >/dev/null 2>&1; then
  script -qec "rusp check --fix" "$L/checkfix.tty" > /dev/null 2>&1; e=$?
  sed 's/\x1b\[[0-9;]*[A-Za-z]//g' "$L/checkfix.tty" | tr '\r' '\n' | grep -v '^ *Spinel .*\[' | grep . | tail -15
  grep -q '100%' "$L/checkfix.tty" && bar="progress bar shown" || bar="no progress bar"
else
  rusp check --fix > "$L/checkfix.tty" 2>&1; e=$?; cat "$L/checkfix.tty"; bar="(no tty)"
fi
check "rusp check --fix (downloads Spinel+Fluxpinel)" "exit $e, $bar, $(grep -o 'done in [0-9.]*m\?s' "$L/checkfix.tty" | tail -1)" test "$e" -eq 0 -a "$(spinel_there && echo y)" = y

# 2. rusp new
cd "$WORK"
start; rusp new pgapp --database postgresql > "$L/new-pg.log" 2>&1; e=$?; show "new pg" "$L/new-pg.log" 6
check "rusp new pgapp --database postgresql (rusp_pg only)" "exit $e" test "$e" -eq 0 -a "$(gem_there rusp_pg && echo y)" = y -a "$(sqlite_there || echo n)" = n
start; rusp new myapp --database mysql > "$L/new-my.log" 2>&1; e=$?; show "new mysql" "$L/new-my.log" 6
check "rusp new myapp --database mysql (rusp_mysql only)" "exit $e" test "$e" -eq 0 -a "$(gem_there rusp_mysql && echo y)" = y -a "$(sqlite_there || echo n)" = n
start; rusp new demo > "$L/new.log" 2>&1; e=$?; show "new demo" "$L/new.log" 6
check "rusp new demo (sqlite3: SQLite downloaded)" "exit $e" test "$e" -eq 0 -a "$(sqlite_there && echo y)" = y
start; rusp new apiapp --api > "$L/new-api.log" 2>&1; e=$?
check "rusp new apiapp --api (no app/views)" "exit $e" test "$e" -eq 0 -a ! -d apiapp/app/views -a -f apiapp/app/controllers/application_controller.rb
start; rusp new nohw --skip-hotwire > "$L/new-nohw.log" 2>&1; e=$?
check "rusp new nohw --skip-hotwire (no Stimulus controllers)" "exit $e" test "$e" -eq 0 -a ! -d nohw/app/javascript/controllers

# 3. the sqlite app's commands
cd "$WORK/demo"
r() { # r NAME LOG CMD...: run, record exit status
  local name="$1" log="$2"; shift 2
  start; "$@" > "$L/$log" 2>&1; local e=$?
  show "$name" "$L/$log"
  check "$name" "exit $e, $(grep -o 'done in [0-9.]*m\?s' "$L/$log" | tail -1)" test "$e" -eq 0
}
r "bin/setup (doctor, the language server installed ahead, db:migrate)" setup.log bin/setup
check "bin/setup: the prebuilt rusp-lsp, not compiled" "$(ls "$CACHE"/*/lsp/rusp-lsp* "$CACHE"/lsp/*/rusp-lsp* 2>/dev/null | head -1)" bash -c "! grep -q 'compiling the language server' '$L/setup.log'"
r "rusp check --fix (in the app)" checkfix-app.log rusp check --fix
# a generator without a name writes nothing (Rails refuses it too)
start; rusp generate scaffold title:string body:text > "$L/g-noname.log" 2>&1; e=$?; show "generate without a name" "$L/g-noname.log" 5
check "rusp generate scaffold title:string body:text (refused, nothing written)" "exit $e: $(grep -m1 -v '^ *$' "$L/g-noname.log")" bash -c "test $e -ne 0 && ! ls app/models/title* app/controllers/title* >/dev/null 2>&1 && ! grep -rq 'Title:string' app db 2>/dev/null"
start; rusp generate model 'Bad=Name' > "$L/g-badname.log" 2>&1; e=$?
check "rusp generate model Bad=Name (refused)" "exit $e: $(grep -m1 -v '^ *$' "$L/g-badname.log")" test "$e" -ne 0
r "rusp generate scaffold Post title:string body:text" scaffold.log rusp generate scaffold Post title:string body:text
r "rusp db:migrate" migrate.log rusp db:migrate
r "rusp db:rollback" rollback.log rusp db:rollback
r "rusp db:status" status.log rusp db:status
r "rusp db:migrate (again)" migrate2.log rusp db:migrate
start; rusp db:migrate > "$L/migrate3.log" 2>&1; e=$?
check "rusp db:migrate no-op: no gems line, quick" "exit $e, $(grep -o 'done in [0-9.]*m\?s' "$L/migrate3.log" | tail -1)" bash -c "test $e -eq 0 && ! grep -qi '^ *gems' '$L/migrate3.log'"
start; rusp generate scaffold Post title:string > "$L/g-dup.log" 2>&1; e=$?; show "second scaffold Post" "$L/g-dup.log" 4
check "rusp generate scaffold Post again (the create_posts migration exists: stops)" "exit $e" bash -c "test $e -ne 0 && grep -q 'create_posts' '$L/g-dup.log' && test \$(ls db/migrate/*_create_posts.rb | wc -l) -eq 1"
start; (cd app/models && rusp routes > "$L/routes-sub.log" 2>&1); e=$?
check "rusp routes from app/models (finds the app root)" "exit $e, $(grep -c . "$L/routes-sub.log") lines" bash -c "test $e -eq 0 && grep -q '/posts' '$L/routes-sub.log'"
start; (cd db && rusp db:status > "$L/status-sub.log" 2>&1); e=$?
check "rusp db:status from db/" "exit $e" test "$e" -eq 0
start; (cd "$WORK" && rusp routes > "$L/routes-out.log" 2>&1); e=$?
check "rusp routes outside an app (one error line, suggests rusp new)" "exit $e: $(head -1 "$L/routes-out.log")" bash -c "test $e -ne 0 && grep -q 'rusp new' '$L/routes-out.log' && ! grep -q 'build/' '$L/routes-out.log'"
printf 'Post.create!(title: "Seeded", body: "from seeds")\nputs "seeded=#{Post.count}"\n' > db/seeds.rb
start; rusp db:seed > "$L/seed.log" 2>&1; e=$?; show seed "$L/seed.log"
check "rusp db:seed" "exit $e" grep -q "seeded=1" "$L/seed.log"
start; rusp routes > "$L/routes.log" 2>&1; e=$?; n=$(grep -c ' /up ' "$L/routes.log")
check "rusp routes (one /up)" "exit $e, /up x$n, $(grep -c . "$L/routes.log") lines" test "$e" -eq 0 -a "$n" -eq 1
start; rusp lint > "$L/lint.log" 2>&1; e=$?; show lint "$L/lint.log"
check "rusp lint (fresh app: no errors)" "exit $e, $(grep 'rusp lint:' "$L/lint.log")" test "$e" -eq 0
check "rusp lint (fresh app: no warnings)" "$(grep 'rusp lint:' "$L/lint.log")" grep -q -E ' 0 warnings|no problems' "$L/lint.log"
start; rusp test > "$L/test.log" 2>&1; e=$?; show test "$L/test.log" 8
check "rusp test" "exit $e, $(grep 'runs,' "$L/test.log")" grep -q ' 0 failures, 0 errors' "$L/test.log"
r "rusp gems:check" gemscheck.log rusp gems:check
start; rusp upgrade > "$L/upgrade.log" 2>&1; e=$?; show upgrade "$L/upgrade.log"
check "rusp upgrade (no-op)" "exit $e: $(head -1 "$L/upgrade.log")" grep -q -i "nothing to do\|newest\|up to date" "$L/upgrade.log"
r "rusp generate scaffold Comment body:text" g-comment.log rusp generate scaffold Comment body:text
start; rusp destroy scaffold Comment > "$L/destroy.log" 2>&1; e=$?; show destroy "$L/destroy.log" 5
check "rusp destroy scaffold Comment" "exit $e" test "$e" -eq 0 -a ! -f app/models/comment.rb -a "$(grep -c comments config/routes.rb)" -eq 0
r "rusp generate authentication" g-auth.log rusp generate authentication
r "rusp generate admin" g-admin.log rusp generate admin
r "rusp admin:create" admin-create.log rusp admin:create admin@example.com --password qa-Passw0rd-123

# 5. console
start
printf '%s\n' '21 * 2' '"posts=#{Post.count}"' 'Post.first.title' '[1, 2, 3].map { |x| x * x }' 'require "digest"' 'Digest::SHA256.hexdigest("abc")[0, 8]' | rusp console > "$L/console.log" 2>&1; e=$?
show console "$L/console.log" 12
check "rusp console: require digest, Digest::SHA256 (the alpha4 crash)" "" bash -c "grep -q 'ba7816bf' '$L/console.log' && ! grep -q 'is not a class' '$L/console.log'"
check "rusp console (expressions + a query)" "exit $e, $(grep '^ready in' "$L/console.log")" bash -c "grep -qx 42 '$L/console.log' && grep -qx '\"posts=1\"' '$L/console.log' && grep -qx '\"Seeded\"' '$L/console.log' && grep -qx '\[1, 4, 9\]' '$L/console.log'"

# 4. rusp server (curl only on Linux)
python_edit() { ruby -e 'f, a, b = ARGV; s = File.read(f); abort("no match in #{f}") unless s.sub!(a) { b }; File.write(f, s)' "$@"; }
python_edit app/controllers/posts_controller.rb "  def show
  end
" "  def show
  end

  def boom
    raise ArgumentError, \"QA boom from a controller\"
  end
"
python_edit config/routes.rb "resources :posts
" "resources :posts
  get \"/boom\", to: \"posts#boom\"
  get \"/threads\", to: \"threads#show\"
  live \"/counter\", CounterLive
  cable \"/cable\"
"
cat > app/controllers/threads_controller.rb <<'RUBY'
class ThreadsController < ApplicationController
  def show
    lock = Mutex.new
    n = 0
    ts = Array.new(4) { |i| Thread.new(i) { |k| lock.synchronize { n += k + 1 } } }
    ts.each(&:join)
    render plain: "threads=#{n}"
  end
end
RUBY
mkdir -p app/live
cat > app/live/counter_live.rb <<'RUBY'
class CounterLive < Rusp::Live
  def mount(params)
    @count = params[:start].to_i
  end

  def inc(params)
    @count += (params[:by] || 1).to_i
  end
end
RUBY
printf '<h1>Live counter</h1>\n<output id="count"><%%= @count %%></output>\n<button id="inc" rusp-click="inc" rusp-value-by="10">+10</button>\n' > app/live/counter_live.html.erb
python_edit app/views/layouts/application.html.erb "<%= javascript_importmap_tags %>
" "<%= javascript_importmap_tags %>
  <%= rusp_javascript_tag %>
"
export P=$((PORT + 1))
start; rusp server -p "$P" > "$L/dev.log" 2>&1 &
DEV=$!; PIDS="$PIDS $DEV"
wait_for 300 bash -c "curl -fsS -o /dev/null http://127.0.0.1:$P/up"
check "rusp server: boots (GET /up 200)" "$(grep '^ready in' "$L/dev.log")" test "$(code /up)" = 200
start; check "rusp server: welcome page (GET / 200, Rusp wordmark, no sponsor)" "" bash -c "body / '$HTML' > '$L/welcome.html'; grep -q 'Rusp' '$L/welcome.html' && ! grep -qi sponsor '$L/welcome.html'"
start; check "rusp server: GET /posts 200" "" test "$(code /posts "$HTML")" = 200
start; body /nope "$HTML" > "$L/dev404.html"
check "rusp server: 404 page with routes" "$(code /nope "$HTML")" bash -c "grep -q 'No route matches' '$L/dev404.html' && grep -q '/posts' '$L/dev404.html'"
start; body /boom "$HTML" > "$L/dev500.html"
check "rusp server: 500 debug page with backtrace" "$(code /boom "$HTML")" bash -c "grep -q 'ArgumentError' '$L/dev500.html' && grep -q 'posts_controller.rb' '$L/dev500.html' && grep -qi backtrace '$L/dev500.html'"
start; check "rusp server: Rusp::Live page renders (GET /counter)" "$(code /counter "$HTML")" bash -c "body /counter '$HTML' | grep -q 'id=\"count\"'"
start; printf '<p>qa-edited-view</p>\n' >> app/views/posts/index.html.erb
wait_for 60 bash -c "curl -fsS http://127.0.0.1:$P/posts | grep -q qa-edited-view"; check "rusp server: an edited view served" "" bash -c "curl -fsS http://127.0.0.1:$P/posts | grep -q qa-edited-view"
start; printf '\nbody { outline-color: rgb(1, 2, 3); }\n' >> app/assets/stylesheets/application.css
css() { for u in $(curl -fsS "http://127.0.0.1:$P/posts" | grep -o 'href="/assets/[^"]*\.css"' | sed 's/href="//; s/"$//'); do curl -fsS "http://127.0.0.1:$P$u"; done; }
wait_for 60 bash -c "$(declare -f css); P=$P css | grep -q 'rgb(1, 2, 3)'"; check "rusp server: an edited stylesheet served" "" bash -c "$(declare -f css); P=$P css | grep -q 'rgb(1, 2, 3)'"
start; python_edit app/controllers/posts_controller.rb "    raise ArgumentError, \"QA boom from a controller\"" "    render plain: qa_marker"
python_edit app/controllers/posts_controller.rb "  private
" "  private

  def qa_marker
    \"controller-method-edit\"
  end
"
wait_for 90 bash -c "curl -fsS http://127.0.0.1:$P/boom | grep -q controller-method-edit"
sleep 2 # (a reload that restarts the workers: the previous ones answer until they are asked to drain, a few ms after the new ones run)
check "rusp server: an edited controller method served" "" bash -c "curl -fsS http://127.0.0.1:$P/boom | grep -q controller-method-edit"
cp app/controllers/posts_controller.rb "$WORK/pc.bak"
start; python_edit app/controllers/posts_controller.rb "  def qa_marker
" "  def qa_marker(
"
wait_for 90 bash -c "curl -sS -H 'Accept: $HTML' http://127.0.0.1:$P/posts | grep -q 'does not boot'"
check "rusp server: a broken Ruby file shows the error page" "" bash -c "curl -sS -H 'Accept: $HTML' http://127.0.0.1:$P/posts | grep -q 'does not boot'"
start; cp "$WORK/pc.bak" app/controllers/posts_controller.rb
wait_for 60 bash -c "test \"\$(curl -sS -m 30 -o /dev/null -w '%{http_code}' -H 'Accept: $HTML' http://127.0.0.1:$P/posts)\" = 200"
check "rusp server: the error page clears after the fix" "HTML GET /posts -> $(code /posts "$HTML"); boot.txt $(ls tmp/rusp_dev/boot.txt 2>/dev/null || echo gone)" test "$(code /posts "$HTML")" = 200
start; check "rusp server: Rails-style request log (Started/Processing/Rendered within layouts/application/Completed with Views, ActiveRecord, GC)" "" bash -c "grep -q '^Started GET \"/posts\" for 127.0.0.1 at' '$L/dev.log' && grep -q '^Processing by PostsController#index as HTML' '$L/dev.log' && grep -q 'Rendered posts/index.html.erb within layouts/application' '$L/dev.log' && grep -q '^Completed 200 OK in .*(Views: .* | ActiveRecord: .* | GC: ' '$L/dev.log'"
kill "$DEV"; wait "$DEV" 2>/dev/null
grep -E '^(Started|Processing|  Rendered|Completed)' "$L/dev.log" | head -8

# 7. LSP
start; ruby "$HERE/lsp_client.rb" "$WORK/demo" > "$L/lsp.log" 2>&1; e=$?; cat "$L/lsp.log"
check "rusp lsp (diagnostics, quick fix, completion/hover/definition < 0.5s)" "$(tail -1 "$L/lsp.log")" test "$e" -eq 0
check "rusp lsp: the prebuilt server (never compiled here)" "" bash -c "! grep -q 'compiling the language server' '$WORK/demo/lsp-stderr.log' 2>/dev/null"
# an app error in a command: the app's file and line, not a backtrace into build/
printf 'Post.find(-424242)\n' > "$WORK/qa_runner.rb"
start; rusp runner "$WORK/qa_runner.rb" > "$L/runner-err.log" 2>&1; e=$?; show "runner error" "$L/runner-err.log" 8
check "rusp runner with a raise (Rails-style error, no build/ backtrace)" "exit $e: $(grep -m1 -i 'error\|not found' "$L/runner-err.log")" bash -c "test $e -ne 0 && ! grep -q '/build/' '$L/runner-err.log'"

# 6. build and the production binary
cd "$WORK/demo"
python_edit app/controllers/posts_controller.rb "    render plain: qa_marker" "    raise ArgumentError, \"QA boom from a controller\"" # (the raise the live-reload step replaced)
start; rusp build > "$L/build.log" 2>&1; e=$?; tail -6 "$L/build.log"
check "rusp build" "exit $e, $(grep -o 'done in [0-9.]*m\?s' "$L/build.log" | tail -1)" test "$e" -eq 0 -a -x bin/demo
export P=$PORT
start; PORT="$P" RUSP_WORKERS=1 RUSP_ENV=production RUSP_LOG=1 SECRET_KEY_BASE="$(printf '%064d' 0)" DATABASE_PATH="$WORK/prod.sqlite3" bin/demo > "$L/prod.log" 2>&1 &
PROD=$!; PIDS="$PIDS $PROD"
wait_for 120 bash -c "test \"\$(curl -sS -o /dev/null -w '%{http_code}' http://127.0.0.1:$P/up)\" = 200"
check "binary: GET /up 200" "" test "$(code /up)" = 200
start; body / "$HTML" > "$L/p404.html"
check "binary: GET / 404 is public/404.html" "$(code / "$HTML")" bash -c "test \"$(code / "$HTML")\" = 404 && cmp -s '$L/p404.html' public/404.html"
start; check "binary: GET /posts 200" "" test "$(code /posts "$HTML")" = 200
start; body /boom "$HTML" > "$L/p500.html"
check "binary: a raise is 500 with public/500.html" "$(code /boom "$HTML")" bash -c "test \"$(code /boom "$HTML")\" = 500 && cmp -s '$L/p500.html' public/500.html"
start; check "binary: Thread/Mutex in a controller (threads=10)" "$(body /threads)" test "$(body /threads)" = "threads=10"
start; check "binary: Rusp::Live page renders" "" bash -c "curl -fsS http://127.0.0.1:$P/counter | grep -q 'id=\"count\"'"
start; check "binary: /dashboard closed in production" "$(code /dashboard "$HTML")" bash -c "c=\$(curl -sS -o /dev/null -w '%{http_code}' -H 'Accept: $HTML' http://127.0.0.1:$P/dashboard); test \"\$c\" != 200 -a \"\$c\" != 000"
sleep 1
start; check "binary: RUSP_LOG=1 request lines" "$(grep -m1 -E 'Started GET|GET /posts' "$L/prod.log")" grep -q -E 'GET "?/posts' "$L/prod.log"
grep -E 'Started|Completed|GET' "$L/prod.log" | head -6
kill "$PROD"; wait "$PROD" 2>/dev/null

# 8. rusp convert
if [ -n "$CONVERT_SRC" ]; then
  mkdir -p "$WORK/out"; echo keep > "$WORK/out/existing.txt"
  start; rusp convert "$CONVERT_SRC" "$WORK/out" > "$L/convert.log" 2>&1; e=$?; tail -15 "$L/convert.log"
  name=$(basename "$CONVERT_SRC")
  check "rusp convert $name into an existing folder (creates out/$name)" "exit $e" test "$e" -eq 0 -a -d "$WORK/out/$name" -a -f "$WORK/out/existing.txt"
  if [ -d "$WORK/out/$name" ]; then
    cd "$WORK/out/$name"
    start; rusp build > "$L/convert-build.log" 2>&1; e=$?; tail -15 "$L/convert-build.log"
    check "rusp build of the converted app" "exit $e" test "$e" -eq 0
  fi
fi

echo
echo "== QA results ($(uname -sm))"
awk -F'|' '{ printf "%-4s %7s  %s  %s\n", $3, $4, $2, $5 }' "$RES"
echo "$(grep -c '|PASS|' "$RES") passed, $(grep -c '|FAIL|' "$RES") failed"
cp "$RES" "${QA_OUT:-$WORK}/results-$(uname -s)-$(uname -m).txt" 2>/dev/null || true
if [ -n "${QA_OUT:-}" ]; then cp -r "$L" "$QA_OUT/logs-$(uname -s)-$(uname -m)" 2>/dev/null || true; fi
st=0; grep -q '|FAIL|' "$RES" && st=1
[ "${QA_KEEP:-}" = 1 ] || rm -rf "$WORK"
exit $st
