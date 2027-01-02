#!/bin/sh
# Builds every benchmark baseline into bench/bin (and seeds the page DB).
#
#   bench/build.sh                 # everything
#   bench/build.sh c-ws page-c     # only these
#
#   bench/build.sh phoenix         # the four Phoenix releases (MIX_ENV=prod)
#   bench/build.sh crud-rusp      # the Rusp CRUD app -> build/crud (needs bin/rusp)
#
# Needs: a C compiler, Go, Rust (cargo), npm (fetches the pinned Bun into
# bench/bun-runtime), Elixir/Erlang with mix (fetches the pinned hex
# packages of the Phoenix baselines), CRuby with the sqlite3 gem (seeds
# bench/page and bench/crud). The Rusp servers are built separately with
# Spinel (see docs/benchmarks.md); `crud-rusp` is a shortcut for one.
set -eu
cd "$(dirname "$0")"
BENCH=$(pwd)
mkdir -p bin
# The competitor servers are not in the repository: they live in the main
# checkout's bench/ only (.gitignore, bench/rivals.rb). RIV is where their
# sources are; their binaries still go to this checkout's bench/bin.
if [ -n "${RUSP_BENCH_RIVALS:-}" ]; then RIV="$RUSP_BENCH_RIVALS/bench"
elif [ -d "$BENCH/page-rust" ]; then RIV="$BENCH"
else RIV="$(dirname "$(git -C "$BENCH" rev-parse --path-format=absolute --git-common-dir)")/bench"; fi
CC=${CC:-cc}
CFLAGS=${CFLAGS:--O2}
case "$(uname)" in Linux) CLIBS="-lpthread" ;; *) CLIBS="" ;; esac

all="loadgen wsload crudload pidstat liveload c-kqueue c-ws page-c crud-c go-nethttp go-fasthttp ws-go page-go crud-go rust-actix ws-rust page-rust crud-rust bun ws-node phoenix page-db crud-db"
# The PostgreSQL/MySQL page servers are built only when asked:
#   bench/build.sh page-go-sql page-rust-sqlx
[ $# -gt 0 ] && all="$*"

# The Go load generators (loadgen, wsload, crudload) are kept with the competitors (RIV).
src() { case $1 in scaleload) echo "$BENCH/$1" ;; *) echo "$RIV/$1" ;; esac; }
gobuild() { (cd "$(src "$1")" && go build -o "$BENCH/bin/$1" .); }
cargobuild() {
  (cd "$RIV/$1" && cargo build --release --quiet)
  cp "$RIV/$1/target/release/$1" "$BENCH/bin/$1"
}
# A Phoenix release: _build/prod/rel/<app>/bin/<app> (the harnesses run it
# from there). Hex packages are pinned by each project's mix.lock.
mixrelease() {
  (cd "$RIV/$1" && MIX_ENV=prod mix deps.get --only prod && MIX_ENV=prod mix release --overwrite --quiet)
}

for t in $all; do
  echo "== $t"
  # Never overwrite an executable in place: macOS keeps a code-signature
  # cache per file and SIGKILLs the next exec of a rewritten binary.
  rm -f "bin/$t"
  case $t in
    loadgen|wsload|crudload|go-nethttp|go-fasthttp|ws-go|page-go|crud-go|page-go-sql) gobuild "$t" ;;
    c-kqueue) $CC $CFLAGS -o bin/c-kqueue "$RIV/c-kqueue/server.c" $CLIBS ;;
    c-ws) $CC $CFLAGS -o bin/c-ws "$RIV/c-ws/server.c" $CLIBS ;;
    pidstat) $CC $CFLAGS -o bin/pidstat pidstat/pidstat.c ;;
    liveload) $CC $CFLAGS -o bin/liveload liveload/liveload.c -lpthread ;;
    page-c) $CC $CFLAGS -o bin/page-c "$RIV/page-c/server.c" -lsqlite3 $CLIBS ;;
    crud-c) $CC $CFLAGS -o bin/crud-c "$RIV/crud-c/server.c" -lsqlite3 $CLIBS ;;
    rust-actix|ws-rust|page-rust|crud-rust|page-rust-sqlx) cargobuild "$t" ;;
    phoenix) for p in phoenix-hello page-phoenix ws-phoenix crud-phoenix; do echo "   $p"; mixrelease "$p"; done ;;
    phoenix-hello|page-phoenix|ws-phoenix|crud-phoenix) mixrelease "$t" ;;
    bun) (cd "$RIV/bun-runtime" && npm install --no-audit --no-fund --silent) && "$RIV/bun-runtime/node_modules/.bin/bun" --version ;;
    ws-node) (cd "$RIV/ws-node" && npm ci --no-audit --no-fund --silent) ;;
    page-db) [ -f page/campfire.sqlite3 ] || ruby page/seed.rb ;;
    crud-db) [ -f crud/seed.sqlite3 ] || ruby crud/seed.rb ;;
    crud-rusp)
      [ -x ../bin/rusp ] || { echo "bin/rusp missing: run cli/build.sh first" >&2; exit 1; }
      (cd crud-rusp && ../../bin/rusp build)
      mkdir -p ../build && rm -f ../build/crud && cp crud-rusp/bin/crud-rusp ../build/crud ;;
    *) echo "unknown target: $t" >&2; exit 2 ;;
  esac
done
