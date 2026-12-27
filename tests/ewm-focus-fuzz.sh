#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Randomized EWM Wayland focus / buffer-switch / insert / C-x b / Escape /
# transient-map fuzzer for ecef (PGTK and pwayl).
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJ="$(dirname "$TEST_DIR")"
OUT="${ECEF_TEST_OUT_DIR:-/tmp/ecef-ewm-ff-$$}"
RESULT="$OUT/ewm-focus-fuzz.result"
LOG="$OUT/ewm-focus-fuzz.log"
EWM_CACHE="${ECEF_EWM_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/ecef-test-elpa/ewm}"
EWM_SRC="$EWM_CACHE/src"
SO="$EWM_SRC/compositor/target/debug/libewm_core.so"

mkdir -p "$OUT"
: > "$RESULT"
: > "$LOG"

skip() {
  local reason="$1"
  echo "SKIP ewm-focus-fuzz $reason" | tee -a "$RESULT"
  if [ "${ECEF_EWM_REQUIRE:-0}" = "1" ]; then
    echo "FAIL ewm-focus-fuzz-required $reason" >> "$RESULT"
    exit 1
  fi
  exit 0
}

find_ewm_emacs() {
  local cand ws
  for cand in \
    "${ECEF_EWM_EMACS:-}" \
    "${ECEF_TEST_EMACS_PGTK:-}" \
    "${ECEF_EWM_EMACS_DIR:-$HOME/.cache/ecef-test-emacs}/pgtk/bin/emacs" \
    "${ECEF_TEST_EMACS_PWAYL:-}" \
    "${ECEF_EWM_EMACS_DIR:-$HOME/.cache/ecef-test-emacs}/pwayl/bin/emacs"; do
    [ -n "$cand" ] || continue
    [ -x "$cand" ] || continue
    ws="$("$cand" -Q --batch --eval '(let ((f system-configuration-features)) (when (string-match-p "MODULES" f) (princ (cond ((string-match-p "PWAYL" f) "pwayl") ((string-match-p "PGTK" f) "pgtk") (t "")))))' 2>/dev/null || true)"
    if [ -n "$ws" ]; then
      echo "$ws $cand"
      return 0
    fi
  done
  return 1
}

EWM_FOUND="$(find_ewm_emacs || true)"
[ -n "$EWM_FOUND" ] || skip "no self-built PGTK or pwayl Emacs with dynamic modules found"
EWM_WS="${EWM_FOUND%% *}"
EWM_EMACS="${EWM_FOUND#* }"
EWM_EMACSCLIENT="$(dirname "$EWM_EMACS")/emacsclient"
[ -x "$EWM_EMACSCLIENT" ] || EWM_EMACSCLIENT="emacsclient"
echo "[ewm-focus-fuzz] Emacs: $EWM_EMACS ($EWM_WS)" >&2

[ -f "$SO" ] || skip "real EWM libewm_core.so not found at $SO"
[ -d "$EWM_SRC/lisp" ] || skip "real EWM lisp dir not found at $EWM_SRC/lisp"
if [ ! -f "$PROJ/build/module/ecef-module.so" ] && [ ! -f "$PROJ/module/build/ecef-module.so" ]; then
  skip "ecef-module.so not built"
fi
if [ ! -f "$PROJ/build/host/ecef-host" ] && [ ! -f "$PROJ/host/build/ecef-host" ]; then
  skip "ecef-host not built"
fi

RUN_DIR="$OUT/run"
mkdir -p "$RUN_DIR" "$OUT/home" "$OUT/xdg/data" "$OUT/xdg/cache" "$OUT/xdg/config" "$OUT/xdg/state" "$OUT/www"
chmod 700 "$RUN_DIR"
SOCK="ecef-ewm-ff-$$"
TAG="ecef-ewm-ff-$$-$(date +%s)"

for tag_bg in "a:#eef" "b:#efe"; do
  t="${tag_bg%%:*}"
  bg="${tag_bg#*:}"
  cat > "$OUT/www/page-$t.html" <<HTML
<!doctype html>
<html>
<head><meta charset="utf-8"><title>EWM-FF-$t</title></head>
<body style="margin:0;padding:16px;background:$bg;height:2400px;font-family:sans-serif;">
  <input id="q" autofocus style="position:fixed;left:16px;top:16px;width:240px;height:32px;font-size:18px">
  <p style="margin-top:64px"><a id="lnk" href="/page-$t.html?n=1" style="font-size:20px;">EWM Link $t</a></p>
  <script>
    window.__keys = 0;
    document.addEventListener('keydown', function(e) {
      if (e.key === 'a') window.__keys++;
    }, true);
  </script>
</body>
</html>
HTML
done

EPID=""
HPID=""
cleanup() {
  if [ -n "$HPID" ]; then
    kill "$HPID" 2>/dev/null || true
    wait "$HPID" 2>/dev/null || true
  fi
  if [ -n "$EPID" ]; then
    "$EWM_EMACSCLIENT" -w 5 -s "$RUN_DIR/emacs/$SOCK" --eval '(kill-emacs 0)' >/dev/null 2>&1 || true
    sleep 0.3
    kill -TERM "$EPID" 2>/dev/null || true
    sleep 0.3
    kill -KILL "$EPID" 2>/dev/null || true
    wait "$EPID" 2>/dev/null || true
  fi
  local f p
  for f in /proc/[0-9]*/environ; do
    p="${f#/proc/}"; p="${p%/environ}"
    [ "$p" = "$$" ] && continue
    [ -r "$f" ] || continue
    if { tr '\0' '\n' < "$f"; } 2>/dev/null | grep -qx "ECEF_TEST_TAG=$TAG"; then
      kill -KILL "$p" 2>/dev/null || true
    fi
  done 2>/dev/null || true
  if [ "${_AUDIO_OWNED:-0}" = "1" ] && [ -n "${_AUDIO_ROOT:-}" ]; then
    python3 "$TEST_DIR/test_isolation.py" audio-stop "$_AUDIO_ROOT" >/dev/null 2>&1 || true
    _AUDIO_OWNED=0
  fi
}
_CLEANED=0
_on_exit() { [ "$_CLEANED" = "1" ] && return; _CLEANED=1; cleanup; }
trap _on_exit EXIT
trap '_on_exit; exit 130' INT
trap '_on_exit; exit 143' TERM

_AUDIO_OWNED=0
_AUDIO_ROOT=""
if _AUDIO_EXPORTS="$(python3 "$TEST_DIR/test_isolation.py" audio-start --reuse 2>/dev/null)"; then
  eval "$_AUDIO_EXPORTS"
  _AUDIO_OWNED="${ECEF_PRIVATE_AUDIO_OWNED:-0}"
  _AUDIO_ROOT="${ECEF_PRIVATE_AUDIO_ROOT:-}"
fi

python3 -m http.server 0 --bind 127.0.0.1 --directory "$OUT/www" >>"$LOG" 2>&1 &
HPID=$!
PORT=""
for _ in $(seq 50); do
  PORT=$(ss -tlnp 2>/dev/null | awk -v pid="pid=$HPID," '$0 ~ pid {split($4,a,":"); print a[length(a)]; exit}' || true)
  [ -n "$PORT" ] && break
  sleep 0.1
done
[ -n "$PORT" ] || { echo "FAIL ewm-ff-http could not start local HTTP server" | tee -a "$RESULT"; exit 1; }
URL_A="http://127.0.0.1:$PORT/page-a.html"
URL_B="http://127.0.0.1:$PORT/page-b.html"

python3 "$TEST_DIR/test_isolation.py" clean-exec \
  --set HOME="$OUT/home" \
  --set ECEF_TEST_TAG="$TAG" \
  --set XDG_RUNTIME_DIR="$RUN_DIR" \
  --set XDG_DATA_HOME="$OUT/xdg/data" \
  --set XDG_CACHE_HOME="$OUT/xdg/cache" \
  --set XDG_CONFIG_HOME="$OUT/xdg/config" \
  --set XDG_STATE_HOME="$OUT/xdg/state" \
  --set GSETTINGS_BACKEND=memory \
  --set EWM_BACKEND=headless \
  --set EWM_MODULE_PATH="$SO" \
  --set RUST_LOG="ewm=warn,smithay=error" \
  -- "$EWM_EMACS" -Q --fg-daemon="$SOCK" \
  -L "$EWM_SRC/lisp" -L "$PROJ/lisp" -L "$TEST_DIR" \
  -l ewm -l ecef -l ecef-hints -l ewm-focus-fuzz \
  -f ewm-start-module >>"$LOG" 2>&1 &
EPID=$!

READY=0
for _ in $(seq 100); do
  if "$EWM_EMACSCLIENT" -s "$RUN_DIR/emacs/$SOCK" --eval \
    '(and ewm-mode (seq-some (lambda (f) (memq (frame-live-p f) (quote (pgtk pwayl)))) (frame-list)) t)' \
    2>/dev/null | grep -q '^t$'; then
    READY=1
    break
  fi
  if ! kill -0 "$EPID" 2>/dev/null; then break; fi
  sleep 0.2
done

if [ "$READY" != "1" ]; then
  echo "FAIL ewm-ff-daemon-start EWM ($EWM_WS) did not become ready (see $LOG)" | tee -a "$RESULT"
  exit 1
fi

FF_STEPS="${ECEF_TEST_FUZZ_STEPS:-120}"
FF_TIMEOUT=$(( FF_STEPS / 3 + 120 ))
[ "$FF_TIMEOUT" -lt 180 ] && FF_TIMEOUT=180
timeout "$FF_TIMEOUT" "$EWM_EMACSCLIENT" -s "$RUN_DIR/emacs/$SOCK" --eval \
  "(ecef-ewm-ff-run \"$OUT\" \"$RESULT\" \"$URL_A\" \"$URL_B\")" >>"$LOG" 2>&1 || true

cat "$RESULT"
if grep -q '^FAIL ' "$RESULT" || ! grep -q '^PASS ' "$RESULT"; then
  exit 1
fi
exit 0
