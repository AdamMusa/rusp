#!/bin/sh
# Builds this machine's release assets into OUT (default pkg/): Spinel and
# Fluxpinel at the pin, the rusp command and SQLite, with
# toolchain-<platform>.json; then checks that every binary in them loads
# on a stock system (script/release_audit.rb). Release CI runs it on macOS
# directly and on Linux inside the manylinux_2_28 container
# (script/release_linux.sh), so the Linux binaries need glibc 2.28 and
# nothing newer.
#
#   sh script/release_build.sh [OUT]
#
# Fluxpinel links libffi, OpenSSL and libcrypt as static archives
# (script/release_static_deps.sh builds them; Spinel's LINK_STATIC). macOS
# binaries are built for macOS 12 (MACOSX_DEPLOYMENT_TARGET). The work
# directory is RUSP_RELEASE_WORK (default tmp/release).
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$ROOT/pkg}"
WORK="${RUSP_RELEASE_WORK:-$ROOT/tmp/release}"
STATIC="$WORK/static"
PLATFORM="$(ruby -r"$ROOT/installer/rusp_installer" -e 'print RuspInstaller.platform')"
[ -n "$PLATFORM" ] || { echo "release_build: no release platform for this machine" >&2; exit 1; }
mkdir -p "$WORK" "$OUT"
MAKEVARS=""
if [ "$(uname -s)" = Darwin ]; then
  export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-12.0}"
  # Spinel records where a program's -lssl finds OpenSSL on a Mac, for apps
  # that use the openssl package: Homebrew's keg, as the user's machine has it
  BREW="$(brew --prefix 2>/dev/null || true)"
  [ -n "$BREW" ] && MAKEVARS="SPINEL_OPENSSL_LIBDIR=$BREW/opt/openssl@3/lib"
  # and Fluxpinel compiles with the static libraries' headers, not Homebrew's
  MAKEVARS="$MAKEVARS BREW_PREFIXES="
fi

sh "$ROOT/script/release_static_deps.sh" "$STATIC"

REV="$(sed -n 1p "$ROOT/SPINEL_VERSION")"
REPO="$(sed -n 2p "$ROOT/SPINEL_VERSION")"
SP="$WORK/spinel"
# the pinned commit alone (its history is not needed to build it)
[ -d "$SP/.git" ] || { git init -q "$SP" && git -C "$SP" remote add origin "$REPO"; }
git -C "$SP" fetch -q --depth 1 origin "$REV"
git -C "$SP" -c advice.detachedHead=false checkout -q "$REV"
JOBS="$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu)"
# the static libraries' headers and archives come first, for the probes of
# Spinel's Makefile and the packages' objects
export CPATH="$STATIC/include${CPATH:+:$CPATH}"
export LIBRARY_PATH="$STATIC/lib${LIBRARY_PATH:+:$LIBRARY_PATH}"
export PKG_CONFIG_PATH="$STATIC/lib/pkgconfig"
unset SPINEL
# shellcheck disable=SC2086
(cd "$SP" && make deps $MAKEVARS && make -j"$JOBS" $MAKEVARS)
# both packages are built only where their library is found: say why not
for pkg in openssl ffi; do
  [ -f "$SP/packages/$pkg/sp_$pkg.o" ] && continue
  echo "release_build: Spinel built without its $pkg package; the probe says:" >&2
  printf '#include <openssl/ssl.h>\n#include <ffi.h>\nint main(void){return 0;}\n' > "$WORK/probe.c"
  cc "$WORK/probe.c" -lssl -lcrypto -lffi -ldl -lpthread -o "$WORK/probe" >&2 || true
  (cd "$SP" && cc -fsyntax-only -Ilib -Ipackages/$pkg "packages/$pkg/sp_$pkg.c") >&2 || true
  pkg-config --cflags --libs libffi >&2 || true
  exit 1
done
# shellcheck disable=SC2086
if ! (cd "$SP" && make fluxpinel LINK_STATIC="$STATIC/lib" $MAKEVARS && ./spinel -v); then
  for f in "$SP/fluxpinel/build/link.log" "$SP/fluxpinel/build/compile.log"; do
    [ -f "$f" ] && { echo "== $f"; tail -60 "$f"; }
  done
  exit 1
fi

ruby "$ROOT/script/release_toolchain.rb" --spinel "$SP" --no-framework \
  --out "$OUT" --toolchain "$OUT/toolchain-$PLATFORM.json"
if [ "$(uname -s)" = Linux ]; then
  ruby "$ROOT/script/release_audit.rb" --max-glibc 2.28 "$OUT"/*-"$PLATFORM".tar.gz
else
  ruby "$ROOT/script/release_audit.rb" --min-macos "$MACOSX_DEPLOYMENT_TARGET" "$OUT"/*-"$PLATFORM".tar.gz
fi
ls -la "$OUT"
