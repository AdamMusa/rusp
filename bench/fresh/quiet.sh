#!/bin/sh
# Runs a command with the machine's shared build lanes all held, so no
# build, suite or analysis runs while it measures:
#   MEASURE_SH=/path/to/measure.sh bench/fresh/quiet.sh ruby bench/fresh/run.rb
# MEASURE_SH is the machine's wrapper that takes every lane (build slots,
# build lock, analysis lock, niced lane) and then runs its arguments.
: "${MEASURE_SH:?set MEASURE_SH to the wrapper that holds every build lane}"
exec "$MEASURE_SH" "$@"
