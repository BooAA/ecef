#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Run a performance measurement on a quiet machine: take the machine-wide
# perf lock (no two benchmarks overlap), then wait (up to ECEF_PERF_WAIT
# seconds, default 600) until the 1-minute load average is below
# ECEF_PERF_MAX_LOAD (default: a quarter of the CPU threads), so builds and
# tests of parallel work do not skew the numbers.
ECEF_PERF_LOCK="${ECEF_PERF_LOCK:-/tmp/ecef-perf.lock}"
export ECEF_PERF_LOCK
exec flock "$ECEF_PERF_LOCK" sh -c '
  export ECEF_PERF_LOCK_HELD=1
  max=${ECEF_PERF_MAX_LOAD:-$(( $(nproc) / 4 ))}; waited=0
  while [ "$(cut -d. -f1 /proc/loadavg)" -ge "$max" ] && [ "$waited" -lt "${ECEF_PERF_WAIT:-600}" ]; do
    sleep 10; waited=$((waited + 10))
  done
  echo "perf-run: lock=$ECEF_PERF_LOCK load $(cut -d" " -f1 /proc/loadavg) after ${waited}s wait" >&2
  exec "$@"' sh "$@"
