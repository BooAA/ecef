#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# EWM Wayland hermetic E2E suite for media sniffer + HLS/direct downloader (pwayl & PGTK).
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJ="$(dirname "$TEST_DIR")"
OUT="${ECEF_TEST_OUT_DIR:-/tmp/ecef-ewm-md-$$}"
RUN_DIR="$OUT/run"
SOCK="md-$$"
EMACS_SOCK="$RUN_DIR/emacs/$SOCK"
# WHY: Linux AF_UNIX sun_path is capped at 108 bytes (107 + NUL); fail fast
# only when the actual Emacs daemon socket path exceeds that limit.
if [ "${#EMACS_SOCK}" -gt 107 ]; then
  echo "error: Emacs daemon socket path '$EMACS_SOCK' exceeds Linux AF_UNIX sun_path limit (${#EMACS_SOCK} > 107 bytes); use a shorter ECEF_TEST_OUT_DIR" >&2
  exit 2
fi
RESULT="$OUT/ewm-media-download.result"
LOG="$OUT/ewm-media-download.log"
EWM_CACHE="${ECEF_EWM_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/ecef-test-elpa/ewm}"
EWM_SRC="$EWM_CACHE/src"
SO="$EWM_SRC/compositor/target/debug/libewm_core.so"

mkdir -p "$OUT"
: > "$RESULT"
: > "$LOG"

skip() {
  local reason="$1"
  echo "SKIP ewm-media-download $reason" | tee -a "$RESULT"
  if [ "${ECEF_EWM_REQUIRE:-0}" = "1" ]; then
    echo "FAIL ewm-media-download-required $reason" >> "$RESULT"
    exit 1
  fi
  exit 0
}

find_ewm_emacs() {
  local cand ws
  for cand in \
    "${ECEF_EWM_EMACS:-}" \
    "${ECEF_TEST_EMACS_PWAYL:-}" \
    "${ECEF_EWM_EMACS_DIR:-$HOME/.cache/ecef-test-emacs}/pwayl/bin/emacs" \
    "${ECEF_TEST_EMACS_PGTK:-}" \
    "${ECEF_EWM_EMACS_DIR:-$HOME/.cache/ecef-test-emacs}/pgtk/bin/emacs"; do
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
[ -n "$EWM_FOUND" ] || skip "no self-built pwayl or PGTK Emacs with dynamic modules found"
EWM_WS="${EWM_FOUND%% *}"
EWM_EMACS="${EWM_FOUND#* }"
EWM_EMACSCLIENT="$(dirname "$EWM_EMACS")/emacsclient"
[ -x "$EWM_EMACSCLIENT" ] || EWM_EMACSCLIENT="emacsclient"
echo "[ewm-media-download] Emacs: $EWM_EMACS ($EWM_WS)" >&2

[ -f "$SO" ] || skip "real EWM libewm_core.so not found at $SO"
[ -d "$EWM_SRC/lisp" ] || skip "real EWM lisp dir not found at $EWM_SRC/lisp"
command -v ffmpeg >/dev/null 2>&1 || skip "ffmpeg not installed"
command -v ffprobe >/dev/null 2>&1 || skip "ffprobe not installed"

mkdir -p "$RUN_DIR" "$OUT/home" "$OUT/xdg/data" "$OUT/xdg/cache" "$OUT/xdg/config" "$OUT/xdg/state" "$OUT/www"
chmod 700 "$RUN_DIR"
TAG="ecef-ewm-md-$$-$(date +%s)"

EPID=""
HPID=""
cleanup() {
  [ -n "$HPID" ] && { kill "$HPID" 2>/dev/null || true; wait "$HPID" 2>/dev/null || true; }
  if [ -n "$EPID" ]; then
    "$EWM_EMACSCLIENT" -w 5 -s "$RUN_DIR/emacs/$SOCK" --eval '(kill-emacs 0)' >/dev/null 2>&1 || true
    sleep 0.3
    kill -TERM "$EPID" 2>/dev/null || true
    sleep 0.3
    kill -KILL "$EPID" 2>/dev/null || true
    wait "$EPID" 2>/dev/null || true
  fi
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

python3 -u "$TEST_DIR/media_download_server.py" \
  --www-dir "$OUT/www" --port-file "$OUT/srv.port" >>"$LOG" 2>&1 &
HPID=$!
PORT=""
for _ in $(seq 150); do
  if [ -s "$OUT/srv.port" ]; then
    read -r PORT < "$OUT/srv.port" || true
  fi
  [ -n "$PORT" ] && break
  kill -0 "$HPID" 2>/dev/null || break
  sleep 0.2
done
[ -n "$PORT" ] || { echo "FAIL ewm-media-download-http server failed (see $LOG)" | tee -a "$RESULT"; exit 1; }
BASE_URL="http://127.0.0.1:$PORT"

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
  -l ewm -l ecef -l media-download \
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
  kill -0 "$EPID" 2>/dev/null || break
  sleep 0.2
done
[ "$READY" = "1" ] || { echo "FAIL ewm-media-download-daemon EWM ($EWM_WS) not ready (see $LOG)" | tee -a "$RESULT"; exit 1; }

RC=0
timeout 180 "$EWM_EMACSCLIENT" -s "$RUN_DIR/emacs/$SOCK" --eval \
  "(ecef-media-download-test-run \"$BASE_URL\" \"$OUT\" \"$RESULT\")" >>"$LOG" 2>&1 || RC=$?

echo "==== ewm-media-download ($EWM_WS) results ===="
cat "$RESULT"
if [ "$RC" -ne 0 ] || grep -q '^FAIL' "$RESULT" || ! grep -q '^PASS' "$RESULT"; then
  exit 1
fi
exit 0
