#!/bin/sh
# Builds every benchmark baseline into bench/bin (and seeds the page DB).
#
#   bench/build.sh                 # everything
#   bench/build.sh c-ws page-c     # only these
#
# Needs: a C compiler, Go, Rust (cargo), npm (fetches the pinned Bun into
# bench/bun-runtime), CRuby with the sqlite3 gem (seeds bench/page). The
# Facet servers are built separately with Spinel (see docs/benchmarks.md).
set -eu
cd "$(dirname "$0")"
BENCH=$(pwd)
mkdir -p bin
CC=${CC:-cc}
CFLAGS=${CFLAGS:--O2}
case "$(uname)" in Linux) CLIBS="-lpthread" ;; *) CLIBS="" ;; esac

all="loadgen wsload c-kqueue c-ws page-c go-nethttp go-fasthttp ws-go page-go rust-actix ws-rust page-rust bun page-db"
# The PostgreSQL/MySQL page servers are built only when asked:
#   bench/build.sh page-go-sql page-rust-sqlx
[ $# -gt 0 ] && all="$*"

gobuild() { (cd "$BENCH/$1" && go build -o "$BENCH/bin/$1" .); }
cargobuild() {
  (cd "$BENCH/$1" && cargo build --release --quiet)
  cp "$BENCH/$1/target/release/$1" "$BENCH/bin/$1"
}

for t in $all; do
  echo "== $t"
  # Never overwrite an executable in place: macOS keeps a code-signature
  # cache per file and SIGKILLs the next exec of a rewritten binary.
  rm -f "bin/$t"
  case $t in
    loadgen|wsload|go-nethttp|go-fasthttp|ws-go|page-go|page-go-sql) gobuild "$t" ;;
    c-kqueue) $CC $CFLAGS -o bin/c-kqueue c-kqueue/server.c $CLIBS ;;
    c-ws) $CC $CFLAGS -o bin/c-ws c-ws/server.c $CLIBS ;;
    page-c) $CC $CFLAGS -o bin/page-c page-c/server.c -lsqlite3 $CLIBS ;;
    rust-actix|ws-rust|page-rust|page-rust-sqlx) cargobuild "$t" ;;
    bun) (cd bun-runtime && npm install --no-audit --no-fund --silent) && bun-runtime/node_modules/.bin/bun --version ;;
    page-db) [ -f page/campfire.sqlite3 ] || ruby page/seed.rb ;;
    *) echo "unknown target: $t" >&2; exit 2 ;;
  esac
done
