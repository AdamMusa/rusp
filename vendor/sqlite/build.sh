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
FTS="-DSQLITE_ENABLE_FTS5"
# `build.sh nofts`: the same without FTS5 (~195 KB less code), for an app
# that declares no `searchable` model and names no fts5 table (facet build).
# Same file name, its own directory: Spinel takes a --link lib<name>.a as
# the sqlite adapter's ffi_lib "facet_sqlite3".
if [ "$1" = "nofts" ]; then
  OUT="$OUT/nofts"
  LIB="$OUT/libfacet_sqlite3.a"
  FTS=""
  shift
fi
CC="${CC:-cc}"
FLAGS="-O2 -ffunction-sections -fdata-sections \
 -DSQLITE_THREADSAFE=0 -DSQLITE_DEFAULT_MEMSTATUS=0 $FTS \
 -DSQLITE_DEFAULT_WAL_SYNCHRONOUS=1 -DSQLITE_DQS=0 -DSQLITE_OMIT_DEPRECATED \
 -DSQLITE_LIKE_DOESNT_MATCH_BLOBS -DSQLITE_USE_ALLOCA -DSQLITE_OMIT_SHARED_CACHE \
 -DSQLITE_OMIT_LOAD_EXTENSION -DSQLITE_MAX_EXPR_DEPTH=0 -DSQLITE_OMIT_PROGRESS_CALLBACK"
STAMP="$CC $FLAGS $(cksum < "$SRC")"
# `build.sh shared`: the same SQLite as a shared library, for `facet server`
# running the app on an interpreter (Fluxpinel dlopens it; a compiled app
# links the static archive below and needs no shared library).
if [ "$1" = "shared" ]; then
  case "$(uname -s)" in
    Darwin) SO="$OUT/libfacet_sqlite3.dylib"; SOFLAGS="-dynamiclib -install_name @rpath/libfacet_sqlite3.dylib" ;;
    *) SO="$OUT/libfacet_sqlite3.so"; SOFLAGS="-shared -fPIC" ;;
  esac
  if [ -f "$SO" ] && [ "$(cat "$OUT/stamp.shared" 2>/dev/null)" = "$STAMP" ]; then
    exit 0
  fi
  mkdir -p "$OUT"
  echo "facet: compiling SQLite as a shared library (once, for facet server) -> ${SO#$ROOT/}" >&2
  # shellcheck disable=SC2086
  $CC $FLAGS $SOFLAGS "$SRC" -o "$SO.tmp.$$"
  mv -f "$SO.tmp.$$" "$SO"
  printf '%s' "$STAMP" > "$OUT/stamp.shared"
  exit 0
fi
if [ -f "$LIB" ] && [ "$(cat "$LIB.stamp" 2>/dev/null)" = "$STAMP" ]; then
  exit 0
fi
mkdir -p "$OUT"
echo "facet: compiling SQLite $(sed -n 's/^#define SQLITE_VERSION  *"\(.*\)"/\1/p' "$ROOT/vendor/sqlite/sqlite3.h") (once) -> ${LIB#$ROOT/}" >&2
TMP="$OUT/tmp.$$"
# shellcheck disable=SC2086
$CC $FLAGS -c "$SRC" -o "$TMP.o"
rm -f "$TMP.a"
ar rcs "$TMP.a" "$TMP.o"
rm -f "$TMP.o"
mv -f "$TMP.a" "$LIB"
printf '%s' "$STAMP" > "$LIB.stamp"
