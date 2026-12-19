#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""GPU/power/CPU benchmark for ecef: VA-API hardware video + GPU scroll vs SW video decode.

Workloads (all local, no network):
  - scroll-1080p : continuous rAF-driven smooth scroll at 1920x1080
  - scroll-4k    : continuous rAF-driven smooth scroll at 3840x2160 (or screen max)
  - video-1080p  : fullscreen 1080p60 H.264 video playback
  - video-4k     : fullscreen 4K60 H.264 video playback

Metrics (sampled per workload, median across >=3 runs):
  - GPU busy %   : AMD sysfs gpu_busy_percent and/or DRM fdinfo engine busy %
  - RAPL pkg W   : /sys/class/powercap/intel-rapl:0/energy_uj (when readable)
  - GPU hwmon W  : /sys/class/drm/card*/device/hwmon/hwmon*/power1_{average,input}
  - Browser CPU% : all ecef processes (emacs + ecef-host + ecef-helper)
  - Host CPU%    : ecef-host alone
  - X server CPU%: Xwayland / Xorg process
  - FPS / p95 ms : achieved frame rate (and dropped frames for video)

Zero external Python dependencies (stdlib only).
"""

import argparse
import glob
import http.server
import json
import os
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

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "tests"))
from gpu_x import GpuX, validate_display  # noqa: E402

CLK_TCK = os.sysconf(os.sysconf_names["SC_CLK_TCK"])


def render_scroll_page(label: str) -> bytes:
    cards = []
    for i in range(360):
        hue = (i * 23) % 360
        cards.append(
            f'<div class="card" style="border-left:5px solid hsl({hue},65%,48%)">'
            f'<h3>{label} Card #{i + 1}</h3>'
            f'<p>GPU power and CPU benchmark. Continuous smooth scrolling exercises '
            f'full-viewport compositing, rasterization, and presentation on every refresh interval.</p>'
            f'<div class="bar" style="background:linear-gradient(90deg,hsl({hue},70%,55%),hsl({(hue + 60) % 360},70%,55%))"></div>'
            f'</div>'
        )
    cards_html = "\n".join(cards)
    html = f"""<!doctype html>
<html><head><meta charset="utf-8"><title>Power Scroll {label}</title>
<style>
*{{box-sizing:border-box}}
body{{margin:0;padding:16px;font-family:sans-serif;background:#eef1f5;color:#1e2229}}
.grid{{display:grid;grid-template-columns:repeat(auto-fill,minmax(360px,1fr));gap:14px}}
.card{{background:#fff;padding:14px 16px;border-radius:8px;box-shadow:0 2px 6px rgba(0,0,0,.1)}}
.card h3{{margin:0 0 6px;font-size:16px}}
.card p{{margin:0 0 10px;font-size:13px;color:#444;line-height:1.45}}
.bar{{height:8px;border-radius:4px}}
</style></head>
<body>
<div class="grid">{cards_html}</div>
<script>
(function() {{
  var last = 0;
  var intervals = [];
  var dir = 1;
  var startWall = performance.now();
  function step(ts) {{
    var now = performance.now();
    if (last > 0) intervals.push(now - last);
    last = now;
    var maxY = Math.max(1, document.documentElement.scrollHeight - window.innerHeight);
    if (window.scrollY >= maxY - 20) dir = -1;
    else if (window.scrollY <= 20) dir = 1;
    window.scrollBy(0, dir * 18);
    if (now - startWall >= 1000 && intervals.length > 0) {{
      var copy = intervals.slice();
      intervals.length = 0;
      startWall = now;
      fetch('/event', {{
        method: 'POST',
        headers: {{'Content-Type': 'application/json'}},
        body: JSON.stringify({{event: 'scroll_stats', intervals: copy}})
      }}).catch(function(){{}});
    }}
    requestAnimationFrame(step);
  }}
  window.addEventListener('load', function() {{
    fetch('/event', {{
      method: 'POST',
      headers: {{'Content-Type': 'application/json'}},
      body: JSON.stringify({{event: 'loaded', page: 'scroll'}})
    }}).catch(function(){{}});
    requestAnimationFrame(step);
  }});
}})();
</script>
</body></html>"""
    return html.encode("utf-8")


def render_video_page(video_url: str, label: str) -> bytes:
    html = f"""<!doctype html>
<html><head><meta charset="utf-8"><title>Power Video {label}</title>
<style>
html,body{{margin:0;width:100%;height:100%;background:#000;overflow:hidden}}
video{{width:100vw;height:100vh;object-fit:contain;display:block}}
</style></head>
<body>
<video id="v" src="{video_url}" autoplay muted loop playsinline></video>
<script>
(function() {{
  var v = document.getElementById('v');
  var started = false;
  v.play().catch(function(){{}});
  setInterval(function() {{
    if (!started && v.currentTime > 0.25 && !v.paused) {{
      started = true;
      fetch('/event', {{
        method: 'POST',
        headers: {{'Content-Type': 'application/json'}},
        body: JSON.stringify({{event: 'video_playing', t: v.currentTime}})
      }}).catch(function(){{}});
    }}
  }}, 100);
  setInterval(function() {{
    if (!started) return;
    var q = v.getVideoPlaybackQuality ? v.getVideoPlaybackQuality() : {{}};
    fetch('/event', {{
      method: 'POST',
      headers: {{'Content-Type': 'application/json'}},
      body: JSON.stringify({{
        event: 'video_tick',
        t: v.currentTime,
        paused: v.paused,
        total_frames: q.totalVideoFrames || 0,
        dropped_frames: q.droppedVideoFrames || 0
      }})
    }}).catch(function(){{}});
  }}, 250);
}})();
</script>
</body></html>"""
    return html.encode("utf-8")


def ensure_test_video(asset_dir: str, name: str, width: int, height: int, fps: int = 60, secs: int = 12) -> str:
    os.makedirs(asset_dir, exist_ok=True)
    path = os.path.join(asset_dir, name)
    if os.path.isfile(path) and os.path.getsize(path) > 100_000:
        return path
    cached = os.path.join(os.path.expanduser("~"), ".cache", "ecef-bench-assets", name)
    if os.path.isfile(cached) and os.path.getsize(cached) > 100_000:
        return cached
    tmp = path + ".tmp.mp4"
    preset = "ultrafast" if width >= 3840 else "veryfast"
    cmd = [
        "ffmpeg", "-nostdin", "-y", "-loglevel", "error",
        "-f", "lavfi", "-i", f"testsrc2=size={width}x{height}:rate={fps}:duration={secs}",
        "-c:v", "libx264", "-preset", preset, "-pix_fmt", "yuv420p",
        "-g", str(fps), "-movflags", "+faststart", tmp,
    ]
    print(f"[bench-power] generating {name} ({width}x{height}@{fps}fps)...", file=sys.stderr)
    subprocess.run(cmd, check=True)
    os.replace(tmp, path)
    return path


class PowerHTTPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, videos: dict):
        self.videos = videos
        self.events: "queue.Queue[dict]" = queue.Queue()
        super().__init__(("127.0.0.1", 0), PowerHandler)
        self.port = self.server_address[1]
        self._thread = threading.Thread(target=self.serve_forever, daemon=True)
        self._thread.start()

    def drain_events(self):
        out = []
        while True:
            try:
                out.append(self.events.get_nowait())
            except queue.Empty:
                break
        return out

    def wait_event(self, event_name: str, timeout: float = 25.0) -> dict:
        deadline = time.monotonic() + timeout
        while True:
            rem = deadline - time.monotonic()
            if rem <= 0:
                raise TimeoutError(f"timed out waiting for event {event_name!r}")
            try:
                ev = self.events.get(timeout=min(rem, 0.25))
            except queue.Empty:
                continue
            if ev.get("event") == event_name:
                return ev


class PowerHandler(http.server.BaseHTTPRequestHandler):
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
        if parsed.path == "/warmup":
            self._send_bytes(
                b"<!doctype html><html><body>warmup<script>"
                b"window.addEventListener('load',function(){"
                b"fetch('/event',{method:'POST',headers:{'Content-Type':'application/json'},"
                b"body:JSON.stringify({event:'loaded',page:'warmup'})}).catch(function(){});});"
                b"</script></body></html>"
            )
        elif parsed.path == "/scroll-1080p":
            self._send_bytes(render_scroll_page("1080p"))
        elif parsed.path == "/scroll-4k":
            self._send_bytes(render_scroll_page("4K"))
        elif parsed.path == "/video-1080p":
            self._send_bytes(render_video_page("/v1080.mp4", "1080p60"))
        elif parsed.path == "/video-4k":
            self._send_bytes(render_video_page("/v4k.mp4", "4K60"))
        elif parsed.path == "/v1080.mp4":
            self._serve_file(self.server.videos["1080p"])
        elif parsed.path == "/v4k.mp4":
            self._serve_file(self.server.videos["4k"])
        else:
            self._send_bytes(b"ok\n", "text/plain")

    def _serve_file(self, path: str):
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
                except (BrokenPipeError, ConnectionResetError, OSError):
                    break
                left -= len(chunk)

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length) if length > 0 else b"{}"
        try:
            payload = json.loads(body.decode("utf-8"))
        except Exception:
            payload = {"event": "parse_error"}
        payload["_recv_mono"] = time.monotonic()
        self.server.events.put(payload)
        self._send_bytes(b"ok", "text/plain")


def _read_text(path: str) -> str:
    try:
        with open(path, "rb") as f:
            return f.read().decode("latin1")
    except OSError:
        return ""


def _read_int(path: str):
    txt = _read_text(path).strip()
    if not txt:
        return None
    try:
        return int(txt)
    except ValueError:
        return None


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
        children_map.setdefault(int(fields[1]), []).append(int(name))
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


def proc_name(pid: int) -> str:
    cmdline = _read_text(f"/proc/{pid}/cmdline")
    if cmdline:
        argv0 = cmdline.split("\0", 1)[0].strip()
        if argv0:
            base = os.path.basename(argv0.split()[0])
            if base:
                return base
    return _read_text(f"/proc/{pid}/comm").strip() or "?"


def pid_cpu_ticks(pid: int) -> int:
    st = _read_text(f"/proc/{pid}/stat")
    idx = st.rfind(")")
    if idx < 0:
        return 0
    fields = st[idx + 2:].split()
    if len(fields) < 13:
        return 0
    return int(fields[11]) + int(fields[12])


def find_xserver_pid(display: str) -> int:
    for name in os.listdir("/proc"):
        if not name.isdigit():
            continue
        cmdline = _read_text(f"/proc/{name}/cmdline")
        if not cmdline:
            continue
        args = cmdline.split("\0")
        exe = os.path.basename(args[0]) if args else ""
        if exe in ("Xwayland", "Xorg", "Xvfb") and display in args[1:]:
            return int(name)
    return 0


def discover_sensors() -> dict:
    info = {
        "gpu_busy_path": None,
        "gpu_power_path": None,
        "gpu_driver": None,
        "gpu_pci": None,
        "rapl_zones": {},
        "rapl_unreadable": False,
        "gpu_freq_path": None,
    }
    for card in sorted(glob.glob("/sys/class/drm/card[0-9]*")):
        if "-" in os.path.basename(card):
            continue
        dev = os.path.join(card, "device")
        if not os.path.isdir(dev):
            continue
        drv_link = os.path.join(dev, "driver")
        if os.path.islink(drv_link):
            info["gpu_driver"] = os.path.basename(os.readlink(drv_link))
        vendor = _read_text(os.path.join(dev, "vendor")).strip()
        device = _read_text(os.path.join(dev, "device")).strip()
        if vendor and device:
            info["gpu_pci"] = f"{vendor}:{device}"
        busy = os.path.join(dev, "gpu_busy_percent")
        if os.access(busy, os.R_OK) and _read_int(busy) is not None:
            info["gpu_busy_path"] = busy
        for pat in ("hwmon/hwmon*/power1_average", "hwmon/hwmon*/power1_input"):
            for p in sorted(glob.glob(os.path.join(dev, pat))):
                if os.access(p, os.R_OK) and _read_int(p) is not None:
                    info["gpu_power_path"] = p
                    break
            if info["gpu_power_path"]:
                break
        for fpath in (
            os.path.join(card, "gt/gt0/rps_act_freq_mhz"),
            os.path.join(dev, "tile0/gt0/freq0/act_freq"),
        ):
            if os.access(fpath, os.R_OK) and _read_int(fpath) is not None:
                info["gpu_freq_path"] = fpath
                break
        if info["gpu_busy_path"] or info["gpu_power_path"] or info["gpu_driver"]:
            break

    for zdir in sorted(glob.glob("/sys/class/powercap/intel-rapl*")):
        energy = os.path.join(zdir, "energy_uj")
        if not os.path.exists(energy):
            continue
        zname = _read_text(os.path.join(zdir, "name")).strip() or os.path.basename(zdir)
        if os.access(energy, os.R_OK):
            val = _read_int(energy)
            if val is not None:
                max_r = _read_int(os.path.join(zdir, "max_energy_range_uj")) or 0
                info["rapl_zones"][zname] = {"energy": energy, "max_range": max_r}
        else:
            info["rapl_unreadable"] = True
    return info


def read_rapl_snapshot(zones: dict) -> dict:
    snap = {}
    for zname, meta in zones.items():
        val = _read_int(meta["energy"])
        if val is not None:
            snap[zname] = val
    return snap


def read_drm_fdinfo_ns(pids: set) -> dict:
    seen_clients = set()
    totals = {}
    for pid in pids:
        fddir = f"/proc/{pid}/fdinfo"
        try:
            entries = os.listdir(fddir)
        except OSError:
            continue
        for fd in entries:
            txt = _read_text(f"{fddir}/{fd}")
            if "drm-engine-" not in txt:
                continue
            cid = None
            eng = {}
            for line in txt.splitlines():
                if line.startswith("drm-client-id:"):
                    cid = line.split(":", 1)[1].strip()
                elif line.startswith("drm-engine-"):
                    k, v = line.split(":", 1)
                    parts = v.strip().split()
                    if parts and parts[0].isdigit():
                        ns = int(parts[0])
                        if len(parts) > 1 and parts[1] == "us":
                            ns *= 1000
                        eng[k] = ns
            if cid is not None:
                if cid in seen_clients:
                    continue
                seen_clients.add(cid)
            for k, ns in eng.items():
                totals[k] = totals.get(k, 0) + ns
    return totals


def sample_window(root_pid: int, tag: str, xserver_pid: int, sensors: dict, secs: float) -> dict:
    pids0 = find_browser_pids(root_pid, tag)
    all_pids0 = set(pids0)
    if xserver_pid > 0:
        all_pids0.add(xserver_pid)

    ticks0 = {p: pid_cpu_ticks(p) for p in pids0}
    x0 = pid_cpu_ticks(xserver_pid) if xserver_pid > 0 else 0
    rapl0 = read_rapl_snapshot(sensors["rapl_zones"])
    fdinfo0 = read_drm_fdinfo_ns(all_pids0)
    t0 = time.monotonic()

    busy_samples = []
    gpu_w_samples = []
    freq_samples = []
    deadline = t0 + secs
    while True:
        if sensors["gpu_busy_path"]:
            v = _read_int(sensors["gpu_busy_path"])
            if v is not None:
                busy_samples.append(float(v))
        if sensors["gpu_power_path"]:
            v = _read_int(sensors["gpu_power_path"])
            if v is not None:
                gpu_w_samples.append(v / 1e6)
        if sensors["gpu_freq_path"]:
            v = _read_int(sensors["gpu_freq_path"])
            if v is not None:
                freq_samples.append(float(v))
        rem = deadline - time.monotonic()
        if rem <= 0:
            break
        time.sleep(min(0.05, rem))

    pids1 = find_browser_pids(root_pid, tag)
    all_pids1 = set(pids1)
    if xserver_pid > 0:
        all_pids1.add(xserver_pid)
    t1 = time.monotonic()
    dt = max(t1 - t0, 1e-6)
    x1 = pid_cpu_ticks(xserver_pid) if xserver_pid > 0 else 0
    rapl1 = read_rapl_snapshot(sensors["rapl_zones"])
    fdinfo1 = read_drm_fdinfo_ns(all_pids1)

    total_ticks = 0
    host_ticks = 0
    by_comm = {}
    for p in pids1:
        cur = pid_cpu_ticks(p)
        prev = ticks0.get(p, 0)
        if cur >= prev:
            d = cur - prev
            total_ticks += d
            nm = proc_name(p)
            by_comm[nm] = by_comm.get(nm, 0) + d
            if nm == "ecef-host":
                host_ticks += d

    browser_cpu = (total_ticks / (CLK_TCK * dt)) * 100.0
    host_cpu = (host_ticks / (CLK_TCK * dt)) * 100.0
    xserver_cpu = (max(0, x1 - x0) / (CLK_TCK * dt)) * 100.0 if xserver_pid > 0 else None

    rapl_w = {}
    for zname, e0 in rapl0.items():
        if zname in rapl1:
            e1 = rapl1[zname]
            max_r = sensors["rapl_zones"][zname]["max_range"]
            diff = (e1 - e0) if e1 >= e0 else ((e1 + max_r - e0) if max_r > 0 else 0)
            rapl_w[zname] = round(diff / (1e6 * dt), 3)

    drm_eng_pct = {}
    for k, ns1 in fdinfo1.items():
        ns0 = fdinfo0.get(k, 0)
        if ns1 >= ns0:
            drm_eng_pct[k] = round(((ns1 - ns0) / (dt * 1e9)) * 100.0, 2)

    gpu_busy = round(statistics.mean(busy_samples), 2) if busy_samples else None
    if gpu_busy is None:
        for k in ("drm-engine-render", "drm-engine-rcs", "drm-engine-gfx"):
            if k in drm_eng_pct:
                gpu_busy = drm_eng_pct[k]
                break

    gpu_power_w = round(statistics.mean(gpu_w_samples), 3) if gpu_w_samples else None
    rapl_pkg_w = None
    for k in ("package-0", "package-0-0"):
        if k in rapl_w:
            rapl_pkg_w = rapl_w[k]
            break
    if rapl_pkg_w is None and rapl_w:
        rapl_pkg_w = next(iter(rapl_w.values()))

    return {
        "dt_s": round(dt, 3),
        "browser_cpu_pct": round(browser_cpu, 2),
        "host_cpu_pct": round(host_cpu, 2),
        "xserver_cpu_pct": round(xserver_cpu, 2) if xserver_cpu is not None else None,
        "gpu_busy_pct": gpu_busy,
        "gpu_power_w": gpu_power_w,
        "rapl_pkg_w": rapl_pkg_w,
        "rapl_zones_w": rapl_w,
        "drm_engine_pct": drm_eng_pct,
        "gpu_freq_mhz": round(statistics.mean(freq_samples), 1) if freq_samples else None,
        "by_comm_pct": {
            k: round((v / (CLK_TCK * dt)) * 100.0, 2)
            for k, v in sorted(by_comm.items(), key=lambda kv: (-kv[1], kv[0]))
        },
    }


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


def probe_display(display: str) -> dict:
    res = subprocess.run(
        ["xdpyinfo", "-display", display],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
    )
    if res.returncode != 0:
        return {"ok": False}
    out = res.stdout
    m = re.search(r"dimensions:\s+(\d+)x(\d+)\s+pixels", out)
    w, h = (int(m.group(1)), int(m.group(2))) if m else (1920, 1080)
    return {
        "ok": True,
        "width": w,
        "height": h,
        "dri3": "DRI3" in out,
        "present": "Present" in out,
    }


class EcefPowerDriver:
    def __init__(self, emacs_bin: str, ecef_dir: str, display: str, out_dir: str,
                 mode_name: str, run_idx: int, extra_env: dict):
        self.emacs_bin = emacs_bin
        self.ecef_dir = ecef_dir
        self.display = display
        self.out_dir = out_dir
        self.mode_name = mode_name
        self.extra_env = extra_env
        self.tag = f"ecef-power-{mode_name}-{os.getpid()}-{run_idx}-{int(time.time())}"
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

        for sub in ("data", "cache", "config", "state"):
            os.makedirs(os.path.join(self.xdg_dir, sub), exist_ok=True)

        env = os.environ.copy()
        env["DISPLAY"] = self.display
        env.pop("WAYLAND_DISPLAY", None)
        env.pop("SESSION_MANAGER", None)
        env["ECEF_BENCH_TAG"] = self.tag
        env["ECEF_BENCH_CTRL_PORT"] = str(ctrl_port)
        env["ECEF_BENCH_MODE"] = "reparent"
        env["XDG_DATA_HOME"] = os.path.join(self.xdg_dir, "data")
        env["XDG_CACHE_HOME"] = os.path.join(self.xdg_dir, "cache")
        env["XDG_CONFIG_HOME"] = os.path.join(self.xdg_dir, "config")
        env["XDG_STATE_HOME"] = os.path.join(self.xdg_dir, "state")
        env.update(self.extra_env)

        driver_el = os.path.join(os.path.dirname(os.path.abspath(__file__)), "ecef-bench-driver.el")
        stderr_path = os.path.join(self.out_dir, f"{self.tag}.stderr")
        stderr_f = open(stderr_path, "wb")
        self.proc = subprocess.Popen(
            [
                self.emacs_bin, "-Q",
                "-L", os.path.join(self.ecef_dir, "lisp"),
                "-l", driver_el,
            ],
            env=env, stdout=stderr_f, stderr=subprocess.STDOUT,
            start_new_session=True,
        )
        stderr_f.close()

        self.srv_sock.settimeout(0.5)
        deadline = time.monotonic() + 45.0
        while True:
            try:
                self.conn, _ = self.srv_sock.accept()
                break
            except socket.timeout:
                if self.proc.poll() is not None:
                    tail = _read_text(stderr_path)[-800:]
                    raise RuntimeError(f"ecef-power driver exited early (rc={self.proc.returncode}): {tail}")
                if time.monotonic() >= deadline:
                    tail = _read_text(stderr_path)[-800:]
                    raise TimeoutError(f"ecef-power driver did not connect within 45s: {tail}")
        self.conn.settimeout(30.0)
        self.conn_file = self.conn.makefile("rwb", buffering=0)
        ready = self.conn_file.readline().decode("utf-8").strip()
        if ready != "READY":
            raise RuntimeError(f"Expected READY from ecef-bench-driver, got {ready!r}")

    def cmd(self, line: str) -> str:
        self.conn_file.write((line + "\n").encode("utf-8"))
        resp = self.conn_file.readline().decode("utf-8").strip()
        if not resp.startswith("OK"):
            raise RuntimeError(f"ecef-bench-driver command {line!r} failed: {resp!r}")
        return resp[2:].strip()

    def stop(self):
        if self.conn_file is not None:
            try:
                self.cmd("QUIT")
            except Exception:
                pass
            try:
                self.conn_file.close()
            except Exception:
                pass
        if self.conn is not None:
            try:
                self.conn.close()
            except Exception:
                pass
        if self.srv_sock is not None:
            try:
                self.srv_sock.close()
            except Exception:
                pass
        if self.proc is not None:
            try:
                self.proc.wait(timeout=4.0)
            except subprocess.TimeoutExpired:
                pass
            kill_browser_pids(self.proc.pid, self.tag)
        shutil.rmtree(self.xdg_dir, ignore_errors=True)


WORKLOADS = [
    ("scroll-1080p", "scroll", "/scroll-1080p", 1920, 1080),
    ("scroll-4k",    "scroll", "/scroll-4k",    3840, 2160),
    ("video-1080p",  "video",  "/video-1080p",  1920, 1080),
    ("video-4k",     "video",  "/video-4k",     3840, 2160),
]


def percentile(vals: list, p: float):
    if not vals:
        return None
    s = sorted(vals)
    idx = min(len(s) - 1, max(0, int(round((p / 100.0) * (len(s) - 1)))))
    return s[idx]


def _merge_vaapi_log_flags(env: dict) -> dict:
    out = dict(env)
    cur = out.get("ECEF_CHROMIUM_FLAGS") or os.environ.get("ECEF_CHROMIUM_FLAGS", "")
    extras = []
    if not re.search(r"--enable-logging(?:=|\b)", cur):
        extras.append("--enable-logging=stderr")
    if "--vmodule=" not in cur:
        extras.append("--vmodule=vaapi_video_decoder=2,video_decoder_pipeline=2,vaapi_wrapper=1")
    if extras:
        out["ECEF_CHROMIUM_FLAGS"] = " ".join(p for p in [cur.strip(), *extras] if p)
    return out


def _parse_host_log_decode_state(host_log_path: str) -> dict:
    txt = _read_text(host_log_path)
    if not txt:
        return {}
    blocks = txt.split("==== ecef-host ")
    session = blocks[-1] if len(blocks) > 1 else txt
    disabled = ""
    path = ""
    mod = ""
    for line in session.splitlines():
        m_dis = re.search(r"(hw decode disabled:[^\r\n]*)", line)
        if m_dis:
            disabled = m_dis.group(1).strip()
            path = "sw-fallback"
            m_mod = re.search(r"(0x[0-9a-fA-F]+)", disabled)
            if m_mod:
                mod = m_mod.group(1).lower()
        elif ("VPP output layout safe for X11 import" in line or
              "VPP output layout native" in line or
              ("ecef-vaapi:" in line and "modifier 0x" in line)):
            m_mod = re.search(r"(0x[0-9a-fA-F]+)", line)
            if m_mod:
                mod = m_mod.group(1).lower()
                if not disabled:
                    if re.fullmatch(r"0x0+", mod):
                        path = "hw + LINEAR"
                    elif re.fullmatch(r"0x0*ffffffffffffff", mod):
                        path = "hw + implicit"
                    else:
                        path = f"hw + {mod}"
    return {
        "hw_decode_path": path,
        "vpp_modifier": mod,
        "hw_decode_disabled_reason": disabled,
    }


def _verify_hw_decode_diag(drv: EcefPowerDriver, mode_name: str) -> dict:
    diag = json.loads(drv.cmd("DIAG"))
    if not diag.get("hw_decode_path"):
        fb = _parse_host_log_decode_state(os.path.join(drv.xdg_dir, "state", "ecef", "host.log"))
        for k in ("hw_decode_path", "vpp_modifier", "hw_decode_disabled_reason"):
            if not diag.get(k) and fb.get(k):
                diag[k] = fb[k]
    path = (diag.get("hw_decode_path") or "").strip()
    reason = (diag.get("hw_decode_disabled_reason") or "").strip()
    mod = (diag.get("vpp_modifier") or "").strip()
    if mode_name == "gpu":
        valid_hw = path in ("hw + LINEAR", "hw + implicit") or path.startswith("hw + 0x")
        valid_sw = path == "sw-fallback" and bool(reason)
        if not (valid_hw or valid_sw):
            raise RuntimeError(
                f"GPU hardware-video-decode check failed: hw_decode_path={path!r} "
                f"vpp_modifier={mod!r} hw_decode_disabled_reason={reason!r} "
                "(expected 'hw + LINEAR', 'hw + implicit', 'hw + 0x...', or 'sw-fallback' with non-empty reason)"
            )
    return diag


def run_mode(mode_name: str, extra_env: dict, run_idx: int, args, disp_info: dict,
             xserver_pid: int, srv: PowerHTTPServer, sensors: dict, out_dir: str) -> dict:
    run_env = _merge_vaapi_log_flags(extra_env) if mode_name == "gpu" else extra_env
    drv = EcefPowerDriver(args.emacs, args.ecef_dir, args.display, out_dir,
                         mode_name, run_idx, run_env)
    drv.start()
    try:
        base = f"http://127.0.0.1:{srv.port}"
        srv.drain_events()
        drv.cmd(f"OPEN {base}/warmup")
        srv.wait_event("loaded", timeout=25.0)
        time.sleep(0.5)
        pipeline = drv.cmd("INFO")

        screen_w = disp_info.get("width", 1920)
        screen_h = disp_info.get("height", 1080)
        results = {}
        for wname, wkind, path, req_w, req_h in WORKLOADS:
            fw = min(req_w, screen_w)
            fh = min(req_h, screen_h)
            actual_sz = drv.cmd(f"RESIZE {fw} {fh}")
            srv.drain_events()
            drv.cmd(f"NAV {base}{path}")
            if wkind == "scroll":
                srv.wait_event("loaded", timeout=25.0)
            else:
                srv.wait_event("video_playing", timeout=25.0)
            time.sleep(args.warmup)
            pre_events = srv.drain_events()

            v_start = None
            if wkind == "video":
                ticks = [e for e in pre_events if e.get("event") == "video_tick"]
                if ticks:
                    v_start = ticks[-1]

            sample = sample_window(drv.proc.pid, drv.tag, xserver_pid, sensors, args.duration)
            post_events = srv.drain_events()

            frame_info = {"frame_size": actual_sz}
            if wkind == "scroll":
                iv = []
                for e in post_events:
                    if e.get("event") == "scroll_stats":
                        iv.extend(e.get("intervals", []))
                if iv:
                    med_ms = statistics.median(iv)
                    frame_info["fps"] = round(1000.0 / med_ms, 1) if med_ms > 0 else 0.0
                    frame_info["p95_ms"] = round(percentile(iv, 95), 2)
                else:
                    frame_info["fps"] = None
                    frame_info["p95_ms"] = None
            else:
                ticks = [e for e in post_events if e.get("event") == "video_tick"]
                if ticks:
                    first = v_start if v_start else ticks[0]
                    last = ticks[-1]
                    df = max(0, last.get("total_frames", 0) - first.get("total_frames", 0))
                    dd = max(0, last.get("dropped_frames", 0) - first.get("dropped_frames", 0))
                    dt_v = max(last.get("_recv_mono", 0) - first.get("_recv_mono", 0), 0.1)
                    frame_info["fps"] = round(df / dt_v, 1) if df > 0 else 0.0
                    frame_info["dropped_frames"] = dd
                else:
                    frame_info["fps"] = None
                    frame_info["dropped_frames"] = None

            sample.update(frame_info)
            results[wname] = sample
        diag = _verify_hw_decode_diag(drv, mode_name)
        return {"pipeline": pipeline, "diag": diag, "workloads": results}
    finally:
        drv.stop()


def med(vals):
    clean = [v for v in vals if v is not None]
    if not clean:
        return None
    return round(statistics.median(clean), 3)


def aggregate_runs(runs: list) -> dict:
    out = {}
    for wname, _, _, _, _ in WORKLOADS:
        ws = [r["workloads"][wname] for r in runs if wname in r["workloads"]]
        if not ws:
            continue
        out[wname] = {
            "frame_size": ws[-1].get("frame_size"),
            "gpu_busy_pct": med([w.get("gpu_busy_pct") for w in ws]),
            "gpu_power_w": med([w.get("gpu_power_w") for w in ws]),
            "rapl_pkg_w": med([w.get("rapl_pkg_w") for w in ws]),
            "browser_cpu_pct": med([w.get("browser_cpu_pct") for w in ws]),
            "host_cpu_pct": med([w.get("host_cpu_pct") for w in ws]),
            "xserver_cpu_pct": med([w.get("xserver_cpu_pct") for w in ws]),
            "fps": med([w.get("fps") for w in ws]),
            "p95_ms": med([w.get("p95_ms") for w in ws]),
            "dropped_frames": med([w.get("dropped_frames") for w in ws]),
        }
    return out


def fmt(v, suffix="", digits=1):
    if v is None:
        return "n/a"
    return f"{v:.{digits}f}{suffix}"


def fmt_delta(a, b, suffix="", digits=1):
    if a is None or b is None:
        return "n/a"
    d = a - b
    sign = "+" if d > 0 else ""
    return f"{sign}{d:.{digits}f}{suffix}"


def print_table(gpu_med: dict, sw_med: dict, meta: dict):
    print()
    print("=== ecef Power & GPU-Load Benchmark (VA-API GPU vs SW Video Decode) ===")
    print(f"Host: {meta['hostname']} | GPU: {meta['gpu_driver'] or '?'} ({meta['gpu_pci'] or '?'}) | "
          f"Display: {meta['display']} ({meta['display_kind']}, {meta['screen']})")
    print(f"Runs: {meta['runs']} (medians, {meta['duration_s']}s window) | "
          f"RAPL: {meta['rapl_status']}")
    print(f"GPU+VAAPI pipeline: {meta.get('gpu_pipeline', '?')} | decode={meta.get('gpu_decode_path', '?')} (mod={meta.get('gpu_vpp_modifier') or '?'})")
    print(f"GPU+SWdec pipeline: {meta.get('swdec_pipeline', '?')} | decode={meta.get('swdec_decode_path', '?')}")
    print()

    hdr = (
        f"{'Workload':<13} | {'Path':<6} | {'GPU%':>6} | {'GPU W':>6} | {'RAPL W':>7} | "
        f"{'CPU%':>6} | {'Host%':>6} | {'Xsrv%':>6} | {'FPS':>5}"
    )
    print(hdr)
    print("-" * len(hdr))
    for wname, _, _, _, _ in WORKLOADS:
        d = gpu_med.get(wname, {})
        g = sw_med.get(wname, {})
        if d:
            print(
                f"{wname:<13} | {'GPU':<6} | {fmt(d.get('gpu_busy_pct'), '%'):>6} | "
                f"{fmt(d.get('gpu_power_w'), 'W', 2):>6} | {fmt(d.get('rapl_pkg_w'), 'W', 2):>7} | "
                f"{fmt(d.get('browser_cpu_pct'), '%'):>6} | {fmt(d.get('host_cpu_pct'), '%'):>6} | "
                f"{fmt(d.get('xserver_cpu_pct'), '%'):>6} | {fmt(d.get('fps')):>5}"
            )
        if g:
            print(
                f"{'':<13} | {'SWdec':<6} | {fmt(g.get('gpu_busy_pct'), '%'):>6} | "
                f"{fmt(g.get('gpu_power_w'), 'W', 2):>6} | {fmt(g.get('rapl_pkg_w'), 'W', 2):>7} | "
                f"{fmt(g.get('browser_cpu_pct'), '%'):>6} | {fmt(g.get('host_cpu_pct'), '%'):>6} | "
                f"{fmt(g.get('xserver_cpu_pct'), '%'):>6} | {fmt(g.get('fps')):>5}"
            )
        if d and g:
            print(
                f"{'':<13} | {'delta':<6} | "
                f"{fmt_delta(d.get('gpu_busy_pct'), g.get('gpu_busy_pct'), '%'):>6} | "
                f"{fmt_delta(d.get('gpu_power_w'), g.get('gpu_power_w'), 'W', 2):>6} | "
                f"{fmt_delta(d.get('rapl_pkg_w'), g.get('rapl_pkg_w'), 'W', 2):>7} | "
                f"{fmt_delta(d.get('browser_cpu_pct'), g.get('browser_cpu_pct'), '%'):>6} | "
                f"{fmt_delta(d.get('host_cpu_pct'), g.get('host_cpu_pct'), '%'):>6} | "
                f"{fmt_delta(d.get('xserver_cpu_pct'), g.get('xserver_cpu_pct'), '%'):>6} | "
                f"{fmt_delta(d.get('fps'), g.get('fps')):>5}"
            )
        print("-" * len(hdr))


def main():
    ecef_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    ws_root = os.path.dirname(ecef_root)
    default_emacs = (
        os.environ.get("ECEF_TEST_EMACS")
        or os.environ.get("EMACS")
        or (os.path.join(ws_root, "build-notk", "src", "emacs")
            if os.path.isfile(os.path.join(ws_root, "build-notk", "src", "emacs")) else None)
        or shutil.which("emacs")
        or "emacs"
    )

    ap = argparse.ArgumentParser(description="ecef GPU/power/CPU benchmark")
    ap.add_argument("--runs", type=int, default=3, help="Number of runs (default: 3)")
    ap.add_argument("--duration", type=float, default=5.0, help="Measurement window in seconds (default: 5)")
    ap.add_argument("--warmup", type=float, default=2.0, help="Warmup seconds per workload (default: 2)")
    ap.add_argument("--display", default=":155", help="X11 display (started via gpu_x.py if absent)")
    ap.add_argument("--emacs", default=default_emacs, help="Emacs binary")
    ap.add_argument("--ecef-dir", default=ecef_root, help="ecef project root")
    ap.add_argument("--out-dir", default="", help="Temporary output/asset directory (cleaned up if omitted)")
    ap.add_argument("--json", default="", help="Write JSON results to this path")
    ap.add_argument("--only", choices=("both", "gpu", "swdec", "dri3", "gl"), default="both",
                    help="Run both paths or only one (dri3=gpu, gl=swdec)")
    args = ap.parse_args()

    disp_str = validate_display(args.display)
    args.display = disp_str
    run_gpu = args.only in ("both", "gpu", "dri3")
    run_sw = args.only in ("both", "swdec", "gl")

    auto_tmp = not bool(args.out_dir)
    out_dir = args.out_dir or tempfile.mkdtemp(prefix="ecef-bench-power-")
    os.makedirs(out_dir, exist_ok=True)
    asset_dir = os.path.join(os.path.expanduser("~"), ".cache", "ecef-bench-assets")
    videos = {
        "1080p": ensure_test_video(asset_dir, "test-1080p60.mp4", 1920, 1080, 60, 12),
        "4k": ensure_test_video(asset_dir, "test-4k60.mp4", 3840, 2160, 60, 12),
    }

    sensors = discover_sensors()
    gpux = None
    disp_info = probe_display(disp_str)
    if not disp_info.get("ok"):
        try:
            gpux = GpuX(disp_str, "3840x2160").start(timeout=60.0)
        except RuntimeError as exc:
            print(f"[bench-power] 3840x2160 display failed ({exc}); retrying 1920x1080", file=sys.stderr)
            gpux = GpuX(disp_str, "1920x1080").start(timeout=60.0)
        disp_info = probe_display(disp_str)
        disp_kind = "private-xwayland"
    else:
        disp_kind = "existing"
    xserver_pid = (gpux.pid if gpux is not None else 0) or find_xserver_pid(disp_str)

    srv = PowerHTTPServer(videos)
    try:
        if not disp_info.get("dri3"):
            print(f"[bench-power] WARNING: display {disp_str} ({disp_kind}) does not advertise DRI3!",
                  file=sys.stderr)

        gpu_runs = []
        sw_runs = []
        for i in range(1, args.runs + 1):
            if run_gpu:
                print(f"[bench-power] run {i}/{args.runs}: GPU+VAAPI...", file=sys.stderr)
                gpu_runs.append(run_mode("gpu", {"ECEF_HW_VIDEO_DECODE": "1"}, i, args,
                                         disp_info, xserver_pid, srv, sensors, out_dir))
            if run_sw:
                print(f"[bench-power] run {i}/{args.runs}: GPU+SWdec (ECEF_HW_VIDEO_DECODE=0)...",
                      file=sys.stderr)
                sw_runs.append(run_mode("swdec", {"ECEF_HW_VIDEO_DECODE": "0"}, i, args,
                                        disp_info, xserver_pid, srv, sensors, out_dir))

        gpu_med = aggregate_runs(gpu_runs)
        sw_med = aggregate_runs(sw_runs)
        rapl_status = (
            ", ".join(sorted(sensors["rapl_zones"].keys()))
            if sensors["rapl_zones"]
            else ("unreadable (root-only)" if sensors["rapl_unreadable"] else "not available")
        )
        meta = {
            "hostname": platform.node(),
            "kernel": platform.release(),
            "gpu_driver": sensors["gpu_driver"],
            "gpu_pci": sensors["gpu_pci"],
            "gpu_busy_path": sensors["gpu_busy_path"],
            "gpu_power_path": sensors["gpu_power_path"],
            "rapl_status": rapl_status,
            "display": disp_str,
            "display_kind": disp_kind,
            "screen": f"{disp_info.get('width', '?')}x{disp_info.get('height', '?')}",
            "display_dri3": disp_info.get("dri3", False),
            "runs": args.runs,
            "duration_s": args.duration,
            "gpu_pipeline": gpu_runs[-1]["pipeline"] if gpu_runs else None,
            "swdec_pipeline": sw_runs[-1]["pipeline"] if sw_runs else None,
            "gpu_decode_path": gpu_runs[-1]["diag"].get("hw_decode_path") if gpu_runs else None,
            "gpu_vpp_modifier": gpu_runs[-1]["diag"].get("vpp_modifier") if gpu_runs else None,
            "gpu_hw_decode_disabled_reason": gpu_runs[-1]["diag"].get("hw_decode_disabled_reason") if gpu_runs else None,
            "swdec_decode_path": sw_runs[-1]["diag"].get("hw_decode_path") if sw_runs else None,
        }
        print_table(gpu_med, sw_med, meta)
        if args.json:
            os.makedirs(os.path.dirname(os.path.abspath(args.json)), exist_ok=True)
            with open(args.json, "w", encoding="utf-8") as f:
                json.dump({
                    "meta": meta,
                    "medians": {"gpu": gpu_med, "swdec": sw_med},
                    "runs": {"gpu": gpu_runs, "swdec": sw_runs},
                }, f, indent=2)
            print(f"\nWrote {args.json}")
    finally:
        srv.shutdown()
        srv.server_close()
        if gpux is not None:
            gpux.stop()
        if auto_tmp:
            shutil.rmtree(out_dir, ignore_errors=True)


if __name__ == "__main__":
    main()
