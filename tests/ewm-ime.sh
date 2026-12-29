#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# EWM Wayland IME + focus-race E2E test for ecef (PGTK and pwayl).
# Tests:
#   1. EWM text-input-v3 commit & preedit + mid-composition buffer switch
#   2. EWM C-x b / M-x / C-x C-g forward-key order under IPC pipe flood
#   3. Real fcitx5 + chewing Wayland input-method-v2 -> text-input-v3
#
# Environment: same as tests/ewm-real.sh.
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJ="$(dirname "$TEST_DIR")"
OUT="${ECEF_TEST_OUT_DIR:-/tmp/ecef-ewm-ime-$$}"
RUN_DIR="$OUT/run"
SOCK="ecef-ewm-ime-$$"
EMACS_SOCK="$RUN_DIR/emacs/$SOCK"
# WHY: Linux AF_UNIX sun_path is capped at 108 bytes (107 + NUL); fail fast
# only when the actual Emacs daemon socket path exceeds that limit.
if [ "${#EMACS_SOCK}" -gt 107 ]; then
  echo "error: Emacs daemon socket path '$EMACS_SOCK' exceeds Linux AF_UNIX sun_path limit (${#EMACS_SOCK} > 107 bytes); use a shorter ECEF_TEST_OUT_DIR" >&2
  exit 2
fi
RESULT="$OUT/ewm-ime.result"
LOG="$OUT/ewm-ime.log"
EWM_CACHE="${ECEF_EWM_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/ecef-test-elpa/ewm}"
EWM_SRC="$EWM_CACHE/src"
SO="$EWM_SRC/compositor/target/debug/libewm_core.so"

mkdir -p "$OUT"
: > "$RESULT"
: > "$LOG"

skip() {
  local reason="$1"
  echo "SKIP ewm-ime $reason" | tee -a "$RESULT"
  if [ "${ECEF_EWM_REQUIRE:-0}" = "1" ]; then
    echo "FAIL ewm-ime-required $reason" >> "$RESULT"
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
echo "[ewm-ime] Emacs: $EWM_EMACS ($EWM_WS)" >&2

[ -f "$SO" ] || skip "real EWM libewm_core.so not found at $SO"
[ -d "$EWM_SRC/lisp" ] || skip "real EWM lisp dir not found at $EWM_SRC/lisp"
if [ ! -f "$PROJ/build/module/ecef-module.so" ] && [ ! -f "$PROJ/module/build/ecef-module.so" ]; then
  skip "ecef-module.so not built"
fi
if [ ! -f "$PROJ/build/host/ecef-host" ] && [ ! -f "$PROJ/host/build/ecef-host" ]; then
  skip "ecef-host not built"
fi

if [ -z "${ECEF_EWM_IME_IN_BUS:-}" ] && command -v dbus-run-session >/dev/null 2>&1; then
  IME_HOME="$OUT/ime-home"
  mkdir -p "$IME_HOME/config/fcitx5/conf" "$IME_HOME/data" "$IME_HOME/cache" "$IME_HOME/state"
  cat > "$IME_HOME/config/fcitx5/profile" <<'EOF'
[Groups/0]
Name=Default
Default Layout=us
DefaultIM=chewing

[Groups/0/Items/0]
Name=keyboard-us
Layout=

[Groups/0/Items/1]
Name=chewing
Layout=

[GroupOrder]
0=Default
EOF
  cat > "$IME_HOME/session.conf" <<'EOF'
<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <type>session</type>
  <listen>unix:tmpdir=/tmp</listen>
  <auth>EXTERNAL</auth>
  <policy context="default">
    <allow send_destination="*" eavesdrop="true"/>
    <allow eavesdrop="true"/>
    <allow own="*"/>
  </policy>
</busconfig>
EOF
  export ECEF_EWM_IME_IN_BUS=1 ECEF_EWM_IME_HOME="$IME_HOME" ECEF_EWM_EMACS="$EWM_EMACS" ECEF_TEST_OUT_DIR="$OUT"
  exec dbus-run-session --config-file="$IME_HOME/session.conf" -- "$0" "$@"
fi

mkdir -p "$RUN_DIR" "$OUT/home" "$OUT/xdg/data" "$OUT/xdg/cache" "$OUT/xdg/config" "$OUT/xdg/state" "$OUT/www"
chmod 700 "$RUN_DIR"
TAG="ecef-ewm-ime-$$-$(date +%s)"

cat > "$OUT/www/index.html" <<'HTML'
<!doctype html>
<html>
<head><meta charset="utf-8"><title>Ecef EWM IME</title></head>
<body style="margin:20px;background:#eef;font-family:sans-serif;">
  <input id="q" style="font-size:24px;width:500px"><br><br>
  <div id="editor" contenteditable="true" style="font-size:24px;width:500px;min-height:60px;border:1px solid #888;padding:4px">Initial text:</div>
  <script>
    window.flood = function(on) {
      clearInterval(window._fid);
      if (!on) return;
      var n = 0;
      window._fid = setInterval(function() {
        for (var k = 0; k < 20; k++) {
          document.title = 'EWM-FR-' + (++n) + '-' + 'x'.repeat(120);
        }
      }, 5);
    };
  </script>
</body>
</html>
HTML

EPID=""
HPID=""
FPID=""
cleanup() {
  if [ -n "$FPID" ]; then
    kill -TERM "$FPID" 2>/dev/null || true
    wait "$FPID" 2>/dev/null || true
  fi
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
[ -n "$PORT" ] || { echo "FAIL ewm-ime-http could not start local HTTP server" | tee -a "$RESULT"; exit 1; }
URL="http://127.0.0.1:$PORT/index.html"

_EMACS_ALLOW=()
[ -n "${ECEF_EWM_IME_IN_BUS:-}" ] && _EMACS_ALLOW+=(--allow DBUS_SESSION_BUS_ADDRESS)
python3 "$TEST_DIR/test_isolation.py" clean-exec \
  "${_EMACS_ALLOW[@]}" \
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
  --set RUST_LOG="${ECEF_EWM_RUST_LOG:-ewm=warn,smithay=error}" \
  -- "$EWM_EMACS" -Q --fg-daemon="$SOCK" \
  -L "$EWM_SRC/lisp" -L "$PROJ/lisp" -L "$TEST_DIR" \
  -l ewm -l ecef -l ewm-ime \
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
  echo "FAIL ewm-ime-daemon-start EWM ($EWM_WS) did not become ready (see $LOG)" | tee -a "$RESULT"
  exit 1
fi

timeout 120 "$EWM_EMACSCLIENT" -s "$RUN_DIR/emacs/$SOCK" --eval \
  "(ecef-ewm-ime-run \"$OUT\" \"$RESULT\" \"$URL\")" >>"$LOG" 2>&1 || true

# External fcitx5 (Wayland input-method-v2 -> text-input-v3) phase
if command -v fcitx5 >/dev/null 2>&1 && [ -n "${ECEF_EWM_IME_HOME:-}" ]; then
  WD="$("$EWM_EMACSCLIENT" -s "$RUN_DIR/emacs/$SOCK" --eval '(getenv "WAYLAND_DISPLAY")' 2>/dev/null | tr -d '"')"
  if [ -n "$WD" ]; then
    "$EWM_EMACSCLIENT" -s "$RUN_DIR/emacs/$SOCK" --eval "(if (boundp 'ewm-im-provider) (setopt ewm-im-provider 'external) (setopt ewm-text-input-provider 'external))" >/dev/null 2>&1 || true
    python3 "$TEST_DIR/test_isolation.py" clean-exec \
      --allow DBUS_SESSION_BUS_ADDRESS \
      --set ECEF_TEST_TAG="$TAG" \
      --set HOME="$ECEF_EWM_IME_HOME" \
      --set XDG_CONFIG_HOME="$ECEF_EWM_IME_HOME/config" \
      --set XDG_DATA_HOME="$ECEF_EWM_IME_HOME/data" \
      --set XDG_CACHE_HOME="$ECEF_EWM_IME_HOME/cache" \
      --set XDG_STATE_HOME="$ECEF_EWM_IME_HOME/state" \
      --set XDG_RUNTIME_DIR="$RUN_DIR" \
      --set WAYLAND_DISPLAY="$WD" \
      --set XDG_SESSION_TYPE=wayland \
      -- fcitx5 --disable=xcb,xim,ibusfrontend,fcitx4frontend,kimpanel,notificationitem,clipboard \
      >"$OUT/fcitx5-ewm.log" 2>&1 &
    FPID=$!
    for _ in $(seq 80); do
      s="$(fcitx5-remote 2>/dev/null || true)"
      [ "$s" = 1 ] || [ "$s" = 2 ] && break
      sleep 0.1
    done
    sleep 0.4
    timeout 120 "$EWM_EMACSCLIENT" -s "$RUN_DIR/emacs/$SOCK" --eval \
      "(ecef-ewm-ime-run-fcitx \"$RESULT\")" >>"$LOG" 2>&1 || true
  fi
fi

cat "$RESULT"
if grep -q '^FAIL ' "$RESULT" || ! grep -q '^PASS ' "$RESULT"; then
  exit 1
fi
exit 0
