#!/usr/bin/env bash
# End-to-end test of ecef's EWM Wayland mode against REAL headless EWM
# (https://github.com/ezemtsov/ewm), supporting both PGTK (built from main)
# and pwayl (native Wayland) Emacs.  Never uses Debian's stock /usr/bin/emacs.
#
# Environment:
#   ECEF_EWM_EMACS          Explicit Wayland Emacs binary (pgtk or pwayl).
#   ECEF_TEST_EMACS_PGTK    Default PGTK Emacs (built from main).
#   ECEF_TEST_EMACS_PWAYL   Default pwayl Emacs (native Wayland).
#   ECEF_EWM_CACHE          Cached EWM checkout/build dir (default: ~/.cache/ecef-test-elpa/ewm).
#   ECEF_TEST_OUT_DIR       Output directory for logs and ewm-real.result.
#   ECEF_EWM_REQUIRE        If 1, treat missing prerequisites as FAIL instead of SKIP.
#   ECEF_EWM_SOAK_SECS      If set, run `ecef-ewm-real-soak' for N seconds instead of full test.
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJ="$(dirname "$TEST_DIR")"
OUT="${ECEF_TEST_OUT_DIR:-/tmp/ecef-ewm-real-$$}"
RUN_DIR="$OUT/run"
SOCK="ecef-ewm-real-$$"
EMACS_SOCK="$RUN_DIR/emacs/$SOCK"
# WHY: Linux AF_UNIX sun_path is capped at 108 bytes (107 + NUL); fail fast
# only when the actual Emacs daemon socket path exceeds that limit.
if [ "${#EMACS_SOCK}" -gt 107 ]; then
  echo "error: Emacs daemon socket path '$EMACS_SOCK' exceeds Linux AF_UNIX sun_path limit (${#EMACS_SOCK} > 107 bytes); use a shorter ECEF_TEST_OUT_DIR" >&2
  exit 2
fi
RESULT="$OUT/ewm-real.result"
LOG="$OUT/ewm-real.log"
EWM_CACHE="${ECEF_EWM_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/ecef-test-elpa/ewm}"
EWM_SRC="$EWM_CACHE/src"
SO="$EWM_SRC/compositor/target/debug/libewm_core.so"

mkdir -p "$OUT"
: > "$RESULT"
: > "$LOG"

skip() {
  local reason="$1"
  echo "SKIP ewm-real $reason" | tee -a "$RESULT"
  if [ "${ECEF_EWM_REQUIRE:-0}" = "1" ]; then
    echo "FAIL ewm-real-required $reason" >> "$RESULT"
    exit 1
  fi
  exit 0
}

# 1. Locate a non-Debian Wayland Emacs binary with dynamic modules (PGTK or pwayl).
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
echo "[ewm-real] Emacs: $EWM_EMACS ($EWM_WS)" >&2

# 2. Verify EWM module and ecef build artifacts exist.
[ -f "$SO" ] || skip "real EWM libewm_core.so not found at $SO"
[ -d "$EWM_SRC/lisp" ] || skip "real EWM lisp dir not found at $EWM_SRC/lisp"
if [ ! -f "$PROJ/build/module/ecef-module.so" ] && [ ! -f "$PROJ/module/build/ecef-module.so" ]; then
  skip "ecef-module.so not built"
fi
if [ ! -f "$PROJ/build/host/ecef-host" ] && [ ! -f "$PROJ/host/build/ecef-host" ]; then
  skip "ecef-host not built"
fi

# 3. Launch headless EWM inside the Wayland Emacs in an isolated runtime dir.
mkdir -p "$RUN_DIR" "$OUT/home" "$OUT/xdg/data" "$OUT/xdg/cache" "$OUT/xdg/config" "$OUT/xdg/state" "$OUT/www"
chmod 700 "$RUN_DIR"
TAG="ecef-ewm-real-$$-$(date +%s)"

cat > "$OUT/www/index.html" <<'HTML'
<!doctype html>
<html>
<head><meta charset="utf-8"><title>Ecef EWM Home</title></head>
<body style="margin:20px;background:#00ee00;color:#000;font-family:sans-serif;">
  <h1>Ecef EWM Home</h1>
  <p><a id="target-link" href="/target.html" style="font-size:24px;">Go Target</a></p>
  <div style="height:3000px;">Tall EWM content</div>
</body>
</html>
HTML

cat > "$OUT/www/target.html" <<'HTML'
<!doctype html>
<html>
<head><meta charset="utf-8"><title>Ecef EWM Target</title></head>
<body style="margin:20px;background:#ee0000;color:#fff;font-family:sans-serif;">
  <h1>Ecef EWM Target</h1>
  <button id="fs-btn" style="position:fixed;left:20px;top:80px;width:160px;height:60px;"
          onclick="document.documentElement.requestFullscreen()">FS</button>
</body>
</html>
HTML

cat > "$OUT/www/parity.html" <<'HTML'
<!doctype html>
<html>
<head><meta charset="utf-8"><title>Ecef EWM Parity</title></head>
<body style="margin:20px;background:#00ee00;color:#000;font-family:sans-serif;">
  <input id="q" style="font-size:24px;">
  <select id="sel" style="font-size:24px;">
    <option value="a">Alpha</option>
    <option value="b" selected>Bravo</option>
    <option value="c">Charlie</option>
  </select>
  <p id="caret-p" style="margin:12px 0;font-size:20px;">alpha beta gamma delta</p>
  <div id="hint-box">
    <button type="button">B0</button><button type="button">B1</button>
    <button type="button">B2</button><button type="button">B3</button>
    <button type="button">B4</button><button type="button">B5</button>
    <button type="button" id="hint-aswe" onclick="window.__asweClicked=1;">TargetBtn</button>
    <button type="button">B7</button><button type="button">B8</button>
    <button type="button">B9</button><button type="button">B10</button>
    <button type="button">B11</button><button type="button">B12</button>
    <button type="button">B13</button>
  </div>
  <p><input id="dt" type="date" value="2026-01-01" style="width:220px;height:40px;font-size:18px;"></p>
  <p><input id="fileinp" type="file" style="width:260px;height:40px;font-size:18px;"></p>
  <div style="height:3000px;">Tall parity content</div>
  <script>
    window.__dtChanged = false;
    window.__fileContent = null;
    document.getElementById('dt').addEventListener('change', function() { window.__dtChanged = true; });
    document.getElementById('fileinp').addEventListener('change', function(e) {
      var f = e.target.files && e.target.files[0];
      if (!f) { window.__fileContent = 'none'; return; }
      var r = new FileReader();
      r.onload = function() { window.__fileContent = r.result; };
      r.readAsText(f);
    });
  </script>
</body>
</html>
HTML

printf '%s' 'ECEF_EWM_UPLOAD_OK' > "$OUT/www/upload.txt"
cat > "$OUT/www/tls.html" <<'HTML'
<!doctype html><html><head><meta charset="utf-8"><title>TLS OK</title></head><body><div id="ok">secure</div></body></html>
HTML

cat > "$OUT/www/oauth.html" <<'HTML'
<!doctype html>
<html>
<head><meta charset="utf-8"><title>Ecef EWM OAuth</title></head>
<body style="margin:20px;background:#ffffff;color:#000;font-family:sans-serif;">
  <button id="oauth-btn" style="position:fixed;left:20px;top:20px;width:180px;height:60px;"
          onclick="window.open('/oauth-popup.html','oauthPop','width=480,height=360')">Login</button>
  <script>
    window.__oauthToken = null;
    window.addEventListener('message', function(e) { window.__oauthToken = e.data; });
  </script>
</body>
</html>
HTML

cat > "$OUT/www/oauth-popup.html" <<'HTML'
<!doctype html>
<html>
<head><meta charset="utf-8"><title>OAuth Popup</title></head>
<body style="margin:20px;background:#eef;color:#000;font-family:sans-serif;">
  <button id="auth-ok" style="position:fixed;left:20px;top:20px;width:180px;height:60px;"
          onclick="if(window.opener){window.opener.postMessage('oauth-ok-777','*');}window.close();">Approve</button>
</body>
</html>
HTML

HAVE_VIDEO=0
if command -v ffmpeg >/dev/null 2>&1; then
  if ffmpeg -nostdin -y -f lavfi -i "testsrc=duration=6:size=640x360:rate=30" \
      -c:v libvpx -b:v 500k -an "$OUT/www/test.webm" >>"$LOG" 2>&1; then
    cat > "$OUT/www/video.html" <<'HTML'
<!doctype html>
<html>
<head><meta charset="utf-8"><title>Ecef EWM Video</title>
<style>html,body{margin:0;padding:0;width:100%;height:100%;background:#000;overflow:hidden}
video{width:100vw;height:100vh;object-fit:fill;display:block}</style></head>
<body><video id="v" src="/test.webm" autoplay muted loop playsinline></video></body>
</html>
HTML
    HAVE_VIDEO=1
  fi
fi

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

TLS_CERT=""
TLS_KEY=""
if command -v openssl >/dev/null 2>&1; then
  if openssl req -x509 -newkey rsa:2048 -keyout "$OUT/www/key.pem" -out "$OUT/www/cert.pem" \
      -days 2 -nodes -subj "/CN=127.0.0.1" >>"$LOG" 2>&1; then
    TLS_CERT="$OUT/www/cert.pem"
    TLS_KEY="$OUT/www/key.pem"
  fi
fi

cat > "$OUT/server.py" <<'PY'
import base64, functools, http.server, socketserver, ssl, sys, threading

www_dir = sys.argv[1]
cert = sys.argv[2] if len(sys.argv) > 2 else ""
key = sys.argv[3] if len(sys.argv) > 3 else ""

class Srv(socketserver.ThreadingMixIn, http.server.HTTPServer):
    allow_reuse_address = True
    daemon_threads = True

class H(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        if self.path == "/auth":
            hdr = self.headers.get("Authorization", "")
            want = "Basic " + base64.b64encode(b"alice:s3cr3t").decode()
            if hdr == want:
                b = b"<!doctype html><html><head><title>Auth OK</title></head><body><div id=who>alice</div></body></html>"
                self.send_response(200)
                self.send_header("Content-Type", "text/html")
                self.send_header("Content-Length", str(len(b)))
                self.end_headers()
                self.wfile.write(b)
            else:
                b = b"<!doctype html><html><head><title>Auth Required</title></head><body>denied</body></html>"
                self.send_response(401)
                self.send_header("WWW-Authenticate", 'Basic realm="EcefRealm"')
                self.send_header("Content-Type", "text/html")
                self.send_header("Content-Length", str(len(b)))
                self.end_headers()
                self.wfile.write(b)
            return
        super().do_GET()

handler = functools.partial(H, directory=www_dir)
http_srv = Srv(("127.0.0.1", 0), handler)
https_port = 0
if cert and key:
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(certfile=cert, keyfile=key)
    class HttpsSrv(Srv):
        def finish_request(self, request, client_address):
            try:
                tls_sock = ctx.wrap_socket(request, server_side=True)
            except OSError:
                return
            super().finish_request(tls_sock, client_address)
    https_srv = HttpsSrv(("127.0.0.1", 0), handler)
    https_port = https_srv.server_address[1]
    threading.Thread(target=https_srv.serve_forever, daemon=True).start()

with open(sys.argv[4], "w") as f:
    f.write(f"{http_srv.server_address[1]}:{https_port}\n")
http_srv.serve_forever()
PY

python3 -u "$OUT/server.py" "$OUT/www" "$TLS_CERT" "$TLS_KEY" "$OUT/ports" >>"$LOG" 2>&1 &
HPID=$!
PORT=""
HTTPS_PORT="0"
for _ in $(seq 50); do
  if [ -s "$OUT/ports" ]; then
    PORTS_VAL="$(cat "$OUT/ports")"
    PORT="${PORTS_VAL%%:*}"
    HTTPS_PORT="${PORTS_VAL#*:}"
    break
  fi
  sleep 0.1
done
[ -n "$PORT" ] || { echo "FAIL ewm-http-server could not start local HTTP server" | tee -a "$RESULT"; exit 1; }
URL="http://127.0.0.1:$PORT/index.html"
VIDEO_URL=""
if [ "$HAVE_VIDEO" = "1" ]; then
  VIDEO_URL="http://127.0.0.1:$PORT/video.html"
fi
TLS_URL=""
if [ "${HTTPS_PORT:-0}" != "0" ]; then
  TLS_URL="https://127.0.0.1:$HTTPS_PORT/tls.html"
fi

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
  -l ewm -l ecef -l ewm-real \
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
  echo "FAIL ewm-daemon-start EWM ($EWM_WS) did not become ready (see $LOG)" | tee -a "$RESULT"
  exit 1
fi

if [ -n "${ECEF_EWM_SOAK_SECS:-}" ]; then
  timeout $(( ECEF_EWM_SOAK_SECS + 120 )) "$EWM_EMACSCLIENT" -s "$RUN_DIR/emacs/$SOCK" --eval \
    "(progn (require 'ewm-soak) (ecef-ewm-soak-run \"$OUT\" \"$RESULT\" \"$URL\" $ECEF_EWM_SOAK_SECS \"$VIDEO_URL\"))" >>"$LOG" 2>&1 || true
else
  timeout 210 "$EWM_EMACSCLIENT" -s "$RUN_DIR/emacs/$SOCK" --eval \
    "(ecef-ewm-real-run \"$OUT\" \"$RESULT\" \"$URL\" \"$VIDEO_URL\" \"$TLS_URL\")" >>"$LOG" 2>&1 || true
fi

if grep -q "no trigger event for menu popup" "$LOG"; then
  echo "FAIL ewm-no-gtk-menu-warning found Gtk-WARNING in $LOG" >> "$RESULT"
else
  echo "PASS ewm-no-gtk-menu-warning" >> "$RESULT"
fi

echo "==== ewm-real ($EWM_WS) results ===="
cat "$RESULT"
if grep -q '^FAIL' "$RESULT" || ! grep -q '^PASS' "$RESULT"; then
  exit 1
fi
exit 0
