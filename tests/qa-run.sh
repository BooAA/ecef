#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Run the production QA suite (tests/qa.el) part by part and keep the
# results of every run.
#
#   tests/qa-run.sh                    # parts sites multi perf heap
#   QA_PARTS="multi" tests/qa-run.sh
#   ECEF_TEST_QA_SEED=1234 tests/qa-run.sh   # replay a random multi-view session
#
# Defaults: ECEF_TEST_DISPLAY=:150 (a spare GPU X display, 1920x1080 recommended:
#   python3 tests/gpu_x.py serve :150 1920x1080 &), ECEF_TEST_WM=xfwm4.
# Results: $OUT/results/PART.{result,stderr,log} + screenshots,
# and a summary at the end.  Exit status 0 = no FAIL anywhere.
set -u
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="${ECEF_TEST_OUT_DIR:-/tmp/ecef-test-qa}"; export ECEF_TEST_OUT_DIR="$OUT"
RES=${QA_RESULTS:-$OUT/results}
export ECEF_TEST_DISPLAY="${ECEF_TEST_DISPLAY:-:150}"
export ECEF_TEST_WM="${ECEF_TEST_WM-xfwm4}"
SEED="${ECEF_TEST_QA_SEED:-$(( $(date +%s) % 1000000 ))}"
export ECEF_TEST_QA_SEED="$SEED"
declare -A TMO=([sites]=720 [multi]=600 [perf]=420 [heap]=150 [idle]=300)
status=0
mkdir -p "$RES"
for part in ${QA_PARTS:-sites multi perf heap}; do
  echo "=== qa: part=$part seed=$SEED display=$ECEF_TEST_DISPLAY ==="
  rm -f "$OUT"/qa-*.png
  ECEF_TEST_QA_PART="$part" ECEF_TEST_TIMEOUT="${ECEF_TEST_TIMEOUT:-${TMO[$part]:-600}}" \
    "$TEST_DIR/run-test.sh" qa > "$RES/$part.log" 2>&1 || status=1
  cp "$OUT/qa.result" "$RES/$part.result" 2>/dev/null || true
  cp "$OUT/qa.stderr" "$RES/$part.stderr" 2>/dev/null || true
  mkdir -p "$RES/shots-$part"; cp "$OUT"/qa-*.png "$RES/shots-$part/" 2>/dev/null || true
  printf '  %s PASS, %s FAIL, %s SITE-ISSUE\n' \
    "$(grep -c '^PASS' "$RES/$part.result" 2>/dev/null || echo 0)" \
    "$(grep -c '^FAIL' "$RES/$part.result" 2>/dev/null || echo 0)" \
    "$(grep -c 'SITE-ISSUE' "$RES/$part.result" 2>/dev/null || echo 0)"
  grep '^FAIL' "$RES/$part.result" 2>/dev/null | cut -c1-300 | sed 's/^/  /'
done
echo "results in $RES"
exit $status
