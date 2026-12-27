#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# EWM Wayland parity suite (PGTK and pwayl) for:
#   - Permission stray-click focus protection
#   - Clipboard readText() prompt focus order, remembered allow/deny, and revoke
#   - getDisplayMedia prompt & C-g cancel
#   - Pointer Lock (MouseLock) prompt, grant, deny, Escape / M-x / C-g unlock
#   - Strict Content-Security-Policy: default-src 'none'; sandbox
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJ="$(dirname "$TEST_DIR")"
OUT="${ECEF_TEST_OUT_DIR:-/tmp/ecef-ewm-perm-edge-$$}"
RESULT="$OUT/ewm-perm-edge.result"
LOG="$OUT/ewm-perm-edge.log"
EWM_CACHE="${ECEF_EWM_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/ecef-test-elpa/ewm}"
EWM_SRC="$EWM_CACHE/src"
SO="$EWM_SRC/compositor/target/debug/libewm_core.so"

mkdir -p "$OUT"
: > "$RESULT"
: > "$LOG"

skip() {
  local reason="$1"
  echo "SKIP ewm-perm-edge $reason" | tee -a "$RESULT"
  if [ "${ECEF_EWM_REQUIRE:-0}" = "1" ]; then
    echo "FAIL ewm-perm-edge-required $reason" >> "$RESULT"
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
echo "[ewm-perm-edge] Emacs: $EWM_EMACS ($EWM_WS)" >&2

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
SOCK="ecef-ewm-pe-$$"
TAG="ecef-ewm-pe-$$-$(date +%s)"

cat > "$OUT/www/edge.html" <<'HTML'
<!doctype html><html><head><meta charset='utf-8'><title>EWM-PERM-EDGE</title></head>
<body style='margin:0;padding:12px;font-family:sans-serif'>
<button id='stray' style='width:180px;height:60px'>Stray</button>
<button id='cb' style='width:180px;height:60px'>ReadClip</button>
<button id='dm' style='width:180px;height:60px'>ShareScreen</button>
<br>
<button id='pl' style='width:180px;height:60px'>PointerLock</button>
<script>
window.__notif = 'idle';
function askNotif() {
  window.__notif = 'pending';
  Notification.requestPermission().then(function(p) { window.__notif = p; });
}
window.__cb = 'idle';
window.__cb_foc = null;
window.__cb_blurs = 0;
window.addEventListener('blur', function() { window.__cb_blurs++; });
document.getElementById('cb').addEventListener('click', function() {
  window.__cb = 'pending';
  window.__cb_foc = null;
  navigator.clipboard.readText().then(
    function(t) { window.__cb_foc = document.hasFocus(); window.__cb = 'ok:' + t; },
    function(e) { window.__cb_foc = document.hasFocus(); window.__cb = 'err:' + (e ? e.name : 'unknown'); }
  );
});
window.__dm = 'idle';
document.getElementById('dm').addEventListener('click', function() {
  window.__dm = 'pending';
  navigator.mediaDevices.getDisplayMedia({video: true}).then(
    function(s) {
      window.__dm = 'ok:' + s.getTracks().length;
      s.getTracks().forEach(function(t) { t.stop(); });
    },
    function(e) { window.__dm = 'err:' + (e ? e.name : 'unknown'); }
  );
});
window.__pl = 'idle';
document.addEventListener('pointerlockchange', function() {
  window.__pl = document.pointerLockElement ? 'locked' : 'unlocked';
});
document.addEventListener('pointerlockerror', function() {
  window.__pl = 'error';
});
document.getElementById('pl').addEventListener('click', function() {
  window.__pl = 'pending';
  var el = document.getElementById('pl');
  try {
    var r = el.requestPointerLock();
    if (r && r.catch) r.catch(function(e) { window.__pl = 'err:' + (e ? e.name : 'unknown'); });
  } catch (e) { window.__pl = 'err:' + e.name; }
});
</script></body></html>
HTML

cat > "$OUT/www/server.py" <<'PY'
import http.server, socketserver, sys
DIR = sys.argv[1]
CSP_HTML = b'''<!doctype html><html><head><meta charset='utf-8'><title>EWM CSP</title></head>
<body>
<p id='top'>EWM_CSP_LINE <a id='lnk' href='/csp-target'>Go Target</a></p>
<p>first cspneedle here</p><pre>''' + (b'\n' * 80) + b'''</pre>
<p>second cspneedle here</p><pre>''' + (b'\n' * 80) + b'''</pre>
<p>third cspneedle here</p><pre>''' + (b'\n' * 80) + b'''</pre>
<p>bottom</p>
</body></html>'''
CSP_TARGET = b'''<!doctype html><html><head><title>EWM CSP Target</title></head><body><p>Arrived</p></body></html>'''

class Srv(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True

class H(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *a, **kw):
        super().__init__(*a, directory=DIR, **kw)
    def log_message(self, *a): pass
    def end_headers(self):
        self.send_header('Cache-Control', 'no-store')
        super().end_headers()
    def do_GET(self):
        if self.path == '/csp-html':
            body = CSP_HTML
        elif self.path == '/csp-target':
            body = CSP_TARGET
        else:
            return super().do_GET()
        self.send_response(200)
        self.send_header('Content-Type', 'text/html; charset=utf-8')
        self.send_header('Content-Security-Policy', "default-src 'none'; sandbox")
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

srv = Srv(('127.0.0.1', 0), H)
print('PORT', srv.server_address[1], flush=True)
srv.serve_forever()
PY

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

python3 -u "$OUT/www/server.py" "$OUT/www" >"$OUT/www/server.out" 2>>"$LOG" &
HPID=$!
PORT=""
for _ in $(seq 50); do
  PORT="$(sed -n 's/^PORT \([0-9][0-9]*\)$/\1/p' "$OUT/www/server.out" | head -n1 || true)"
  [ -n "$PORT" ] && break
  sleep 0.1
done
[ -n "$PORT" ] || { echo "FAIL ewm-perm-edge-http could not start HTTP server" | tee -a "$RESULT"; exit 1; }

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
  -l ewm -l ecef -l ewm-perm-edge \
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
  echo "FAIL ewm-perm-edge-daemon-start EWM ($EWM_WS) did not become ready (see $LOG)" | tee -a "$RESULT"
  exit 1
fi

timeout 180 "$EWM_EMACSCLIENT" -s "$RUN_DIR/emacs/$SOCK" --eval \
  "(ecef-ewm-pe-run \"$OUT\" \"$RESULT\" $PORT)" >>"$LOG" 2>&1 || true

cat "$RESULT"
if grep -q '^FAIL ' "$RESULT" || ! grep -q '^PASS ' "$RESULT"; then
  exit 1
fi
exit 0
