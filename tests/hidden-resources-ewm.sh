#!/usr/bin/env bash
# End-to-end hidden/background-tab resource gate under REAL headless EWM.
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJ="$(dirname "$TEST_DIR")"
OUT="${ECEF_TEST_OUT_DIR:-/tmp/ecef-hr-ewm-$$}"
RESULT="$OUT/hidden-resources-ewm.result"
LOG="$OUT/hidden-resources-ewm.log"
EWM_CACHE="${ECEF_EWM_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/ecef-test-elpa/ewm}"
EWM_SRC="$EWM_CACHE/src"
SO="$EWM_SRC/compositor/target/debug/libewm_core.so"

mkdir -p "$OUT"
: > "$RESULT"
: > "$LOG"

skip() {
  local reason="$1"
  echo "SKIP hidden-resources-ewm $reason" | tee -a "$RESULT"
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
SOCK="ecef-hr-ewm-$$"
TAG="ecef-hr-ewm-$$-$(date +%s)"

cat > "$OUT/www/server.py" <<'PY'
import http.server, json, os, sys, threading, urllib.parse
ROOT = sys.argv[1]
LOCK = threading.Lock()
COUNTS = {}

class Handler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=ROOT, **kwargs)
    def log_message(self, fmt, *args):
        pass
    def do_GET(self):
        p = urllib.parse.urlparse(self.path)
        if p.path == '/ping':
            qs = urllib.parse.parse_qs(p.query)
            tag = (qs.get('tag') or ['default'])[0]
            with LOCK:
                COUNTS[tag] = COUNTS.get(tag, 0) + 1
            self.send_response(200)
            self.send_header('Content-Type', 'text/plain')
            self.send_header('Content-Length', '2')
            self.send_header('Cache-Control', 'no-store')
            self.end_headers()
            self.wfile.write(b'ok')
            return
        if p.path == '/counts':
            with LOCK:
                body = json.dumps(COUNTS).encode()
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.send_header('Content-Length', str(len(body)))
            self.send_header('Cache-Control', 'no-store')
            self.end_headers()
            self.wfile.write(body)
            return
        super().do_GET()

class Server(http.server.ThreadingHTTPServer):
    allow_reuse_address = True

srv = Server(('127.0.0.1', 0), Handler)
print(f'PORT={srv.server_address[1]}', flush=True)
srv.serve_forever()
PY

cat > "$OUT/www/cpu_probe.py" <<'PY'
import os, sys, time
root = int(sys.argv[1])
dur = float(sys.argv[2])
clk = os.sysconf(os.sysconf_names['SC_CLK_TCK'])

def descendants(r):
    children = {}
    for ent in os.listdir('/proc'):
        if not ent.isdigit():
            continue
        p = int(ent)
        try:
            with open(f'/proc/{p}/stat') as f:
                s = f.read()
            rp = s.rfind(')')
            ppid = int(s[rp + 2:].split()[1])
            children.setdefault(ppid, []).append(p)
        except OSError:
            pass
    out, q = [], [r]
    while q:
        cur = q.pop()
        out.append(cur)
        q.extend(children.get(cur, ()))
    return out

def proc_role(p):
    try:
        with open(f'/proc/{p}/cmdline', 'rb') as f:
            cmd = f.read().replace(b'\x00', b' ').decode('utf-8', 'replace')
        if '--type=gpu-process' in cmd:
            return 'gpu'
        if '--type=renderer' in cmd:
            return 'renderer'
    except OSError:
        pass
    return 'other'

def sample_ticks(pids):
    tot = gpu = ren = 0
    for p in pids:
        try:
            with open(f'/proc/{p}/stat') as f:
                s = f.read()
            rp = s.rfind(')')
            fields = s[rp + 2:].split()
            t = int(fields[11]) + int(fields[12])
            tot += t
            role = proc_role(p)
            if role == 'gpu':
                gpu += t
            elif role == 'renderer':
                ren += t
        except OSError:
            pass
    return tot, gpu, ren

pids0 = descendants(root)
a0, g0, r0 = sample_ticks(pids0)
t0 = time.monotonic()
time.sleep(dur)
dt = max(0.05, time.monotonic() - t0)
pids1 = descendants(root)
a1, g1, r1 = sample_ticks(pids1)
def pct(d):
    return max(0.0, 100.0 * d / (clk * dt))
print(f'{pct(a1 - a0):.2f} {pct(g1 - g0):.2f} {pct(r1 - r0):.2f}')
PY

cat > "$OUT/www/resource.html" <<'HTML'
<!doctype html><html><head><meta charset='utf-8'><title>HR Main</title>
<style>html,body{margin:0;padding:12px;font-family:sans-serif;}#box{width:64px;height:64px;background:#0a8;}</style>
</head><body><div id='box'></div><script>
const qs = new URLSearchParams(location.search);
const TAG = qs.get('tag') || 'main';
window.__raf = 0;
window.__timers = 0;
window.__freezeCount = 0;
window.__resumeCount = 0;
window.__timersAtFreeze = 0;
window.__timersAtResume = 0;
window.__rafAtFreeze = 0;
window.__rafAtResume = 0;
const box = document.getElementById('box');
function step() {
  window.__raf++;
  box.style.transform = 'translateX(' + (window.__raf % 80) + 'px)';
  requestAnimationFrame(step);
}
requestAnimationFrame(step);
setInterval(function() {
  window.__timers++;
  fetch('/ping?tag=' + encodeURIComponent(TAG) + '&n=' + window.__timers, {cache: 'no-store'}).catch(function(){});
}, 25);
document.addEventListener('freeze', function() {
  window.__freezeCount++;
  window.__timersAtFreeze = window.__timers;
  window.__rafAtFreeze = window.__raf;
});
document.addEventListener('resume', function() {
  window.__resumeCount++;
  window.__timersAtResume = window.__timers;
  window.__rafAtResume = window.__raf;
});
</script></body></html>
HTML

cat > "$OUT/www/audio.html" <<'HTML'
<!doctype html><html><head><meta charset='utf-8'><title>HR Audio</title>
<style>html,body{margin:0;padding:0;} button{display:block;width:200px;height:80px;}</style>
</head><body><button id='playbtn' onclick='window.startTone()'>Play</button><script>
window.__freezeCount = 0;
document.addEventListener('freeze', function() { window.__freezeCount++; });
window.startTone = function() {
  if (window._ac) return;
  const ac = new (window.AudioContext || window.webkitAudioContext)();
  const osc = ac.createOscillator();
  const gain = ac.createGain();
  osc.frequency.value = 440;
  gain.gain.value = 0.25;
  osc.connect(gain);
  gain.connect(ac.destination);
  osc.start();
  window._ac = ac;
  window._osc = osc;
};
window.stopTone = function() {
  if (window._osc) { try { window._osc.stop(); } catch (e) {} window._osc = null; }
  if (window._ac) { try { window._ac.close(); } catch (e) {} window._ac = null; }
};
</script></body></html>
HTML

cat > "$OUT/www/webrtc.html" <<'HTML'
<!doctype html><html><head><meta charset='utf-8'><title>HR WebRTC</title></head>
<body><script>
window.__freezeCount = 0;
window.__rtcConnected = false;
document.addEventListener('freeze', function() { window.__freezeCount++; });
let pc1 = null, pc2 = null;
(async function() {
  pc1 = new RTCPeerConnection();
  pc2 = new RTCPeerConnection();
  const dc = pc1.createDataChannel('hr');
  dc.onopen = function() { window.__rtcConnected = true; };
  pc1.onicecandidate = function(e) { if (e.candidate) pc2.addIceCandidate(e.candidate); };
  pc2.onicecandidate = function(e) { if (e.candidate) pc1.addIceCandidate(e.candidate); };
  const off = await pc1.createOffer();
  await pc1.setLocalDescription(off);
  await pc2.setRemoteDescription(off);
  const ans = await pc2.createAnswer();
  await pc2.setLocalDescription(ans);
  await pc1.setRemoteDescription(ans);
})();
window.closeRtc = function() {
  if (pc1) { try { pc1.close(); } catch (e) {} pc1 = null; }
  if (pc2) { try { pc2.close(); } catch (e) {} pc2 = null; }
};
</script></body></html>
HTML

ffmpeg -nostdin -y -loglevel error \
  -f lavfi -i "color=c=blue:s=160x120:r=30:d=12" \
  -f lavfi -i "anullsrc=r=44100:cl=stereo" \
  -shortest -c:v libvpx -b:v 200k -c:a libopus \
  "$OUT/www/clip.webm"

cat > "$OUT/www/muted-video.html" <<'HTML'
<!doctype html><html><head><meta charset='utf-8'><title>HR Muted Video</title></head>
<body>
<video id='mv' src='/clip.webm' loop autoplay playsinline width='160' height='120'></video>
<script>
window.__freezeCount = 0;
document.addEventListener('freeze', function() { window.__freezeCount++; });
window.pauseVideo = function() {
  var v = document.getElementById('mv');
  if (v) v.pause();
};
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

python3 "$OUT/www/server.py" "$OUT/www" >"$OUT/www/server.port" 2>>"$LOG" &
HPID=$!
PORT=""
for _ in $(seq 50); do
  if grep -q '^PORT=' "$OUT/www/server.port" 2>/dev/null; then
    PORT="$(sed -n 's/^PORT=//p' "$OUT/www/server.port" | head -n1)"
    break
  fi
  sleep 0.1
done
[ -n "$PORT" ] || { echo "FAIL hr-ewm-http-server could not start" | tee -a "$RESULT"; exit 1; }
BASE_URL="http://127.0.0.1:$PORT"

python3 "$TEST_DIR/test_isolation.py" clean-exec \
  --set HOME="$OUT/home" \
  --set ECEF_TEST_TAG="$TAG" \
  --set ECEF_FREEZE_DELAY_MS=2200 \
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
  -l ewm -l ecef -l hidden-resources-ewm \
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
  echo "FAIL hr-ewm-daemon-start EWM ($EWM_WS) did not become ready (see $LOG)" | tee -a "$RESULT"
  exit 1
fi

timeout 120 "$EWM_EMACSCLIENT" -s "$RUN_DIR/emacs/$SOCK" --eval \
  "(ecef-hr-ewm-run \"$OUT\" \"$RESULT\" \"$BASE_URL\")" >>"$LOG" 2>&1 || true

echo "==== hidden-resources-ewm ($EWM_WS) results ===="
cat "$RESULT"
if grep -q '^FAIL' "$RESULT" || ! grep -q '^PASS' "$RESULT"; then
  exit 1
fi
exit 0