#!/bin/sh
# Builds one Spinel revision into ROOT/<full commit hash>/, for
# `rusp spinel:install` (and the gem's exe/rusp, which runs it before any
# Spinel exists):
#
#   sh cli/spinel_install.sh REVISION ROOT [REPOSITORY [fluxpinel [PINNED_REPOSITORY]]]
#
# git clone, checkout REVISION, make deps && make, in a scratch directory
# that is moved into place whole: a failed build leaves nothing behind, and
# several revisions sit side by side. A REPOSITORY that is a local checkout
# with its dependencies fetched already (vendor/prism, vendor/rbs at the
# versions this revision's Makefile names) lends them, so no network is
# needed. With `fluxpinel` it also builds Spinel's interpreter (make
# fluxpinel, for `rusp server`'s instant reloads), into an installed
# revision that lacks it too. The install records where its Spinel is
# from in .rusp-repository: PINNED_REPOSITORY (the pin's repository, when
# REPOSITORY is a mirror or a local copy of it), else REPOSITORY.
# Prints the installed spinel's path on stdout. With RUSP_STAGES=1 (the
# gem's launcher) it also marks each stage on stderr ("::rusp-stage clone",
# deps, spinel, fluxpinel) and lets git report its clone progress.
set -e
stage() { if [ -n "$RUSP_STAGES" ]; then echo "::rusp-stage $1" >&2; fi; }
unset SPINEL # Spinel's own Makefiles read SPINEL as their checkout
# Spinel's build scripts read UTF-8 files: Ruby must not default to US-ASCII
# when the locale is unset (a bare shell, CI)
RUBYOPT="-Eutf-8 ${RUBYOPT:-}"
export RUBYOPT
REV="$1"
ROOT="$2"
REPO="${3:-https://github.com/AdamMusa/spinel}"
FLUX="$4"
IDENTITY="${5:-$REPO}"
if [ -z "$REV" ] || [ -z "$ROOT" ]; then
  echo "usage: sh cli/spinel_install.sh REVISION ROOT [REPOSITORY [fluxpinel]]" >&2
  exit 2
fi
# make fluxpinel in DIR; a local REPOSITORY lends the Ruby libraries of
# its --irb (fluxpinel/deps/libs), which make would fetch otherwise.
fluxpinel() {
  if [ -d "$REPO/fluxpinel/deps/libs" ] && [ ! -d "$1/fluxpinel/deps/libs" ]; then
    mkdir -p "$1/fluxpinel/deps"
    cp -R "$REPO/fluxpinel/deps/libs" "$1/fluxpinel/deps/"
    echo "rusp: Fluxpinel's libraries from $REPO/fluxpinel/deps/libs" >&2
  fi
  stage fluxpinel
  echo "rusp: building Fluxpinel in $1 (make fluxpinel; a few minutes, once)" >&2
  (cd "$1" && make fluxpinel >&2)
}
for d in "$ROOT/$REV"*; do
  if [ -x "$d/spinel" ]; then
    if [ "$FLUX" = "fluxpinel" ] && [ ! -x "$d/bin/fluxpinel" ]; then
      fluxpinel "$d"
    fi
    echo "$d/spinel"
    exit 0
  fi
done
command -v git >/dev/null || { echo "rusp: spinel:install needs git" >&2; exit 1; }
command -v make >/dev/null || { echo "rusp: spinel:install needs make" >&2; exit 1; }
# Spinel's build generates tables with Ruby's prism library, a default gem
# from Ruby 3.3 on; an older Ruby gets the gem (whose extension compiles
# against Ruby's headers).
if ! ruby -e 'require "prism"' 2>/dev/null; then
  echo "rusp: Spinel's build needs Ruby's prism library; installing the prism gem" >&2
  if [ -n "${GEM_HOME:-}" ]; then
    gem install --no-document prism >&2 || true
  else
    gem install --no-document --user-install prism >&2 || true
  fi
  if ! ruby -e 'require "prism"' 2>/dev/null; then
    echo "rusp: could not install the prism gem. Install Ruby's headers (ruby-dev on Debian and Ubuntu)" \
         "and run this again, or use Ruby 3.3 or newer, which has prism built in." >&2
    exit 1
  fi
fi
mkdir -p "$ROOT"
STAGE="$ROOT/.build-$$" # (not TMP: an exported TMP is where the compiler writes its own temporary files)
trap 'rm -rf "$STAGE"' EXIT INT TERM
stage clone
echo "rusp: fetching Spinel $REV from $REPO" >&2
# git's progress when someone watches (the launcher's stages, a terminal):
# the repository's whole history is large, so a quiet clone looked hung
PROGRESS=--quiet
if [ -n "$RUSP_STAGES" ] || [ -t 2 ]; then PROGRESS=--progress; fi
# a full commit hash: that commit alone (no history; it is all the build
# needs); else, or where the server refuses it, the whole repository
mkdir -p "$STAGE"
if [ "${#REV}" -eq 40 ] && git -C "$STAGE" init --quiet && git -C "$STAGE" remote add origin "$REPO" &&
   git -C "$STAGE" fetch $PROGRESS --depth 1 origin "$REV" >&2; then
  git -C "$STAGE" -c advice.detachedHead=false checkout --quiet FETCH_HEAD
else
  rm -rf "$STAGE"
  git clone $PROGRESS "$REPO" "$STAGE"
  git -C "$STAGE" -c advice.detachedHead=false checkout --quiet "$REV"
fi
cd "$STAGE"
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
stage deps
make deps >&2
stage spinel
make >&2
[ -x "$STAGE/spinel" ] || { echo "rusp: the build finished without $STAGE/spinel" >&2; exit 1; }
cd "$ROOT"
if [ -x "$ROOT/$FULL/spinel" ]; then
  echo "$ROOT/$FULL/spinel" # another install finished first
  exit 0
fi
printf '%s\n' "$IDENTITY" > "$STAGE/.rusp-repository"
rm -rf "$ROOT/$FULL"
mv "$STAGE" "$ROOT/$FULL"
if [ "$FLUX" = "fluxpinel" ]; then
  fluxpinel "$ROOT/$FULL" # in place: the interpreter is built where it runs
fi
echo "$ROOT/$FULL/spinel"
