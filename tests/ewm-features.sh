#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# EWM Wayland parity suite (PGTK and pwayl) for:
#   - Hook hygiene at 0 views & quiet echo area/*Messages*
#   - Unsolicited popup blocking, form Enter submit, <form target="_blank">
#   - Attachment PDF download, ecef-download-open, concurrent progress & cancel
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJ="$(dirname "$TEST_DIR")"
OUT="${ECEF_TEST_OUT_DIR:-/tmp/ecef-ewm-feat-$$}"
RESULT="$OUT/ewm-features.result"
LOG="$OUT/ewm-features.log"
EWM_CACHE="${ECEF_EWM_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/ecef-test-elpa/ewm}"
EWM_SRC="$EWM_CACHE/src"
SO="$EWM_SRC/compositor/target/debug/libewm_core.so"

mkdir -p "$OUT"
: > "$RESULT"
: > "$LOG"

skip() {
  local reason="$1"
  echo "SKIP ewm-features $reason" | tee -a "$RESULT"
  if [ "${ECEF_EWM_REQUIRE:-0}" = "1" ]; then
    echo "FAIL ewm-features-required $reason" >> "$RESULT"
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
echo "[ewm-features] Emacs: $EWM_EMACS ($EWM_WS)" >&2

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
SOCK="ecef-ewm-feat-$$"
TAG="ecef-ewm-feat-$$-$(date +%s)"

cat > "$OUT/www/result.html" <<'HTML'
<!doctype html><html><head><meta charset='utf-8'><title>Search Result</title></head>
<body><h1 id=res>Search Result</h1>
<script>document.getElementById('res').textContent = location.search;</script>
</body></html>
HTML

cat > "$OUT/www/search.html" <<'HTML'
<!doctype html><html><head><meta charset='utf-8'><title>Search Fixtures</title></head>
<body style='margin:20px;font-size:16px'>
  <form id=bili-form style='margin-bottom:16px'>
    <input id=bili-inp type=text placeholder='bili search' style='width:220px;height:28px'>
    <button id=bili-btn type=button style='height:32px'>Search</button>
  </form>
  <div style='margin-bottom:16px'>
    <input id=kd-inp type=text placeholder='keydown open' style='width:220px;height:28px'>
  </div>
  <div style='margin-bottom:16px'>
    <input id=kp-inp type=text placeholder='keypress/keyup' style='width:220px;height:28px'>
  </div>
  <form id=blank-form target='_blank' action='result.html' method='get' style='margin-bottom:16px'>
    <input id=blank-inp name='q' type=text placeholder='target blank form' style='width:220px;height:28px'>
  </form>
  <script>
    window.kpFired = null;
    window.kuFired = null;
    window.unsolicitedTried = false;
    window.__consoleErrors = [];
    window.addEventListener('error', function(e){ window.__consoleErrors.push(String(e.message || e)); });
    setTimeout(function () {
      window.unsolicitedTried = true;
      window.open('result.html?src=unsolicited');
    }, 100);
    var biliForm = document.getElementById('bili-form');
    var biliInp = document.getElementById('bili-inp');
    var biliBtn = document.getElementById('bili-btn');
    biliForm.addEventListener('submit', function (e) {
      e.preventDefault();
      window.open('result.html?src=bili-submit&q=' + encodeURIComponent(biliInp.value));
    });
    biliBtn.addEventListener('click', function () {
      window.open('result.html?src=bili-click&q=' + encodeURIComponent(biliInp.value));
    });
    document.getElementById('kd-inp').addEventListener('keydown', function (e) {
      if (e.key === 'Enter' && e.keyCode === 13 && e.which === 13) {
        e.preventDefault();
        window.open('result.html?src=keydown&q=' + encodeURIComponent(this.value));
      }
    });
    var kpInp = document.getElementById('kp-inp');
    kpInp.addEventListener('keypress', function (e) {
      if (e.key === 'Enter' && e.keyCode === 13 && e.which === 13) {
        window.kpFired = this.value;
      }
    });
    kpInp.addEventListener('keyup', function (e) {
      if (e.key === 'Enter' && e.keyCode === 13 && e.which === 13) {
        window.kuFired = this.value;
      }
    });
  </script>
</body></html>
HTML

cat > "$OUT/www/dl-page.html" <<'HTML'
<!doctype html><html><head><meta charset='utf-8'><title>DLX</title></head><body>
<a id=c1 href=/conc1 download=conc-one.bin>C1</a>
<a id=c2 href=/conc2 download=conc-two.bin>C2</a>
<a id=s1 href=/slow1 download=slow-one.bin>S1</a>
<a id=s2 href=/fast2 download=fast-two.bin>S2</a>
</body></html>
HTML

cat > "$OUT/www/focus.html" <<'HTML'
<!doctype html><html><head><meta charset='utf-8'><title>ECEF EWM Focus</title></head>
<body style='background:#ddeeff;font-size:20px'>
<input id='q' autofocus style='font-size:20px;width:80%'>
<div id='modal-keyup' role='dialog' aria-modal='true' style='display:none;position:fixed;inset:20px;background:#fff;padding:16px;border:2px solid #333'>
  <button id='mkbtn'>Keyup Modal Button</button>
</div>
<ul id='pmenu' role='menu' style='display:none;position:fixed;top:40px;left:40px;background:#fff;padding:8px;border:1px solid #333'>
  <li role='menuitem' tabindex='-1' id='mitem'>Item 1</li>
</ul>
<script>
window.escEvents = [];
document.addEventListener('keydown', function (e) {
  if (e.key === 'Escape') {
    window.escEvents.push('keydown');
    var pm = document.getElementById('pmenu');
    if (pm.style.display !== 'none') { pm.style.display = 'none'; e.preventDefault(); }
  }
}, true);
document.addEventListener('keyup', function (e) {
  if (e.key === 'Escape') {
    window.escEvents.push('keyup');
    var mk = document.getElementById('modal-keyup');
    if (mk.style.display !== 'none') { mk.style.display = 'none'; e.preventDefault(); }
  }
}, true);
</script></body></html>
HTML

cat > "$OUT/www/a11y.html" <<'HTML'
<!doctype html><html><head><meta charset='utf-8'><title>ECEF EWM A11y</title></head>
<body style='margin:16px;font:16px sans-serif'>
  <button id='visbtn' onclick="window.visClicked=true">VisibleBtn</button>
  <div id='ced' contenteditable='true' style='display:inline-block;min-width:140px;padding:4px;border:1px solid #000'>Texto inicial</div>
  <a id='ghost' href='#top' style='display:inline-block;width:100px;height:30px;opacity:0'>Back to Top</a>
</body></html>
HTML

cat > "$OUT/www/caret-basic.html" <<'HTML'
<!doctype html><html><head><meta charset='utf-8'><title>CARET basic</title></head>
<body style='margin:16px;font:20px/1.6 monospace;background:#fff'>
<p id='p1'>alpha beta gamma delta</p>
<p id='p2'>first second third fourth</p>
</body></html>
HTML

cat > "$OUT/www/caret-iframe.html" <<'HTML'
<!doctype html><html><head><meta charset='utf-8'><title>CARET iframe</title></head>
<body style='margin:16px;background:#fff'>
<iframe id='fr' srcdoc="<!doctype html><html><body style='margin:12px;font:20px/1.6 monospace'><p id='fp'>iframe-alpha iframe-beta iframe-gamma</p></body></html>"
 style='width:520px;height:180px;border:1px solid #000'></iframe>
</body></html>
HTML

cat > "$OUT/www/server.py" <<'PY'
import http.server, socketserver, sys, time

DIR = sys.argv[1]

def make_min_pdf():
    objs = [
        b'1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n',
        b'2 0 obj<</Type/Pages/Kids[3 0 R]/Count 1>>endobj\n',
        b'3 0 obj<</Type/Page/MediaBox[0 0 200 200]/Parent 2 0 R>>endobj\n',
    ]
    out = bytearray(b'%PDF-1.4\n')
    offs = []
    for o in objs:
        offs.append(len(out))
        out += o
    xref = len(out)
    out += f'xref\n0 {len(objs)+1}\n0000000000 65535 f \n'.encode()
    for off in offs:
        out += f'{off:010d} 00000 n \n'.encode()
    out += f'trailer<</Size {len(objs)+1}/Root 1 0 R>>\nstartxref\n{xref}\n%%EOF\n'.encode()
    return bytes(out)

MIN_PDF = make_min_pdf()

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
    def send_stream(self, name, byte_ch, chunks, chunk_sz, delay):
        total = chunks * chunk_sz
        self.send_response(200)
        self.send_header('Content-Type', 'application/octet-stream')
        self.send_header('Content-Disposition', f'attachment; filename="{name}"')
        self.send_header('Content-Length', str(total))
        self.end_headers()
        blk = byte_ch * chunk_sz
        try:
            for _ in range(chunks):
                self.wfile.write(blk)
                self.wfile.flush()
                time.sleep(delay)
        except OSError:
            pass
    def do_GET(self):
        path = self.path.split('?', 1)[0]
        if path == '/pdf-attach':
            self.send_response(200)
            self.send_header('Content-Type', 'application/pdf')
            self.send_header('Content-Disposition', 'Attachment; filename="statement.pdf"')
            self.send_header('Content-Length', str(len(MIN_PDF)))
            self.end_headers()
            self.wfile.write(MIN_PDF)
        elif path == '/pdf-inline.pdf':
            self.send_response(200)
            self.send_header('Content-Type', 'application/pdf')
            self.send_header('Content-Length', str(len(MIN_PDF)))
            self.end_headers()
            self.wfile.write(MIN_PDF)
        elif path == '/conc1':
            self.send_stream('conc-one.bin', b'A', 12, 256 * 1024, 0.06)
        elif path == '/conc2':
            self.send_stream('conc-two.bin', b'B', 16, 256 * 1024, 0.06)
        elif path == '/slow1':
            self.send_stream('slow-one.bin', b'S', 200, 65536, 0.05)
        elif path == '/fast2':
            self.send_stream('fast-two.bin', b'F', 8, 128 * 1024, 0.04)
        else:
            super().do_GET()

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
[ -n "$PORT" ] || { echo "FAIL ewm-features-http could not start HTTP server" | tee -a "$RESULT"; exit 1; }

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
  -l ewm -l ecef -l ecef-hints -l ecef-caret -l ewm-features \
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
  echo "FAIL ewm-features-daemon-start EWM ($EWM_WS) did not become ready (see $LOG)" | tee -a "$RESULT"
  exit 1
fi

timeout 180 "$EWM_EMACSCLIENT" -s "$RUN_DIR/emacs/$SOCK" --eval \
  "(ecef-ewm-feat-run \"$OUT\" \"$RESULT\" $PORT)" >>"$LOG" 2>&1 || true

cat "$RESULT"
if grep -q '^FAIL ' "$RESULT" || ! grep -q '^PASS ' "$RESULT"; then
  exit 1
fi
exit 0
