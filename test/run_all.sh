#!/bin/sh
# Builds every example app and runs every black-box suite.
#   SPINEL=/path/to/spinel FACET_TEST_PORT=8100 test/run_all.sh
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SPINEL="${SPINEL:-$HOME/spinel-src-dl/spinel/spinel}"
BASE="${FACET_TEST_PORT:-7400}"
cd "$ROOT"
[ -x bin/facet ] || SPINEL="$SPINEL" cli/build.sh
mkdir -p build
"$SPINEL" examples/blog/app.rb -o build/blog
(cd examples/notes && ../../bin/facet build)
(cd examples/chat && ../../bin/facet build)
FACET_TEST_PORT=$BASE ruby test/integration_test.rb build/blog
FACET_TEST_PORT=$((BASE + 10)) ruby test/fullstack_test.rb examples/notes/bin/notes
FACET_TEST_PORT=$((BASE + 20)) ruby -ruri test/api_cable_test.rb examples/chat/bin/chat
for t in test/unit_*.rb test/*_feature_test.rb; do
  [ -f "$t" ] || continue
  echo "== $t"
  FACET_TEST_PORT=$((BASE + 30)) ruby "$t"
done
echo "all suites passed"
