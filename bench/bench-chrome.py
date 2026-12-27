#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Benchmark ecef (reparent & EXWM top-level) vs Google Chrome on the same GPU X display.

Measures the PRODUCT.md scorecard metrics:
  1. Key -> page keydown latency (p95, ms): performance.now() - event.timeStamp
     (plus end-to-end wall-clock from xdotool as a secondary check)
  2. Wheel scroll frame interval (p95, ms; and count > 34 ms) via rAF probe page
  3. Idle CPU with 5 local pages open (all browser processes, %)
  4. CPU at 1080p60 local H.264 video playback (all browser processes, %)
  5. First paint of a local page, warm (ms, wall clock from open to FCP/rAF)
  6. Memory (PSS) per extra page (MiB, (PSS_5 - PSS_1) / 4 from smaps_rollup)

Produces bench/scorecard.md with medians across >=3 runs for both modes and Chrome.
Zero external Python dependencies (stdlib only).
"""

import argparse
import http.server
import json
import os
from pathlib import Path
import platform
import queue
import re
import shutil
import signal
import socket
import socketserver
import statistics
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import urllib.request

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "tests"))
from gpu_x import GpuX, has_dri3, validate_display  # noqa: E402

CLK_TCK = os.sysconf(os.sysconf_names["SC_CLK_TCK"])

# ---------------------------------------------------------------------------
# HTML / video test assets
# ---------------------------------------------------------------------------


def make_static_cards_html(n_cards: int, seed: int) -> str:
    cards = []
    for i in range(n_cards):
        hue = (i * 37 + seed * 53) % 360
        cards.append(
            f'<article class="card" style="border-left:4px solid hsl({hue},60%,45%)">'
            f'<h3>Section {seed}.{i + 1}: Local Benchmark Document</h3>'
            f'<p>Lorem ipsum dolor sit amet, consectetur adipiscing elit. '
            f'Integer nec odio. Praesent libero. Sed cursus ante dapibus diam. '
            f'Item {i} on page {seed} with realistic text density and layout boxes.</p>'
            f'<div class="meta"><span>Tag #{i % 12}</span>'
            f'<a href="#item-{i}">Link {i}</a></div></article>'
        )
    return "\n".join(cards)


STATIC_CSS = """
*{box-sizing:border-box}
body{margin:0;padding:16px 24px;font-family:sans-serif;background:#f5f6f8;color:#1e2229;line-height:1.5}
header{background:linear-gradient(135deg,#1d3557,#457b9d);color:#fff;padding:16px 20px;border-radius:8px;margin-bottom:16px}
.grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(320px,1fr));gap:12px}
.card{background:#fff;padding:12px 14px;border-radius:6px;box-shadow:0 1px 3px rgba(0,0,0,.08)}
.card h3{margin:0 0 6px;font-size:15px}
.card p{margin:0 0 8px;font-size:13px;color:#444}
.meta{display:flex;justify-content:space-between;font-size:12px;color:#666}
"""


def render_static_page(page_id: str) -> bytes:
    seed = abs(hash(page_id)) % 100
    body = make_static_cards_html(120, seed)
    html = f"""<!doctype html>
<html><head><meta charset="utf-8"><title>Bench Page {page_id}</title>
<style>{STATIC_CSS}</style></head>
<body>
<header><h1>ecef vs Chrome — Static Page {page_id}</h1></header>
<main class="grid">{body}</main>
<script>
window.addEventListener('load', function() {{
  fetch('/event', {{
    method: 'POST',
    headers: {{'Content-Type': 'application/json'}},
    body: JSON.stringify({{event: 'loaded', page: {json.dumps(page_id)}}})
  }}).catch(function(){{}});
}});
</script>
</body></html>"""
    return html.encode("utf-8")


def render_firstpaint_page(trial: str) -> bytes:
    body = make_static_cards_html(80, 7)
    html = f"""<!doctype html>
<html><head><meta charset="utf-8"><title>First Paint {trial}</title>
<style>{STATIC_CSS}</style>
<script>
(function() {{
  var sent = false;
  var fcpStart = null;
  var rafNow = null;
  function trySend() {{
    if (sent) return;
    if (fcpStart !== null || rafNow !== null) {{
      sent = true;
      var payload = {{
        event: 'firstpaint',
        trial: {json.dumps(trial)},
        has_fcp: fcpStart !== null,
        fcp_ms: fcpStart,
        wall_fcp_ms: fcpStart !== null ? (performance.timeOrigin + fcpStart) : null,
        wall_raf_ms: rafNow !== null ? (performance.timeOrigin + rafNow) : null
      }};
      fetch('/event', {{
        method: 'POST',
        headers: {{'Content-Type': 'application/json'}},
        body: JSON.stringify(payload)
      }}).catch(function(){{}});
    }}
  }}
  try {{
    var po = new PerformanceObserver(function(list) {{
      var entries = list.getEntries();
      for (var i = 0; i < entries.length; i++) {{
        if (entries[i].name === 'first-contentful-paint') {{
          fcpStart = entries[i].startTime;
          po.disconnect();
          trySend();
          return;
        }}
      }}
    }});
    po.observe({{type: 'paint', buffered: true}});
  }} catch (e) {{}}
  window.addEventListener('DOMContentLoaded', function() {{
    requestAnimationFrame(function() {{
      rafNow = performance.now();
      setTimeout(trySend, 50);
    }});
  }});
}})();
</script></head>
<body>
<header><h1>First Paint Probe (trial {trial})</h1></header>
<main class="grid">{body}</main>
</body></html>"""
    return html.encode("utf-8")


def render_scroll_page() -> bytes:
    cards = []
    for i in range(260):
        hue = (i * 19) % 360
        cards.append(
            f'<div class="row" style="border-left:6px solid hsl({hue},65%,48%)">'
            f'<h3>Scroll Card #{i + 1}</h3>'
            f'<p>Continuous wheel scroll frame-interval probe. '
            f'Gradient header, shadow box, multi-line text content to exercise '
            f'compositing and rasterization on every frame.</p></div>'
        )
    rows_html = "\n".join(cards)
    html = f"""<!doctype html>
<html><head><meta charset="utf-8"><title>Scroll rAF Probe</title>
<style>
body{{margin:0;padding:16px 32px;font-family:sans-serif;background:#eef1f5;color:#222}}
.row{{background:#fff;margin:12px 0;padding:18px 20px;border-radius:8px;
      box-shadow:0 2px 5px rgba(0,0,0,.09);min-height:130px}}
.row h3{{margin:0 0 8px}}
</style></head>
<body>
<h1>Scroll Frame Interval Probe</h1>
{rows_html}
<script>
(function() {{
  var active = false;
  var done = false;
  var intervals = [];
  var lastRaf = 0;
  var idleTimer = null;
  var wheelCount = 0;

  function rafLoop(ts) {{
    var now = performance.now();
    if (lastRaf > 0) intervals.push(now - lastRaf);
    lastRaf = now;
    if (active) requestAnimationFrame(rafLoop);
  }}

  function finish() {{
    if (done) return;
    done = true;
    active = false;
    fetch('/event', {{
      method: 'POST',
      headers: {{'Content-Type': 'application/json'}},
      body: JSON.stringify({{
        event: 'scroll_done',
        intervals: intervals,
        wheel_count: wheelCount,
        scroll_y: window.scrollY
      }})
    }}).catch(function(){{}});
  }}

  window.addEventListener('wheel', function() {{
    wheelCount++;
    if (!active && !done) {{
      active = true;
      lastRaf = 0;
      requestAnimationFrame(rafLoop);
    }}
    if (idleTimer) clearTimeout(idleTimer);
    idleTimer = setTimeout(finish, 450);
  }}, {{passive: true}});

  window.addEventListener('load', function() {{
    fetch('/event', {{
      method: 'POST',
      headers: {{'Content-Type': 'application/json'}},
      body: JSON.stringify({{event: 'loaded', page: 'scroll'}})
    }}).catch(function(){{}});
  }});
}})();
</script>
</body></html>"""
    return html.encode("utf-8")


def render_keys_page() -> bytes:
    html = """<!doctype html>
<html><head><meta charset="utf-8"><title>Key Latency Probe</title>
<style>
html,body{margin:0;width:100%;height:100%;display:flex;align-items:center;
          justify-content:center;background:#fafafa;font-family:sans-serif}
#box{width:640px;height:180px;font-size:24px;padding:16px;border:3px solid #2b6cb0;border-radius:8px}
</style></head>
<body>
<input id="box" type="text" autofocus placeholder="Key latency target">
<script>
(function() {
  var samples = [];
  var box = document.getElementById('box');
  box.focus();
  window.addEventListener('keydown', function(e) {
    var now = performance.now();
    if (e.key === 'Enter') {
      fetch('/event', {
        method: 'POST',
        headers: {'Content-Type': 'application/json'},
        body: JSON.stringify({event: 'keys_done', samples: samples})
      }).catch(function(){});
      return;
    }
    if (e.key.length === 1) {
      samples.push({
        key: e.key,
        perf_now: now,
        event_ts: e.timeStamp,
        perf_minus_ts: now - e.timeStamp,
        wall_ms: performance.timeOrigin + now
      });
    }
  }, true);
  window.addEventListener('load', function() {
    box.focus();
    fetch('/event', {
      method: 'POST',
      headers: {'Content-Type': 'application/json'},
      body: JSON.stringify({event: 'loaded', page: 'keys'})
    }).catch(function(){});
  });
})();
</script>
</body></html>"""
    return html.encode("utf-8")


def render_video_page() -> bytes:
    html = """<!doctype html>
<html><head><meta charset="utf-8"><title>1080p60 Video Probe</title>
<style>
html,body{margin:0;width:100%;height:100%;background:#000;overflow:hidden}
video{width:100vw;height:100vh;object-fit:contain;display:block}
</style></head>
<body>
<video id="v" src="/video.mp4" autoplay muted loop playsinline></video>
<script>
(function() {
  var v = document.getElementById('v');
  var reportedStart = false;
  v.play().catch(function(){});
  setInterval(function() {
    if (!reportedStart && v.currentTime > 0.3 && !v.paused) {
      reportedStart = true;
      fetch('/event', {
        method: 'POST',
        headers: {'Content-Type': 'application/json'},
        body: JSON.stringify({event: 'video_playing', t: v.currentTime})
      }).catch(function(){});
    }
  }, 100);
  setInterval(function() {
    if (!reportedStart) return;
    var q = v.getVideoPlaybackQuality ? v.getVideoPlaybackQuality() : {};
    fetch('/event', {
      method: 'POST',
      headers: {'Content-Type': 'application/json'},
      body: JSON.stringify({
        event: 'video_tick',
        t: v.currentTime,
        paused: v.paused,
        total_frames: q.totalVideoFrames || 0,
        dropped_frames: q.droppedVideoFrames || 0
      })
    }).catch(function(){});
  }, 1000);
})();
</script>
</body></html>"""
    return html.encode("utf-8")


def ensure_test_video(asset_dir: str) -> str:
    os.makedirs(asset_dir, exist_ok=True)
    path = os.path.join(asset_dir, "test-1080p60.mp4")
    if os.path.isfile(path) and os.path.getsize(path) > 100_000:
        return path
    cached = os.path.join(os.path.expanduser("~"), ".cache", "ecef-bench-assets", "test-1080p60.mp4")
    if os.path.isfile(cached) and os.path.getsize(cached) > 100_000:
        return cached
    tmp = path + ".tmp.mp4"
    cmd = [
        "ffmpeg", "-nostdin", "-y", "-loglevel", "error",
        "-f", "lavfi", "-i", "testsrc2=size=1920x1080:rate=60:duration=12",
        "-c:v", "libx264", "-preset", "veryfast", "-pix_fmt", "yuv420p",
        "-g", "60", "-movflags", "+faststart", tmp,
    ]
    subprocess.run(cmd, check=True)
    os.replace(tmp, path)
    return path


# ---------------------------------------------------------------------------
# Local HTTP server
# ---------------------------------------------------------------------------


class BenchHTTPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, video_path: str):
        self.video_path = video_path
        self.events: "queue.Queue[dict]" = queue.Queue()
        super().__init__(("127.0.0.1", 0), BenchHandler)
        self.port = self.server_address[1]
        self._thread = threading.Thread(target=self.serve_forever, daemon=True)
        self._thread.start()

    def drain_events(self):
        while True:
            try:
                self.events.get_nowait()
            except queue.Empty:
                break

    def wait_event(self, event_name: str, timeout: float = 45.0, pred=None) -> dict:
        deadline = time.monotonic() + timeout
        while True:
            rem = deadline - time.monotonic()
            if rem <= 0:
                raise TimeoutError(f"timed out waiting for event {event_name!r}")
            try:
                ev = self.events.get(timeout=min(rem, 0.25))
            except queue.Empty:
                continue
            if ev.get("event") == event_name and (pred is None or pred(ev)):
                return ev


class BenchHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass

    def _send_bytes(self, data: bytes, content_type: str = "text/html; charset=utf-8", status: int = 200):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        qs = urllib.parse.parse_qs(parsed.query)
        if parsed.path == "/page":
            pid = qs.get("id", ["1"])[0]
            self._send_bytes(render_static_page(pid))
        elif parsed.path == "/firstpaint":
            trial = qs.get("trial", ["0"])[0]
            self._send_bytes(render_firstpaint_page(trial))
        elif parsed.path == "/scroll":
            self._send_bytes(render_scroll_page())
        elif parsed.path == "/keys":
            self._send_bytes(render_keys_page())
        elif parsed.path == "/video":
            self._send_bytes(render_video_page())
        elif parsed.path == "/video.mp4":
            self._serve_video()
        else:
            self._send_bytes(b"ok\n", "text/plain")

    def _serve_video(self):
        path = self.server.video_path
        size = os.path.getsize(path)
        rng = self.headers.get("Range")
        start, end = 0, size - 1
        status = 200
        if rng and rng.startswith("bytes="):
            spec = rng[6:].split(",")[0].strip()
            a, b = spec.split("-", 1)
            if a:
                start = int(a)
            if b:
                end = min(int(b), size - 1)
            status = 206
        length = end - start + 1
        self.send_response(status)
        self.send_header("Content-Type", "video/mp4")
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(length))
        if status == 206:
            self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        self.end_headers()
        with open(path, "rb") as f:
            f.seek(start)
            left = length
            while left > 0:
                chunk = f.read(min(65536, left))
                if not chunk:
                    break
                try:
                    self.wfile.write(chunk)
                except BrokenPipeError:
                    break
                left -= len(chunk)

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length) if length > 0 else b"{}"
        try:
            payload = json.loads(body.decode("utf-8"))
        except Exception:
            payload = {"event": "parse_error"}
        payload["_recv_wall_ms"] = time.time() * 1000.0
        self.server.events.put(payload)
        self._send_bytes(b"ok", "text/plain")


# ---------------------------------------------------------------------------
# Process accounting (CPU ticks + PSS) & safe cleanup
# ---------------------------------------------------------------------------


def _read_text(path: str) -> str:
    try:
        with open(path, "rb") as f:
            return f.read().decode("latin1")
    except OSError:
        return ""


def _descendants(root_pid: int) -> set:
    children_map = {}
    for name in os.listdir("/proc"):
        if not name.isdigit():
            continue
        st = _read_text(f"/proc/{name}/stat")
        idx = st.rfind(")")
        if idx < 0:
            continue
        fields = st[idx + 2:].split()
        if len(fields) < 2:
            continue
        ppid = int(fields[1])
        children_map.setdefault(ppid, []).append(int(name))
    out = set()
    stack = [root_pid]
    while stack:
        p = stack.pop()
        if p in out:
            continue
        if os.path.isdir(f"/proc/{p}"):
            out.add(p)
        for c in children_map.get(p, ()):
            if c not in out:
                stack.append(c)
    return out


def find_browser_pids(root_pid: int, tag: str) -> set:
    pids = _descendants(root_pid)
    needle = f"ECEF_BENCH_TAG={tag}"
    for name in os.listdir("/proc"):
        if not name.isdigit():
            continue
        p = int(name)
        if p == os.getpid():
            continue
        env = _read_text(f"/proc/{name}/environ")
        if needle in env.split("\0"):
            pids.add(p)
    excluded = {"xdotool", "sh", "bash"}
    return {p for p in pids if _read_text(f"/proc/{p}/comm").strip() not in excluded}


def pid_cpu_ticks(pid: int) -> int:
    st = _read_text(f"/proc/{pid}/stat")
    idx = st.rfind(")")
    if idx < 0:
        return 0
    fields = st[idx + 2:].split()
    if len(fields) < 13:
        return 0
    return int(fields[11]) + int(fields[12])


def pid_pss_kb(pid: int) -> int:
    txt = _read_text(f"/proc/{pid}/smaps_rollup")
    for line in txt.splitlines():
        if line.startswith("Pss:"):
            parts = line.split()
            if len(parts) >= 2:
                return int(parts[1])
    return 0


def sample_total_pss_mb(root_pid: int, tag: str) -> float:
    pids = find_browser_pids(root_pid, tag)
    return sum(pid_pss_kb(p) for p in pids) / 1024.0


def measure_cpu_pct(root_pid: int, tag: str, secs: float, xserver_pid: int = 0) -> tuple:
    """Return (browser_cpu_pct, xserver_cpu_pct, proc_count, by_comm_pct)."""
    pids0 = find_browser_pids(root_pid, tag)
    t0 = time.monotonic()
    ticks0 = {p: pid_cpu_ticks(p) for p in pids0}
    x0 = pid_cpu_ticks(xserver_pid) if xserver_pid else 0

    time.sleep(secs)

    pids1 = find_browser_pids(root_pid, tag)
    t1 = time.monotonic()
    dt = max(t1 - t0, 1e-6)
    x1 = pid_cpu_ticks(xserver_pid) if xserver_pid else 0

    def _proc_name(pid: int) -> str:
        cmdline = _read_text(f"/proc/{pid}/cmdline")
        if cmdline:
            argv0 = cmdline.split("\0", 1)[0].strip()
            if argv0:
                base = os.path.basename(argv0.split()[0])
                if base:
                    return base
        return _read_text(f"/proc/{pid}/comm").strip() or "?"

    delta_ticks = 0
    by_comm = {}
    for p in pids1:
        cur = pid_cpu_ticks(p)
        prev = ticks0.get(p, 0)
        if cur >= prev:
            d = cur - prev
            delta_ticks += d
            name = _proc_name(p)
            by_comm[name] = by_comm.get(name, 0) + d

    browser_pct = (delta_ticks / (CLK_TCK * dt)) * 100.0
    xserver_pct = ((max(0, x1 - x0)) / (CLK_TCK * dt)) * 100.0
    by_comm_pct = {
        k: round((v / (CLK_TCK * dt)) * 100.0, 2)
        for k, v in sorted(by_comm.items(), key=lambda kv: (-kv[1], kv[0]))
    }
    return browser_pct, xserver_pct, len(pids1), by_comm_pct


def kill_browser_pids(root_pid: int, tag: str):
    pids = find_browser_pids(root_pid, tag)
    for sig, wait_s in ((signal.SIGTERM, 0.8), (signal.SIGKILL, 0.2)):
        alive = [p for p in pids if os.path.isdir(f"/proc/{p}")]
        if not alive:
            break
        for p in alive:
            try:
                os.kill(p, sig)
            except ProcessLookupError:
                pass
        time.sleep(wait_s)
        pids = find_browser_pids(root_pid, tag)


# ---------------------------------------------------------------------------
# Browser drivers (ecef and Google Chrome)
# ---------------------------------------------------------------------------


class EcefDriver:
    def __init__(self, emacs_bin: str, ecef_dir: str, display: str, out_dir: str,
                 run_idx: int, mode: str = "reparent", exwm_dir: str = ""):
        self.emacs_bin = emacs_bin
        self.ecef_dir = ecef_dir
        self.display = display
        self.out_dir = out_dir
        self.mode = mode
        self.exwm_dir = exwm_dir
        self.tag = f"ecef-bench-{mode}-{os.getpid()}-{run_idx}-{int(time.time())}"
        self.xdg_dir = os.path.join(self.out_dir, f"xdg-{self.tag}")
        self.proc = None
        self.srv_sock = None
        self.conn = None
        self.conn_file = None

    def start(self):
        self.srv_sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.srv_sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.srv_sock.bind(("127.0.0.1", 0))
        self.srv_sock.listen(1)
        self.srv_sock.settimeout(30.0)
        ctrl_port = self.srv_sock.getsockname()[1]

        for sub in ("home", "data", "cache", "config", "state"):
            os.makedirs(os.path.join(self.xdg_dir, sub), exist_ok=True)

        tests_dir = os.path.join(self.ecef_dir, "tests")
        if tests_dir not in sys.path:
            sys.path.insert(0, tests_dir)
        import test_isolation

        overrides = {
            "DISPLAY": self.display,
            "ECEF_BENCH_TAG": self.tag,
            "ECEF_BENCH_CTRL_PORT": str(ctrl_port),
            "ECEF_BENCH_MODE": self.mode,
            "HOME": os.path.join(self.xdg_dir, "home"),
            "XDG_DATA_HOME": os.path.join(self.xdg_dir, "data"),
            "XDG_CACHE_HOME": os.path.join(self.xdg_dir, "cache"),
            "XDG_CONFIG_HOME": os.path.join(self.xdg_dir, "config"),
            "XDG_STATE_HOME": os.path.join(self.xdg_dir, "state"),
            "GSETTINGS_BACKEND": "memory",
        }
        if self.exwm_dir:
            overrides["ECEF_BENCH_EXWM_DIR"] = self.exwm_dir
        env = test_isolation.build_clean_env(
            overrides=overrides,
            preserve_xauth=True,
            inherit_private_audio=True,
        )

        driver_el = os.path.join(os.path.dirname(os.path.abspath(__file__)), "ecef-bench-driver.el")
        log_path = os.path.join(self.out_dir, f"{self.tag}.log")
        self._log_fp = open(log_path, "w")

        cmd = [
            self.emacs_bin, "-Q",
            "-L", os.path.join(self.ecef_dir, "lisp"),
            "-l", driver_el,
        ]
        self.proc = subprocess.Popen(
            cmd, env=env, stdout=self._log_fp, stderr=subprocess.STDOUT,
            start_new_session=True,
        )
        self.srv_sock.settimeout(0.5)
        deadline = time.monotonic() + 45.0
        while True:
            try:
                self.conn, _ = self.srv_sock.accept()
                break
            except socket.timeout:
                if self.proc.poll() is not None:
                    self._log_fp.flush()
                    tail = _read_text(log_path)[-800:]
                    raise RuntimeError(f"ecef driver exited early (rc={self.proc.returncode}): {tail}")
                if time.monotonic() >= deadline:
                    self._log_fp.flush()
                    tail = _read_text(log_path)[-800:]
                    raise TimeoutError(f"ecef driver did not connect within 45s: {tail}")
        self.conn.settimeout(30.0)
        self.conn_file = self.conn.makefile("r", encoding="utf-8")
        line = self.conn_file.readline().strip()
        if line != "READY":
            raise RuntimeError(f"ecef driver expected READY, got {line!r}")

    def _cmd(self, text: str) -> str:
        self.conn.sendall((text + "\n").encode("utf-8"))
        resp = self.conn_file.readline().strip()
        if not resp.startswith("OK"):
            raise RuntimeError(f"ecef driver cmd {text!r} failed: {resp!r}")
        return resp

    def open_tab(self, url: str):
        self._cmd(f"OPEN {url}")

    def navigate(self, url: str):
        self._cmd(f"NAV {url}")

    def focus_page(self):
        self._cmd("FOCUS")

    def close_extra_tabs(self):
        self._cmd("CLOSE_EXTRA")

    def stop(self):
        try:
            if self.conn:
                self._cmd("QUIT")
        except Exception:
            pass
        if self.proc:
            try:
                self.proc.wait(timeout=3.0)
            except subprocess.TimeoutExpired:
                pass
            kill_browser_pids(self.proc.pid, self.tag)
        for obj in (self.conn_file, self.conn, self.srv_sock, getattr(self, "_log_fp", None)):
            if obj:
                try:
                    obj.close()
                except Exception:
                    pass
        shutil.rmtree(self.xdg_dir, ignore_errors=True)


class ChromeDriver:
    def __init__(self, chrome_bin: str, display: str, out_dir: str, run_idx: int):
        self.chrome_bin = chrome_bin
        self.display = display
        self.out_dir = out_dir
        self.tag = f"ecef-bench-chrome-{os.getpid()}-{run_idx}-{int(time.time())}"
        self.user_data_dir = os.path.join(out_dir, f"chrome-prof-{self.tag}")
        self.env_dir = os.path.join(out_dir, f"chrome-env-{self.tag}")
        self.proc = None
        self.cdp_port = self._free_port()
        self.primary_tab_id = None

    @staticmethod
    def _free_port() -> int:
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
            s.bind(("127.0.0.1", 0))
            return s.getsockname()[1]

    def _cdp(self, path: str, method: str = "GET"):
        url = f"http://127.0.0.1:{self.cdp_port}{path}"
        req = urllib.request.Request(url, method=method)
        with urllib.request.urlopen(req, timeout=15.0) as r:
            body = r.read().decode("utf-8")
            try:
                return json.loads(body)
            except Exception:
                return body

    def _build_env(self, base_env: dict | None = None) -> dict:
        # Isolate HOME, XDG_*_HOME, and IM env vars from the host desktop:
        # inheriting XDG_CONFIG_HOME with GTK_IM_MODULE unset lets GTK3's
        # im-ibus open stale ~/.config/ibus/bus/*-unix-<N> files (e.g. an
        # empty IBUS_ADDRESS=), queueing and dropping all synthetic keystrokes
        # into editable inputs while also breaking benchmark rig isolation.
        dirs = {}
        for sub in ("home", "config", "data", "cache", "state"):
            d = os.path.join(self.env_dir, sub)
            os.makedirs(d, exist_ok=True)
            dirs[sub] = d
        tests_dir = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "tests"))
        if tests_dir not in sys.path:
            sys.path.insert(0, tests_dir)
        import test_isolation

        env = test_isolation.build_clean_env(
            base_env=os.environ if base_env is None else base_env,
            overrides={
                "DISPLAY": self.display,
                "GTK_IM_MODULE": "gtk-im-context-simple",
                "HOME": dirs["home"],
                "XDG_CONFIG_HOME": dirs["config"],
                "XDG_DATA_HOME": dirs["data"],
                "XDG_CACHE_HOME": dirs["cache"],
                "XDG_STATE_HOME": dirs["state"],
                "GSETTINGS_BACKEND": "memory",
                "ECEF_BENCH_TAG": self.tag,
            },
            inherit_private_audio=True,
        )
        return env

    def start(self):
        os.makedirs(self.user_data_dir, exist_ok=True)
        env = self._build_env()

        log_path = os.path.join(self.out_dir, f"{self.tag}.log")
        self._log_fp = open(log_path, "w")

        cmd = [
            self.chrome_bin,
            f"--user-data-dir={self.user_data_dir}",
            "--no-first-run",
            "--no-default-browser-check",
            "--disable-default-apps",
            "--disable-sync",
            "--disable-background-networking",
            "--disable-component-update",
            "--disable-extensions",
            "--metrics-recording-only",
            "--password-store=basic",
            "--use-mock-keychain",
            "--window-position=0,0",
            "--window-size=1280,1024",
            "--autoplay-policy=no-user-gesture-required",
            f"--remote-debugging-port={self.cdp_port}",
            "about:blank",
        ]
        self.proc = subprocess.Popen(
            cmd, env=env, stdout=self._log_fp, stderr=subprocess.STDOUT,
            start_new_session=True,
        )
        deadline = time.monotonic() + 45.0
        while time.monotonic() < deadline:
            try:
                tabs = self._cdp("/json/list")
                pages = [t for t in tabs if t.get("type") == "page"]
                if pages:
                    self.primary_tab_id = pages[0]["id"]
                    return
            except Exception:
                time.sleep(0.15)
        raise TimeoutError("Chrome remote debugging port did not become ready")

    def open_tab(self, url: str):
        enc = urllib.parse.quote(url, safe=":/?=&")
        res = self._cdp(f"/json/new?{enc}", method="PUT")
        if isinstance(res, dict) and res.get("id"):
            if self.primary_tab_id is None:
                self.primary_tab_id = res["id"]
            self._cdp(f"/json/activate/{res['id']}")

    def navigate(self, url: str):
        tabs_before = [t["id"] for t in self._cdp("/json/list") if t.get("type") == "page"]
        enc = urllib.parse.quote(url, safe=":/?=&")
        res = self._cdp(f"/json/new?{enc}", method="PUT")
        new_id = res["id"]
        self._cdp(f"/json/activate/{new_id}")
        for tid in tabs_before:
            if tid != new_id:
                try:
                    self._cdp(f"/json/close/{tid}")
                except Exception:
                    pass
        self.primary_tab_id = new_id

    def focus_page(self):
        pass

    def close_extra_tabs(self):
        tabs = [t["id"] for t in self._cdp("/json/list") if t.get("type") == "page"]
        if not tabs:
            return
        keep = self.primary_tab_id if self.primary_tab_id in tabs else tabs[0]
        for tid in tabs:
            if tid != keep:
                try:
                    self._cdp(f"/json/close/{tid}")
                except Exception:
                    pass
        self.primary_tab_id = keep
        try:
            self._cdp(f"/json/activate/{keep}")
        except Exception:
            pass

    def stop(self):
        if self.proc:
            kill_browser_pids(self.proc.pid, self.tag)
        if getattr(self, "_log_fp", None):
            try:
                self._log_fp.close()
            except Exception:
                pass
        shutil.rmtree(self.user_data_dir, ignore_errors=True)
        shutil.rmtree(self.env_dir, ignore_errors=True)


# ---------------------------------------------------------------------------
# Benchmark execution
# ---------------------------------------------------------------------------


def percentile(vals: list, q: float) -> float:
    if not vals:
        return 0.0
    s = sorted(vals)
    idx = min(len(s) - 1, int(q * len(s)))
    return float(s[idx])


def xdotool(display: str, *args):
    env = os.environ.copy()
    env["DISPLAY"] = display
    subprocess.run(["xdotool", *args], env=env, check=True,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def run_single_browser_pass(
    browser_name: str,
    driver,
    server: BenchHTTPServer,
    display: str,
    xserver_pid: int,
    idle_secs: float,
    video_secs: float,
) -> dict:
    base = f"http://127.0.0.1:{server.port}"
    res = {"browser": browser_name}

    driver.start()
    try:
        # ---- 1. PSS (1 tab -> 5 tabs) & Idle CPU (5 tabs) ----
        server.drain_events()
        driver.navigate(f"{base}/page?id=1")
        server.wait_event("loaded", timeout=45.0, pred=lambda e: e.get("page") == "1")
        time.sleep(2.5)
        pss_1 = sample_total_pss_mb(driver.proc.pid, driver.tag)

        for i in range(2, 6):
            driver.open_tab(f"{base}/page?id={i}")
            server.wait_event("loaded", timeout=45.0, pred=lambda e, k=str(i): e.get("page") == k)
        time.sleep(6.0)
        pss_5 = sample_total_pss_mb(driver.proc.pid, driver.tag)
        idle_cpu, idle_xsrv, idle_procs, idle_by_comm = measure_cpu_pct(
            driver.proc.pid, driver.tag, idle_secs, xserver_pid
        )
        res["pss_1_mb"] = round(pss_1, 2)
        res["pss_5_mb"] = round(pss_5, 2)
        res["pss_per_extra_mb"] = round((pss_5 - pss_1) / 4.0, 2)
        res["idle_cpu_5tabs_pct"] = round(idle_cpu, 3)
        res["idle_xserver_pct"] = round(idle_xsrv, 3)
        res["idle_procs"] = idle_procs
        res["idle_by_comm_pct"] = idle_by_comm

        # ---- 2. First paint (warm, median of 3 trials) ----
        driver.close_extra_tabs()
        time.sleep(1.5)
        fp_vals = []
        fp_fcp_used = 0
        for trial in range(3):
            server.drain_events()
            t0_ms = time.time() * 1000.0
            driver.open_tab(f"{base}/firstpaint?trial={trial}")
            ev = server.wait_event("firstpaint", timeout=25.0,
                                   pred=lambda e, tr=str(trial): e.get("trial") == tr)
            if ev.get("has_fcp") and ev.get("wall_fcp_ms") is not None:
                dt_ms = ev["wall_fcp_ms"] - t0_ms
                fp_fcp_used += 1
            else:
                dt_ms = ev["wall_raf_ms"] - t0_ms
            fp_vals.append(max(0.0, dt_ms))
            driver.close_extra_tabs()
            time.sleep(0.5)
        res["first_paint_ms"] = round(statistics.median(fp_vals), 1)
        res["first_paint_trials_ms"] = [round(v, 1) for v in fp_vals]
        res["first_paint_used_fcp"] = fp_fcp_used > 0

        # ---- 3. Wheel scroll frame intervals (rAF probe page) ----
        server.drain_events()
        driver.navigate(f"{base}/scroll")
        server.wait_event("loaded", timeout=25.0, pred=lambda e: e.get("page") == "scroll")
        time.sleep(1.0)
        xdotool(display, "mousemove", "640", "512")
        time.sleep(0.2)
        xdotool(display, "click", "--repeat", "140", "--delay", "25", "5")
        sev = server.wait_event("scroll_done", timeout=20.0)
        ivs = [float(x) for x in sev.get("intervals", []) if x > 0]
        res["scroll_raf_p50_ms"] = round(percentile(ivs, 0.50), 2)
        res["scroll_raf_p95_ms"] = round(percentile(ivs, 0.95), 2)
        res["scroll_raf_p99_ms"] = round(percentile(ivs, 0.99), 2)
        res["scroll_raf_max_ms"] = round(max(ivs) if ivs else 0.0, 2)
        res["scroll_over34_count"] = sum(1 for x in ivs if x > 34.0)
        res["scroll_raf_frames"] = len(ivs)
        res["scroll_y"] = int(sev.get("scroll_y", 0))

        # ---- 4. Key -> keydown latency ----
        server.drain_events()
        driver.navigate(f"{base}/keys")
        server.wait_event("loaded", timeout=25.0, pred=lambda e: e.get("page") == "keys")
        time.sleep(0.8)
        xdotool(display, "mousemove", "640", "512")
        xdotool(display, "click", "1")
        driver.focus_page()
        time.sleep(0.4)

        send_times = []
        n_keys = 35
        for _ in range(n_keys):
            send_times.append(time.time() * 1000.0)
            xdotool(display, "key", "a")
            time.sleep(0.08)
        time.sleep(0.2)
        xdotool(display, "key", "Return")
        kev = server.wait_event("keys_done", timeout=15.0)
        samples = kev.get("samples", [])
        perf_minus_ts = [float(s["perf_minus_ts"]) for s in samples]
        e2e_lat = []
        if len(samples) == len(send_times):
            e2e_lat = [float(s["wall_ms"]) - t0 for s, t0 in zip(samples, send_times)]
        res["key_n"] = len(samples)
        res["key_perf_minus_ts_p50_ms"] = round(percentile(perf_minus_ts, 0.50), 2)
        res["key_perf_minus_ts_p95_ms"] = round(percentile(perf_minus_ts, 0.95), 2)
        res["key_perf_minus_ts_max_ms"] = round(max(perf_minus_ts) if perf_minus_ts else 0.0, 2)
        res["key_e2e_p50_ms"] = round(percentile(e2e_lat, 0.50), 2) if e2e_lat else None
        res["key_e2e_p95_ms"] = round(percentile(e2e_lat, 0.95), 2) if e2e_lat else None

        # ---- 5. CPU at 1080p60 video ----
        server.drain_events()
        driver.navigate(f"{base}/video")
        server.wait_event("video_playing", timeout=45.0)
        time.sleep(1.0)
        video_cpu, video_xsrv, video_procs, video_by_comm = measure_cpu_pct(
            driver.proc.pid, driver.tag, video_secs, xserver_pid
        )
        last_tick = {}
        while True:
            try:
                ev = server.events.get_nowait()
                if ev.get("event") == "video_tick":
                    last_tick = ev
            except queue.Empty:
                break
        res["video_cpu_pct"] = round(video_cpu, 2)
        res["video_xserver_pct"] = round(video_xsrv, 2)
        res["video_procs"] = video_procs
        res["video_by_comm_pct"] = video_by_comm
        res["video_total_frames"] = int(last_tick.get("total_frames", 0))
        res["video_dropped_frames"] = int(last_tick.get("dropped_frames", 0))
    finally:
        driver.stop()

    return res


ECEF_PROCS = [
    "emacs",
    "ecef-host",
    "ecef-helper",
]


def aggregate_runs(runs: list) -> dict:
    keys = [
        "key_perf_minus_ts_p50_ms", "key_perf_minus_ts_p95_ms", "key_e2e_p50_ms", "key_e2e_p95_ms",
        "scroll_raf_p50_ms", "scroll_raf_p95_ms", "scroll_raf_p99_ms", "scroll_over34_count",
        "idle_cpu_5tabs_pct", "video_cpu_pct",
        "first_paint_ms", "pss_1_mb", "pss_5_mb", "pss_per_extra_mb",
    ]
    med = {}
    for k in keys:
        vals = [r[k] for r in runs if r.get(k) is not None]
        med[k] = round(statistics.median(vals), 2) if vals else None
    return med


def aggregate_by_comm(runs: list, field: str, canonical: list = None) -> dict:
    all_names = set(canonical or ())
    for r in runs:
        all_names.update((r.get(field) or {}).keys())
    ordered = list(canonical or ())
    for n in sorted(all_names):
        if n not in ordered:
            ordered.append(n)
    out = {}
    for name in ordered:
        vals = [float((r.get(field) or {}).get(name, 0.0)) for r in runs]
        if vals:
            out[name] = round(statistics.median(vals), 2)
    return out


# ---------------------------------------------------------------------------
# Scorecard Markdown generation
# ---------------------------------------------------------------------------


def get_cmd_version(cmd: list) -> str:
    try:
        out = subprocess.check_output(cmd, stderr=subprocess.STDOUT, text=True).strip()
        return out.splitlines()[0] if out else "unknown"
    except Exception:
        return "unknown"


def get_qt_version(ecef_dir: str) -> str:
    for base in (Path(ecef_dir).parent / "deps" / "cef" / "selfbuilt",
                 Path(ecef_dir).parent / "ecef-deps" / "selfbuilt"):
        for inc in sorted(base.glob("*/cef_binary_*/include/cef_version.h"), reverse=True):
            vtxt = _read_text(str(inc))
            cm = re.search(r'#define\s+CEF_VERSION\s+"([^"]+)"', vtxt)
            if cm:
                return f"CEF {cm.group(1)}"
    return "CEF 158"


def get_cpu_model() -> str:
    for line in _read_text("/proc/cpuinfo").splitlines():
        if line.lower().startswith("model name"):
            return line.split(":", 1)[1].strip()
    return platform.processor() or "unknown"


def fmt(val, unit="", ndigits=2):
    if val is None:
        return "n/a"
    if isinstance(val, int) or ndigits == 0:
        return f"{val:.0f}{unit}"
    return f"{val:.{ndigits}f}{unit}"


def eval_ecef_statuses(ew: dict, ch: dict) -> dict:
    def status_le(val, limit):
        if val is None or limit is None:
            return "n/a"
        return "PASS" if val <= limit else "MISS"

    key_ok = (
        ew["key_perf_minus_ts_p95_ms"] is not None
        and 0.0 <= ew["key_perf_minus_ts_p95_ms"] <= 8.0
        and (ch["key_perf_minus_ts_p95_ms"] is None
             or ew["key_perf_minus_ts_p95_ms"] <= ch["key_perf_minus_ts_p95_ms"])
    )
    scroll_ok = (
        ew["scroll_raf_p95_ms"] is not None
        and ew["scroll_raf_p95_ms"] <= 18.33
    )
    scroll_over34_ok = (
        ew["scroll_over34_count"] is not None
        and ew["scroll_over34_count"] == 0
    )
    idle_ok = (
        ew["idle_cpu_5tabs_pct"] is not None
        and ew["idle_cpu_5tabs_pct"] <= 0.5
        and (ch["idle_cpu_5tabs_pct"] is None
             or ew["idle_cpu_5tabs_pct"] <= ch["idle_cpu_5tabs_pct"])
    )
    return {
        "key": "PASS" if key_ok else "MISS",
        "scroll": "PASS" if scroll_ok else "MISS",
        "scroll_over34": "PASS" if scroll_over34_ok else "MISS",
        "idle": "PASS" if idle_ok else "MISS",
        "video": status_le(ew["video_cpu_pct"], ch["video_cpu_pct"]),
        "fp": status_le(ew["first_paint_ms"], 150.0),
        "pss": (
            status_le(ew["pss_per_extra_mb"], 1.1 * ch["pss_per_extra_mb"])
            if ch["pss_per_extra_mb"] is not None else "n/a"
        ),
    }


def fmt_delta_gate(rep_val, exwm_val, abs_tol=0.0):
    if rep_val is None or exwm_val is None:
        return "—"
    if exwm_val <= rep_val:
        if rep_val == 0:
            return "0.0% (**PASS**)"
        pct = ((exwm_val - rep_val) / rep_val) * 100.0
        return f"{pct:+.1f}% (**PASS**)"
    if rep_val == 0:
        ok = (exwm_val - rep_val) <= abs_tol
        return f"+{exwm_val:.2f} (**{'PASS' if ok else 'MISS'}**)"
    pct = ((exwm_val - rep_val) / rep_val) * 100.0
    ok = pct <= 5.0 or (exwm_val - rep_val) <= abs_tol
    return f"{pct:+.1f}% (**{'PASS' if ok else 'MISS'}**)"


def _append_per_run_table(lines: list, heading: str, runs: list):
    lines += [
        "",
        f"### {heading}",
        "",
        "| Run | Key p95 (ms) | Scroll p95 (ms) | >34ms | Idle 5-tab CPU (%) | 1080p60 Video CPU (%) | First Paint (ms) | PSS / extra page (MiB) |",
        "|---:|---:|---:|---:|---:|---:|---:|---:|",
    ]
    for i, r in enumerate(runs, 1):
        lines.append(
            f"| {i} | {fmt(r['key_perf_minus_ts_p95_ms'])} | {fmt(r['scroll_raf_p95_ms'])} | "
            f"{r['scroll_over34_count']} | {fmt(r['idle_cpu_5tabs_pct'])} | "
            f"{fmt(r['video_cpu_pct'], '', 1)} | {fmt(r['first_paint_ms'], '', 1)} | "
            f"{fmt(r['pss_per_extra_mb'], '', 1)} |"
        )


def write_scorecard(
    path: str,
    reparent_runs: list,
    exwm_runs: list,
    chrome_runs: list,
    meta: dict,
):
    ch = aggregate_runs(chrome_runs) if chrome_runs else {k: None for k in (
        "key_perf_minus_ts_p95_ms", "key_e2e_p95_ms", "scroll_raf_p95_ms",
        "scroll_over34_count", "idle_cpu_5tabs_pct", "video_cpu_pct",
        "first_paint_ms", "pss_per_extra_mb", "pss_1_mb", "pss_5_mb",
    )}
    dual = bool(reparent_runs and exwm_runs)
    mode_desc = (
        "reparent + EXWM top-level + Google Chrome"
        if dual else ("EXWM top-level + Google Chrome" if exwm_runs else "reparent + Google Chrome")
    )

    lines = [
        "# ecef vs Google Chrome — Dual-Mode Scorecard",
        "",
        f"Generated by `bench/bench-chrome.py` ({meta['runs']} runs per configuration: {mode_desc}; medians reported).",
        "",
        "## Summary vs `PRODUCT.md` Targets",
        "",
    ]

    if dual:
        rep = aggregate_runs(reparent_runs)
        exw = aggregate_runs(exwm_runs)
        st_rep = eval_ecef_statuses(rep, ch)
        st_exw = eval_ecef_statuses(exw, ch)
        def comb(k):
            return f"**{st_rep[k]}** / **{st_exw[k]}**"
        lines += [
            "| Metric | `PRODUCT.md` Target | ecef reparent | ecef EXWM top-level | Chrome | EXWM vs Reparent (<= +5%) | Status (Rep / EXWM) |",
            "|---|---|---:|---:|---:|---|---|",
            f"| Key -> `keydown` latency, p95 (`performance.now() - event.timeStamp`) | <= 8 ms; <= Chrome | {fmt(rep['key_perf_minus_ts_p95_ms'], ' ms')} | {fmt(exw['key_perf_minus_ts_p95_ms'], ' ms')} | {fmt(ch['key_perf_minus_ts_p95_ms'], ' ms')} | {fmt_delta_gate(rep['key_perf_minus_ts_p95_ms'], exw['key_perf_minus_ts_p95_ms'])} | {comb('key')} |",
            f"| Key -> `keydown` end-to-end, p95 (wall clock from `xdotool`) | *(reference)* | {fmt(rep['key_e2e_p95_ms'], ' ms')} | {fmt(exw['key_e2e_p95_ms'], ' ms')} | {fmt(ch['key_e2e_p95_ms'], ' ms')} | {fmt_delta_gate(rep['key_e2e_p95_ms'], exw['key_e2e_p95_ms'])} | — |",
            f"| Wheel scroll rAF interval, p95 | <= 18.3 ms (1.1x60 Hz) | {fmt(rep['scroll_raf_p95_ms'], ' ms')} | {fmt(exw['scroll_raf_p95_ms'], ' ms')} | {fmt(ch['scroll_raf_p95_ms'], ' ms')} | {fmt_delta_gate(rep['scroll_raf_p95_ms'], exw['scroll_raf_p95_ms'])} | {comb('scroll')} |",
            f"| Wheel scroll long frames (> 34 ms) | 0 | {fmt(rep['scroll_over34_count'], '', 0)} | {fmt(exw['scroll_over34_count'], '', 0)} | {fmt(ch['scroll_over34_count'], '', 0)} | — | {comb('scroll_over34')} |",
            f"| Idle CPU, 5 pages open (all processes) | <= 0.5 %; <= Chrome | {fmt(rep['idle_cpu_5tabs_pct'], ' %')} | {fmt(exw['idle_cpu_5tabs_pct'], ' %')} | {fmt(ch['idle_cpu_5tabs_pct'], ' %')} | {fmt_delta_gate(rep['idle_cpu_5tabs_pct'], exw['idle_cpu_5tabs_pct'])} | {comb('idle')} |",
            f"| CPU at 1080p60 video (all processes) | <= Chrome | {fmt(rep['video_cpu_pct'], ' %', 1)} | {fmt(exw['video_cpu_pct'], ' %', 1)} | {fmt(ch['video_cpu_pct'], ' %', 1)} | {fmt_delta_gate(rep['video_cpu_pct'], exw['video_cpu_pct'])} | {comb('video')} |",
            f"| First paint of local page, warm | <= 150 ms | {fmt(rep['first_paint_ms'], ' ms', 1)} | {fmt(exw['first_paint_ms'], ' ms', 1)} | {fmt(ch['first_paint_ms'], ' ms', 1)} | {fmt_delta_gate(rep['first_paint_ms'], exw['first_paint_ms'])} | {comb('fp')} |",
            f"| Memory (PSS) per extra page | <= 1.1 x Chrome | {fmt(rep['pss_per_extra_mb'], ' MiB', 1)} | {fmt(exw['pss_per_extra_mb'], ' MiB', 1)} | {fmt(ch['pss_per_extra_mb'], ' MiB', 1)} | {fmt_delta_gate(rep['pss_per_extra_mb'], exw['pss_per_extra_mb'])} | {comb('pss')} |",
            f"| Total PSS, 1 page -> 5 pages | *(reference)* | {fmt(rep['pss_1_mb'], ' -> ', 1)}{fmt(rep['pss_5_mb'], ' MiB', 1)} | {fmt(exw['pss_1_mb'], ' -> ', 1)}{fmt(exw['pss_5_mb'], ' MiB', 1)} | {fmt(ch['pss_1_mb'], ' -> ', 1)}{fmt(ch['pss_5_mb'], ' MiB', 1)} | — | — |",
        ]
    else:
        single_runs = reparent_runs if reparent_runs else exwm_runs
        label = "ecef reparent" if reparent_runs else "ecef EXWM top-level"
        ew = aggregate_runs(single_runs)
        st = eval_ecef_statuses(ew, ch)
        lines += [
            f"| Metric | `PRODUCT.md` Target | {label} (median) | Chrome (median) | Status |",
            "|---|---|---:|---:|---|",
            f"| Key -> `keydown` latency, p95 (`performance.now() - event.timeStamp`) | <= 8 ms; <= Chrome | {fmt(ew['key_perf_minus_ts_p95_ms'], ' ms')} | {fmt(ch['key_perf_minus_ts_p95_ms'], ' ms')} | **{st['key']}** |",
            f"| Key -> `keydown` end-to-end, p95 (wall clock from `xdotool`) | *(reference)* | {fmt(ew['key_e2e_p95_ms'], ' ms')} | {fmt(ch['key_e2e_p95_ms'], ' ms')} | — |",
            f"| Wheel scroll rAF interval, p95 | <= 18.3 ms (1.1x60 Hz) | {fmt(ew['scroll_raf_p95_ms'], ' ms')} | {fmt(ch['scroll_raf_p95_ms'], ' ms')} | **{st['scroll']}** |",
            f"| Wheel scroll long frames (> 34 ms) | 0 | {fmt(ew['scroll_over34_count'], '', 0)} | {fmt(ch['scroll_over34_count'], '', 0)} | **{st['scroll_over34']}** |",
            f"| Idle CPU, 5 pages open (all processes) | <= 0.5 %; <= Chrome | {fmt(ew['idle_cpu_5tabs_pct'], ' %')} | {fmt(ch['idle_cpu_5tabs_pct'], ' %')} | **{st['idle']}** |",
            f"| CPU at 1080p60 video (all processes) | <= Chrome | {fmt(ew['video_cpu_pct'], ' %', 1)} | {fmt(ch['video_cpu_pct'], ' %', 1)} | **{st['video']}** |",
            f"| First paint of local page, warm | <= 150 ms | {fmt(ew['first_paint_ms'], ' ms', 1)} | {fmt(ch['first_paint_ms'], ' ms', 1)} | **{st['fp']}** |",
            f"| Memory (PSS) per extra page | <= 1.1 x Chrome | {fmt(ew['pss_per_extra_mb'], ' MiB', 1)} | {fmt(ch['pss_per_extra_mb'], ' MiB', 1)} | **{st['pss']}** |",
            f"| Total PSS, 1 page -> 5 pages | *(reference)* | {fmt(ew['pss_1_mb'], ' -> ', 1)}{fmt(ew['pss_5_mb'], ' MiB', 1)} | {fmt(ch['pss_1_mb'], ' -> ', 1)}{fmt(ch['pss_5_mb'], ' MiB', 1)} | — |",
        ]

    lines += ["", "## Per-Process CPU Breakdown (Median %)", ""]
    if dual:
        rep_idle = aggregate_by_comm(reparent_runs, "idle_by_comm_pct", ECEF_PROCS)
        exw_idle = aggregate_by_comm(exwm_runs, "idle_by_comm_pct", ECEF_PROCS)
        rep_vid = aggregate_by_comm(reparent_runs, "video_by_comm_pct", ECEF_PROCS)
        exw_vid = aggregate_by_comm(exwm_runs, "video_by_comm_pct", ECEF_PROCS)
        lines += [
            "| Process | Idle (5 tabs) Reparent | Idle (5 tabs) EXWM | 1080p60 Video Reparent | 1080p60 Video EXWM |",
            "|---|---:|---:|---:|---:|",
        ]
        for proc in ECEF_PROCS:
            lines.append(
                f"| `{proc}` | {fmt(rep_idle.get(proc, 0.0), ' %')} | {fmt(exw_idle.get(proc, 0.0), ' %')} | "
                f"{fmt(rep_vid.get(proc, 0.0), ' %', 1)} | {fmt(exw_vid.get(proc, 0.0), ' %', 1)} |"
            )
    else:
        single_runs = reparent_runs if reparent_runs else exwm_runs
        s_idle = aggregate_by_comm(single_runs, "idle_by_comm_pct", ECEF_PROCS)
        s_vid = aggregate_by_comm(single_runs, "video_by_comm_pct", ECEF_PROCS)
        lines += ["| Process | Idle (5 tabs) | 1080p60 Video |", "|---|---:|---:|"]
        for proc in ECEF_PROCS:
            lines.append(
                f"| `{proc}` | {fmt(s_idle.get(proc, 0.0), ' %')} | {fmt(s_vid.get(proc, 0.0), ' %', 1)} |"
            )

    lines += ["", "## Per-Run Breakdown"]
    if reparent_runs:
        _append_per_run_table(lines, "ecef (reparent mode)", reparent_runs)
    if exwm_runs:
        _append_per_run_table(lines, "ecef (EXWM top-level mode)", exwm_runs)
    if chrome_runs:
        _append_per_run_table(lines, "Google Chrome", chrome_runs)

    lines += [
        "",
        "## Environment",
        "",
        f"- **Date:** {meta['date']}",
        f"- **Host CPU:** {meta['cpu']} ({meta['nproc']} logical cores)",
        f"- **Kernel:** {meta['kernel']}",
        f"- **Display:** private GPU X server `{meta['display']}` (headless gnome-shell + rootful Xwayland, `1280x1024`, DRI3)",
        f"- **Emacs:** `{meta['emacs_version']}`",
        f"- **Chrome:** `{meta['chrome_version']}`",
        f"- **Engine:** `{meta.get('engine_version') or meta['qt_version']}`",
        "",
    ]

    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        f.write("\n".join(lines))


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------


def main():
    repo_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    ws_root = os.path.dirname(repo_root)
    default_emacs = (
        os.environ.get("ECEF_TEST_EMACS")
        or os.environ.get("EMACS")
        or (os.path.join(ws_root, "build-notk", "src", "emacs")
            if os.path.isfile(os.path.join(ws_root, "build-notk", "src", "emacs")) else None)
        or shutil.which("emacs")
        or "emacs"
    )
    default_display = os.environ.get("ECEF_BENCH_DISPLAY", ":155")
    default_mode = os.environ.get("ECEF_BENCH_MODE", "reparent")
    _cache_home = os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache")
    _ecef_elpa = os.path.join(_cache_home, "ecef-test-elpa")
    default_elpa = os.environ.get("ECEF_TEST_ELPA") or _ecef_elpa
    default_exwm_dir = os.environ.get("ECEF_BENCH_EXWM_DIR", default_elpa)

    ap = argparse.ArgumentParser(description="Dual-mode scorecard benchmark: ecef (reparent/EXWM) vs Google Chrome")
    ap.add_argument("--runs", type=int, default=3, help="Runs per configuration (default: 3)")
    ap.add_argument("--display", default=default_display, help="GPU X display (default: :155; started if absent)")
    ap.add_argument("--mode", choices=["reparent", "exwm", "both"], default=default_mode,
                    help="ecef embedding mode: reparent, exwm, or both (default: reparent)")
    ap.add_argument("--exwm-dir", default=default_exwm_dir,
                    help="Directory containing xelb-* and exwm-* packages")
    ap.add_argument("--emacs", default=default_emacs, help="Path to Emacs binary")
    ap.add_argument("--chrome", default=shutil.which("google-chrome") or "/usr/bin/google-chrome",
                    help="Path to Google Chrome binary")
    ap.add_argument("--ecef-dir", default=repo_root, help="Path to ecef repo containing lisp/")
    ap.add_argument("--out-dir", default="", help="Temp output directory (cleaned up if omitted)")
    ap.add_argument("--scorecard", default=os.path.join(repo_root, "bench", "scorecard.md"),
                    help="Output Markdown scorecard path")
    ap.add_argument("--json-out", default="", help="Optional JSON output path")
    ap.add_argument("--from-json", default="", help="Re-render scorecard from existing JSON without re-running")
    ap.add_argument("--browsers", default="ecef,chrome", help="Comma-separated: ecef,chrome")
    ap.add_argument("--idle-secs", type=float, default=6.0, help="Idle CPU window seconds")
    ap.add_argument("--video-secs", type=float, default=6.0, help="Video CPU window seconds")
    args = ap.parse_args()

    if args.from_json:
        with open(args.from_json, "r", encoding="utf-8") as f:
            data = json.load(f)
        meta = data["meta"]
        reparent_runs = data.get("ecef_reparent_runs") or []
        exwm_runs = data.get("ecef_exwm_runs") or []
        chrome_runs = data.get("chrome_runs") or []
        if args.scorecard:
            write_scorecard(args.scorecard, reparent_runs, exwm_runs, chrome_runs, meta)
            print(f"[bench-chrome] wrote {args.scorecard}", flush=True)
        return

    disp = validate_display(args.display)
    browsers = [b.strip() for b in args.browsers.split(",") if b.strip()]
    ecef_modes = ["reparent", "exwm"] if args.mode == "both" else [args.mode]

    auto_tmp = not bool(args.out_dir)
    out_dir = args.out_dir or tempfile.mkdtemp(prefix="ecef-bench-chrome-")
    os.makedirs(out_dir, exist_ok=True)
    asset_dir = os.path.join(out_dir, "assets")
    video_path = ensure_test_video(asset_dir)

    gpux = None
    xserver_pid = 0
    if not has_dri3(disp):
        env_d = os.environ.copy()
        env_d["DISPLAY"] = disp
        if subprocess.run(["xdpyinfo"], env=env_d, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode != 0:
            for _att in range(2):
                try:
                    gpux = GpuX(disp, "1280x1024").start(timeout=60.0)
                    xserver_pid = gpux.pid
                    break
                except RuntimeError:
                    if _att == 1:
                        raise
                    time.sleep(1.0)

    server = BenchHTTPServer(video_path)
    reparent_runs = []
    exwm_runs = []
    chrome_runs = []
    audio_rig = None
    try:
        tests_dir = os.path.join(args.ecef_dir, "tests")
        if tests_dir not in sys.path:
            sys.path.insert(0, tests_dir)
        import test_isolation
        try:
            audio_rig = test_isolation.PrivateAudioRig(reuse_existing=True)
            os.environ.update(audio_rig.start(reuse_existing=True))
        except Exception:
            audio_rig = None

        for r in range(args.runs):
            if "ecef" in browsers:
                for emode in ecef_modes:
                    label = f"ecef-{emode}"
                    print(f"[bench-chrome] {label} run {r + 1}/{args.runs}...", flush=True)
                    drv = EcefDriver(args.emacs, args.ecef_dir, disp, out_dir,
                                    r, mode=emode, exwm_dir=args.exwm_dir)
                    res = run_single_browser_pass(label, drv, server, disp, xserver_pid,
                                                  args.idle_secs, args.video_secs)
                    if emode == "exwm":
                        exwm_runs.append(res)
                    else:
                        reparent_runs.append(res)
                    print(f"  {label}[{r + 1}]: key_p95={res['key_perf_minus_ts_p95_ms']}ms "
                          f"scroll_p95={res['scroll_raf_p95_ms']}ms(>34:{res['scroll_over34_count']}) "
                          f"idle={res['idle_cpu_5tabs_pct']}% video={res['video_cpu_pct']}% "
                          f"fp={res['first_paint_ms']}ms pss/tab={res['pss_per_extra_mb']}MiB", flush=True)

            if "chrome" in browsers:
                if not shutil.which(args.chrome):
                    print(f"[bench-chrome] skipping chrome: {args.chrome} not found", file=sys.stderr)
                    continue
                print(f"[bench-chrome] chrome run {r + 1}/{args.runs}...", flush=True)
                drv = ChromeDriver(args.chrome, disp, out_dir, r)
                res = run_single_browser_pass("chrome", drv, server, disp, xserver_pid,
                                              args.idle_secs, args.video_secs)
                chrome_runs.append(res)
                print(f"  chrome[{r + 1}]: key_p95={res['key_perf_minus_ts_p95_ms']}ms "
                      f"scroll_p95={res['scroll_raf_p95_ms']}ms(>34:{res['scroll_over34_count']}) "
                      f"idle={res['idle_cpu_5tabs_pct']}% video={res['video_cpu_pct']}% "
                      f"fp={res['first_paint_ms']}ms pss/tab={res['pss_per_extra_mb']}MiB", flush=True)
    finally:
        if audio_rig is not None:
            audio_rig.stop()
        server.shutdown()
        server.server_close()
        if gpux is not None:
            gpux.stop()
        if auto_tmp:
            shutil.rmtree(out_dir, ignore_errors=True)

    meta = {
        "date": time.strftime("%Y-%m-%d %H:%M %Z"),
        "runs": args.runs,
        "mode": args.mode,
        "display": disp,
        "cpu": get_cpu_model(),
        "nproc": os.cpu_count() or 1,
        "kernel": platform.release(),
        "emacs_version": get_cmd_version([args.emacs, "--version"]),
        "chrome_version": get_cmd_version([args.chrome, "--version"]),
        "qt_version": get_qt_version(args.ecef_dir),
        "idle_secs": args.idle_secs,
        "video_secs": args.video_secs,
    }

    if (reparent_runs or exwm_runs) and args.scorecard:
        write_scorecard(args.scorecard, reparent_runs, exwm_runs, chrome_runs, meta)
        print(f"[bench-chrome] wrote {args.scorecard}", flush=True)

    if args.json_out:
        out_obj = {
            "meta": meta,
            "ecef_reparent_runs": reparent_runs,
            "ecef_exwm_runs": exwm_runs,
            "chrome_runs": chrome_runs,
            "ecef_reparent_median": aggregate_runs(reparent_runs) if reparent_runs else None,
            "ecef_exwm_median": aggregate_runs(exwm_runs) if exwm_runs else None,
            "chrome_median": aggregate_runs(chrome_runs) if chrome_runs else None,
            "ecef_reparent_idle_by_comm": aggregate_by_comm(reparent_runs, "idle_by_comm_pct", ECEF_PROCS) if reparent_runs else None,
            "ecef_reparent_video_by_comm": aggregate_by_comm(reparent_runs, "video_by_comm_pct", ECEF_PROCS) if reparent_runs else None,
            "ecef_exwm_idle_by_comm": aggregate_by_comm(exwm_runs, "idle_by_comm_pct", ECEF_PROCS) if exwm_runs else None,
            "ecef_exwm_video_by_comm": aggregate_by_comm(exwm_runs, "video_by_comm_pct", ECEF_PROCS) if exwm_runs else None,
        }
        os.makedirs(os.path.dirname(os.path.abspath(args.json_out)), exist_ok=True)
        with open(args.json_out, "w", encoding="utf-8") as f:
            json.dump(out_obj, f, indent=2)
        print(f"[bench-chrome] wrote {args.json_out}", flush=True)


if __name__ == "__main__":
    main()
