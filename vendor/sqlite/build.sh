#!/bin/sh
# Compiles the vendored SQLite amalgamation (vendor/sqlite/sqlite3.c, public
# domain) once into build/sqlite/libfacet_sqlite3.a, which `facet build`
# links into every database app (`spinel --link`). Rebuilt only when the
# source or the flags below change. cli/build.sh and `facet build` run it.
#
# THREADSAFE=0: each Facet worker is one process, one thread (multi-loop
# workers serialize every call). MEMSTATUS=0: no allocation statistics (a
# lock and two counters per malloc). DQS=0: "x" is an identifier, never a
# string. FTS5 for `searchable`. WAL with synchronous=NORMAL by default.
set -e
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SRC="$ROOT/vendor/sqlite/sqlite3.c"
OUT="$ROOT/build/sqlite"
LIB="$OUT/libfacet_sqlite3.a"
CC="${CC:-cc}"
FLAGS="-O2 -ffunction-sections -fdata-sections \
 -DSQLITE_THREADSAFE=0 -DSQLITE_DEFAULT_MEMSTATUS=0 -DSQLITE_ENABLE_FTS5 \
 -DSQLITE_DEFAULT_WAL_SYNCHRONOUS=1 -DSQLITE_DQS=0 -DSQLITE_OMIT_DEPRECATED \
 -DSQLITE_LIKE_DOESNT_MATCH_BLOBS -DSQLITE_USE_ALLOCA -DSQLITE_OMIT_SHARED_CACHE \
 -DSQLITE_OMIT_LOAD_EXTENSION -DSQLITE_MAX_EXPR_DEPTH=0 -DSQLITE_OMIT_PROGRESS_CALLBACK"
STAMP="$CC $FLAGS $(cksum < "$SRC")"
if [ -f "$LIB" ] && [ "$(cat "$OUT/stamp" 2>/dev/null)" = "$STAMP" ]; then
  exit 0
fi
mkdir -p "$OUT"
echo "facet: compiling SQLite $(sed -n 's/^#define SQLITE_VERSION  *"\(.*\)"/\1/p' "$ROOT/vendor/sqlite/sqlite3.h") (once) -> build/sqlite/libfacet_sqlite3.a" >&2
TMP="$OUT/tmp.$$"
# shellcheck disable=SC2086
$CC $FLAGS -c "$SRC" -o "$TMP.o"
rm -f "$TMP.a"
ar rcs "$TMP.a" "$TMP.o"
rm -f "$TMP.o"
mv -f "$TMP.a" "$LIB"
printf '%s' "$STAMP" > "$OUT/stamp"
