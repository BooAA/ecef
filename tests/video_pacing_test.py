#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Regression test: ecef 1080p60 video frame-pacing & cadence vs Chrome (X11).

Generates a high-motion barcoded 1080p60 H.264 clip, plays it in
ecef (embedded in Emacs) and optionally Chrome (--ozone-platform=x11) on the
same GPU X display, records at 60 fps via ffmpeg -nostdin x11grab, decodes
every frame's checksummed barcode, and asserts cadence/stall/drop thresholds.

Exit 0 = pass, 1 = fail, 77 = skipped (no ffmpeg/libx264 or no GPU display).
"""
import argparse
import json
import os
import shutil
import signal
import socketserver
import http.server
import subprocess
import sys
import tempfile
import threading
import time
import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
ECEF_ROOT = os.path.abspath(os.path.join(HERE, ".."))
sys.path.insert(0, HERE)
import gpu_x  # noqa: E402


W, H, FPS = 1920, 1080, 60


def frame_checksum(idx: int) -> int:
    return ((idx >> 8) ^ (idx >> 4) ^ idx ^ 0xA) & 0xF


def generate_barcoded_clip(out_mp4: str, duration_s: int = 12) -> bool:
    n_frames = FPS * duration_s
    rng = np.random.default_rng(42)
    yy, xx = np.mgrid[0:H, 0:W]
    r = (np.sin(xx * 0.04) * 60 + np.cos(yy * 0.03) * 60 + 128).astype(np.int16)
    g = (np.sin((xx + yy) * 0.025) * 60 + 110).astype(np.int16)
    b = (np.cos((xx - yy) * 0.035) * 60 + 130).astype(np.int16)
    chk = (((xx // 64) ^ (yy // 64)) & 1) * 35
    grain = rng.integers(-24, 25, size=(H, W, 3), dtype=np.int16)
    base = np.clip(np.stack([r + chk, g + chk, b + chk], axis=-1) + grain, 0, 255).astype(np.uint8)

    cmd = [
        "ffmpeg", "-nostdin", "-y", "-loglevel", "error",
        "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", f"{W}x{H}", "-r", str(FPS),
        "-i", "pipe:0",
        "-c:v", "libx264", "-preset", "ultrafast", "-crf", "22",
        "-profile:v", "high", "-level:v", "4.2",
        "-pix_fmt", "yuv420p", "-g", "60", "-movflags", "+faststart",
        out_mp4,
    ]
    proc = subprocess.Popen(cmd, stdin=subprocess.PIPE)
    for idx in range(n_frames):
        frame = np.roll(np.roll(base, (idx * 17) % W, axis=1), (idx * 11) % H, axis=0).copy()
        bx = (idx * 16) % W
        frame[110:H, bx:min(W, bx + 28)] = (240, 240, 240)
        frame[12:100, 588:1284] = (16, 16, 16)
        frame[24:88, 600:648] = (255, 0, 255)
        frame[24:88, 1224:1272] = (0, 255, 255)
        code = ((idx & 0xFFF) << 4) | frame_checksum(idx)
        for bit_i in range(16):
            v = 255 if ((code >> (15 - bit_i)) & 1) else 0
            cx0 = 648 + bit_i * 36
            frame[24:88, cx0:cx0 + 36] = (v, v, v)
        proc.stdin.write(frame.tobytes())
    proc.stdin.close()
    return proc.wait() == 0 and os.path.exists(out_mp4)


def find_barcode_box(rgb: np.ndarray):
    r, g, b = rgb[:, :, 0].astype(np.int16), rgb[:, :, 1].astype(np.int16), rgb[:, :, 2].astype(np.int16)
    mag = (r > 170) & (g < 100) & (b > 170)
    cyn = (r < 100) & (g > 170) & (b > 170)
    both_rows = np.where((mag.sum(axis=1) >= 8) & (cyn.sum(axis=1) >= 8))[0]
    if len(both_rows) < 6:
        return None
    runs = np.split(both_rows, np.where(np.diff(both_rows) > 3)[0] + 1)
    best = max(runs, key=len)
    if len(best) < 6:
        return None
    y0, y1 = int(best[0]), int(best[-1]) + 1
    ym0, ym1 = y0 + max(1, (y1 - y0) // 4), y1 - max(1, (y1 - y0) // 4)
    mag_cols = np.where(mag[ym0:ym1, :].mean(axis=0) > 0.5)[0]
    cyn_cols = np.where(cyn[ym0:ym1, :].mean(axis=0) > 0.5)[0]
    if len(mag_cols) < 4 or len(cyn_cols) < 4:
        return None
    return (y0, y1, int(mag_cols[-1]) + 1, int(cyn_cols[0]))


def decode_frame(rgb: np.ndarray, box):
    y0, y1, xs, xe = box
    ym0, ym1 = y0 + max(1, (y1 - y0) // 4), y1 - max(1, (y1 - y0) // 4)
    span = xe - xs
    if span < 32 or ym1 <= ym0:
        return None
    lumas = []
    for b in range(16):
        cx0 = int(round(xs + (b + 0.25) * span / 16.0))
        cx1 = max(cx0 + 1, int(round(xs + (b + 0.75) * span / 16.0)))
        lumas.append(float(rgb[ym0:ym1, cx0:cx1, :].mean()))
    lo, hi = min(lumas), max(lumas)
    thresh = (lo + hi) * 0.5 if (hi - lo) > 40.0 else 127.5
    code = 0
    for luma in lumas:
        code = (code << 1) | (1 if luma >= thresh else 0)
    idx, csum = (code >> 4) & 0xFFF, code & 0xF
    return idx if csum == frame_checksum(idx) else None


def analyze_mp4(mp4_path: str):
    proc = subprocess.Popen(
        ["ffmpeg", "-nostdin", "-v", "error", "-i", mp4_path,
         "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"],
        stdout=subprocess.PIPE,
    )
    frame_bytes = W * H * 3
    box = None
    srcs = []
    while True:
        buf = proc.stdout.read(frame_bytes)
        if len(buf) < frame_bytes:
            break
        rgb = np.frombuffer(buf, dtype=np.uint8).reshape((H, W, 3))
        if box is None:
            box = find_barcode_box(rgb)
        val = decode_frame(rgb, box) if box else None
        if val is None:
            box = find_barcode_box(rgb)
            val = decode_frame(rgb, box) if box else None
        srcs.append(val)
    proc.wait()

    # Trim first 60 and last 30 frames for steady state
    steady = [s for s in srcs[60:-30] if s is not None]
    if len(steady) < 60:
        return {"error": f"only {len(steady)} decoded steady frames"}
    n_ok = n_rep = n_skip = 0
    rep_runs = []
    cur_rep = 0
    for a, b in zip(steady, steady[1:]):
        d = b - a
        if d < -500:
            continue
        if d == 1:
            n_ok += 1
            if cur_rep:
                rep_runs.append(cur_rep)
                cur_rep = 0
        elif d == 0:
            n_rep += 1
            cur_rep += 1
        elif d > 1:
            n_skip += 1
            if cur_rep:
                rep_runs.append(cur_rep)
                cur_rep = 0
    if cur_rep:
        rep_runs.append(cur_rep)
    tot = n_ok + n_rep + n_skip
    return {
        "steady_transitions": tot,
        "ok_pct": round(100.0 * n_ok / tot, 2) if tot else 0.0,
        "repeat_pct": round(100.0 * n_rep / tot, 2) if tot else 0.0,
        "skip_pct": round(100.0 * n_skip / tot, 2) if tot else 0.0,
        "stalls_ge_3": sum(1 for x in rep_runs if x >= 3),
        "max_repeat_run": max(rep_runs) if rep_runs else 0,
    }


PROBE_HTML = """<!doctype html><html><body style="margin:0;background:#000">
<video id="v" src="/clip.mp4" muted playsinline loop style="width:100vw;height:100vh;object-fit:contain;display:block"></video>
<script>
(async () => {
  const v = document.getElementById('v');
  await v.play();
  await new Promise(r => setTimeout(r, 1500));
  const q0 = v.getVideoPlaybackQuality();
  const rafs = []; let last = null, run = true;
  function step(t){ if(!run) return; if(last!==null) rafs.push(t-last); last=t; requestAnimationFrame(step); }
  requestAnimationFrame(step);
  await new Promise(r => setTimeout(r, 8000));
  run = false;
  const q1 = v.getVideoPlaybackQuality();
  rafs.sort((a,b)=>a-b);
  const p99 = rafs.length ? rafs[Math.floor((rafs.length-1)*0.99)] : null;
  const tot = q1.totalVideoFrames - q0.totalVideoFrames;
  const drop = q1.droppedVideoFrames - q0.droppedVideoFrames;
  fetch('/__res', {method:'POST', body: JSON.stringify({tot, drop, drop_pct: tot?100*drop/tot:0, raf_p99: p99})});
})();
</script></body></html>"""


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--display", default=":196")
    ap.add_argument("--emacs", default=os.environ.get("EMACS", "emacs"))
    ap.add_argument("--chrome", default=shutil.which("google-chrome") or "")
    ap.add_argument("--keep-artifacts", default="")
    args = ap.parse_args()

    if not shutil.which("ffmpeg"):
        print("SKIP: ffmpeg not found")
        sys.exit(77)

    tmp = args.keep_artifacts or tempfile.mkdtemp(prefix="ecef-video-pacing-test-")
    os.makedirs(tmp, exist_ok=True)
    clip = os.path.join(tmp, "clip.mp4")
    if not os.path.exists(clip):
        if not generate_barcoded_clip(clip, duration_s=12):
            print("SKIP: failed to generate H.264 barcoded clip")
            sys.exit(77)
    with open(os.path.join(tmp, "index.html"), "w") as f:
        f.write(PROBE_HTML)

    res_box = {"val": None, "ev": threading.Event()}

    class Handler(http.server.SimpleHTTPRequestHandler):
        def __init__(self, *a, **kw):
            super().__init__(*a, directory=tmp, **kw)
        def log_message(self, *a):
            pass
        def do_POST(self):
            if self.path == "/__res":
                n = int(self.headers.get("Content-Length", "0"))
                res_box["val"] = json.loads(self.rfile.read(n).decode())
                res_box["ev"].set()
                self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")

    class Srv(socketserver.ThreadingMixIn, http.server.HTTPServer):
        allow_reuse_address = True; daemon_threads = True
        def handle_error(self, *a): pass

    srv = Srv(("127.0.0.1", 0), Handler)
    port = srv.server_address[1]
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    url = f"http://127.0.0.1:{port}/index.html"

    def run_target(name, cmd, env):
        res_box["val"] = None; res_box["ev"].clear()
        mp4 = os.path.join(tmp, f"{name}.mp4")
        bp = subprocess.Popen(cmd, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, preexec_fn=os.setsid)
        time.sleep(1.5)
        rec = subprocess.Popen(
            ["ffmpeg", "-nostdin", "-y", "-loglevel", "error",
             "-f", "x11grab", "-framerate", "60", "-video_size", "1920x1080",
             "-i", f"{args.display}+0,0",
             "-c:v", "libx264", "-preset", "ultrafast", "-crf", "18", "-pix_fmt", "yuv420p", mp4],
            env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, preexec_fn=os.setsid,
        )
        res_box["ev"].wait(timeout=20)
        time.sleep(0.5)
        rec.send_signal(signal.SIGINT); rec.wait(timeout=10)
        os.killpg(os.getpgid(bp.pid), signal.SIGTERM)
        try: bp.wait(timeout=5)
        except subprocess.TimeoutExpired: os.killpg(os.getpgid(bp.pid), signal.SIGKILL)
        return {"probe": res_box["val"] or {}, "cadence": analyze_mp4(mp4)}

    failures = []
    try:
        with gpu_x.GpuX(args.display, "1920x1080"):
            env = os.environ.copy()
            env.pop("WAYLAND_DISPLAY", None)
            env["DISPLAY"] = args.display
            elisp = (
                f'(progn (add-to-list \'load-path "{ECEF_ROOT}/lisp") '
                f'(add-to-list \'load-path "{ECEF_ROOT}/build/module") '
                f'(setq ecef-host-program "{ECEF_ROOT}/build/host/ecef-host" '
                f'ecef-profile-dir "{tmp}/ecef-prof" ecef-autoplay-policy \'allow) '
                f'(require \'ecef) (menu-bar-mode -1) (tool-bar-mode -1) (scroll-bar-mode -1) '
                f'(set-frame-position (selected-frame) 0 0) (set-frame-size (selected-frame) 1920 1080 t) '
                f'(ecef-open "{url}"))'
            )
            ecef_res = run_target("ecef", [args.emacs, "-Q", "--eval", elisp], env)
            print("ECEF:", json.dumps(ecef_res))

            chrome_res = None
            if args.chrome and os.path.exists(args.chrome):
                chrome_res = run_target(
                    "chrome_x11",
                    [args.chrome, "--ozone-platform=x11", "--no-first-run", "--no-default-browser-check",
                     "--password-store=basic", "--disable-sync", "--disable-extensions",
                     "--autoplay-policy=no-user-gesture-required",
                     "--window-position=0,0", "--window-size=1920,1080",
                     f"--user-data-dir={tmp}/chrome-prof", f"--app={url}"],
                    env,
                )
                print("CHROME_X11:", json.dumps(chrome_res))

            ec, ep = ecef_res["cadence"], ecef_res["probe"]
            if ec.get("error"):
                failures.append(f"ecef decode error: {ec['error']}")
            else:
                min_ok = 90.0
                if chrome_res and not chrome_res["cadence"].get("error"):
                    min_ok = min(90.0, chrome_res["cadence"]["ok_pct"] - 5.0)
                if ec["ok_pct"] < min_ok:
                    failures.append(f"ecef ok_pct {ec['ok_pct']}% < {min_ok:.1f}%")
                if ec["stalls_ge_3"] > 0:
                    failures.append(f"ecef stalls_ge_3={ec['stalls_ge_3']} > 0")
            if ep.get("drop_pct", 100) > 2.0:
                failures.append(f"ecef drop_pct={ep.get('drop_pct'):.2f}% > 2.0%")
            if (ep.get("raf_p99") or 999) > 25.0:
                failures.append(f"ecef raf_p99={ep.get('raf_p99')}ms > 25.0ms")
    finally:
        srv.shutdown()
        if not args.keep_artifacts and not failures:
            shutil.rmtree(tmp, ignore_errors=True)

    if failures:
        print("FAIL:", "; ".join(failures))
        print("Artifacts kept in:", tmp)
        sys.exit(1)
    print("PASS: video-pacing regression test")


if __name__ == "__main__":
    main()
