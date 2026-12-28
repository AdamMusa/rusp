#!/bin/sh
# Compiles the vendored SQLite amalgamation (vendor/sqlite/sqlite3.c, public
# domain) once into build/sqlite/librusp_sqlite3.a (or RUSP_SQLITE_DIR: the
# rusp gem uses ~/.cache/rusp/<version>/sqlite), which `rusp build` links
# into every database app (`spinel --link`). Rebuilt only when the source
# or the flags below change. cli/build.sh and `rusp build` run it.
#
# THREADSAFE=0: each Rusp worker is one process, one thread (multi-loop
# workers serialize every call). MEMSTATUS=0: no allocation statistics (a
# lock and two counters per malloc). DQS=0: "x" is an identifier, never a
# string. FTS5 for `searchable`. WAL with synchronous=NORMAL by default.
set -e
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SRC="$ROOT/vendor/sqlite/sqlite3.c"
OUT="${RUSP_SQLITE_DIR:-$ROOT/build/sqlite}"
LIB="$OUT/librusp_sqlite3.a"
FTS="-DSQLITE_ENABLE_FTS5"
# `build.sh nofts`: the same without FTS5 (~195 KB less code), for an app
# that declares no `searchable` model and names no fts5 table (rusp build).
# Same file name, its own directory: Spinel takes a --link lib<name>.a as
# the sqlite adapter's ffi_lib "rusp_sqlite3".
if [ "$1" = "nofts" ]; then
  OUT="$OUT/nofts"
  LIB="$OUT/librusp_sqlite3.a"
  FTS="-DSQLITE_OMIT_INCRBLOB" # (FTS5 reads and writes its pages with the blob API)
  shift
fi
CC="${CC:-cc}"
FLAGS="-O2 -ffunction-sections -fdata-sections \
 -DSQLITE_THREADSAFE=0 -DSQLITE_DEFAULT_MEMSTATUS=0 $FTS \
 -DSQLITE_DEFAULT_WAL_SYNCHRONOUS=1 -DSQLITE_DQS=0 -DSQLITE_OMIT_DEPRECATED \
 -DSQLITE_LIKE_DOESNT_MATCH_BLOBS -DSQLITE_USE_ALLOCA -DSQLITE_OMIT_SHARED_CACHE \
 -DSQLITE_OMIT_LOAD_EXTENSION -DSQLITE_MAX_EXPR_DEPTH=0 -DSQLITE_OMIT_PROGRESS_CALLBACK \
 -DSQLITE_OMIT_AUTHORIZATION -DSQLITE_OMIT_COMPLETE -DSQLITE_OMIT_GET_TABLE -DSQLITE_OMIT_TRACE \
 -DSQLITE_OMIT_UTF16 -DSQLITE_OMIT_DESERIALIZE -DSQLITE_UNTESTABLE -DSQLITE_OMIT_TCL_VARIABLE \
 -DSQLITE_MAX_MMAP_SIZE=0"
STAMP="$CC $FLAGS $(cksum < "$SRC")"
# `build.sh shared`: the same SQLite as a shared library, for `rusp server`
# running the app on an interpreter (Fluxpinel dlopens it; a compiled app
# links the static archive below and needs no shared library).
if [ "$1" = "shared" ]; then
  case "$(uname -s)" in
    Darwin) SO="$OUT/librusp_sqlite3.dylib"; SOFLAGS="-dynamiclib -install_name @rpath/librusp_sqlite3.dylib" ;;
    MINGW*|MSYS*) SO="$OUT/librusp_sqlite3.dll"; SOFLAGS="-shared" ;;
    *) SO="$OUT/librusp_sqlite3.so"; SOFLAGS="-shared -fPIC" ;;
  esac
  if [ -f "$SO" ] && [ "$(cat "$OUT/stamp.shared" 2>/dev/null)" = "$STAMP" ]; then
    exit 0
  fi
  mkdir -p "$OUT"
  echo "rusp: compiling SQLite as a shared library (once, for rusp server) -> $SO" >&2
  # (linked under its own name in a directory of its own, then moved: a
  # Windows DLL keeps the name it was linked as, and a DLL linked against
  # it imports from that name)
  rm -rf "$OUT/so.$$" && mkdir -p "$OUT/so.$$"
  # shellcheck disable=SC2086
  $CC $FLAGS $SOFLAGS "$SRC" -o "$OUT/so.$$/${SO##*/}"
  mv -f "$OUT/so.$$/${SO##*/}" "$SO"
  rmdir "$OUT/so.$$"
  printf '%s' "$STAMP" > "$OUT/stamp.shared"
  exit 0
fi
if [ -f "$LIB" ] && [ "$(cat "$LIB.stamp" 2>/dev/null)" = "$STAMP" ]; then
  exit 0
fi
mkdir -p "$OUT"
echo "rusp: compiling SQLite $(sed -n 's/^#define SQLITE_VERSION  *"\(.*\)"/\1/p' "$ROOT/vendor/sqlite/sqlite3.h") (once) -> ${LIB#$ROOT/}" >&2
PART="$OUT/tmp.$$" # (not TMP: an exported TMP is where the compiler writes its own temporary files)
# shellcheck disable=SC2086
$CC $FLAGS -c "$SRC" -o "$PART.o"
rm -f "$PART.a"
ar rcs "$PART.a" "$PART.o"
rm -f "$PART.o"
mv -f "$PART.a" "$LIB"
printf '%s' "$STAMP" > "$LIB.stamp"
