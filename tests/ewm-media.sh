#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# EWM Wayland VA-API video pixel-correctness & flicker verification (PGTK & pwayl).
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJ="$(dirname "$TEST_DIR")"
OUT="${ECEF_TEST_OUT_DIR:-/tmp/ecef-ewm-media-$$}"
RESULT="$OUT/ewm-media.result"
LOG="$OUT/ewm-media.log"
EWM_CACHE="${ECEF_EWM_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/ecef-test-elpa/ewm}"
EWM_SRC="$EWM_CACHE/src"
SO="$EWM_SRC/compositor/target/debug/libewm_core.so"

mkdir -p "$OUT"
: > "$RESULT"
: > "$LOG"

skip() {
  echo "SKIP ewm-media $1" | tee -a "$RESULT"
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
command -v ffmpeg >/dev/null 2>&1 || skip "ffmpeg not installed"
python3 -c "import PIL" 2>/dev/null || skip "Pillow not installed"

RUN_DIR="$OUT/run"
mkdir -p "$RUN_DIR" "$OUT/home" "$OUT/xdg/data" "$OUT/xdg/cache" "$OUT/xdg/config" "$OUT/xdg/state" "$OUT/www"
chmod 700 "$RUN_DIR"
SOCK="ecef-ewm-media-$$"
TAG="ecef-ewm-media-$$-$(date +%s)"

python3 "$TEST_DIR/video_pixels.py" generate --out-dir "$OUT/www" --clips h264-1080p60 >>"$LOG" 2>&1

cat > "$OUT/www/video-h264.html" <<'HTML'
<!doctype html>
<html>
<head><meta charset='utf-8'><title>EWM Video Pixels</title></head>
<body style='margin:0;padding:0;overflow:hidden;background:#000;'>
<video id='v' src='/h264-1080p60.mp4' autoplay muted playsinline loop
       style='position:fixed;left:0;top:0;width:100vw;height:100vh;object-fit:fill;background:#000;'></video>
<canvas id='c' width='320' height='180' style='display:none;'></canvas>
<script>
const v = document.getElementById('v');
const c = document.getElementById('c');
const ctx = c.getContext('2d', { willReadFrequently: true });
window.__vp = { frames: 0, w: 0, h: 0, t: 0, err: null, powerEfficient: null };
v.addEventListener('error', () => { window.__vp.err = v.error ? v.error.code : 'err'; });
if (navigator.mediaCapabilities) {
  navigator.mediaCapabilities.decodingInfo({
    type: 'file',
    video: { contentType: 'video/mp4; codecs="avc1.64002a"',
             width: 1920, height: 1080, bitrate: 2000000, framerate: 60 }
  }).then(r => { window.__vp.powerEfficient = !!r.powerEfficient; })
    .catch(() => { window.__vp.powerEfficient = false; });
}
function onFrame() {
  window.__vp.frames++;
  window.__vp.w = v.videoWidth;
  window.__vp.h = v.videoHeight;
  window.__vp.t = v.currentTime;
  v.requestVideoFrameCallback(onFrame);
}
v.requestVideoFrameCallback(onFrame);
window.__seekRes = null;
window.__seekTo = function(target) {
  window.__seekRes = null;
  const dest = Math.min(target, Math.max(0.2, (isFinite(v.duration) ? v.duration : 5.0) - 0.5));
  let framesAfter = 0;
  function done() {
    window.__seekRes = { ok: true, t: v.currentTime, framesAfter: framesAfter };
  }
  function waitFrames() {
    framesAfter++;
    if (framesAfter >= 3) done();
    else v.requestVideoFrameCallback(waitFrames);
  }
  const onSeeked = () => {
    v.removeEventListener('seeked', onSeeked);
    if (v.paused) { const p = v.play(); if (p && p.catch) p.catch(() => {}); }
    v.requestVideoFrameCallback(waitFrames);
  };
  v.addEventListener('seeked', onSeeked);
  v.currentTime = dest;
};
window.__sampleCanvas = function() {
  const W = 320, H = 180;
  ctx.drawImage(v, 0, 0, W, H);
  const data = ctx.getImageData(0, 0, W, H).data;
  function stats(nx0, ny0, nx1, ny1) {
    const x0 = Math.floor(nx0 * W), x1 = Math.floor(nx1 * W);
    const y0 = Math.floor(ny0 * H), y1 = Math.floor(ny1 * H);
    let sr = 0, sg = 0, sb = 0, n = 0;
    for (let y = y0; y < y1; y++)
      for (let x = x0; x < x1; x++) {
        const i = (y * W + x) * 4;
        sr += data[i]; sg += data[i + 1]; sb += data[i + 2]; n++;
      }
    const mr = sr / n, mg = sg / n, mb = sb / n;
    let vr = 0, vg = 0, vb = 0;
    for (let y = y0; y < y1; y++)
      for (let x = x0; x < x1; x++) {
        const i = (y * W + x) * 4;
        vr += (data[i] - mr) ** 2; vg += (data[i + 1] - mg) ** 2; vb += (data[i + 2] - mb) ** 2;
      }
    return { mean: [mr, mg, mb], std: [Math.sqrt(vr/n), Math.sqrt(vg/n), Math.sqrt(vb/n)] };
  }
  const exp = { TL: [235, 30, 30], TR: [30, 220, 30], BL: [30, 60, 235], BR: [235, 220, 30] };
  const boxes = { TL: [0.10, 0.10, 0.40, 0.35], TR: [0.60, 0.10, 0.90, 0.35],
                  BL: [0.10, 0.65, 0.40, 0.90], BR: [0.60, 0.65, 0.90, 0.90] };
  const failures = [];
  for (const k of Object.keys(boxes)) {
    const st = stats(...boxes[k]);
    const diff = Math.max(Math.abs(st.mean[0]-exp[k][0]), Math.abs(st.mean[1]-exp[k][1]), Math.abs(st.mean[2]-exp[k][2]));
    const ms = Math.max(st.std[0], st.std[1], st.std[2]);
    if (diff > 40) failures.push(k + ':diff=' + diff.toFixed(1));
    if (ms > 22) failures.push(k + ':std=' + ms.toFixed(1));
  }
  const bx0 = 0.18, bx1 = 0.82, by0 = 0.44, by1 = 0.56, bw = (bx1 - bx0) / 8;
  let code = 0;
  for (let b = 0; b < 8; b++) {
    const st = stats(bx0 + (b + 0.25) * bw, by0 + 0.25 * (by1 - by0),
                     bx0 + (b + 0.75) * bw, by0 + 0.75 * (by1 - by0));
    const luma = 0.299 * st.mean[0] + 0.587 * st.mean[1] + 0.114 * st.mean[2];
    if (luma >= 165) code = (code << 1) | 1;
    else if (luma <= 95) code = (code << 1) | 0;
    else { code = (code << 1) | (luma >= 130 ? 1 : 0); failures.push('bit' + b + '=' + Math.round(luma)); }
  }
  if (code === 0) failures.push('barcode=0');
  return { ok: failures.length === 0, barcode: code, w: window.__vp.w, h: window.__vp.h, failures: failures };
};
</script></body></html>
HTML

make_tab() {
  local file="$1" title="$2" bg="$3" fg="$4" acc="$5"
  python3 - "$file" "$title" "$bg" "$fg" "$acc" <<'PY'
import sys
fn, title, bg, fg, acc = sys.argv[1:6]
cells = "".join(f"<div class='c'>{title} Card {i}</div>" for i in range(1, 25))
open(fn, "w").write(
    f"<!doctype html><html><head><meta charset=utf-8><title>{title}</title><style>"
    f"html,body{{margin:0;padding:12px;background:{bg};color:{fg};font:16px sans-serif}}"
    f".h{{padding:10px 14px;background:{acc};color:#fff;font-weight:700;margin-bottom:10px;border-radius:6px}}"
    f".g{{display:grid;grid-template-columns:repeat(4,1fr);gap:10px}}"
    f".c{{padding:22px 10px;border:3px solid {acc};border-radius:6px;background:rgba(255,255,255,0.12);font-weight:700}}"
    f"</style></head><body><div class='h'>{title}</div><div class='g'>{cells}</div>"
    f"<script>window._tabReady=true;</script></body></html>"
)
PY
}
make_tab "$OUT/www/tab-a.html" "EWM ALPHA" "#7f1d1d" "#fef2f2" "#ef4444"
make_tab "$OUT/www/tab-b.html" "EWM BETA" "#1b4332" "#d8f3dc" "#40916c"
make_tab "$OUT/www/tab-c.html" "EWM GAMMA" "#1d3557" "#f1faee" "#e63946"

cat > "$OUT/srv.py" <<'PY'
import http.server, os, socket, socketserver, struct, sys, threading

sys.path.insert(0, sys.argv[3])
from video_pixels import make_range_handler

def stun_loop(sock):
    while True:
        try:
            data, addr = sock.recvfrom(2048)
        except OSError:
            break
        if len(data) >= 20 and data[0:2] == b'\x00\x01' and data[4:8] == b'\x21\x12\xa4\x42':
            txid = data[8:20]
            ip_int = int.from_bytes(socket.inet_aton(addr[0]), 'big')
            hdr = struct.pack('!HHI12s', 0x0101, 12, 0x2112A442, txid)
            attr = struct.pack('!HHBBHI', 0x0020, 8, 0, 1,
                               addr[1] ^ 0x2112, ip_int ^ 0x2112A442)
            sock.sendto(hdr + attr, addr)

stun = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
stun.bind(('127.0.0.1', 0))
threading.Thread(target=stun_loop, args=(stun,), daemon=True).start()

class Srv(socketserver.ThreadingMixIn, http.server.HTTPServer):
    allow_reuse_address = True
    daemon_threads = True

s = Srv(('127.0.0.1', 0), make_range_handler(sys.argv[1]))
with open(sys.argv[2], 'w') as f:
    f.write(f"{s.server_address[1]} {stun.getsockname()[1]}\n")
s.serve_forever()
PY

EPID=""
HPID=""
PA_M1=""
PA_M2=""
PA_M3=""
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
  for m in "$PA_M3" "$PA_M2" "$PA_M1"; do
    [ -n "$m" ] && [ -n "${PULSE_SRV:-}" ] && PULSE_SERVER="$PULSE_SRV" pactl unload-module "$m" >/dev/null 2>&1 || true
  done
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

# Always use a private PipeWire + WirePlumber + pipewire-pulse rig (never
# connect to the user's real /run/user/<uid>/pulse/native).
_AUDIO_OWNED=0
_AUDIO_ROOT=""
PULSE_SRV=""
PW_RDIR=""
if _AUDIO_EXPORTS="$(python3 "$TEST_DIR/test_isolation.py" audio-start --reuse 2>/dev/null)"; then
  eval "$_AUDIO_EXPORTS"
  _AUDIO_OWNED="${ECEF_PRIVATE_AUDIO_OWNED:-0}"
  _AUDIO_ROOT="${ECEF_PRIVATE_AUDIO_ROOT:-}"
  PULSE_SRV="${PULSE_SERVER:-}"
  PW_RDIR="${PIPEWIRE_RUNTIME_DIR:-}"
fi
OUT_SINK="ewm_media_out_$$"
MIC_SINK="ewm_media_mic_$$"
MIC_SRC="ewm_media_micsrc_$$"
AUDIO_READY=0
if [ -n "$PULSE_SRV" ] && command -v pactl >/dev/null 2>&1 && command -v parec >/dev/null 2>&1; then
  PA_M1="$(PULSE_SERVER="$PULSE_SRV" pactl load-module module-null-sink "sink_name=$OUT_SINK" 2>/dev/null || true)"
  PA_M2="$(PULSE_SERVER="$PULSE_SRV" pactl load-module module-null-sink "sink_name=$MIC_SINK" 2>/dev/null || true)"
  if [ -n "$PA_M1" ] && [ -n "$PA_M2" ]; then
    PA_M3="$(PULSE_SERVER="$PULSE_SRV" pactl load-module module-remap-source "master=${MIC_SINK}.monitor" "source_name=$MIC_SRC" 2>/dev/null || true)"
    [ -n "$PA_M3" ] && AUDIO_READY=1
  fi
fi

python3 -u "$OUT/srv.py" "$OUT/www" "$OUT/srv.ports" "$TEST_DIR" >>"$LOG" 2>&1 &
HPID=$!
PORT=""
STUN_PORT=""
for _ in $(seq 50); do
  if [ -s "$OUT/srv.ports" ]; then
    read -r PORT STUN_PORT < "$OUT/srv.ports" || true
  fi
  [ -n "$PORT" ] && [ -n "$STUN_PORT" ] && break
  sleep 0.1
done
[ -n "$PORT" ] && [ -n "$STUN_PORT" ] || { echo "FAIL ewm-media-http could not start HTTP+STUN server" | tee -a "$RESULT"; exit 1; }
BASE_URL="http://127.0.0.1:$PORT"

cat > "$OUT/www/cam.html" <<'HTML'
<!doctype html>
<html>
<head><meta charset='utf-8'><title>EWM Camera Test</title></head>
<body style='margin:0;padding:0;overflow:hidden;background:#000;'>
<video id='camv' autoplay muted playsinline
       style='position:fixed;left:0;top:0;width:100vw;height:100vh;object-fit:fill;background:#000;'></video>
<canvas id='camc' width='320' height='180' style='display:none;'></canvas>
<script>
const camV = document.getElementById('camv');
const camC = document.getElementById('camc');
const camCtx = camC.getContext('2d', { willReadFrequently: true });
window.__camStreams = [];

function sampleVideoFrame(videoEl) {
  const W = 320, H = 180;
  camCtx.drawImage(videoEl, 0, 0, W, H);
  const data = camCtx.getImageData(0, 0, W, H).data;
  function stats(nx0, ny0, nx1, ny1) {
    const x0 = Math.floor(nx0 * W), x1 = Math.floor(nx1 * W);
    const y0 = Math.floor(ny0 * H), y1 = Math.floor(ny1 * H);
    let sr = 0, sg = 0, sb = 0, n = 0;
    for (let y = y0; y < y1; y++)
      for (let x = x0; x < x1; x++) {
        const i = (y * W + x) * 4;
        sr += data[i]; sg += data[i + 1]; sb += data[i + 2]; n++;
      }
    const mr = sr / n, mg = sg / n, mb = sb / n;
    let vr = 0, vg = 0, vb = 0;
    for (let y = y0; y < y1; y++)
      for (let x = x0; x < x1; x++) {
        const i = (y * W + x) * 4;
        vr += (data[i] - mr) ** 2; vg += (data[i + 1] - mg) ** 2; vb += (data[i + 2] - mb) ** 2;
      }
    return { mean: [mr, mg, mb], std: [Math.sqrt(vr/n), Math.sqrt(vg/n), Math.sqrt(vb/n)] };
  }
  const exp = { TL: [235, 30, 30], TR: [30, 220, 30], BL: [30, 60, 235], BR: [235, 220, 30] };
  const boxes = { TL: [0.08, 0.08, 0.38, 0.35], TR: [0.62, 0.08, 0.92, 0.35],
                  BL: [0.08, 0.65, 0.38, 0.92], BR: [0.62, 0.65, 0.92, 0.92] };
  const failures = [];
  for (const k of Object.keys(boxes)) {
    const st = stats(...boxes[k]);
    const diff = Math.max(Math.abs(st.mean[0]-exp[k][0]), Math.abs(st.mean[1]-exp[k][1]), Math.abs(st.mean[2]-exp[k][2]));
    const ms = Math.max(st.std[0], st.std[1], st.std[2]);
    if (diff > 55) failures.push(k + ':diff=' + diff.toFixed(1));
    if (ms > 30) failures.push(k + ':std=' + ms.toFixed(1));
  }
  // Center white bar centroid across x=[0.09..0.91], y=[0.44..0.56]
  const y0 = Math.floor(0.45 * H), y1 = Math.floor(0.55 * H);
  const x0 = Math.floor(0.10 * W), x1 = Math.floor(0.90 * W);
  let wx = 0, wsum = 0;
  for (let y = y0; y < y1; y++)
    for (let x = x0; x < x1; x++) {
      const i = (y * W + x) * 4;
      const l = 0.299 * data[i] + 0.587 * data[i + 1] + 0.114 * data[i + 2];
      if (l > 160) { wx += x * l; wsum += l; }
    }
  if (wsum <= 0) failures.push('nobar');
  return { ok: failures.length === 0, barX: wsum > 0 ? Math.round(wx / wsum) : -1, failures: failures };
}

async function countFrames(track, ms, targetVideo) {
  const v = targetVideo || document.createElement('video');
  v.muted = true; v.playsInline = true;
  v.srcObject = new MediaStream([track]);
  await v.play();
  let n = 0, w = 0, h = 0, run = true;
  const cb = (now, meta) => { n++; w = meta.width; h = meta.height; if (run) v.requestVideoFrameCallback(cb); };
  v.requestVideoFrameCallback(cb);
  await new Promise(r => setTimeout(r, ms));
  run = false;
  const px1 = sampleVideoFrame(v);
  await new Promise(r => setTimeout(r, 280));
  const px2 = sampleVideoFrame(v);
  if (!targetVideo) { v.pause(); v.srcObject = null; }
  return { frames: n, w: w, h: h, px1: px1, px2: px2 };
}

async function getDevId() {
  let d = await navigator.mediaDevices.enumerateDevices();
  if (!d.some(x => x.kind === 'videoinput' && x.label)) {
    const s = await navigator.mediaDevices.getUserMedia({ video: true });
    s.getTracks().forEach(t => t.stop());
    d = await navigator.mediaDevices.enumerateDevices();
  }
  const m = d.find(x => x.kind === 'videoinput');
  return m ? m.deviceId : undefined;
}

window.stopCam = function() {
  for (const s of window.__camStreams) s.getTracks().forEach(t => t.stop());
  window.__camStreams = [];
  camV.pause(); camV.srcObject = null;
  return true;
};

window.runSingle = async function(w, h) {
  window.__cam = null;
  window.stopCam();
  try {
    const id = await getDevId();
    const s = await navigator.mediaDevices.getUserMedia({
      video: { deviceId: id ? { exact: id } : undefined, width: w, height: h }
    });
    window.__camStreams.push(s);
    const f = await countFrames(s.getVideoTracks()[0], 1400, camV);
    window.__cam = { ok: true, ...f };
  } catch (e) {
    window.__cam = { ok: false, err: e.name + ': ' + e.message };
  }
};

window.runConcurrent = async function() {
  window.__cam = null;
  window.stopCam();
  try {
    const id = await getDevId();
    const c = id ? { exact: id } : undefined;
    const [s1, s2] = await Promise.all([
      navigator.mediaDevices.getUserMedia({ video: { deviceId: c, width: 640, height: 360 } }),
      navigator.mediaDevices.getUserMedia({ video: { deviceId: c, width: 1280, height: 720 } })
    ]);
    window.__camStreams.push(s1, s2);
    const [f1, f2] = await Promise.all([
      countFrames(s1.getVideoTracks()[0], 1400, null),
      countFrames(s2.getVideoTracks()[0], 1400, null)
    ]);
    window.stopCam();
    window.__cam = { ok: true, a: f1, b: f2 };
  } catch (e) {
    window.__cam = { ok: false, err: e.name + ': ' + e.message };
  }
};
</script></body></html>
HTML

cat > "$OUT/www/webrtc.html" <<HTML
<!doctype html><html><head><meta charset='utf-8'><title>EWM WebRTC Test</title></head>
<body style='margin:0'>
<canvas id='src' width='160' height='120'></canvas>
<video id='dst' width='160' height='120' autoplay muted playsinline></video>
<script>
window.__freezeCount = 0;
document.addEventListener('freeze', () => { window.__freezeCount++; });
window.startLoopback = async function() {
  const res = {
    pc1: null, pc2: null, dcMsg: null, framesDecoded: 0, rvfc: 0,
    videoWidth: 0, err: null, ready: false,
    bgHideAt: 0, bgEchoTimes: [], bgFrameSamples: []
  };
  window.__rtc = res;
  const canvas = document.getElementById('src');
  const ctx = canvas.getContext('2d');
  const video = document.getElementById('dst');
  let frameN = 0, running = true;
  function draw() {
    if (!running) return;
    frameN++;
    ctx.fillStyle = '#182438';
    ctx.fillRect(0, 0, 160, 120);
    ctx.fillStyle = '#ff6b35';
    ctx.fillRect((frameN * 5) % 120, 30, 40, 40);
  }
  draw();
  const tickBlob = new Blob(['setInterval(() => postMessage(1), 40);'], {type: 'application/javascript'});
  const tickUrl = URL.createObjectURL(tickBlob);
  const ticker = new Worker(tickUrl);
  let tickN = 0;
  if (video.requestVideoFrameCallback) {
    const onVf = () => { res.rvfc++; if (running) video.requestVideoFrameCallback(onVf); };
    video.requestVideoFrameCallback(onVf);
  }
  let pc1, pc2, dc, localStream, bgSeq = 0;
  window.markHide = function() {
    window.__freezeCount = 0;
    res.bgHideAt = Date.now();
    res.bgEchoTimes = [];
    res.bgFrameSamples = [];
    return res.bgHideAt;
  };
  window.getBgReport = function() {
    const tShow = Date.now();
    const afterFreeze = res.bgEchoTimes.filter(t => t >= res.bgHideAt + 250 && t <= tShow);
    const frameSamples = res.bgFrameSamples.filter(s => s.t >= res.bgHideAt + 200 && s.t <= tShow);
    const minF = frameSamples.length ? frameSamples[0].f : 0;
    const maxF = frameSamples.length ? frameSamples[frameSamples.length - 1].f : 0;
    return {
      hiddenMs: tShow - res.bgHideAt,
      echoCountAfterFreeze: afterFreeze.length,
      frameDeltaWhileHidden: maxF - minF,
      freezeCount: window.__freezeCount
    };
  };
  window.stopLoopback = function() {
    running = false;
    ticker.terminate();
    URL.revokeObjectURL(tickUrl);
    if (pc1) pc1.close();
    if (pc2) pc2.close();
    if (localStream) {
      try { localStream.getTracks().forEach(t => t.stop()); } catch (e) {}
    }
    if (video) {
      try {
        if (video.srcObject) {
          video.srcObject.getTracks().forEach(t => t.stop());
          video.srcObject = null;
        }
        video.pause();
      } catch (e) {}
    }
    return true;
  };
  try {
    ticker.onmessage = () => { if (running) draw(); };
    const stream = localStream = canvas.captureStream(30);
    const cfg = {iceServers: [{urls: 'stun:127.0.0.1:$STUN_PORT'}]};
    pc1 = new RTCPeerConnection(cfg);
    pc2 = new RTCPeerConnection(cfg);
    pc1.onicecandidate = e => { if (e.candidate) pc2.addIceCandidate(e.candidate).catch(() => {}); };
    pc2.onicecandidate = e => { if (e.candidate) pc1.addIceCandidate(e.candidate).catch(() => {}); };
    pc2.ontrack = e => {
      if (!video.srcObject) video.srcObject = new MediaStream();
      video.srcObject.addTrack(e.track);
      video.play().catch(() => {});
    };
    const dcDone = new Promise(resolve => {
      pc2.ondatachannel = ev => { ev.channel.onmessage = m => ev.channel.send('echo:' + m.data); };
      dc = pc1.createDataChannel('test');
      dc.onopen = () => dc.send('hello-ecef');
      dc.onmessage = m => {
        if (!res.dcMsg) { res.dcMsg = m.data; resolve(); }
        else if (res.bgHideAt > 0) res.bgEchoTimes.push(Date.now());
      };
    });
    for (const t of stream.getTracks()) pc1.addTrack(t, stream);
    const offer = await pc1.createOffer();
    await pc1.setLocalDescription(offer);
    await pc2.setRemoteDescription(offer);
    const answer = await pc2.createAnswer();
    await pc2.setLocalDescription(answer);
    await pc1.setRemoteDescription(answer);
    await Promise.race([dcDone, new Promise((_, rej) => setTimeout(() => rej(new Error('dc timeout')), 10000))]);
    await new Promise(r => setTimeout(r, 900));
    res.pc1 = pc1.iceConnectionState;
    res.pc2 = pc2.iceConnectionState;
    res.videoWidth = video.videoWidth;
    const stats = await pc2.getStats();
    stats.forEach(s => { if (s.type === 'inbound-rtp' && s.kind === 'video') res.framesDecoded = Math.max(res.framesDecoded, s.framesDecoded || 0); });
    ticker.onmessage = () => {
      if (!running) return;
      tickN++;
      draw();
      if (res.bgHideAt > 0) {
        if (tickN % 2 === 0 && dc && dc.readyState === 'open') dc.send('bg-' + (++bgSeq));
        if (tickN % 3 === 0 && pc2) {
          pc2.getStats().then(st => {
            let fd = 0;
            st.forEach(s => { if (s.type === 'inbound-rtp' && s.kind === 'video') fd = Math.max(fd, s.framesDecoded || 0); });
            res.bgFrameSamples.push({t: Date.now(), f: fd});
          }).catch(() => {});
        }
      }
    };
    res.ready = true;
  } catch (e) {
    res.err = e.name + ': ' + e.message;
    res.ready = true;
  }
};
</script></body></html>
HTML

cat > "$OUT/www/idle.html" <<'HTML'
<!doctype html><html><head><meta charset='utf-8'><title>EWM Idle Page</title></head>
<body><h1>Idle</h1>
<script>
window.__freezeCount = 0;
document.addEventListener('freeze', () => { window.__freezeCount++; });
</script></body></html>
HTML

cat > "$OUT/www/audio.html" <<'HTML'
<!doctype html><html><head><meta charset='utf-8'><title>EWM Audio Test</title></head>
<body style='margin:0'>
<button id='play-tone' style='position:fixed;inset:0;width:100vw;height:100vh;font-size:24px'>Play 440Hz</button>
<script>
let ctx = null, osc = null;
window.__audioRunning = false;
document.getElementById('play-tone').addEventListener('click', () => {
  if (window.__audioRunning) return;
  ctx = new AudioContext();
  osc = ctx.createOscillator();
  const g = ctx.createGain();
  osc.type = 'sine'; osc.frequency.value = 440; g.gain.value = 0.4;
  osc.connect(g); g.connect(ctx.destination);
  osc.start();
  if (ctx.state === 'suspended') ctx.resume();
  window.__audioRunning = true;
});
window.stopTone = () => {
  try { if (osc) osc.stop(); } catch (e) {}
  try { if (ctx) ctx.close(); } catch (e) {}
  osc = null; ctx = null; window.__audioRunning = false;
  return true;
};
</script></body></html>
HTML

cat > "$OUT/www/mic.html" <<'HTML'
<!doctype html><html><head><meta charset='utf-8'><title>EWM Mic Test</title></head>
<body style='margin:0'>
<button id='btn-mic' style='position:fixed;inset:0;width:100vw;height:100vh;font-size:24px'>Start Mic</button>
<script>
window.__mic = null;
document.getElementById('btn-mic').addEventListener('click', async () => {
  window.__mic = { status: 'pending' };
  try {
    const s = await navigator.mediaDevices.getUserMedia({ audio: true });
    const ctx = new AudioContext();
    const src = ctx.createMediaStreamSource(s);
    const an = ctx.createAnalyser(); an.fftSize = 2048;
    src.connect(an);
    const tbuf = new Uint8Array(an.fftSize);
    const fbuf = new Uint8Array(an.frequencyBinCount);
    const bin440 = Math.round(440 * an.fftSize / ctx.sampleRate);
    setTimeout(() => {
      an.getByteTimeDomainData(tbuf);
      an.getByteFrequencyData(fbuf);
      let peak = 0;
      for (let i = 0; i < tbuf.length; i++) peak = Math.max(peak, Math.abs(tbuf[i] - 128));
      let m440 = 0;
      for (let b = Math.max(0, bin440 - 2); b <= Math.min(fbuf.length - 1, bin440 + 2); b++) {
        m440 = Math.max(m440, fbuf[b]);
      }
      window.__mic = { ok: true, peak: peak, m440: m440 };
      s.getTracks().forEach(t => t.stop());
      ctx.close().catch(() => {});
    }, 550);
  } catch (e) {
    window.__mic = { ok: false, err: e.name + ': ' + e.message };
  }
});
</script></body></html>
HTML

if [ "$AUDIO_READY" = "1" ]; then
  export PULSE_SINK="$OUT_SINK"
  export PULSE_SOURCE="$MIC_SRC"
fi

python3 "$TEST_DIR/test_isolation.py" clean-exec \
  --set HOME="$OUT/home" \
  --set ECEF_TEST_TAG="$TAG" \
  --set ECEF_EWM_AUDIO_READY="$AUDIO_READY" \
  --set ECEF_EWM_OUT_SINK="$OUT_SINK" \
  --set ECEF_EWM_MIC_SINK="$MIC_SINK" \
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
  -l ewm -l ecef -l ewm-media \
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
[ "$READY" = "1" ] || { echo "FAIL ewm-media-daemon EWM ($EWM_WS) did not become ready (see $LOG)" | tee -a "$RESULT"; exit 1; }

timeout 180 "$EWM_EMACSCLIENT" -s "$RUN_DIR/emacs/$SOCK" --eval \
  "(ecef-ewm-media-run \"$OUT\" \"$RESULT\" \"$BASE_URL\" \"$PROJ\")" >>"$LOG" 2>&1 || true

echo "==== ewm-media ($EWM_WS) results ===="
cat "$RESULT"
if grep -q '^FAIL' "$RESULT" || ! grep -q '^PASS' "$RESULT"; then
  exit 1
fi
exit 0
