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
# `build.sh stub [shared]`: vendor/sqlite/stub.c instead, for a database
# app whose config/database.yml names no SQLite database (PostgreSQL or
# MySQL only): the SQLite binding's calls resolve, and fail, with no
# SQLite compiled or downloaded. Into $OUT/stub, under the same file names.
if [ "$1" = "stub" ]; then
  OUT="$OUT/stub"
  CC="${CC:-cc}"
  STUB="$ROOT/vendor/sqlite/stub.c"
  STAMP="$CC $(cksum < "$STUB")"
  mkdir -p "$OUT"
  if [ "$2" = "shared" ]; then
    case "$(uname -s)" in
      Darwin) SO="$OUT/librusp_sqlite3.dylib"; SOFLAGS="-dynamiclib -install_name @rpath/librusp_sqlite3.dylib" ;;
      MINGW*|MSYS*) SO="$OUT/librusp_sqlite3.dll"; SOFLAGS="-shared" ;;
      *) SO="$OUT/librusp_sqlite3.so"; SOFLAGS="-shared -fPIC" ;;
    esac
    [ -f "$SO" ] && [ "$(cat "$OUT/stamp.shared" 2>/dev/null)" = "$STAMP" ] && exit 0
    # (under its own name, then moved: below)
    rm -rf "$OUT/so.$$" && mkdir -p "$OUT/so.$$"
    # shellcheck disable=SC2086
    $CC -O2 $SOFLAGS "$STUB" -o "$OUT/so.$$/${SO##*/}"
    mv -f "$OUT/so.$$/${SO##*/}" "$SO"
    rmdir "$OUT/so.$$"
    printf '%s' "$STAMP" > "$OUT/stamp.shared"
    exit 0
  fi
  LIB="$OUT/librusp_sqlite3.a"
  [ -f "$LIB" ] && [ "$(cat "$LIB.stamp" 2>/dev/null)" = "$STAMP" ] && exit 0
  $CC -O2 -ffunction-sections -fdata-sections -c "$STUB" -o "$OUT/stub.$$.o"
  rm -f "$OUT/tmp.$$.a"
  ar rcs "$OUT/tmp.$$.a" "$OUT/stub.$$.o"
  rm -f "$OUT/stub.$$.o"
  mv -f "$OUT/tmp.$$.a" "$LIB"
  printf '%s' "$STAMP" > "$LIB.stamp"
  exit 0
fi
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
# The rusp gem leaves the amalgamation out: the prebuilt SQLite release
# asset is installed into $OUT instead (its libraries are taken as they
# are), or, where none fits, the source is downloaded beside this script
# first (cli/toolchain.rb).
if [ ! -f "$SRC" ]; then
  case "$1" in
    shared) for so in "$OUT/librusp_sqlite3.dylib" "$OUT/librusp_sqlite3.so" "$OUT/librusp_sqlite3.dll"; do [ -f "$so" ] && exit 0; done ;;
    *) [ -f "$LIB" ] && exit 0 ;;
  esac
  echo "rusp: $SRC is missing (the rusp gem downloads SQLite when an app needs it)" >&2
  exit 1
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
