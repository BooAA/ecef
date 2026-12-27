#!/usr/bin/env bash
# End-to-end 2x HiDPI gate under real headless EWM (PGTK and pwayl).
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJ="$(dirname "$TEST_DIR")"
OUT="${ECEF_TEST_OUT_DIR:-/tmp/ecef-ewm-hidpi-$$}"
RESULT="$OUT/ewm-hidpi.result"
LOG="$OUT/ewm-hidpi.log"
EWM_CACHE="${ECEF_EWM_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/ecef-test-elpa/ewm}"
EWM_SRC="$EWM_CACHE/src"
SO="$EWM_SRC/compositor/target/debug/libewm_core.so"

mkdir -p "$OUT"
: > "$RESULT"
: > "$LOG"

skip() {
  local reason="$1"
  echo "SKIP ewm-hidpi $reason" | tee -a "$RESULT"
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
[ -f "$SO" ] || skip "real EWM libewm_core.so not found at $SO"
[ -d "$EWM_SRC/lisp" ] || skip "real EWM lisp dir not found at $EWM_SRC/lisp"

RUN_DIR="$OUT/run"
mkdir -p "$RUN_DIR" "$OUT/home" "$OUT/xdg/data" "$OUT/xdg/cache" "$OUT/xdg/config" "$OUT/xdg/state" "$OUT/www"
chmod 700 "$RUN_DIR"
SOCK="ecef-ewm-hd-$$"
TAG="ecef-ewm-hd-$$-$(date +%s)"

cat > "$OUT/www/hidpi.html" <<'HTML'
<!doctype html><html><head><meta charset='utf-8'><title>EWM HiDPI</title>
<style>
  html,body { margin:0; padding:0; background:#ffffff; font-family:monospace; font-size:16px; }
  #sel { position:absolute; left:20px; top:16px; width:120px; height:28px; }
  #lnk { position:absolute; left:160px; top:16px; width:140px; height:28px; display:block;
         line-height:28px; text-align:center; background:#ddeeff; color:#000; text-decoration:none; }
  #fsbtn { position:absolute; left:320px; top:16px; width:120px; height:28px; }
  #hoverbox { position:absolute; left:20px; top:56px; width:100px; height:50px; background:#eeeeee; }
  #hoverbox:hover { background:#00cc00; }
  #box { position:absolute; left:140px; top:56px; width:80px; height:60px; background:#ff0000; }
  #line { position:absolute; left:240px; top:56px; width:1px; height:60px; background:#0000ff; }
  #q { position:absolute; left:20px; top:160px; width:200px; height:32px; }
  :fullscreen body, html:fullscreen, html:fullscreen body { background:#102030 !important; }
</style></head><body>
<select id='sel' onchange='window.__selVal=this.value'>
  <option value='a'>Apple</option>
  <option value='b'>Banana</option>
  <option value='c'>Cherry</option>
</select>
<a id='lnk' href='https://example.invalid/hidpi-ewm'>Link</a>
<button id='fsbtn' onclick='document.documentElement.requestFullscreen()'>FS</button>
<div id='hoverbox'></div>
<div id='box'></div>
<div id='line'></div>
<input id='q' type='text' value=''/>
<script>
  window.__clicks = [];
  window.__hovers = [];
  document.addEventListener('mousedown', function(e) {
    window.__clicks.push([Math.round(e.clientX), Math.round(e.clientY), e.target.id || '', e.button]);
  });
  document.getElementById('hoverbox').addEventListener('mousemove', function(e) {
    window.__hovers.push([Math.round(e.clientX), Math.round(e.clientY)]);
  });
</script></body></html>
HTML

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

python3 -u -c '
import http.server, sys
class H(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *a, **kw): super().__init__(*a, directory=sys.argv[1], **kw)
    def log_message(self, *a): pass
srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
print(f"PORT={srv.server_address[1]}", flush=True)
srv.serve_forever()
' "$OUT/www" >"$OUT/www/server.port" 2>>"$LOG" &
HPID=$!

PORT=""
for _ in $(seq 50); do
  if grep -q '^PORT=' "$OUT/www/server.port" 2>/dev/null; then
    PORT="$(sed -n 's/^PORT=//p' "$OUT/www/server.port" | head -n1)"
    break
  fi
  sleep 0.1
done
[ -n "$PORT" ] || { echo "FAIL ewm-hidpi-http-server could not start" | tee -a "$RESULT"; exit 1; }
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
  -l ewm -l ecef -l ewm-hidpi \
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
  echo "FAIL ewm-hidpi-daemon-start EWM ($EWM_WS) did not become ready (see $LOG)" | tee -a "$RESULT"
  exit 1
fi

RC=0
timeout 120 "$EWM_EMACSCLIENT" -s "$RUN_DIR/emacs/$SOCK" --eval \
  "(ecef-ewm-hd-run \"$OUT\" \"$RESULT\" \"$BASE_URL\")" >>"$LOG" 2>&1 || RC=$?
if [ "$RC" -eq 124 ]; then
  echo "FAIL ewm-hidpi-timeout timed out after 120s" | tee -a "$RESULT"
fi

echo "==== ewm-hidpi ($EWM_WS) results ===="
cat "$RESULT"
if grep -q '^FAIL' "$RESULT" || ! grep -q '^PASS' "$RESULT"; then
  exit 1
fi
exit 0
