#!/bin/sh
# Builds one Spinel revision into ROOT/<full commit hash>/, for
# `rusp spinel:install` (and the gem's exe/rusp, which runs it before any
# Spinel exists):
#
#   sh cli/spinel_install.sh REVISION ROOT [REPOSITORY [fluxpinel]]
#
# git clone, checkout REVISION, make deps && make, in a scratch directory
# that is moved into place whole: a failed build leaves nothing behind, and
# several revisions sit side by side. A REPOSITORY that is a local checkout
# with its dependencies fetched already (vendor/prism, vendor/rbs at the
# versions this revision's Makefile names) lends them, so no network is
# needed. With `fluxpinel` it also builds Spinel's interpreter (make
# fluxpinel, for `rusp server`'s instant reloads), into an installed
# revision that lacks it too. Prints the installed spinel's path on stdout.
set -e
REV="$1"
ROOT="$2"
REPO="${3:-https://github.com/matz/spinel}"
FLUX="$4"
if [ -z "$REV" ] || [ -z "$ROOT" ]; then
  echo "usage: sh cli/spinel_install.sh REVISION ROOT [REPOSITORY [fluxpinel]]" >&2
  exit 2
fi
for d in "$ROOT/$REV"*; do
  if [ -x "$d/spinel" ]; then
    if [ "$FLUX" = "fluxpinel" ] && [ ! -x "$d/bin/fluxpinel" ]; then
      echo "rusp: building Fluxpinel in $d (make fluxpinel; a few minutes, once)" >&2
      (cd "$d" && make fluxpinel >&2)
    fi
    echo "$d/spinel"
    exit 0
  fi
done
command -v git >/dev/null || { echo "rusp: spinel:install needs git" >&2; exit 1; }
command -v make >/dev/null || { echo "rusp: spinel:install needs make" >&2; exit 1; }
mkdir -p "$ROOT"
TMP="$ROOT/.build-$$"
trap 'rm -rf "$TMP"' EXIT INT TERM
echo "rusp: fetching Spinel $REV from $REPO" >&2
git clone --quiet "$REPO" "$TMP"
cd "$TMP"
git -c advice.detachedHead=false checkout --quiet "$REV"
FULL="$(git rev-parse HEAD)"
if [ -f "$REPO/Makefile" ]; then
  for dep in prism rbs; do
    var="$(echo "$dep" | tr 'a-z' 'A-Z')_VERSION"
    want="$(sed -n "s/^$var ?= *//p" Makefile | head -1)"
    have="$(sed -n "s/^$var ?= *//p" "$REPO/Makefile" | head -1)"
    if [ -n "$want" ] && [ "$want" = "$have" ] && [ -d "$REPO/vendor/$dep/include" ]; then
      mkdir -p vendor
      cp -R "$REPO/vendor/$dep" vendor/
      echo "rusp: $dep $want from $REPO/vendor/$dep" >&2
    fi
  done
fi
echo "rusp: building Spinel $(echo "$FULL" | cut -c1-12) (make deps && make; several minutes, once)" >&2
make deps >&2
make >&2
[ -x "$TMP/spinel" ] || { echo "rusp: the build finished without $TMP/spinel" >&2; exit 1; }
cd "$ROOT"
if [ -x "$ROOT/$FULL/spinel" ]; then
  echo "$ROOT/$FULL/spinel" # another install finished first
  exit 0
fi
rm -rf "$ROOT/$FULL"
mv "$TMP" "$ROOT/$FULL"
if [ "$FLUX" = "fluxpinel" ]; then
  # in place: the interpreter is built where it will run
  echo "rusp: building Fluxpinel (make fluxpinel)" >&2
  (cd "$ROOT/$FULL" && make fluxpinel >&2)
fi
echo "$ROOT/$FULL/spinel"
