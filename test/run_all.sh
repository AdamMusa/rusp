#!/bin/sh
# Builds every example app and runs every suite: the black-box HTTP suites,
# the app tests of examples/notes (`facet test`), the Spinel-compiled
# framework unit tests, the feature suites (ops, CLI, telemetry, ...) and
# the fuzzers (black box over sockets, and in process over the parsers).
#   SPINEL=/path/to/spinel FACET_TEST_PORT=8500 test/run_all.sh
# Ports used: FACET_TEST_PORT .. FACET_TEST_PORT+49.
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SPINEL="${SPINEL:-$HOME/spinel-src-dl/spinel/spinel}"
export SPINEL
BASE="${FACET_TEST_PORT:-7400}"
cd "$ROOT"
cli/build.sh >/dev/null
mkdir -p build
# A single-file app: `facet build app.rb` generates its dispatch (and
# writes a fresh binary file: macOS can SIGKILL one overwritten in place).
bin/facet build examples/blog/app.rb -o build/blog
(cd examples/notes && ../../bin/facet build)
(cd examples/chat && ../../bin/facet build)
(cd examples/ops && ../../bin/facet build)
FACET_TEST_PORT=$BASE ruby test/integration_test.rb build/blog
FACET_TEST_PORT=$((BASE + 10)) ruby test/fullstack_test.rb examples/notes/bin/notes
FACET_TEST_PORT=$((BASE + 20)) ruby -ruri test/api_cable_test.rb examples/chat/bin/chat
echo "== facet test (examples/notes)"
(cd examples/notes && ../../bin/facet test)
for t in test/unit_*.rb test/*_feature_test.rb; do
  [ -f "$t" ] || continue
  echo "== $t"
  FACET_TEST_PORT=$((BASE + 30)) ruby "$t"
done
# each integration's own suites (lib/facet/integrations/<name>/test)
for t in lib/facet/integrations/*/test/*_feature_test.rb; do
  [ -f "$t" ] || continue
  echo "== $t"
  FACET_TEST_PORT=$((BASE + 30)) ruby "$t"
done
echo "== test/active_record_parity_test.rb"
FACET_TEST_PORT=$((BASE + 35)) ruby test/active_record_parity_test.rb
echo "== test/database_adapters_test.rb (PostgreSQL and MySQL when installed)"
FACET_TEST_PORT=$((BASE + 41)) ruby test/database_adapters_test.rb
echo "== fuzz (seed: FUZZ_SEED; size: FUZZ_HTTP, FUZZ_WS)"
FACET_TEST_PORT=$((BASE + 40)) ruby test/fuzz/fuzz.rb examples/chat/bin/chat
echo "== parser fuzz (in process; seed: FUZZ_SEED; size: FUZZ_ITERS, FUZZ_DB_ITERS)"
ruby test/fuzz/parsers.rb
echo "== image codec fuzz (ASan+UBSan; size: FUZZ_IMAGE_ITERS)"
ruby test/fuzz/image.rb
echo "all suites passed"
