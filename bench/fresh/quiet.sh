#!/bin/sh
# Runs a command with every lock of this machine's shared lanes held (the
# build lock, the Spinel analysis lock, the niced scratch-build lock), so no
# build, suite or analysis runs while it measures:
#   bench/fresh/quiet.sh ruby bench/fresh/run.rb
# BENCH_LOCK_DIR overrides the folder that holds the three lock files.
D=${BENCH_LOCK_DIR:?set BENCH_LOCK_DIR to the folder of the shared lock files}
exec lockf -k "$D/rusp-build.lock" lockf -k "$D/spinel-analysis.lock" lockf -k "$D/niced-build.lock" "$@"
