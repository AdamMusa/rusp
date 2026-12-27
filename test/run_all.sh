#!/bin/sh
# Builds every example app and runs every suite: the black-box HTTP suites,
# the app tests of examples/notes (`rusp test`), the Spinel-compiled
# framework unit tests, the feature suites (ops, CLI, telemetry, ...) and
# the fuzzers (black box over sockets, and in process over the parsers).
#   SPINEL=/path/to/spinel RUSP_TEST_PORT=8500 test/run_all.sh
# Ports used: RUSP_TEST_PORT .. RUSP_TEST_PORT+49.
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SPINEL="${SPINEL:-$HOME/spinel-src-dl/spinel/spinel}"
export SPINEL
# A release binary refuses to serve without SECRET_KEY_BASE; suites that do
# not test that run their apps with a random secret per boot.
export SECRET_KEY_BASE_DUMMY=1
BASE="${RUSP_TEST_PORT:-7400}"
cd "$ROOT"
cli/build.sh >/dev/null
mkdir -p build
# A single-file app: `rusp build app.rb` generates its dispatch (and
# writes a fresh binary file: macOS can SIGKILL one overwritten in place).
bin/rusp build examples/blog/app.rb -o build/blog
(cd examples/notes && ../../bin/rusp build)
(cd examples/chat && ../../bin/rusp build)
(cd examples/ops && ../../bin/rusp build)
RUSP_TEST_PORT=$BASE ruby test/integration_test.rb build/blog
RUSP_TEST_PORT=$((BASE + 10)) ruby test/fullstack_test.rb examples/notes/bin/notes
RUSP_TEST_PORT=$((BASE + 20)) ruby -ruri test/api_cable_test.rb examples/chat/bin/chat
echo "== rusp test (examples/notes)"
(cd examples/notes && ../../bin/rusp test)
for t in test/unit_*.rb test/*_feature_test.rb; do
  [ -f "$t" ] || continue
  echo "== $t"
  RUSP_TEST_PORT=$((BASE + 30)) ruby "$t"
done
# each integration's, first-party gem's and provided package's own suites (lib/rusp/integrations/<name>/test, gems/<name>/test)
for t in lib/rusp/integrations/*/test/*_feature_test.rb gems/*/test/*_feature_test.rb; do
  [ -f "$t" ] || continue
  echo "== $t"
  RUSP_TEST_PORT=$((BASE + 30)) ruby "$t"
done
echo "== test/active_record_parity_test.rb"
RUSP_TEST_PORT=$((BASE + 35)) ruby test/active_record_parity_test.rb
echo "== test/database_adapters_test.rb (PostgreSQL and MySQL when installed)"
RUSP_TEST_PORT=$((BASE + 41)) ruby test/database_adapters_test.rb
echo "== fuzz (seed: FUZZ_SEED; size: FUZZ_HTTP, FUZZ_WS)"
RUSP_TEST_PORT=$((BASE + 40)) ruby test/fuzz/fuzz.rb examples/chat/bin/chat
echo "== parser fuzz (in process; seed: FUZZ_SEED; size: FUZZ_ITERS, FUZZ_DB_ITERS)"
ruby test/fuzz/parsers.rb
echo "== image codec fuzz (ASan+UBSan; size: FUZZ_IMAGE_ITERS)"
ruby test/fuzz/image.rb
echo "== native fragment fuzz (ASan+UBSan: head, cable, pg, mysql, escape; size: FUZZ_NATIVE_ITERS)"
ruby test/fuzz/native.rb
echo "all suites passed"
