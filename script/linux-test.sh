#!/bin/sh
# Builds Facet with Spinel and runs test/run_all.sh on Linux (epoll), inside
# a Colima VM, from macOS. Nothing is built in this checkout: the source is
# synced to the VM's own disk and built there.
#
#   script/linux-test.sh
#
# Environment:
#   FACET_COLIMA_PROFILE  Colima profile to use            (default facet-linux)
#   SPINEL_SRC            host Spinel git checkout to clone (default $HOME/spinel-src-dl/spinel)
#   FACET_TEST_PORT       base port for the suites          (default 8550)
#   FACET_VM_SPINEL_DIR   Spinel build dir inside the VM    (default ~/spinel, VM home)
#   FACET_VM_DIR          Facet copy inside the VM          (default ~/facet, VM home)
#
# The Spinel revision is the SHA in SPINEL_VERSION at the repository root.
# Exits with run_all.sh's status.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PROFILE="${FACET_COLIMA_PROFILE:-facet-linux}"
SPINEL_SRC="${SPINEL_SRC:-$HOME/spinel-src-dl/spinel}"
PORT="${FACET_TEST_PORT:-8550}"
VM_SPINEL="${FACET_VM_SPINEL_DIR:-}"
VM_FACET="${FACET_VM_DIR:-}"

say() { printf '==> %s\n' "$*"; }
die() { printf 'linux-test: %s\n' "$*" >&2; exit 1; }

COLIMA="$(command -v colima || true)"
if [ -z "$COLIMA" ] && [ -x /opt/homebrew/bin/colima ]; then COLIMA=/opt/homebrew/bin/colima; fi
[ -n "$COLIMA" ] || die "colima not found (brew install colima)"
if ! "$COLIMA" status -p "$PROFILE" >/dev/null 2>&1; then
  echo "linux-test: Colima profile '$PROFILE' is not running. Start it with:" >&2
  echo "  colima start $PROFILE --runtime containerd --cpu 4 --memory 6" >&2
  exit 1
fi

[ -f "$ROOT/SPINEL_VERSION" ] || echo 76523c459a8b15a454449bb0f5e19cba3f3333af > "$ROOT/SPINEL_VERSION"
REV="$(tr -d ' \t\r\n' < "$ROOT/SPINEL_VERSION")"
[ -n "$REV" ] || die "SPINEL_VERSION is empty"
[ -d "$SPINEL_SRC/.git" ] || die "SPINEL_SRC=$SPINEL_SRC is not a git checkout"
# Colima mounts the macOS home at the same path; the VM reads both trees there.
case "$ROOT/" in "$HOME"/*) ;; *) die "$ROOT is outside $HOME, which is all Colima mounts" ;; esac
case "$SPINEL_SRC/" in "$HOME"/*) ;; *) die "$SPINEL_SRC is outside $HOME, which is all Colima mounts" ;; esac

# colima ssh reports any failure as status 1, so the VM side records the
# real run_all.sh status in a file on the shared mount.
mkdir -p "$ROOT/tmp"
STATUS_FILE="$ROOT/tmp/linux-test.status"
rm -f "$STATUS_FILE"
START=$(date +%s)

"$COLIMA" ssh -p "$PROFILE" -- bash -s -- "$ROOT" "$SPINEL_SRC" "$REV" "$PORT" "$STATUS_FILE" "$VM_SPINEL" "$VM_FACET" <<'VM' || true
set -eu
ROOT="$1"; SPINEL_SRC="$2"; REV="$3"; PORT="$4"; STATUS_FILE="$5"
SP="${6:-$HOME/spinel}"; FD="${7:-$HOME/facet}"
say() { printf '==> [vm] %s\n' "$*"; }
secs() { echo $(( $(date +%s) - $1 ))s; }

# (b) packages, installed once.
PKGS="build-essential git ruby ruby-dev libsqlite3-dev libssl-dev pkg-config zlib1g-dev libyaml-dev libffi-dev rsync curl procps"
if ! dpkg -s $PKGS >/dev/null 2>&1; then
  say "installing packages"
  sudo DEBIAN_FRONTEND=noninteractive apt-get update -qq
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq $PKGS >/dev/null
fi
ruby -e 'require "minitest"' 2>/dev/null || sudo gem install --no-document minitest

# (c) Spinel at $REV. Its build generates tables with CRuby + the prism gem,
# which Ubuntu's Ruby 3.2 does not bundle.
if [ ! -d "$SP/.git" ]; then
  say "cloning Spinel from $SPINEL_SRC"
  git -c safe.directory='*' clone -q "$SPINEL_SRC" "$SP"
fi
cd "$SP"
if [ "$(cat .facet-built-rev 2>/dev/null)" = "$REV" ] && [ -x bin/spinel ]; then
  say "Spinel $REV already built"
else
  git -c safe.directory='*' cat-file -e "$REV^{commit}" 2>/dev/null ||
    git -c safe.directory='*' fetch -q "$SPINEL_SRC" '+refs/heads/*:refs/remotes/origin/*'
  git -c safe.directory='*' checkout -q --detach "$REV"
  PRISM_VERSION="$(sed -n 's/^PRISM_VERSION *?= *//p' Makefile)"
  gem list -i prism -v "${PRISM_VERSION:-1.9.0}" >/dev/null 2>&1 ||
    sudo gem install --no-document prism -v "${PRISM_VERSION:-1.9.0}"
  if [ ! -f vendor/prism/include/prism.h ]; then
    if [ -f "$SPINEL_SRC/vendor/prism/include/prism.h" ]; then
      mkdir -p vendor && cp -a "$SPINEL_SRC/vendor/." vendor/
    else
      make deps
    fi
  fi
  say "building Spinel $REV"
  t=$(date +%s)
  make -j"$(nproc)" > build-facet.log 2>&1 || { tail -40 build-facet.log; echo 1 > "$STATUS_FILE"; exit 1; }
  echo "$REV" > .facet-built-rev
  say "Spinel built in $(secs $t)"
fi

# (d) Facet, synced without build outputs; the VM keeps its own.
say "syncing $ROOT -> $FD"
mkdir -p "$FD"
rsync -a --delete \
  --exclude=/.git --exclude=/bin/ --exclude=/build/ --exclude=/tmp/ --exclude=/bench/ \
  --exclude='/examples/*/bin/' --exclude='/examples/*/build/' --exclude='/examples/*/tmp/' \
  --exclude='*.sqlite3' --exclude='*.sqlite3-*' --exclude=/cli/config.rb \
  "$ROOT/" "$FD/"
cd "$FD"
t=$(date +%s)
SPINEL="$SP/spinel" cli/build.sh || { echo 1 > "$STATUS_FILE"; exit 1; }
say "running test/run_all.sh (FACET_TEST_PORT=$PORT)"
set +e
FACET_TEST_PORT="$PORT" SPINEL="$SP/spinel" test/run_all.sh
st=$?
set -e
say "run_all.sh exited $st after $(secs $t)"
echo "$st" > "$STATUS_FILE"
VM

STATUS="$(cat "$STATUS_FILE" 2>/dev/null || echo 1)"
rm -f "$STATUS_FILE"
say "linux-test finished in $(( $(date +%s) - START ))s with status $STATUS"
exit "$STATUS"
