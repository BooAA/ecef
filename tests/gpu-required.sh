#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# tests/gpu-required.sh --- ecef is GPU-only: check refusal and GPU-failure handling.
#
# Runs tests/gpu-required.el once per mode on a GPU X display:
#   software  LIBGL_ALWAYS_SOFTWARE=1 (Mesa llvmpipe): opening a page is a clear
#             user-error, the host is not restarted
#   runtime   GPU_FAILED across restarts -> past restart limit, views close
#             and subsequent ecef-new calls signal GPU unavailability
#   none      real GPU path: hardware GL, 0 failures, 0 restarts
set -u

DIR="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${ECEF_TEST_OUT_DIR:-/tmp/ecef-gpu-required-$$}"
mkdir -p "$OUT"
RES_ALL="$OUT/gpu-required.result"
: > "$RES_ALL"
FAIL=0

for mode in software runtime none; do
  SUB="$OUT/$mode"
  mkdir -p "$SUB"
  echo "=== gpu-required mode=$mode on ${ECEF_TEST_DISPLAY:-:150} ==="
  if [ "$mode" = "software" ]; then
    env ECEF_TEST_OUT_DIR="$SUB" ECEF_TEST_GPU_MODE="$mode" LIBGL_ALWAYS_SOFTWARE=1 \
      "$DIR/tests/run-test.sh" gpu-required || FAIL=1
  else
    env ECEF_TEST_OUT_DIR="$SUB" ECEF_TEST_GPU_MODE="$mode" \
      "$DIR/tests/run-test.sh" gpu-required || FAIL=1
  fi
  [ -f "$SUB/gpu-required.result" ] && cat "$SUB/gpu-required.result" >> "$RES_ALL"
done

echo "=== SUMMARY ==="
cat "$RES_ALL"
exit "$FAIL"
