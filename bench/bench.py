#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Cross-engine benchmark suite & statistical regression checker for ecef.

Measures on the SAME GPU X display (:150-:169 / :183-:185), SAME viewport, and
SAME local HTTP pages across ecef and google-chrome:
  - Cold startup & warm first-paint latency
  - Page-load time (400-card DOM)
  - Key-to-keydown (perf_now - event.timeStamp) & key-to-present (XTest+XGetImage)
  - Scroll-to-present latency, scroll rAF p50/p95, dropped frames, PDF%
  - Hover seekbar PDF% & input-to-present p95
  - Video 720p30 VP8 & 1080p60 H.264 CPU%, video PDF%, video input-to-present p95
  - Idle CPU%, CSS anim CPU%, 4K canvas ms/frame, Emacs max stall ms
  - PSS / RSS total + per-role RSS (emacs, host, web/view), process count

Usage:
  bench/bench.py                          # run ecef, chrome
  bench/bench.py --engines ecef           # subset of engines
  bench/bench.py --head-to-head           # interleaved x5 ecef vs chrome judged vs baselines.json
  bench/bench.py --check                  # MWU check vs bench/history.jsonl (fallback: baselines.json)
  bench/bench.py --check-slos             # also fail if tests/cuj/cujs.json SLOs miss
  bench/bench.py --record-baseline        # save bench/results.json medians to tests/baselines.json
  bench/bench.py --self-test              # verify MWU, fallback, history, SLOs, and head-to-head
"""

import argparse
import hashlib
import http.server
import io
import json
import math
import os
import random
import re
import shutil
import signal
import socketserver
import statistics
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
from contextlib import redirect_stdout
from pathlib import Path

HERE = Path(__file__).resolve().parent
ECEF_DIR = HERE.parent
ROOT_DIR = ECEF_DIR.parent
_CANDIDATE_EMACS = ROOT_DIR / "build-notk" / "src" / "emacs"
DEFAULT_EMACS = Path(
    os.environ.get("ECEF_TEST_EMACS")
    or os.environ.get("EMACS")
    or (str(_CANDIDATE_EMACS) if _CANDIDATE_EMACS.is_file() else (shutil.which("emacs") or str(_CANDIDATE_EMACS)))
)

sys.path.insert(0, str(ECEF_DIR / "tests"))
from gpu_x import GpuX, has_dri3, validate_display  # noqa: E402

CLK_TCK = os.sysconf(os.sysconf_names["SC_CLK_TCK"])
MIN_BASELINE_RUNS = 7
DEFAULT_ALPHA = 0.05
DEFAULT_WINDOW = 30

# Canonical floor table: metric_name -> (unit, min_abs_delta, higher_is_better)
DEFAULT_METRIC_FLOORS: dict[str, tuple[str, float, bool]] = {
    "idle_cpu_pct": ("%", 0.2, False),
    "key_latency_p50_ms": ("ms", 0.5, False),
    "key_latency_p95_ms": ("ms", 1.0, False),
    "key_present_p50_ms": ("ms", 1.0, False),
    "key_present_p95_ms": ("ms", 1.5, False),
    "scroll_raf_p50_ms": ("ms", 1.0, False),
    "scroll_raf_p95_ms": ("ms", 1.0, False),
    "scroll_dropped_frames": ("frames", 2.0, False),
    "scroll_long_frames": ("frames", 2.0, False),
    "scroll_pdf_pct": ("%", 2.0, False),
    "scroll_input_present_p95_ms": ("ms", 2.0, False),
    "scroll_present_p50_ms": ("ms", 1.0, False),
    "scroll_present_p95_ms": ("ms", 1.5, False),
    "hover_pdf_pct": ("%", 2.0, False),
    "hover_input_present_p95_ms": ("ms", 2.0, False),
    "video_pdf_pct": ("%", 2.0, False),
    "video_input_present_p95_ms": ("ms", 2.0, False),
    "first_paint_ms": ("ms", 5.0, False),
    "rss_emacs_mb": ("MB", 3.0, False),
    "rss_host_mb": ("MB", 5.0, False),
    "rss_web_per_view_mb": ("MB", 5.0, False),
    "sw_4k_ms_per_frame": ("ms", 0.5, False),
    "max_stall_ms": ("ms", 2.0, False),
    "startup_ms": ("ms", 25.0, False),
    "page_load_ms": ("ms", 15.0, False),
    "page_load_wall_ms": ("ms", 15.0, False),
    "page_load_dom_ms": ("ms", 15.0, False),
    "scroll_cpu_pct": ("%", 2.0, False),
    "anim_cpu_pct": ("%", 2.0, False),
    "video_cpu_pct": ("%", 3.0, False),
    "video_h264_cpu_pct": ("%", 3.0, False),
    "pss_mb": ("MiB", 8.0, False),
    "pss_total_mb": ("MB", 8.0, False),
    "pss_priv_mb": ("MB", 8.0, False),
    "pss_host_mb": ("MB", 5.0, False),
    "pss_web_per_view_mb": ("MB", 5.0, False),
    "rss_mb": ("MiB", 8.0, False),
    "process_count": ("procs", 1.0, False),
}

# Full per-metric tolerance specs matching tests/baselines.json + bench.py extras.
DEFAULT_THRESHOLDS: dict[str, dict] = {
    "idle_cpu_pct":                {"max_ratio": 1.50, "max_abs_delta": 0.5,  "min_rel_delta": 0.05, "min_abs_delta": 0.2,  "unit": "%"},
    "key_latency_p50_ms":          {"max_ratio": 1.35, "max_abs_delta": 5.0,  "min_rel_delta": 0.05, "min_abs_delta": 0.5,  "unit": "ms"},
    "key_latency_p95_ms":          {"max_ratio": 1.40, "max_abs_delta": 8.0,  "min_rel_delta": 0.05, "min_abs_delta": 1.0,  "unit": "ms"},
    "scroll_raf_p95_ms":           {"max_ratio": 1.30, "max_abs_delta": 5.0,  "min_rel_delta": 0.05, "min_abs_delta": 1.0,  "unit": "ms"},
    "scroll_dropped_frames":       {"max_ratio": 1.50, "max_abs_delta": 3.0,  "min_rel_delta": 0.05, "min_abs_delta": 2.0,  "unit": "frames"},
    "scroll_pdf_pct":              {"max_ratio": 1.50, "max_abs_delta": 5.0,  "min_rel_delta": 0.05, "min_abs_delta": 2.0,  "unit": "%"},
    "scroll_input_present_p95_ms": {"max_ratio": 1.40, "max_abs_delta": 10.0, "min_rel_delta": 0.05, "min_abs_delta": 2.0,  "unit": "ms"},
    "hover_pdf_pct":               {"max_ratio": 1.50, "max_abs_delta": 5.0,  "min_rel_delta": 0.05, "min_abs_delta": 2.0,  "unit": "%"},
    "hover_input_present_p95_ms":  {"max_ratio": 1.40, "max_abs_delta": 10.0, "min_rel_delta": 0.05, "min_abs_delta": 2.0,  "unit": "ms"},
    "video_pdf_pct":               {"max_ratio": 1.50, "max_abs_delta": 5.0,  "min_rel_delta": 0.05, "min_abs_delta": 2.0,  "unit": "%"},
    "video_input_present_p95_ms":  {"max_ratio": 1.40, "max_abs_delta": 10.0, "min_rel_delta": 0.05, "min_abs_delta": 2.0,  "unit": "ms"},
    "first_paint_ms":              {"max_ratio": 1.35, "max_abs_delta": 40.0, "min_rel_delta": 0.05, "min_abs_delta": 5.0,  "unit": "ms"},
    "rss_emacs_mb":                {"max_ratio": 1.25, "max_abs_delta": 15.0, "min_rel_delta": 0.05, "min_abs_delta": 3.0,  "unit": "MB"},
    "rss_host_mb":                 {"max_ratio": 1.25, "max_abs_delta": 15.0, "min_rel_delta": 0.05, "min_abs_delta": 5.0,  "unit": "MB", "informational": True},
    "rss_web_per_view_mb":         {"max_ratio": 1.25, "max_abs_delta": 15.0, "min_rel_delta": 0.05, "min_abs_delta": 5.0,  "unit": "MB", "informational": True},
    "pss_total_mb":                {"max_ratio": 1.25, "max_abs_delta": 25.0, "min_rel_delta": 0.05, "min_abs_delta": 8.0,  "unit": "MB"},
    "pss_priv_mb":                 {"max_ratio": 1.25, "max_abs_delta": 25.0, "min_rel_delta": 0.05, "min_abs_delta": 8.0,  "unit": "MB", "informational": True},
    "pss_host_mb":                 {"max_ratio": 1.25, "max_abs_delta": 35.0, "min_rel_delta": 0.05, "min_abs_delta": 5.0,  "unit": "MB", "informational": True},
    "pss_web_per_view_mb":         {"max_ratio": 1.25, "max_abs_delta": 10.0, "min_rel_delta": 0.05, "min_abs_delta": 3.0,  "unit": "MB"},
    "sw_4k_ms_per_frame":          {"max_ratio": 1.35, "max_abs_delta": 5.0,  "min_rel_delta": 0.05, "min_abs_delta": 0.5,  "unit": "ms"},
    "max_stall_ms":                {"max_ratio": 1.50, "max_abs_delta": 10.0, "min_rel_delta": 0.05, "min_abs_delta": 2.0,  "unit": "ms"},
}
for _mk, (_unit, _floor, _hib) in DEFAULT_METRIC_FLOORS.items():
    if _mk not in DEFAULT_THRESHOLDS:
        DEFAULT_THRESHOLDS[_mk] = {
            "max_ratio": 1.35,
            "max_abs_delta": max(5.0, _floor * 4.0),
            "min_rel_delta": 0.05,
            "min_abs_delta": _floor,
            "unit": _unit,
        }


def pctl(vals: list[float], q: float) -> float:
    if not vals:
        return 0.0
    s = sorted(vals)
    idx = min(len(s) - 1, max(0, int(math.ceil(q * len(s)) - 1)))
    return float(s[idx])


def compute_pdf_pct(rafs: list[float], hz: float = 60.0) -> float:
    if not rafs:
        return 0.0
    period = 1000.0 / (hz if hz > 0 else 60.0)
    presented = len(rafs)
    dropped = sum(max(0, round(dt / period) - 1) for dt in rafs if dt > 0)
    total = presented + dropped
    return round((100.0 * dropped / total), 3) if total > 0 else 0.0


def display_active(disp: str) -> bool:
    env = os.environ.copy()
    env["DISPLAY"] = disp
    r = subprocess.run(["xdpyinfo"], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return r.returncode == 0


def get_loadavg() -> list[float]:
    try:
        return [round(x, 2) for x in os.getloadavg()]
    except OSError:
        return []


def collect_tree_metadata(proj_dir: Path) -> dict:
    meta: dict[str, object] = {
        "git_rev": None,
        "git_dirty": None,
        "version": None,
        "tree_hash": None,
    }
    ecef_el = proj_dir / "lisp" / "ecef.el"
    if ecef_el.is_file():
        # `ecef-version', not the `Version:' header, which changes only in
        # the native-bundle pin commit (ADR-024).
        m = re.search(r'^\(defconst ecef-version "([^"]+)"', ecef_el.read_text(errors="replace"), re.M)
        if m:
            meta["version"] = m.group(1).strip()

    try:
        r = subprocess.run(
            ["git", "-C", str(proj_dir), "rev-parse", "--short", "HEAD"],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, timeout=5,
        )
        if r.returncode == 0:
            meta["git_rev"] = r.stdout.strip()
            s = subprocess.run(
                ["git", "-C", str(proj_dir), "status", "--porcelain"],
                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, timeout=5,
            )
            if s.returncode == 0:
                meta["git_dirty"] = bool(s.stdout.strip())
    except (OSError, subprocess.SubprocessError):
        pass

    h = hashlib.sha256()
    paths: list[Path] = []
    cm = proj_dir / "CMakeLists.txt"
    if cm.is_file():
        paths.append(cm)
    for sub, pats in (("module", ("*.c", "*.h")), ("host", ("*.cpp", "*.h")), ("lisp", ("*.el",))):
        d = proj_dir / sub
        if d.is_dir():
            for pat in pats:
                paths.extend(d.glob(pat))
    for p in sorted(set(paths)):
        h.update(str(p.relative_to(proj_dir)).encode())
        h.update(b"\0")
        h.update(p.read_bytes())
        h.update(b"\0")
    if paths:
        meta["tree_hash"] = h.hexdigest()[:12]
    return meta


# ---------------------------------------------------------------------------
# Process accounting
# ---------------------------------------------------------------------------


def proc_tree(root_pid: int) -> list[int]:
    seen = set()
    stack = [root_pid]
    while stack:
        p = stack.pop()
        if p in seen or not os.path.exists(f"/proc/{p}/stat"):
            continue
        seen.add(p)
        try:
            for tid in os.listdir(f"/proc/{p}/task"):
                cpath = f"/proc/{p}/task/{tid}/children"
                try:
                    for tok in open(cpath).read().split():
                        cp = int(tok)
                        if cp not in seen:
                            stack.append(cp)
                except OSError:
                    pass
        except OSError:
            pass
    return sorted(seen)


def tagged_pids(tag: str) -> list[int]:
    out = []
    needle = f"ECEF_BENCH_TAG={tag}".encode()
    for name in os.listdir("/proc"):
        if not name.isdigit():
            continue
        pid = int(name)
        if pid == os.getpid():
            continue
        try:
            data = open(f"/proc/{pid}/environ", "rb").read()
            if needle in data.split(b"\0"):
                out.append(pid)
        except OSError:
            pass
    return sorted(out)


def cpu_ticks(pids: list[int]) -> int:
    total = 0
    for p in pids:
        try:
            raw = open(f"/proc/{p}/stat").read()
            rp = raw.rfind(")")
            fields = raw[rp + 2:].split()
            total += int(fields[11]) + int(fields[12])
        except (OSError, IndexError, ValueError):
            pass
    return total


def mem_kb(pids: list[int]) -> tuple[int, int]:
    pss = 0
    rss = 0
    for p in pids:
        try:
            for line in open(f"/proc/{p}/smaps_rollup"):
                if line.startswith("Pss:"):
                    pss += int(line.split()[1])
                elif line.startswith("Rss:"):
                    rss += int(line.split()[1])
        except OSError:
            pass
    return pss, rss


def pid_rss_kb(pid: int) -> int:
    try:
        for line in open(f"/proc/{pid}/status"):
            if line.startswith("VmRSS:"):
                return int(line.split()[1])
    except OSError:
        pass
    return 0


def proc_name(pid: int) -> str:
    try:
        cmdline = open(f"/proc/{pid}/cmdline", "rb").read().decode("latin1")
        if cmdline:
            argv0 = cmdline.split("\0", 1)[0].strip()
            if argv0:
                base = os.path.basename(argv0.split()[0])
                if base:
                    return base
        return open(f"/proc/{pid}/comm").read().strip()
    except OSError:
        return ""


def _pid_smaps_kb(pid: int) -> tuple[int, int]:
    """Return (Pss_kb, Pss_Anon+Pss_Shmem_kb) from /proc/<pid>/smaps_rollup."""
    pss = 0
    anon = shmem = None
    try:
        for line in open(f"/proc/{pid}/smaps_rollup"):
            if line.startswith("Pss:"):
                pss = int(line.split()[1])
            elif line.startswith("Pss_Anon:"):
                anon = int(line.split()[1])
            elif line.startswith("Pss_Shmem:"):
                shmem = int(line.split()[1])
    except OSError:
        return 0, 0
    priv = (anon + (shmem or 0)) if anon is not None else pss
    return pss, priv


def pid_pss_kb(pid: int) -> int:
    return _pid_smaps_kb(pid)[0]


def pid_priv_pss_kb(pid: int) -> int:
    return _pid_smaps_kb(pid)[1]


def mem_breakdown_mb(tag: str, root_pid: int | None, engine: str, n_views: int = 1) -> dict[str, float | None]:
    """Return RSS and PSS breakdowns across emacs, host, and renderer/web processes."""
    pids = set(tagged_pids(tag))
    if root_pid:
        pids.update(proc_tree(root_pid))
    rss_emacs_kb = rss_host_kb = rss_web_kb = 0
    pss_emacs_kb = pss_tot_kb = pss_priv_kb = pss_host_kb = pss_web_kb = 0
    pss_browser_kb = pss_gpu_kb = pss_utility_kb = pss_zygote_kb = 0
    for p in pids:
        nm = proc_name(p)
        if not nm:
            continue
        r = pid_rss_kb(p)
        ps, priv_ps = _pid_smaps_kb(p)
        pss_tot_kb += ps
        pss_priv_kb += priv_ps
        cmd = ""
        try:
            cmd = open(f"/proc/{p}/cmdline", "rb").read().decode("latin1")
        except OSError:
            pass
        if nm == "emacs":
            rss_emacs_kb += r
            pss_emacs_kb += ps
        elif engine == "ecef":
            if nm == "ecef-host":
                rss_host_kb += r
                pss_host_kb += ps
                pss_browser_kb += ps
            elif nm.startswith("ecef-helper"):
                if "--type=renderer" in cmd:
                    rss_web_kb += r
                    pss_web_kb += ps
                else:
                    rss_host_kb += r
                    pss_host_kb += ps
                    if "--type=gpu-process" in cmd:
                        pss_gpu_kb += ps
                    elif "--type=utility" in cmd:
                        pss_utility_kb += ps
                    elif "--type=zygote" in cmd:
                        pss_zygote_kb += ps
                    else:
                        pss_browser_kb += ps
        else:
            if "--type=renderer" in cmd:
                rss_web_kb += r
                pss_web_kb += ps
            else:
                # Parity with ecef: count browser, gpu-process, utility, and zygote in host.
                rss_host_kb += r
                pss_host_kb += ps
                if "--type=gpu-process" in cmd:
                    pss_gpu_kb += ps
                elif "--type=utility" in cmd:
                    pss_utility_kb += ps
                elif "--type=zygote" in cmd:
                    pss_zygote_kb += ps
                else:
                    pss_browser_kb += ps
    div = max(1, n_views)
    return {
        "rss_emacs_mb": round(rss_emacs_kb / 1024.0, 2) if engine == "ecef" else None,
        "rss_host_mb": round(rss_host_kb / 1024.0, 2),
        "rss_web_per_view_mb": round((rss_web_kb / 1024.0) / div, 2),
        "pss_total_mb": round(pss_tot_kb / 1024.0, 2),
        "pss_browser_only_mb": round((pss_tot_kb - pss_emacs_kb) / 1024.0, 2),
        "pss_emacs_mb": round(pss_emacs_kb / 1024.0, 2) if engine == "ecef" else None,
        "pss_priv_mb": round(pss_priv_kb / 1024.0, 2),
        "pss_host_mb": round(pss_host_kb / 1024.0, 2),
        "pss_browser_mb": round(pss_browser_kb / 1024.0, 2),
        "pss_gpu_mb": round(pss_gpu_kb / 1024.0, 2),
        "pss_utility_mb": round(pss_utility_kb / 1024.0, 2),
        "pss_zygote_mb": round(pss_zygote_kb / 1024.0, 2),
        "pss_renderer_total_mb": round(pss_web_kb / 1024.0, 2),
        "pss_web_per_view_mb": round((pss_web_kb / 1024.0) / div, 2),
    }


def browser_pids(tag: str, root_pid: int | None = None, exclude_emacs: bool = True) -> list[int]:
    pids = set(tagged_pids(tag))
    if root_pid:
        pids.update(proc_tree(root_pid))
    if not exclude_emacs:
        return sorted(pids)
    out = []
    for p in sorted(pids):
        if root_pid and p == root_pid:
            continue
        try:
            comm = open(f"/proc/{p}/comm").read().strip()
            if comm == "emacs":
                continue
            out.append(p)
        except OSError:
            pass
    return out


def kill_pids(pids: list[int]) -> None:
    for sig in (signal.SIGTERM, signal.SIGKILL):
        alive = []
        for p in pids:
            try:
                os.kill(p, sig)
                alive.append(p)
            except OSError:
                pass
        if not alive:
            return
        deadline = time.monotonic() + (1.5 if sig == signal.SIGTERM else 0.5)
        while time.monotonic() < deadline:
            if not any(os.path.exists(f"/proc/{p}/stat") for p in alive):
                return
            time.sleep(0.05)


# ---------------------------------------------------------------------------
# Benchmark HTML pages & local HTTP server
# ---------------------------------------------------------------------------

_NAV_JS = """
<script>
(function(){
  var cur = location.href;
  function poll() {
    fetch('/nav_wait?cur=' + encodeURIComponent(cur)).then(function(r){ return r.text(); }).then(function(u){
      if (u && u !== cur) { location.href = u; }
      else { setTimeout(poll, 50); }
    }).catch(function(){ setTimeout(poll, 200); });
  }
  setTimeout(poll, 100);
})();
</script>
"""


def make_pages(page_dir: Path) -> None:
    (page_dir / "static.html").write_text(
        """<!doctype html><html><head><meta charset="utf-8"><title>Bench Static</title></head>
<body style="margin:0;background:#f8f9fa;font:16px sans-serif">
<h1 style="padding:16px">Static Benchmark Page</h1>
<script>
window.addEventListener('load', () => {
  requestAnimationFrame(() => fetch('/beacon?tag=static_ready&t=' + Date.now()).catch(()=>{}));
});
</script>""" + _NAV_JS + "</body></html>"
    )

    (page_dir / "firstpaint.html").write_text(
        """<!doctype html><html><head><meta charset="utf-8"><title>Bench First Paint</title>
<style>body{margin:0;background:#eef2f7;font:16px sans-serif}.card{margin:12px;padding:12px;background:#fff;border-radius:6px}</style>
<script>
(function(){
  var sent = false, fcpStart = null, rafNow = null;
  function send() {
    if (sent) return;
    if (fcpStart !== null || rafNow !== null) {
      sent = true;
      var w = (fcpStart !== null) ? (performance.timeOrigin + fcpStart) : (performance.timeOrigin + rafNow);
      fetch('/beacon?tag=firstpaint_ready&wall_ms=' + w.toFixed(3)).catch(()=>{});
    }
  }
  try {
    var po = new PerformanceObserver(function(list) {
      var entries = list.getEntries();
      for (var i = 0; i < entries.length; i++) {
        if (entries[i].name === 'first-contentful-paint') {
          fcpStart = entries[i].startTime;
          po.disconnect();
          send();
          return;
        }
      }
    });
    po.observe({type: 'paint', buffered: true});
  } catch (e) {}
  window.addEventListener('DOMContentLoaded', function() {
    requestAnimationFrame(function() {
      rafNow = performance.now();
      setTimeout(send, 40);
    });
  });
})();
</script></head><body><div class="card"><h1>First Paint</h1><p>Warm open probe.</p></div>""" + _NAV_JS + "</body></html>"""
    )

    (page_dir / "heavy.html").write_text(
        """<!doctype html><html><head><meta charset="utf-8"><title>Bench Heavy</title>
<style>
body{margin:0;font:15px sans-serif;background:#fff}
.card{height:90px;margin:8px;padding:10px;border-left:6px solid hsl(var(--h),60%,45%);
      background:#f4f4f6;border-radius:4px;box-shadow:0 1px 3px rgba(0,0,0,0.08)}
</style></head><body><div id="cards"></div>
<script>
const t0 = performance.now();
const c = document.getElementById('cards');
for (let i = 0; i < 400; i++) {
  const d = document.createElement('div');
  d.className = 'card';
  d.style.setProperty('--h', (i * 37) % 360);
  d.innerHTML = '<b>Card #' + i + '</b><p>Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor.</p>';
  c.appendChild(d);
}
window.addEventListener('load', () => {
  requestAnimationFrame(() => {
    const dt = (performance.now() - t0).toFixed(2);
    fetch('/beacon?tag=heavy_loaded&ms=' + dt).catch(()=>{});
  });
});
</script>""" + _NAV_JS + "</body></html>"
    )

    (page_dir / "latency.html").write_text(
        """<!doctype html><html><head><meta charset="utf-8"><title>Bench Latency</title>
<style>html,body{margin:0;width:100vw;height:100vh;overflow:hidden;background:#000}</style>
</head><body tabindex="0">
<script>
let flip = false;
const keyLats = [];
function toggle() {
  flip = !flip;
  document.documentElement.style.background = flip ? '#ffffff' : '#000000';
  document.body.style.background = flip ? '#ffffff' : '#000000';
}
window.addEventListener('keydown', (e) => {
  const now = performance.now();
  if (e.key === 'a') keyLats.push(Math.max(0, +(now - e.timeStamp).toFixed(3)));
  if (e.key === 'r') {
    fetch('/report', {
      method: 'POST',
      headers: {'Content-Type': 'application/json'},
      body: JSON.stringify({key_lats: keyLats})
    }).catch(()=>{});
    return;
  }
  toggle();
}, true);
window.addEventListener('wheel', toggle, {passive: true, capture: true});
window.addEventListener('load', () => {
  document.body.focus();
  requestAnimationFrame(() => fetch('/beacon?tag=latency_ready').catch(()=>{}));
});
</script>""" + _NAV_JS + "</body></html>"
    )

    (page_dir / "scroll.html").write_text(
        """<!doctype html><html><head><meta charset="utf-8"><title>Bench Scroll</title>
<style>
body{margin:0;font:15px sans-serif}
.card{height:120px;margin:8px;border-left:6px solid hsl(var(--h),60%,45%);background:#f4f4f4;padding:8px}
</style></head><body><div id="cards"></div>
<script>
const c = document.getElementById('cards');
for (let i = 0; i < 500; i++) {
  const d = document.createElement('div');
  d.className = 'card'; d.style.setProperty('--h', (i * 37) % 360);
  d.textContent = 'Scroll card ' + i + ' — smooth scrolling benchmark content.';
  c.appendChild(d);
}
const rafs = [];
let last = 0, recording = false;
function tick(t) {
  if (recording && last) rafs.push(+(t - last).toFixed(2));
  last = t;
  requestAnimationFrame(tick);
}
requestAnimationFrame(tick);
window.addEventListener('wheel', () => { recording = true; }, {passive: true, capture: true});
window.addEventListener('keydown', e => {
  if (e.key === 'r') {
    recording = false;
    fetch('/report', {
      method: 'POST',
      headers: {'Content-Type': 'application/json'},
      body: JSON.stringify({raf: rafs, scrollY: window.scrollY})
    }).catch(()=>{});
  }
}, true);
window.addEventListener('load', () => {
  requestAnimationFrame(() => fetch('/beacon?tag=scroll_ready').catch(()=>{}));
});
</script>""" + _NAV_JS + "</body></html>"
    )

    (page_dir / "hover.html").write_text(
        """<!doctype html><html><head><meta charset="utf-8"><title>Bench Hover</title>
<style>
html,body{margin:0;width:100vw;height:100vh;overflow:hidden;background:#000;font:14px sans-serif;color:#fff}
#track{position:relative;margin:240px 60px 0 60px;height:80px;background:#333;border-radius:6px}
#fill{position:absolute;left:0;top:0;bottom:0;width:0;background:#39f;border-radius:6px}
#tip{position:absolute;top:-34px;left:0;padding:4px 8px;background:#222;border:1px solid #888;white-space:nowrap}
</style></head><body>
<div id="track"><div id="fill"></div><div id="tip">0px</div></div>
<script>
const track = document.getElementById('track');
const fill = document.getElementById('fill');
const tip = document.getElementById('tip');
const rafs = [];
let last = 0, recording = false, flip = false;
function tick(t) {
  if (recording && last) rafs.push(+(t - last).toFixed(2));
  last = t;
  requestAnimationFrame(tick);
}
requestAnimationFrame(tick);
track.addEventListener('pointermove', (e) => {
  recording = true;
  flip = !flip;
  document.documentElement.style.background = flip ? '#ffffff' : '#000000';
  document.body.style.background = flip ? '#ffffff' : '#000000';
  const r = track.getBoundingClientRect();
  const x = Math.max(0, Math.min(r.width, e.clientX - r.left));
  fill.style.width = x + 'px';
  tip.style.left = x + 'px';
  tip.textContent = Math.round(x) + 'px';
});
window.addEventListener('keydown', e => {
  if (e.key === 'r') {
    recording = false;
    fetch('/report', {
      method: 'POST',
      headers: {'Content-Type': 'application/json'},
      body: JSON.stringify({raf: rafs})
    }).catch(()=>{});
  }
}, true);
window.addEventListener('load', () => {
  requestAnimationFrame(() => fetch('/beacon?tag=hover_ready').catch(()=>{}));
});
</script>""" + _NAV_JS + "</body></html>"
    )

    (page_dir / "anim.html").write_text(
        """<!doctype html><html><head><meta charset="utf-8"><title>Bench Anim</title>
<style>
body{margin:0;background:#111;display:flex;align-items:center;justify-content:center;height:100vh}
.box{width:180px;height:180px;margin:20px;background:linear-gradient(135deg,#f63,#39f);
     border-radius:16px;animation:spin 1s linear infinite}
@keyframes spin{to{transform:rotate(360deg)}}
</style></head><body><div class="box"></div><div class="box"></div><div class="box"></div>
<script>
window.addEventListener('load', () => {
  requestAnimationFrame(() => fetch('/beacon?tag=anim_ready').catch(()=>{}));
});
</script>""" + _NAV_JS + "</body></html>"
    )

    (page_dir / "video.html").write_text(
        """<!doctype html><html><head><meta charset="utf-8"><title>Bench Video</title>
<style>
html,body{margin:0;width:100vw;height:100vh;background:#000;overflow:hidden}
video{width:100%;height:100%;object-fit:contain;display:block}
#bar{position:absolute;left:40px;right:40px;bottom:24px;height:56px;background:#000;border:2px solid #666;border-radius:4px}
#knob{position:absolute;top:12px;left:0;width:12px;height:32px;background:#f44;border-radius:2px}
</style></head>
<body>
<video id="v" src="/clip.webm" autoplay muted playsinline loop></video>
<div id="bar"><div id="knob"></div></div>
<script>
const v = document.getElementById('v');
const bar = document.getElementById('bar');
const knob = document.getElementById('knob');
let sent = false, flip = false, last = 0, recording = true;
const rafs = [];
function tick(t) {
  if (recording && last) rafs.push(+(t - last).toFixed(2));
  last = t;
  requestAnimationFrame(tick);
}
requestAnimationFrame(tick);
bar.addEventListener('pointermove', (e) => {
  flip = !flip;
  bar.style.background = flip ? '#ffffff' : '#000000';
  const r = bar.getBoundingClientRect();
  const x = Math.max(0, Math.min(r.width - 12, e.clientX - r.left));
  knob.style.left = x + 'px';
});
window.addEventListener('keydown', e => {
  if (e.key === 'r') {
    recording = false;
    const q = v.getVideoPlaybackQuality ? v.getVideoPlaybackQuality() : {};
    fetch('/report', {
      method: 'POST',
      headers: {'Content-Type': 'application/json'},
      body: JSON.stringify({
        raf: rafs,
        total_frames: q.totalVideoFrames || 0,
        dropped_frames: q.droppedVideoFrames || 0
      })
    }).catch(()=>{});
  }
}, true);
function onF() {
  if (!sent) { sent = true; fetch('/beacon?tag=video_ready').catch(()=>{}); }
}
if (v.requestVideoFrameCallback) v.requestVideoFrameCallback(onF);
else v.addEventListener('playing', onF);
</script>""" + _NAV_JS + "</body></html>"
    )

    (page_dir / "video_h264.html").write_text(
        """<!doctype html><html><head><meta charset="utf-8"><title>Bench Video H264</title></head>
<body style="margin:0;background:#000">
<video id="v" src="/clip1080p60.mp4" autoplay muted playsinline loop width="960" height="540"></video>
<script>
const v = document.getElementById('v');
let sent = false;
function onF() {
  if (!sent) { sent = true; fetch('/beacon?tag=video_h264_ready').catch(()=>{}); }
}
if (v.requestVideoFrameCallback) v.requestVideoFrameCallback(onF);
else v.addEventListener('playing', onF);
</script>""" + _NAV_JS + "</body></html>"
    )

    (page_dir / "sw4k.html").write_text(
        """<!doctype html><html><head><meta charset="utf-8"><title>Bench 4K Canvas</title></head>
<body style="margin:0;overflow:hidden;background:#000">
<canvas id="c" width="3840" height="2160" style="width:100vw;height:100vh;display:block"></canvas>
<script>
const c = document.getElementById('c').getContext('2d');
const times = [];
let k = 0, running = true;
const tStart = performance.now();
function step() {
  if (!running) return;
  const a = performance.now();
  k = (k + 3) % 256;
  c.fillStyle = 'rgb(' + k + ',' + (255 - k) + ',128)';
  c.fillRect(0, 0, 3840, 2160);
  times.push(performance.now() - a);
  if (performance.now() - tStart >= 1800) {
    running = false;
    fetch('/report', {
      method: 'POST',
      headers: {'Content-Type': 'application/json'},
      body: JSON.stringify({draw_ms: times})
    }).catch(()=>{});
    return;
  }
  requestAnimationFrame(step);
}
window.addEventListener('load', () => {
  requestAnimationFrame(() => {
    fetch('/beacon?tag=sw4k_ready').catch(()=>{});
    requestAnimationFrame(step);
  });
});
</script>""" + _NAV_JS + "</body></html>"
    )


class BenchServer:
    def __init__(self, page_dir: Path):
        self.page_dir = page_dir
        self.beacons: list[tuple[float, str, dict]] = []
        self.reports: list[dict] = []
        self.nav_target: str = ""
        self.cond = threading.Condition()
        srv_ref = self

        class H(http.server.SimpleHTTPRequestHandler):
            def __init__(self, *a, **kw):
                super().__init__(*a, directory=str(page_dir), **kw)

            def log_message(self, *a):
                pass

            def end_headers(self):
                self.send_header("Cache-Control", "no-store")
                super().end_headers()

            def do_GET(self):
                u = urllib.parse.urlsplit(self.path)
                if u.path == "/nav_wait":
                    qs = urllib.parse.parse_qs(u.query)
                    cur = qs.get("cur", [""])[0]
                    deadline = time.monotonic() + 15.0
                    with srv_ref.cond:
                        while not srv_ref.nav_target or srv_ref.nav_target == cur:
                            rem = deadline - time.monotonic()
                            if rem <= 0:
                                break
                            srv_ref.cond.wait(rem)
                        target = srv_ref.nav_target
                    body = target.encode("utf-8")
                    try:
                        self.send_response(200)
                        self.send_header("Content-Type", "text/plain")
                        self.send_header("Content-Length", str(len(body)))
                        self.end_headers()
                        self.wfile.write(body)
                    except BrokenPipeError:
                        pass
                    return
                if u.path == "/beacon":
                    qs = urllib.parse.parse_qs(u.query)
                    tag = qs.get("tag", [""])[0]
                    with srv_ref.cond:
                        srv_ref.beacons.append((time.monotonic(), tag, {k: v[0] for k, v in qs.items()}))
                        srv_ref.cond.notify_all()
                    self.send_response(204)
                    self.end_headers()
                    return
                super().do_GET()

            def do_POST(self):
                if self.path == "/report":
                    n = int(self.headers.get("Content-Length", "0"))
                    body = self.rfile.read(n)
                    try:
                        data = json.loads(body.decode("utf-8"))
                    except Exception:
                        data = {}
                    with srv_ref.cond:
                        srv_ref.reports.append(data)
                        srv_ref.cond.notify_all()
                    self.send_response(204)
                    self.end_headers()
                    return
                self.send_response(404)
                self.end_headers()

        class S(socketserver.ThreadingMixIn, http.server.HTTPServer):
            allow_reuse_address = True
            daemon_threads = True

        self.httpd = S(("127.0.0.1", 0), H)
        self.port = self.httpd.server_address[1]
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self.thread.start()

    def clear(self):
        with self.cond:
            self.beacons.clear()
            self.reports.clear()
            self.nav_target = ""

    def wait_beacon(self, tag: str, since: float, timeout: float = 20.0):
        deadline = time.monotonic() + timeout
        with self.cond:
            while True:
                for ts, tg, qs in self.beacons:
                    if tg == tag and ts >= since:
                        return ts, qs
                rem = deadline - time.monotonic()
                if rem <= 0:
                    return None
                self.cond.wait(rem)

    def wait_report(self, count_before: int, timeout: float = 10.0):
        deadline = time.monotonic() + timeout
        with self.cond:
            while len(self.reports) <= count_before:
                rem = deadline - time.monotonic()
                if rem <= 0:
                    return None
                self.cond.wait(rem)
            return self.reports[-1]

    def stop(self):
        self.httpd.shutdown()
        self.httpd.server_close()


# ---------------------------------------------------------------------------
# Drivers (EmacsDriver for ecef, ChromeDriver for Chrome)
# ---------------------------------------------------------------------------


class EmacsDriver:
    """Drives ecef inside Emacs using a local command file polled by a timer."""

    def __init__(self, engine: str, disp: str, work_dir: Path, tag: str,
                 emacs_bin: Path = DEFAULT_EMACS,
                 ecef_dir: Path = ECEF_DIR,
                 mode: str = "reparent",
                 exwm_dir: str = ""):
        self.engine = engine
        self.disp = disp
        self.work_dir = work_dir
        self.tag = tag
        self.emacs_bin = emacs_bin
        self.ecef_dir = ecef_dir
        self.mode = mode
        self.exwm_dir = exwm_dir
        self.cmd_file = work_dir / "cmd.el"
        self.ack_file = work_dir / "ack.txt"
        self.proc = None

    def start(self, initial_url: str) -> None:
        xdg = self.work_dir / "xdg"
        for sub in ("home", "data", "cache", "config", "state"):
            (xdg / sub).mkdir(parents=True, exist_ok=True)
        # Preserve Chromium's bundled fontconfig cache-12 across runs (matching real
        # user ~/.cache/fontconfig persistence) while keeping the browser profile fresh.
        fc_dst = xdg / "cache" / "fontconfig"
        if not fc_dst.exists() and not fc_dst.is_symlink():
            fc_shared = Path.home() / ".cache" / "ecef-bench-fontconfig"
            fc_shared.mkdir(parents=True, exist_ok=True)
            fc_dst.symlink_to(fc_shared)

        tests_dir = str(self.ecef_dir / "tests")
        if tests_dir not in sys.path:
            sys.path.insert(0, tests_dir)
        import test_isolation

        env = test_isolation.build_clean_env(
            overrides={
                "DISPLAY": self.disp,
                "ECEF_BENCH_TAG": self.tag,
                "HOME": str(xdg / "home"),
                "XDG_DATA_HOME": str(xdg / "data"),
                "XDG_CACHE_HOME": str(xdg / "cache"),
                "XDG_CONFIG_HOME": str(xdg / "config"),
                "XDG_STATE_HOME": str(xdg / "state"),
                "GSETTINGS_BACKEND": "memory",
            },
            preserve_xauth=True,
            inherit_private_audio=True,
        )

        lisp_dir = self.ecef_dir / "lisp"
        load_expr = f"""
(add-to-list 'load-path {json.dumps(str(lisp_dir))})
(require 'ecef)
(setq ecef-embed-mode (if (equal {json.dumps(self.mode)} "exwm") 'toplevel 'reparent))
(defvar bench--bufs nil)
(defun bench-open (url)
  (let ((b (seq-find (lambda (x) (and (buffer-live-p x) (buffer-local-value 'ecef--id x)))
                     (cons (current-buffer) (buffer-list)))))
    (if b (with-current-buffer b (ecef-open url))
      (push (ecef-new url) bench--bufs))))
(defun bench-open-new (url)
  (let ((b (ecef-new url)))
    (push b bench--bufs)
    b))
(defun bench-close-extra ()
  (let* ((live (cl-remove-if-not #'buffer-live-p bench--bufs))
         (keep (car (last live))))
    (dolist (b live)
      (unless (eq b keep)
        (with-current-buffer b (ecef-close))))
    (setq bench--bufs (if keep (list keep) nil))
    (when keep (switch-to-buffer keep))))
(defun bench-insert ()
  (let ((b (seq-find (lambda (x) (and (buffer-live-p x) (buffer-local-value 'ecef--id x)))
                     (cons (current-buffer) (buffer-list)))))
    (when b (with-current-buffer b (ecef-insert-mode)))))
(defun bench-geom ()
  (let* ((w (selected-window))
         (e (window-inside-pixel-edges w)))
    (format "%d %d %d %d" (nth 0 e) (nth 1 e) (- (nth 2 e) (nth 0 e)) (- (nth 3 e) (nth 1 e)))))
(push (ecef-new {json.dumps(initial_url)}) bench--bufs)
"""

        exwm_init = ""
        if self.mode == "exwm":
            _cache_home = os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache")
            elpa_dir = (
                self.exwm_dir
                or os.environ.get("ECEF_TEST_ELPA")
                or os.path.join(_cache_home, "ecef-test-elpa")
            )
            exwm_init = f"""
(let ((dir (file-name-as-directory {json.dumps(elpa_dir)})))
  (dolist (pkg '("xelb" "exwm"))
    (let ((d (car (last (sort (seq-filter #'file-directory-p
                                          (file-expand-wildcards (concat dir pkg "-[0-9]*")))
                              #'string<)))))
      (when d (add-to-list 'load-path d)))))
(when (require 'exwm nil t)
  (setq exwm-workspace-number 1
        exwm-workspace-show-all-buffers nil
        exwm-layout-show-all-buffers nil
        exwm-manage-force-tiling t)
  (if (fboundp 'exwm-wm-mode) (exwm-wm-mode 1) (exwm-enable)))
"""

        init_el = self.work_dir / "init.el"
        init_el.write_text(
            f"""(setq user-emacs-directory {json.dumps(str(self.work_dir / 'emacs.d') + '/')}
      inhibit-startup-screen t use-dialog-box nil confirm-kill-processes nil
      make-backup-files nil auto-save-list-file-prefix nil)
(make-directory user-emacs-directory t)
(require 'cl-lib)
(require 'seq)
(set-frame-position (selected-frame) 20 40)
(set-frame-size (selected-frame) 960 720 t)
(menu-bar-mode -1)
(tool-bar-mode -1)
(scroll-bar-mode -1)
{exwm_init}
{load_expr}
(defun bench-reset-stall ()
  (cond ((fboundp 'ecef-module-stats) (ecef-module-stats t) "OK")
        (t "OK")))
(defun bench-max-stall ()
  (let ((s (cond ((fboundp 'ecef-module-stats) (plist-get (ecef-module-stats) :max-stall-ms))
                 (t nil))))
    (if (numberp s) (format "%.3f" s) "0.000")))
(defvar bench--cmd-file {json.dumps(str(self.cmd_file))})
(defvar bench--ack-file {json.dumps(str(self.ack_file))})
(run-with-timer 0.02 0.02
  (lambda ()
    (when (file-exists-p bench--cmd-file)
      (let* ((txt (with-temp-buffer (insert-file-contents bench--cmd-file) (buffer-string)))
             (_ (ignore-errors (delete-file bench--cmd-file)))
             (res (condition-case err (format "%s" (eval (read txt))) (error (format "ERR:%S" err)))))
        (write-region res nil bench--ack-file nil 'silent)))))
"""
        )
        logf = open(self.work_dir / f"{self.engine}.stderr", "wb")
        self.proc = subprocess.Popen(
            [str(self.emacs_bin), "-Q", "-l", str(init_el)],
            env=env,
            stdout=logf,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )

    def eval(self, form: str, timeout: float = 10.0) -> str:
        if self.ack_file.exists():
            self.ack_file.unlink()
        tmp = self.work_dir / "cmd.tmp"
        tmp.write_text(form)
        tmp.rename(self.cmd_file)
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if self.ack_file.exists():
                txt = self.ack_file.read_text()
                self.ack_file.unlink()
                return txt
            time.sleep(0.01)
        return ""

    def navigate(self, url: str) -> None:
        self.eval(f"(bench-open {json.dumps(url)})")

    def open_new(self, url: str) -> None:
        self.eval(f"(bench-open-new {json.dumps(url)})")

    def close_extra(self) -> None:
        self.eval("(bench-close-extra)")

    def focus_view(self) -> None:
        self.eval("(bench-insert)")
        time.sleep(0.25)

    def reset_stall(self) -> None:
        self.eval("(bench-reset-stall)")

    def max_stall_ms(self) -> float | None:
        raw = self.eval("(bench-max-stall)")
        try:
            return round(float(raw), 3)
        except (TypeError, ValueError):
            return None

    def viewport_rect(self) -> tuple[int, int, int, int]:
        raw = self.eval("(bench-geom)")
        parts = [int(x) for x in raw.split()] if raw and not raw.startswith("ERR") else [0, 0, 960, 700]
        return 20 + parts[0], 40 + parts[1], parts[2], parts[3]

    def viewport_center(self) -> tuple[int, int]:
        vx, vy, vw, vh = self.viewport_rect()
        return vx + vw // 2, vy + vh // 2

    def stop(self) -> None:
        pids = tagged_pids(self.tag)
        if self.proc and self.proc.poll() is None:
            pids.append(self.proc.pid)
        kill_pids(sorted(set(pids)))


class ChromeDriver:
    """Drives google-chrome on the same GPU X display and viewport size."""

    def __init__(self, disp: str, work_dir: Path, tag: str, srv: BenchServer):
        self.disp = disp
        self.work_dir = work_dir
        self.tag = tag
        self.srv = srv
        self.env_dir = self.work_dir / "chrome-env"
        self.proc = None

    def _build_env(self, base_env: dict | None = None) -> dict:
        # Isolate HOME, XDG_*_HOME, and IM env vars from the host desktop so
        # reference Chrome never reads host ~/.config (e.g. stale IBus bus
        # files that make GTK3 im-ibus drop synthetic keystrokes).
        dirs = {}
        for sub in ("home", "config", "data", "cache", "state"):
            d = self.env_dir / sub
            d.mkdir(parents=True, exist_ok=True)
            dirs[sub] = str(d)
        tests_dir = str((Path(__file__).resolve().parent.parent / "tests"))
        if tests_dir not in sys.path:
            sys.path.insert(0, tests_dir)
        import test_isolation

        return test_isolation.build_clean_env(
            base_env=os.environ if base_env is None else base_env,
            overrides={
                "DISPLAY": self.disp,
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

    def start(self, initial_url: str) -> None:
        chrome = shutil.which("google-chrome") or shutil.which("google-chrome-stable")
        if not chrome:
            raise RuntimeError("google-chrome not found")
        env = self._build_env()
        prof = self.work_dir / "chrome-profile"
        prof.mkdir(parents=True, exist_ok=True)
        self.srv.nav_target = initial_url
        logf = open(self.work_dir / "chrome.stderr", "wb")
        self.proc = subprocess.Popen(
            [
                chrome,
                f"--user-data-dir={prof}",
                "--no-first-run",
                "--no-default-browser-check",
                "--password-store=basic",
                "--disable-sync",
                "--disable-background-networking",
                "--disable-component-update",
                "--disable-extensions",
                "--autoplay-policy=no-user-gesture-required",
                "--window-position=20,40",
                "--window-size=960,720",
                f"--app={initial_url}",
            ],
            env=env,
            stdout=logf,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )

    def navigate(self, url: str) -> None:
        with self.srv.cond:
            self.srv.nav_target = url
            self.srv.cond.notify_all()

    def open_new(self, url: str) -> None:
        self.navigate(url)

    def close_extra(self) -> None:
        pass

    def focus_view(self) -> None:
        env = os.environ.copy()
        env["DISPLAY"] = self.disp
        cx, cy = self.viewport_center()
        subprocess.run(["xdotool", "mousemove", "--sync", str(cx), str(cy), "click", "1"], env=env, check=False)
        time.sleep(0.2)

    def reset_stall(self) -> None:
        pass

    def max_stall_ms(self) -> float | None:
        return None

    def viewport_rect(self) -> tuple[int, int, int, int]:
        return 20, 40, 960, 720

    def viewport_center(self) -> tuple[int, int]:
        return 20 + 480, 40 + 360

    def stop(self) -> None:
        pids = set(tagged_pids(self.tag))
        if self.proc:
            pids.update(proc_tree(self.proc.pid))
        kill_pids(sorted(pids))
        shutil.rmtree(self.env_dir, ignore_errors=True)


# ---------------------------------------------------------------------------
# Benchmark measurement
# ---------------------------------------------------------------------------


def measure_cpu_pct(tag: str, root_pid: int | None, duration: float, exclude_emacs: bool) -> float:
    pids0 = browser_pids(tag, root_pid=root_pid, exclude_emacs=exclude_emacs)
    c0 = cpu_ticks(pids0)
    t0 = time.monotonic()
    time.sleep(duration)
    pids1 = sorted(set(pids0) | set(browser_pids(tag, root_pid=root_pid, exclude_emacs=exclude_emacs)))
    c1 = cpu_ticks(pids1)
    dt = max(0.01, time.monotonic() - t0)
    return round(100.0 * max(0, c1 - c0) / CLK_TCK / dt, 2)


def run_xprobe(xprobe_bin: Path, disp: str, *args) -> list[float]:
    env = os.environ.copy()
    env["DISPLAY"] = disp
    r = subprocess.run(
        [str(xprobe_bin), *(str(a) for a in args)],
        env=env,
        capture_output=True,
        text=True,
        timeout=35,
    )
    if r.returncode != 0:
        return []
    try:
        return json.loads(r.stdout.strip())
    except Exception:
        return []


def generate_h264_clip(dst: Path) -> bool:
    try:
        subprocess.run(
            [
                "ffmpeg", "-nostdin", "-y", "-loglevel", "error",
                "-f", "lavfi", "-i", "testsrc2=size=1920x1080:rate=60:duration=6",
                "-c:v", "libx264", "-preset", "ultrafast",
                "-profile:v", "high", "-pix_fmt", "yuv420p",
                "-b:v", "6M", "-movflags", "+faststart", str(dst),
            ],
            check=True,
        )
        return dst.exists() and dst.stat().st_size > 0
    except (FileNotFoundError, subprocess.CalledProcessError, OSError) as exc:
        print(f"Skipping 1080p60 H.264 bench: ffmpeg libx264 unavailable ({exc})", file=sys.stderr)
        dst.unlink(missing_ok=True)
        return False


def bench_engine(engine: str, disp: str, srv: BenchServer, xprobe_bin: Path, base_tmp: Path,
                 has_h264: bool = False, idle_secs: float = 5.0,
                 emacs_bin: Path = DEFAULT_EMACS, ecef_dir: Path = ECEF_DIR,
                 mode: str = "reparent",
                 exwm_dir: str = "", run_label: str = "") -> dict:
    work = base_tmp / f"run-{engine}-{run_label or '0'}"
    work.mkdir(parents=True, exist_ok=True)
    tag = f"{engine}-{os.getpid()}-{int(time.time() * 1000)}"
    base_url = f"http://127.0.0.1:{srv.port}"
    exclude_emacs = engine == "ecef"
    res: dict = {"engine": engine}

    drv = (
        ChromeDriver(disp, work, tag, srv)
        if engine == "chrome"
        else EmacsDriver(engine, disp, work, tag, emacs_bin=emacs_bin,
                         ecef_dir=ecef_dir, mode=mode, exwm_dir=exwm_dir)
    )
    env = os.environ.copy()
    env["DISPLAY"] = disp
    try:
        # 1. Cold startup -> static.html load + first rAF
        srv.clear()
        t_start = time.monotonic()
        drv.start(f"{base_url}/static.html")
        b = srv.wait_beacon("static_ready", t_start, timeout=40.0)
        res["startup_ms"] = round((b[0] - t_start) * 1000.0, 1) if b else None
        time.sleep(1.5)

        root_pid = drv.proc.pid if drv.proc else None

        # 2a. 1-view PSS snapshot (apples-to-apples with 1-view Chrome)
        mb1 = mem_breakdown_mb(tag, root_pid, engine, n_views=1)
        res["pss_1view_total_mb"] = mb1["pss_total_mb"]
        res["pss_1view_browser_only_mb"] = mb1["pss_browser_only_mb"]
        res["pss_1view_priv_mb"] = mb1["pss_priv_mb"]

        # 2b. PSS / RSS (total + per role) and Idle CPU (5 views for EmacsDriver, 1 for Chrome app)
        n_idle_views = 5 if isinstance(drv, EmacsDriver) else 1
        if n_idle_views > 1:
            for vi in range(1, n_idle_views):
                t_v = time.monotonic()
                drv.open_new(f"{base_url}/static.html?v={vi}")
                srv.wait_beacon("static_ready", t_v, timeout=15.0)
            time.sleep(1.5)
        pids = browser_pids(tag, root_pid=root_pid, exclude_emacs=exclude_emacs)
        pss_kb, rss_kb = mem_kb(pids)
        res["process_count"] = len(pids)
        res["pss_mb"] = round(pss_kb / 1024.0, 1)
        res["rss_mb"] = round(rss_kb / 1024.0, 1)
        mb = mem_breakdown_mb(tag, root_pid, engine, n_views=n_idle_views)
        res.update(mb)
        res["idle_cpu_pct"] = measure_cpu_pct(tag, root_pid, idle_secs, exclude_emacs)
        if n_idle_views > 1:
            drv.close_extra()
            time.sleep(0.3)
        drv.reset_stall()

        # 3. Warm first paint (median of 3 opens)
        fp_vals = []
        for trial in range(3):
            t_fp_mono = time.monotonic()
            t_fp_ms = time.time() * 1000.0
            drv.open_new(f"{base_url}/firstpaint.html?t={trial}")
            b_fp = srv.wait_beacon("firstpaint_ready", t_fp_mono, timeout=15.0)
            if b_fp and "wall_ms" in b_fp[1]:
                fp_vals.append(max(0.0, float(b_fp[1]["wall_ms"]) - t_fp_ms))
            elif b_fp:
                fp_vals.append(max(0.0, (b_fp[0] - t_fp_mono) * 1000.0))
            drv.close_extra()
            time.sleep(0.25)
        res["first_paint_ms"] = round(statistics.median(fp_vals), 2) if fp_vals else None

        # 4. Page-load time (heavy 400-card DOM)
        t_nav = time.monotonic()
        drv.navigate(f"{base_url}/heavy.html")
        b = srv.wait_beacon("heavy_loaded", t_nav, timeout=15.0)
        res["page_load_wall_ms"] = round((b[0] - t_nav) * 1000.0, 1) if b else None
        res["page_load_ms"] = res["page_load_wall_ms"]
        res["page_load_dom_ms"] = float(b[1]["ms"]) if (b and "ms" in b[1]) else None

        # 5. Key-to-keydown + key-to-present + scroll-to-present (latency.html)
        t_lat = time.monotonic()
        drv.navigate(f"{base_url}/latency.html")
        srv.wait_beacon("latency_ready", t_lat, timeout=15.0)
        time.sleep(0.3)
        drv.focus_view()
        cx, cy = drv.viewport_center()
        subprocess.run(["xdotool", "mousemove", "--sync", str(cx), str(cy), "click", "1"], env=env, check=False)
        time.sleep(0.25)

        rep_before = len(srv.reports)
        key_samples = run_xprobe(xprobe_bin, disp, "key", cx, cy, 25, 100)
        res["key_present_p50_ms"] = round(pctl(key_samples, 0.50), 2) if key_samples else None
        res["key_present_p95_ms"] = round(pctl(key_samples, 0.95), 2) if key_samples else None
        res["key_present_n"] = len(key_samples)

        subprocess.run(["xdotool", "key", "r"], env=env, check=False)
        krep = srv.wait_report(rep_before, timeout=6.0)
        klats = [float(x) for x in (krep or {}).get("key_lats", [])]
        res["key_latency_p50_ms"] = round(pctl(klats, 0.50), 3) if klats else res["key_present_p50_ms"]
        res["key_latency_p95_ms"] = round(pctl(klats, 0.95), 3) if klats else res["key_present_p95_ms"]

        wheel_samples = run_xprobe(xprobe_bin, disp, "wheel", cx, cy, 25, 100)
        res["scroll_present_p50_ms"] = round(pctl(wheel_samples, 0.50), 2) if wheel_samples else None
        res["scroll_present_p95_ms"] = round(pctl(wheel_samples, 0.95), 2) if wheel_samples else None
        res["scroll_input_present_p95_ms"] = res["scroll_present_p95_ms"]
        res["scroll_present_n"] = len(wheel_samples)

        # 6. Frame pacing while wheel-scrolling + scroll CPU% + scroll PDF%
        t_scr = time.monotonic()
        drv.navigate(f"{base_url}/scroll.html")
        srv.wait_beacon("scroll_ready", t_scr, timeout=15.0)
        time.sleep(0.3)
        drv.focus_view()
        subprocess.run(["xdotool", "mousemove", "--sync", str(cx), str(cy)], env=env, check=False)
        rep_before = len(srv.reports)
        pids0 = browser_pids(tag, root_pid=root_pid, exclude_emacs=exclude_emacs)
        c0, t0 = cpu_ticks(pids0), time.monotonic()
        for _ in range(70):
            subprocess.run(["xdotool", "click", "5"], env=env, check=False)
            time.sleep(0.025)
        pids1 = sorted(set(pids0) | set(browser_pids(tag, root_pid=root_pid, exclude_emacs=exclude_emacs)))
        res["scroll_cpu_pct"] = round(100.0 * max(0, cpu_ticks(pids1) - c0) / CLK_TCK / max(0.01, time.monotonic() - t0), 2)
        subprocess.run(["xdotool", "key", "r"], env=env, check=False)
        rep = srv.wait_report(rep_before, timeout=8.0)
        if rep and rep.get("raf"):
            rafs = [float(x) for x in rep["raf"]]
            over34 = sum(1 for x in rafs if x > 34.0)
            res["scroll_raf_p50_ms"] = round(pctl(rafs, 0.50), 2)
            res["scroll_raf_p95_ms"] = round(pctl(rafs, 0.95), 2)
            res["scroll_raf_over34"] = over34
            res["scroll_dropped_frames"] = over34
            res["scroll_long_frames"] = over34
            res["scroll_pdf_pct"] = compute_pdf_pct(rafs)
            res["scrolled_px"] = rep.get("scrollY", 0)
        else:
            res["scroll_raf_p50_ms"] = None
            res["scroll_raf_p95_ms"] = None
            res["scroll_raf_over34"] = None
            res["scroll_dropped_frames"] = None
            res["scroll_long_frames"] = None
            res["scroll_pdf_pct"] = None

        # 7. Hover seekbar PDF% & input-to-present p95
        t_hov = time.monotonic()
        drv.navigate(f"{base_url}/hover.html")
        srv.wait_beacon("hover_ready", t_hov, timeout=15.0)
        time.sleep(0.3)
        drv.focus_view()
        vx, vy, vw, vh = drv.viewport_rect()
        hx0 = vx + 80
        hx1 = vx + max(200, vw - 80)
        hy = vy + 280
        hpx = vx + 40
        hpy = vy + 40
        rep_before = len(srv.reports)
        hov_samples = run_xprobe(xprobe_bin, disp, "hover", hx0, hy, hx1, hy, hpx, hpy, 40, 35)
        subprocess.run(["xdotool", "key", "r"], env=env, check=False)
        hrep = srv.wait_report(rep_before, timeout=8.0)
        hrafs = [float(x) for x in (hrep or {}).get("raf", [])]
        res["hover_input_present_p95_ms"] = round(pctl(hov_samples, 0.95), 2) if hov_samples else None
        res["hover_pdf_pct"] = compute_pdf_pct(hrafs) if hrafs else 0.0

        # 8. CSS animation CPU %
        t_an = time.monotonic()
        drv.navigate(f"{base_url}/anim.html")
        srv.wait_beacon("anim_ready", t_an, timeout=15.0)
        time.sleep(0.5)
        res["anim_cpu_pct"] = measure_cpu_pct(tag, root_pid, 5.0, exclude_emacs)

        # 9. Video playback CPU %, PDF%, and overlay hover input-to-present p95 (720p30 VP8)
        t_vid = time.monotonic()
        drv.navigate(f"{base_url}/video.html")
        srv.wait_beacon("video_ready", t_vid, timeout=15.0)
        time.sleep(0.5)
        res["video_cpu_pct"] = measure_cpu_pct(tag, root_pid, 5.0, exclude_emacs)
        drv.focus_view()
        bx0 = vx + 80
        bx1 = vx + max(200, vw - 80)
        by = vy + vh - 52
        bpx = vx + 50
        bpy = vy + vh - 40
        rep_before = len(srv.reports)
        vid_hov = run_xprobe(xprobe_bin, disp, "hover", bx0, by, bx1, by, bpx, bpy, 30, 40)
        subprocess.run(["xdotool", "key", "r"], env=env, check=False)
        vrep = srv.wait_report(rep_before, timeout=8.0)
        res["video_input_present_p95_ms"] = round(pctl(vid_hov, 0.95), 2) if vid_hov else None
        v_tot = int((vrep or {}).get("total_frames", 0))
        v_drop = int((vrep or {}).get("dropped_frames", 0))
        vrafs = [float(x) for x in (vrep or {}).get("raf", [])]
        if v_tot > 0:
            res["video_pdf_pct"] = round(100.0 * v_drop / v_tot, 3)
        elif vrafs:
            res["video_pdf_pct"] = compute_pdf_pct(vrafs)
        else:
            res["video_pdf_pct"] = 0.0

        # 10. Video playback CPU % (1080p60 H.264 MP4)
        if has_h264:
            t_vid_h264 = time.monotonic()
            drv.navigate(f"{base_url}/video_h264.html")
            b_h264 = srv.wait_beacon("video_h264_ready", t_vid_h264, timeout=15.0)
            if b_h264:
                time.sleep(0.5)
                res["video_h264_cpu_pct"] = measure_cpu_pct(tag, root_pid, 5.0, exclude_emacs)
            else:
                res["video_h264_cpu_pct"] = None
        else:
            res["video_h264_cpu_pct"] = None

        # 11. 4K canvas draw ms/frame
        t_4k = time.monotonic()
        rep_before = len(srv.reports)
        drv.navigate(f"{base_url}/sw4k.html")
        b_4k = srv.wait_beacon("sw4k_ready", t_4k, timeout=15.0)
        if b_4k:
            rep4 = srv.wait_report(rep_before, timeout=8.0)
            dtimes = [float(x) for x in (rep4 or {}).get("draw_ms", [])]
            res["sw_4k_ms_per_frame"] = round(float(statistics.median(dtimes)), 3) if dtimes else None
        else:
            res["sw_4k_ms_per_frame"] = None

        # 12. Max Emacs main-thread stall
        res["max_stall_ms"] = drv.max_stall_ms()
    finally:
        drv.stop()
        time.sleep(0.4)

    return res


# ---------------------------------------------------------------------------
# Statistical comparison, history, CUJ SLOs, and head-to-head judgment
# ---------------------------------------------------------------------------


def load_cujs(cujs_path: Path) -> dict:
    if not cujs_path.exists():
        return {"schema_version": None, "cujs": []}
    return json.loads(cujs_path.read_text())


def evaluate_cuj_slos(medians: dict, cujs_doc: dict) -> list[dict]:
    results = []
    for cuj in cujs_doc.get("cujs", []):
        for slo in cuj.get("slos", []):
            metric = slo.get("metric")
            target = slo.get("target")
            if metric not in medians or medians[metric] is None or target is None:
                continue
            actual = float(medians[metric])
            tgt = float(target)
            op = slo.get("op", "<=")
            meets = (actual <= tgt) if op == "<=" else (actual >= tgt)
            results.append({
                "cuj": cuj["id"],
                "metric": metric,
                "actual": actual,
                "op": op,
                "target": tgt,
                "unit": slo.get("unit", ""),
                "meets_slo": meets,
            })
    return results


def print_cuj_slos(evals: list[dict], schema_version: str | None) -> None:
    if not evals:
        return
    print(f"\nCUJ SLOs (tests/cuj/cujs.json v{schema_version or '?'}):")
    print(f"  {'CUJ':<26} {'Metric':<28} {'Actual':>8} {'SLO':>10}  Status")
    print("  " + "-" * 80)
    for e in evals:
        status = "MEETS" if e["meets_slo"] else "MISS"
        slo_str = f"{e['op']} {e['target']:.2f}"
        print(f"  {e['cuj']:<26} {e['metric']:<28} {e['actual']:>8.2f} {slo_str:>10}  {status} ({e['unit']})")


def append_history(history_path: Path, entry: dict) -> None:
    history_path.parent.mkdir(parents=True, exist_ok=True)
    with open(history_path, "a", encoding="utf-8") as f:
        f.write(json.dumps(entry, separators=(",", ":")) + "\n")


def load_history(history_path: Path) -> list[dict]:
    if not history_path.exists():
        return []
    entries: list[dict] = []
    for lineno, line in enumerate(history_path.read_text(encoding="utf-8", errors="replace").splitlines(), 1):
        line = line.strip()
        if not line:
            continue
        try:
            obj = json.loads(line)
            if isinstance(obj, dict):
                entries.append(obj)
        except json.JSONDecodeError as exc:
            print(f"Warning: skipping malformed {history_path}:{lineno}: {exc}", file=sys.stderr)
    return entries


def mann_whitney_u(x: list[float], y: list[float]) -> tuple[float, float]:
    """Pure-Python two-sided Mann-Whitney U test."""
    n1, n2 = len(x), len(y)
    if n1 == 0 or n2 == 0:
        return 0.0, 1.0

    combined = [(val, 0) for val in x] + [(val, 1) for val in y]
    combined.sort(key=lambda pair: pair[0])

    n = n1 + n2
    rank_sum_1 = 0.0
    tie_sum = 0.0
    i = 0
    while i < n:
        j = i + 1
        while j < n and combined[j][0] == combined[i][0]:
            j += 1
        count = j - i
        avg_rank = (i + 1 + j) / 2.0
        for k in range(i, j):
            if combined[k][1] == 0:
                rank_sum_1 += avg_rank
        if count > 1:
            tie_sum += count * (count * count - 1)
        i = j

    u1 = rank_sum_1 - n1 * (n1 + 1) / 2.0
    u2 = n1 * n2 - u1

    if tie_sum == 0.0 and n <= 30:
        u_min = int(round(min(u1, u2)))
        dp = [[0] * (u_min + 1) for _ in range(n1 + 1)]
        dp[0][0] = 1
        for m in range(n):
            for c1 in range(min(m, n1 - 1), -1, -1):
                c2 = m - c1
                if c2 > n2 or c2 > u_min:
                    continue
                src = dp[c1]
                dst = dp[c1 + 1]
                for u in range(u_min - c2, -1, -1):
                    v = src[u]
                    if v:
                        dst[u + c2] += v
        tail = sum(dp[n1])
        total = math.comb(n, n1)
        p = min(1.0, 2.0 * tail / total)
        return u1, p

    mean_u = n1 * n2 / 2.0
    var_u = (n1 * n2 / 12.0) * ((n + 1.0) - tie_sum / (n * (n - 1.0))) if n > 1 else 0.0
    if var_u <= 0.0:
        return u1, 1.0
    z = max(0.0, abs(u1 - mean_u) - 0.5) / math.sqrt(var_u)
    p = math.erfc(z / math.sqrt(2.0))
    return u1, p


def _rel_delta(base: float, cur: float) -> float:
    diff = cur - base
    if base > 0.0:
        return diff / base
    if diff > 0.0:
        return math.inf
    if diff < 0.0:
        return -math.inf
    return 0.0


def _fmt_rel(rel: float) -> str:
    if math.isinf(rel):
        return "+inf%" if rel > 0 else "-inf%"
    return f"{rel * 100.0:+6.1f}%"


def evaluate_metric_stat(cur_samples: list[float], base_samples: list[float],
                         spec: dict, alpha: float = DEFAULT_ALPHA) -> dict:
    base_med = float(statistics.median(base_samples))
    cur_med = float(statistics.median(cur_samples))
    abs_delta = cur_med - base_med
    rel = _rel_delta(base_med, cur_med)
    _, p_val = mann_whitney_u(cur_samples, base_samples)

    min_rel = float(spec.get("min_rel_delta", 0.05))
    min_abs = float(spec.get("min_abs_delta", 0.0))

    if abs_delta > 0.0 and p_val < alpha and abs_delta >= min_abs and rel >= min_rel:
        verdict = "REGRESSION"
    elif abs_delta < 0.0 and p_val < alpha and abs(abs_delta) >= min_abs and abs(rel) >= min_rel:
        verdict = "IMPROVED"
    else:
        verdict = "PASS"

    return {
        "baseline": base_med,
        "current": cur_med,
        "abs_delta": abs_delta,
        "rel_delta": rel,
        "p_value": p_val,
        "verdict": verdict,
    }


def _extract_entry_samples(entry: dict, metric: str) -> list[float]:
    raw = entry.get("raw_runs")
    if isinstance(raw, list) and raw:
        vals = [float(r[metric]) for r in raw if isinstance(r, dict) and r.get(metric) is not None]
        if vals:
            return vals
    med = entry.get("medians")
    if isinstance(med, dict) and med.get(metric) is not None:
        return [float(med[metric])]
    return []


def _merged_spec(metric: str, base_metrics: dict) -> dict:
    spec = dict(DEFAULT_THRESHOLDS.get(metric, {}))
    if metric in base_metrics:
        spec.update(base_metrics[metric])
    return spec


def _check_static_metric(metric: str, cur: float, spec: dict) -> tuple[bool, str]:
    bval = float(spec["baseline"])
    limit = max(bval * float(spec.get("max_ratio", 1.35)),
                bval + float(spec.get("max_abs_delta", 0.0)))
    diff = cur - bval
    rel = _rel_delta(bval, cur)
    passed = cur <= limit
    info_only = bool(spec.get("informational"))
    verdict = "PASS" if passed else ("INFO-WORSE" if info_only else "FAIL")
    unit = spec.get("unit", "")
    line = (f"{metric:<28} {bval:>9.2f} {cur:>9.2f} {diff:>+8.2f} {_fmt_rel(rel)} "
            f"{'n/a':>7}  {verdict} (<= {limit:.2f} {unit})")
    return (passed or info_only), line


def judge_head_to_head(ecef_runs: list[dict], ref_runs: list[dict],
                       baselines_path: Path, alpha: float = DEFAULT_ALPHA) -> tuple[list[dict], list[str]]:
    """Judge ecef against live reference (chrome) numbers using baselines.json tolerances + MWU."""
    base_metrics = {}
    if baselines_path.is_file():
        base_metrics = json.loads(baselines_path.read_text()).get("metrics", {})
    keys = list(base_metrics.keys()) if base_metrics else [k for k in DEFAULT_THRESHOLDS]
    if "pss_priv_mb" not in keys:
        keys.append("pss_priv_mb")

    rows: list[dict] = []
    regressions: list[str] = []
    for k in keys:
        ecef_vals = [float(r[k]) for r in ecef_runs if isinstance(r, dict) and r.get(k) is not None]
        ref_vals = [float(r[k]) for r in ref_runs if isinstance(r, dict) and r.get(k) is not None]
        if not ecef_vals or not ref_vals:
            continue
        spec = _merged_spec(k, base_metrics)
        ref_med = float(statistics.median(ref_vals))
        ecef_med = float(statistics.median(ecef_vals))
        max_ratio = float(spec.get("max_ratio", 1.35))
        max_abs = float(spec.get("max_abs_delta", 5.0))
        min_rel = float(spec.get("min_rel_delta", 0.05))
        min_abs = float(spec.get("min_abs_delta", 0.0))
        limit = max(ref_med * max_ratio, ref_med + max_abs)
        abs_delta = ecef_med - ref_med
        rel = _rel_delta(ref_med, ecef_med)
        _, p_val = mann_whitney_u(ecef_vals, ref_vals)
        info_only = bool(spec.get("informational"))

        if ecef_med > limit:
            verdict = "INFO-WORSE" if info_only else "REGRESSION"
            if not info_only:
                regressions.append(k)
        elif abs_delta < 0.0 and p_val < alpha and abs(abs_delta) >= min_abs and abs(rel) >= min_rel:
            verdict = "IMPROVED"
        else:
            verdict = "PASS"

        rows.append({
            "metric": k,
            "unit": spec.get("unit", ""),
            "ref_median": round(ref_med, 3),
            "ecef_median": round(ecef_med, 3),
            "limit": round(limit, 3),
            "abs_delta": round(abs_delta, 3),
            "rel_delta_pct": None if math.isinf(rel) else round(rel * 100.0, 2),
            "p_value": round(p_val, 4),
            "n_ecef": len(ecef_vals),
            "n_ref": len(ref_vals),
            "verdict": verdict,
        })
    return rows, regressions


def print_head_to_head(rows: list[dict]) -> None:
    if not rows:
        return
    print("\nHead-to-Head Verdict (ecef vs live chrome, judged via baselines.json tolerances):")
    print(f"  {'Metric':<28} {'chrome':>9} {'ecef':>9} {'Limit':>9} {'Delta':>8} {'p':>7}  Verdict")
    print("  " + "-" * 86)
    for r in rows:
        print(
            f"  {r['metric']:<28} {r['ref_median']:>9.2f} {r['ecef_median']:>9.2f} "
            f"{r['limit']:>9.2f} {r['abs_delta']:>+8.2f} {r['p_value']:>7.4f}  "
            f"{r['verdict']} ({r['unit']})"
        )


def compare_vs_chrome(ecef_runs: list[dict], chrome_runs: list[dict],
                      baselines_path: Path, alpha: float = DEFAULT_ALPHA) -> tuple[list[dict], list[str]]:
    """Compare ecef vs live Chrome side-by-side, flagging any metric >10% worse."""
    base_metrics = {}
    if baselines_path.is_file():
        base_metrics = json.loads(baselines_path.read_text()).get("metrics", {})
    keys = list(base_metrics.keys()) if base_metrics else [k for k in DEFAULT_THRESHOLDS]
    if "pss_priv_mb" not in keys:
        keys.append("pss_priv_mb")

    rows: list[dict] = []
    gaps: list[str] = []
    for k in keys:
        ev = [float(r[k]) for r in ecef_runs if isinstance(r, dict) and r.get(k) is not None]
        cv = [float(r[k]) for r in chrome_runs if isinstance(r, dict) and r.get(k) is not None]
        if not ev or not cv:
            continue
        spec = _merged_spec(k, base_metrics)
        em = float(statistics.median(ev))
        cm = float(statistics.median(cv))
        abs_delta = em - cm
        rel = _rel_delta(cm, em)
        _, p_val = mann_whitney_u(ev, cv)
        worse_10pct = (cm > 0.0 and em > cm * 1.10) or (cm == 0.0 and em > 0.5)
        if worse_10pct:
            verdict = "CHROME-GAP (>10%)"
            gaps.append(k)
        elif abs_delta < 0.0 and p_val < alpha:
            verdict = "BEATS-CHROME"
        else:
            verdict = "PARITY"
        rows.append({
            "metric": k,
            "unit": spec.get("unit", ""),
            "chrome_median": round(cm, 3),
            "ecef_median": round(em, 3),
            "abs_delta": round(abs_delta, 3),
            "rel_delta_pct": None if math.isinf(rel) else round(rel * 100.0, 2),
            "p_value": round(p_val, 4),
            "verdict": verdict,
        })
    return rows, gaps


def print_chrome_comparison(rows: list[dict]) -> None:
    if not rows:
        return
    print("\nSide-by-Side Comparison (ecef vs Google Chrome; >10% worse flagged):")
    print(f"  {'Metric':<28} {'chrome':>9} {'ecef':>9} {'Delta':>8} {'Rel':>8} {'p':>7}  Verdict")
    print("  " + "-" * 86)
    for r in rows:
        rel_str = "   n/a" if r["rel_delta_pct"] is None else f"{r['rel_delta_pct']:>+6.1f}%"
        print(
            f"  {r['metric']:<28} {r['chrome_median']:>9.2f} {r['ecef_median']:>9.2f} "
            f"{r['abs_delta']:>+8.2f} {rel_str:>8} {r['p_value']:>7.4f}  "
            f"{r['verdict']} ({r['unit']})"
        )


def check_baselines(results_path: Path, baselines_path: Path,
                    history_path: Path | None = None,
                    min_runs: int = MIN_BASELINE_RUNS,
                    alpha: float = DEFAULT_ALPHA,
                    window: int = DEFAULT_WINDOW,
                    cujs_path: Path | None = None,
                    strict_slos: bool = False) -> int:
    if not results_path.exists():
        print(f"Missing {results_path}; run bench/bench.py first.", file=sys.stderr)
        return 2
    if not baselines_path.exists():
        print(f"Missing {baselines_path}.", file=sys.stderr)
        return 2

    cur_doc = json.loads(results_path.read_text())
    cur_medians = cur_doc.get("medians") or {}
    if not cur_medians and isinstance(cur_doc.get("results"), list):
        for r in cur_doc["results"]:
            if isinstance(r, dict) and r.get("engine") == "ecef":
                cur_medians = r
                break
    base_metrics = json.loads(baselines_path.read_text())["metrics"]

    hist_path = history_path or (results_path.parent / "history.jsonl")
    history = load_history(hist_path)
    cur_ts = cur_doc.get("timestamp")
    if history and cur_ts and history[-1].get("timestamp") == cur_ts:
        prior_history = history[:-1]
    else:
        prior_history = history
    if window > 0 and len(prior_history) > window:
        prior_history = prior_history[-window:]

    use_stat = len(prior_history) >= min_runs
    if use_stat:
        print(f"Mode: Mann-Whitney U (baseline_runs={len(prior_history)}, "
              f"alpha={alpha:.2f}, window={window}, history={hist_path})")
    else:
        print(f"Mode: static fallback (history has {len(prior_history)} < {min_runs} "
              f"baseline runs; using {baselines_path})")

    print(f"{'Metric':<28} {'Baseline':>9} {'Current':>9} {'Delta':>8} {'Rel%':>7} {'p':>7}  Verdict")
    print("-" * 92)

    ok = True
    for k in base_metrics:
        spec = _merged_spec(k, base_metrics)
        cur_samples = _extract_entry_samples(cur_doc, k)
        if not cur_samples and cur_medians.get(k) is not None:
            cur_samples = [float(cur_medians[k])]
        if not cur_samples:
            info_only = bool(spec.get("informational"))
            tag = "MISSING (info)" if info_only else "MISSING"
            print(f"{k:<28} {'-':>9} {'MISSING':>9} {'-':>8} {'-':>7} {'-':>7}  {tag}")
            if not info_only:
                ok = False
            continue

        if use_stat:
            base_entries = [e for e in prior_history if _extract_entry_samples(e, k)]
            if len(base_entries) >= min_runs:
                base_samples: list[float] = []
                for e in base_entries:
                    base_samples.extend(_extract_entry_samples(e, k))
                ev = evaluate_metric_stat(cur_samples, base_samples, spec, alpha=alpha)
                if ev["verdict"] == "REGRESSION" and not spec.get("informational"):
                    ok = False
                elif ev["verdict"] == "REGRESSION" and spec.get("informational"):
                    ev["verdict"] = "INFO-WORSE"
                unit = spec.get("unit", "")
                print(
                    f"{k:<28} {ev['baseline']:>9.2f} {ev['current']:>9.2f} "
                    f"{ev['abs_delta']:>+8.2f} {_fmt_rel(ev['rel_delta'])} "
                    f"{ev['p_value']:>7.4f}  {ev['verdict']} ({unit})"
                )
                continue

        passed, line = _check_static_metric(k, float(cur_medians[k]), spec)
        if not passed:
            ok = False
        print(line)

    if cujs_path and cujs_path.exists():
        cujs_doc = load_cujs(cujs_path)
        evals = evaluate_cuj_slos(cur_medians, cujs_doc)
        print_cuj_slos(evals, cujs_doc.get("schema_version"))
        if strict_slos and any(not e["meets_slo"] for e in evals):
            ok = False

    return 0 if ok else 1


def record_baseline(results_path: Path, baselines_path: Path) -> int:
    if not results_path.exists():
        print(f"Missing {results_path}; run bench/bench.py first.", file=sys.stderr)
        return 2
    res = json.loads(results_path.read_text())
    existing_doc = json.loads(baselines_path.read_text()) if baselines_path.exists() else {}
    existing = existing_doc.get("metrics", {})
    medians = res.get("medians") or {}
    metrics = {}
    keys = list(existing.keys()) or list(DEFAULT_THRESHOLDS.keys())
    for k in keys:
        if k not in medians or medians[k] is None:
            continue
        spec = dict(DEFAULT_THRESHOLDS.get(k, {}))
        spec.update(existing.get(k, {}))
        spec["baseline"] = medians[k]
        metrics[k] = spec
    out = dict(existing_doc)
    out["recorded_at"] = res.get("timestamp", time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()))
    out["runs"] = res.get("runs", 1)
    out["metrics"] = metrics
    baselines_path.write_text(json.dumps(out, indent=2) + "\n")
    print(f"Recorded baselines in {baselines_path}")
    return 0


# ---------------------------------------------------------------------------
# Self-test
# ---------------------------------------------------------------------------


def _synth_entry(rng: random.Random, base_vals: dict[str, float], ts: str,
                 runs: int = 3, noise_rel: float = 0.015,
                 inject: dict[str, float] | None = None,
                 include_raw: bool = True) -> dict:
    inject = inject or {}
    raw_runs = []
    for _ in range(runs):
        r = {}
        for k, b in base_vals.items():
            mult = inject.get(k, 1.0)
            if b == 0.0:
                val = 0.0 if mult == 1.0 else mult
            else:
                jitter = rng.gauss(0.0, b * noise_rel)
                val = max(0.0, b * mult + jitter)
            r[k] = round(val, 4)
        raw_runs.append(r)
    medians = {k: round(float(statistics.median(r[k] for r in raw_runs)), 3) for k in base_vals}
    entry: dict[str, object] = {
        "timestamp": ts,
        "tree": {"git_rev": "test000", "git_dirty": False, "version": "0.1.0", "tree_hash": "deadbeef1234"},
        "loadavg": [0.5, 0.4, 0.3],
        "runs": runs,
        "idle_secs": 5,
        "medians": medians,
    }
    if include_raw:
        entry["raw_runs"] = raw_runs
    return entry


def self_test(baselines_path: Path, cujs_path: Path | None = None) -> int:
    failures: list[str] = []

    def check(name: str, cond: bool, detail: str = "") -> None:
        status = "PASS" if cond else "FAIL"
        print(f"  [{status}] {name}" + (f" ({detail})" if detail else ""))
        if not cond:
            failures.append(f"{name}: {detail}")

    print("[bench self-test]")

    u, p_sep = mann_whitney_u([10, 11, 12], [1, 2, 3, 4, 5, 6, 7])
    expected_p = 2.0 / math.comb(10, 3)
    check("mwu-exact-separated", abs(p_sep - expected_p) < 1e-9 and u == 21.0,
          f"u={u}, p={p_sep:.6f} vs {expected_p:.6f}")

    _, p_same = mann_whitney_u([5.0, 5.0, 5.0], [5.0, 5.0, 5.0, 5.0, 5.0, 5.0, 5.0])
    check("mwu-all-ties", p_same == 1.0, f"p={p_same}")

    _, p_overlap = mann_whitney_u([1, 4, 7], [2, 3, 5, 6, 8, 9, 10])
    check("mwu-overlapping-not-significant", p_overlap > 0.2, f"p={p_overlap:.4f}")

    base_doc = json.loads(baselines_path.read_text()) if baselines_path.exists() else None
    if base_doc:
        base_vals = {k: float(v["baseline"]) for k, v in base_doc["metrics"].items()}
    else:
        base_vals = {k: 100.0 for k in DEFAULT_THRESHOLDS}

    with tempfile.TemporaryDirectory(prefix="ecef-bench-selftest-") as td:
        tdir = Path(td)
        bpath = tdir / "baselines.json"
        if baselines_path.exists():
            bpath.write_text(baselines_path.read_text())
        else:
            bpath.write_text(json.dumps({
                "recorded_at": "2026-01-01T00:00:00Z",
                "runs": 3,
                "metrics": {k: {**spec, "baseline": base_vals[k]} for k, spec in DEFAULT_THRESHOLDS.items()},
            }))

        rng = random.Random(42)
        hpath_short = tdir / "short.jsonl"
        rpath = tdir / "results.json"
        cur_ok = _synth_entry(rng, base_vals, "2026-12-04T00:00:00Z")
        rpath.write_text(json.dumps(cur_ok))
        buf = io.StringIO()
        with redirect_stdout(buf):
            rc_fb0 = check_baselines(rpath, bpath, hpath_short)
        check("fallback-0-runs-pass", rc_fb0 == 0 and "static fallback" in buf.getvalue(), f"rc={rc_fb0}")

        for i in range(6):
            append_history(hpath_short, _synth_entry(rng, base_vals, f"2026-12-03T00:0{i}:00Z"))
        check("history-append-and-load", len(load_history(hpath_short)) == 6,
              f"len={len(load_history(hpath_short))}")

        buf = io.StringIO()
        with redirect_stdout(buf):
            rc_fb6 = check_baselines(rpath, bpath, hpath_short)
        check("fallback-6-runs-pass", rc_fb6 == 0 and "static fallback" in buf.getvalue(), f"rc={rc_fb6}")

        hpath = tdir / "history.jsonl"
        for i in range(10):
            append_history(hpath, _synth_entry(rng, base_vals, f"2026-12-03T01:{i:02d}:00Z"))

        false_alarms = 0
        for trial in range(20):
            cur_noise = _synth_entry(rng, base_vals, f"2026-12-04T02:{trial:02d}:00Z")
            rpath.write_text(json.dumps(cur_noise))
            with redirect_stdout(io.StringIO()):
                if check_baselines(rpath, bpath, hpath) != 0:
                    false_alarms += 1
        check("noise-only-reruns-pass", false_alarms == 0, f"false_alarms={false_alarms}/20")

        cur_tiny = _synth_entry(rng, base_vals, "2026-12-04T03:00:00Z",
                                noise_rel=0.0005, inject={"rss_host_mb": 1.01})
        rpath.write_text(json.dumps(cur_tiny))
        buf = io.StringIO()
        with redirect_stdout(buf):
            rc_tiny = check_baselines(rpath, bpath, hpath)
        check("below-noise-floor-passes", rc_tiny == 0 and "Mann-Whitney U" in buf.getvalue(),
              f"rc={rc_tiny}")

        # 3c. Injected 10% regression on first_paint_ms (and also appended to history!) must FAIL.
        cur_reg = _synth_entry(rng, base_vals, "2026-12-04T04:00:00Z",
                               inject={"first_paint_ms": 1.10})
        rpath.write_text(json.dumps(cur_reg))
        hpath_with_cur = tdir / "history_with_cur.jsonl"
        hpath_with_cur.write_text(hpath.read_text())
        append_history(hpath_with_cur, cur_reg)
        buf = io.StringIO()
        with redirect_stdout(buf):
            rc_reg = check_baselines(rpath, bpath, hpath_with_cur)
        out_reg = buf.getvalue()
        check("injected-10pct-regression-first-paint-fails",
              rc_reg == 1 and "REGRESSION" in out_reg and "first_paint_ms" in out_reg,
              f"rc={rc_reg}")

        for metric in ("pss_total_mb", "scroll_input_present_p95_ms"):
            cur_m = _synth_entry(rng, base_vals, "2026-12-04T04:10:00Z", inject={metric: 1.10})
            rpath.write_text(json.dumps(cur_m))
            buf = io.StringIO()
            with redirect_stdout(buf):
                rc_m = check_baselines(rpath, bpath, hpath)
            check(f"injected-10pct-regression-{metric}-fails",
                  rc_m == 1 and "REGRESSION" in buf.getvalue(), f"rc={rc_m}")

        cur_imp = _synth_entry(rng, base_vals, "2026-12-04T05:00:00Z", inject={"first_paint_ms": 0.90})
        rpath.write_text(json.dumps(cur_imp))
        buf = io.StringIO()
        with redirect_stdout(buf):
            rc_imp = check_baselines(rpath, bpath, hpath)
        check("injected-10pct-improvement-passes",
              rc_imp == 0 and "IMPROVED" in buf.getvalue(), f"rc={rc_imp}")

        hpath_med = tdir / "history_med.jsonl"
        for i in range(7):
            append_history(hpath_med, _synth_entry(rng, base_vals, f"2026-12-03T06:{i:02d}:00Z",
                                                   include_raw=False))
        rpath.write_text(json.dumps(cur_reg))
        buf = io.StringIO()
        with redirect_stdout(buf):
            rc_med_reg = check_baselines(rpath, bpath, hpath_med)
        check("median-only-history-7-runs-catches-10pct",
              rc_med_reg == 1 and "REGRESSION" in buf.getvalue(), f"rc={rc_med_reg}")

        # Head-to-head tolerance check (ecef vs chrome/reference)
        ecef_h2h_ok = _synth_entry(rng, base_vals, "2026-12-04T06:00:00Z", runs=5)["raw_runs"]
        ref_h2h = _synth_entry(rng, base_vals, "2026-12-04T06:01:00Z", runs=5)["raw_runs"]
        _, h2h_regs_ok = judge_head_to_head(ecef_h2h_ok, ref_h2h, bpath)
        check("head-to-head-within-tolerance-passes", len(h2h_regs_ok) == 0, f"regs={h2h_regs_ok}")

        ecef_h2h_bad = _synth_entry(rng, base_vals, "2026-12-04T06:02:00Z", runs=5,
                                   inject={"pss_total_mb": 1.60})["raw_runs"]
        _, h2h_regs_bad = judge_head_to_head(ecef_h2h_bad, ref_h2h, bpath)
        check("head-to-head-exceeds-tolerance-fails", "pss_total_mb" in h2h_regs_bad,
              f"regs={h2h_regs_bad}")

        for r in ecef_h2h_ok:
            r["pss_priv_mb"] = 300.0
        for r in ref_h2h:
            r["pss_priv_mb"] = 100.0
        priv_rows, priv_regs = judge_head_to_head(ecef_h2h_ok, ref_h2h, bpath)
        priv_row = next((x for x in priv_rows if x["metric"] == "pss_priv_mb"), None)
        check("pss-priv-mb-informational-only",
              priv_row is not None and priv_row["verdict"] == "INFO-WORSE" and "pss_priv_mb" not in priv_regs,
              f"row={priv_row}, regs={priv_regs}")

        if cujs_path and cujs_path.exists():
            cujs_doc = load_cujs(cujs_path)
            evals_base = evaluate_cuj_slos(base_vals, cujs_doc)
            check("cuj-slos-loaded", len(evals_base) >= 5, f"n={len(evals_base)}")
            cur_slo_miss = _synth_entry(rng, base_vals, "2026-12-04T06:00:00Z")
            cur_slo_miss["medians"]["idle_cpu_pct"] = 2.0
            rpath.write_text(json.dumps(cur_slo_miss))
            buf = io.StringIO()
            with redirect_stdout(buf):
                rc_info = check_baselines(rpath, bpath, hpath, cujs_path=cujs_path, strict_slos=False)
            check("cuj-slos-informational-check-passes",
                  rc_info == 0 and "CUJ SLOs" in buf.getvalue(), f"rc={rc_info}")
            buf = io.StringIO()
            with redirect_stdout(buf):
                rc_strict = check_baselines(rpath, bpath, hpath, cujs_path=cujs_path, strict_slos=True)
            check("cuj-slos-strict-fails-on-miss",
                  rc_strict == 1 and "MISS" in buf.getvalue(), f"rc={rc_strict}")

    if failures:
        print(f"Self-test FAILED ({len(failures)} failure(s))", file=sys.stderr)
        return 1
    print("Self-test PASSED (all checks)")
    return 0


def print_table(results: list[dict]) -> None:
    cols = [r["engine"] for r in results]
    metrics = [
        ("Startup (ms)", "startup_ms"),
        ("First paint (ms)", "first_paint_ms"),
        ("Page load wall (ms)", "page_load_wall_ms"),
        ("Page load DOM (ms)", "page_load_dom_ms"),
        ("Key->keydown p50 (ms)", "key_latency_p50_ms"),
        ("Key->keydown p95 (ms)", "key_latency_p95_ms"),
        ("Key->present p50 (ms)", "key_present_p50_ms"),
        ("Key->present p95 (ms)", "key_present_p95_ms"),
        ("Scroll->present p50 (ms)", "scroll_present_p50_ms"),
        ("Scroll->present p95 (ms)", "scroll_input_present_p95_ms"),
        ("Scroll rAF p50 (ms)", "scroll_raf_p50_ms"),
        ("Scroll rAF p95 (ms)", "scroll_raf_p95_ms"),
        ("Scroll dropped (>34ms)", "scroll_dropped_frames"),
        ("Scroll PDF (%)", "scroll_pdf_pct"),
        ("Hover->present p95 (ms)", "hover_input_present_p95_ms"),
        ("Hover PDF (%)", "hover_pdf_pct"),
        ("Video->present p95 (ms)", "video_input_present_p95_ms"),
        ("Video PDF (%)", "video_pdf_pct"),
        ("Idle CPU (%)", "idle_cpu_pct"),
        ("Scroll CPU (%)", "scroll_cpu_pct"),
        ("Anim CPU (%)", "anim_cpu_pct"),
        ("Video 720p CPU (%)", "video_cpu_pct"),
        ("Video 1080p60 H264 (%)", "video_h264_cpu_pct"),
        ("4K canvas ms/frame", "sw_4k_ms_per_frame"),
        ("Max Emacs stall (ms)", "max_stall_ms"),
        ("PSS total (MB)", "pss_total_mb"),
        ("PSS anon+shmem (MB)", "pss_priv_mb"),
        ("PSS Host (MB)", "pss_host_mb"),
        ("PSS Web/view (MB)", "pss_web_per_view_mb"),
        ("PSS browser (MB)", "pss_mb"),
        ("RSS total (MB)", "rss_mb"),
        ("RSS Emacs (MB)", "rss_emacs_mb"),
        ("RSS Host (MB)", "rss_host_mb"),
        ("RSS Web/view (MB)", "rss_web_per_view_mb"),
        ("Processes", "process_count"),
    ]
    header = f"{'Metric':<26}" + "".join(f"{c:>14}" for c in cols)
    print("\n" + header)
    print("-" * len(header))
    for label, key in metrics:
        row = f"{label:<26}"
        for r in results:
            v = r.get(key)
            row += f"{'-' if v is None else str(v):>14}"
        print(row)


def _median_row(runs: list[dict], engine: str) -> dict:
    row: dict = {"engine": engine}
    keys: set[str] = set()
    for r in runs:
        for k, v in r.items():
            if isinstance(v, (int, float)) and not isinstance(v, bool):
                keys.add(k)
    for k in sorted(keys):
        vals = [float(r[k]) for r in runs if r.get(k) is not None and isinstance(r[k], (int, float))]
        if vals:
            med = statistics.median(vals)
            row[k] = int(round(med)) if k in ("process_count", "scroll_raf_over34", "scroll_dropped_frames", "scroll_long_frames") else round(float(med), 3)
    return row


def main() -> int:
    ap = argparse.ArgumentParser(description="ecef benchmark suite & regression checker")
    ap.add_argument("--engines", nargs="+", default=["ecef", "chrome"],
                    choices=["ecef", "chrome"])
    ap.add_argument("--display", default=":155", help="GPU X display (e.g. :155 or :183)")
    ap.add_argument("--out", default=str(HERE / "results.json"), help="Output JSON path")
    ap.add_argument("--runs", type=int, default=0, help="Number of runs per engine (default: 1, or 5 with --head-to-head)")
    ap.add_argument("--idle-secs", type=float, default=0.0, help="Idle CPU window in seconds")
    ap.add_argument("--mode", choices=["reparent", "exwm"], default="reparent", help="Emacs embedding mode")
    ap.add_argument("--exwm-dir", default="", help="ELPA directory with xelb/exwm")
    ap.add_argument("--emacs", default="", help="Path to Emacs binary")
    ap.add_argument("--ecef-dir", default=str(ECEF_DIR), help="Path to ecef repo")
    ap.add_argument("--head-to-head", action="store_true",
                    help="Run ecef vs chrome interleaved x5 on the same display and judge via baselines.json")
    ap.add_argument("--no-fail", action="store_true",
                    help="Do not exit non-zero on head-to-head regressions (still reports them)")
    ap.add_argument("--check", action="store_true",
                    help="Compare results.json against history.jsonl (MWU) or baselines.json + CUJ SLOs")
    ap.add_argument("--check-slos", action="store_true",
                    help="Also fail --check if any CUJ SLO target in tests/cuj/cujs.json is missed")
    ap.add_argument("--record-baseline", action="store_true",
                    help="Save results.json medians to tests/baselines.json")
    ap.add_argument("--self-test", action="store_true",
                    help="Run statistical alerting, CUJ SLO, and head-to-head self-test")
    ap.add_argument("--results", default="", help="Override path to results.json")
    ap.add_argument("--baselines", default="", help="Override path to baselines.json")
    ap.add_argument("--history", default="", help="Override path to history.jsonl")
    ap.add_argument("--no-history", action="store_true", help="Do not append to history.jsonl")
    ap.add_argument("--alpha", type=float, default=DEFAULT_ALPHA, help="MWU alpha (default: 0.05)")
    ap.add_argument("--min-runs", type=int, default=MIN_BASELINE_RUNS, help="Min prior runs for MWU (default: 7)")
    ap.add_argument("--window", type=int, default=DEFAULT_WINDOW, help="Max prior runs in MWU pool (default: 30)")
    args = ap.parse_args()

    results_path = Path(args.results) if args.results else Path(args.out)
    baselines_path = Path(args.baselines) if args.baselines else (ECEF_DIR / "tests" / "baselines.json")
    cujs_path = ECEF_DIR / "tests" / "cuj" / "cujs.json"
    hist_env = os.environ.get("ECEF_BENCH_HISTORY", "")
    history_path = Path(args.history or hist_env) if (args.history or hist_env) else (HERE / "history.jsonl")

    if args.self_test:
        return self_test(baselines_path, cujs_path=cujs_path)
    if (args.check or args.check_slos) and args.runs <= 0 and not args.head_to_head:
        return check_baselines(results_path, baselines_path, history_path=history_path,
                               min_runs=args.min_runs, alpha=args.alpha, window=args.window,
                               cujs_path=cujs_path, strict_slos=args.check_slos)
    if args.record_baseline and args.runs <= 0:
        return record_baseline(results_path, baselines_path)

    disp = validate_display(args.display)
    ecef_dir = Path(args.ecef_dir).resolve()
    emacs_bin = Path(args.emacs or os.environ.get("ECEF_TEST_EMACS") or os.environ.get("EMACS") or DEFAULT_EMACS)
    runs = args.runs if args.runs > 0 else (5 if args.head_to_head else int(os.environ.get("ECEF_BENCH_RUNS", "1")))
    idle_secs = args.idle_secs if args.idle_secs > 0 else float(os.environ.get("ECEF_BENCH_IDLE_SECS", "5.0"))

    engines = []
    for e in args.engines:
        if e == "chrome" and not (shutil.which("google-chrome") or shutil.which("google-chrome-stable")):
            print("Skipping chrome: google-chrome not found", file=sys.stderr)
            continue
        engines.append(e)

    run_h2h = bool(args.head_to_head)
    if run_h2h and ("ecef" not in engines or "chrome" not in engines):
        print("[bench] SKIP head-to-head: google-chrome not available",
              file=sys.stderr)
        run_h2h = False
        if not engines:
            return 0

    base_tmp = Path(tempfile.mkdtemp(prefix="ecef-bench-"))
    page_dir = base_tmp / "pages"
    page_dir.mkdir()
    make_pages(page_dir)

    xprobe_bin = base_tmp / "xprobe"
    subprocess.run(
        ["cc", "-O2", str(HERE / "xprobe.c"), "-o", str(xprobe_bin), "-lX11", "-lXtst"],
        check=True,
    )

    subprocess.run(
        [
            "ffmpeg", "-nostdin", "-y", "-loglevel", "error",
            "-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30:duration=6",
            "-c:v", "libvpx", "-b:v", "1M", str(page_dir / "clip.webm"),
        ],
        check=True,
    )
    has_h264 = generate_h264_clip(page_dir / "clip1080p60.mp4")

    srv = BenchServer(page_dir)
    by_engine: dict[str, list[dict]] = {e: [] for e in engines}
    interleaving: list[str] = []
    gpux = None
    audio_rig = None
    try:
        tests_dir = str(ecef_dir / "tests")
        if tests_dir not in sys.path:
            sys.path.insert(0, tests_dir)
        import test_isolation
        try:
            audio_rig = test_isolation.PrivateAudioRig(reuse_existing=True)
            os.environ.update(audio_rig.start(reuse_existing=True))
        except Exception:
            audio_rig = None

        if not (display_active(disp) and has_dri3(disp)):
            for _att in range(2):
                try:
                    gpux = GpuX(disp, "1280x1024").start(timeout=60.0)
                    break
                except RuntimeError:
                    if _att == 1:
                        raise
                    time.sleep(1.0)

        for r_idx in range(1, runs + 1):
            order = list(engines)
            if run_h2h and r_idx % 2 == 0 and len(order) >= 2:
                # Alternate ecef/chrome order each pair so host drift cancels out.
                i_ecef = order.index("ecef")
                i_chrome = order.index("chrome")
                order[i_ecef], order[i_chrome] = order[i_chrome], order[i_ecef]
            for e in order:
                interleaving.append(e)
                print(f"[bench] run {r_idx}/{runs} {e} on {disp}...", flush=True)
                r = bench_engine(
                    e, disp, srv, xprobe_bin, base_tmp,
                    has_h264=has_h264, idle_secs=idle_secs,
                    emacs_bin=emacs_bin, ecef_dir=ecef_dir,
                    mode=args.mode, exwm_dir=args.exwm_dir,
                    run_label=f"r{r_idx}",
                )
                by_engine[e].append(r)
                print(
                    f"[bench] done {e}[{r_idx}]: startup={r.get('startup_ms')}ms fp={r.get('first_paint_ms')}ms "
                    f"pss={r.get('pss_mb')}MB key_p95={r.get('key_present_p95_ms')}ms "
                    f"raf_p95={r.get('scroll_raf_p95_ms')}ms",
                    flush=True,
                )
    finally:
        if audio_rig is not None:
            audio_rig.stop()
        if gpux is not None:
            gpux.stop()
        srv.stop()
        shutil.rmtree(base_tmp, ignore_errors=True)

    summary_rows = [_median_row(by_engine[e], e) for e in engines if by_engine[e]]
    print_table(summary_rows)

    ecef_runs = by_engine.get("ecef") or []
    chrome_runs = by_engine.get("chrome") or []
    ecef_med = _median_row(ecef_runs, "ecef") if ecef_runs else {}
    cujs_doc = load_cujs(cujs_path)
    cuj_slos = evaluate_cuj_slos(ecef_med, cujs_doc) if ecef_med else []
    if cuj_slos:
        print_cuj_slos(cuj_slos, cujs_doc.get("schema_version"))

    h2h_rows: list[dict] = []
    h2h_regs: list[str] = []
    if run_h2h and ecef_runs and chrome_runs:
        h2h_rows, h2h_regs = judge_head_to_head(ecef_runs, chrome_runs, baselines_path, alpha=args.alpha)
        print_head_to_head(h2h_rows)

    chrome_rows: list[dict] = []
    chrome_gaps: list[str] = []
    if ecef_runs and chrome_runs:
        chrome_rows, chrome_gaps = compare_vs_chrome(ecef_runs, chrome_runs, baselines_path, alpha=args.alpha)
        print_chrome_comparison(chrome_rows)

    out_doc = {
        "timestamp": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "display": disp,
        "mode": args.mode,
        "runs": runs,
        "idle_secs": idle_secs,
        "tree": collect_tree_metadata(ecef_dir),
        "loadavg": get_loadavg(),
        "cuj_schema_version": cujs_doc.get("schema_version"),
        "medians": {k: v for k, v in ecef_med.items() if k != "engine"} if ecef_med else {},
        "cuj_slos": cuj_slos,
        "raw_runs": ecef_runs,
        "results": summary_rows,
        "by_engine": by_engine,
        "interleaving": interleaving,
        "head_to_head": {
            "verdict": "PASS" if not h2h_regs else "FAIL",
            "regressions": h2h_regs,
            "rows": h2h_rows,
        } if h2h_rows else None,
        "chrome_comparison": {
            "gaps_gt_10pct": chrome_gaps,
            "rows": chrome_rows,
        } if chrome_rows else None,
    }
    results_path.parent.mkdir(parents=True, exist_ok=True)
    results_path.write_text(json.dumps(out_doc, indent=2) + "\n")
    print(f"\nSaved results to {results_path}")

    if not args.no_history and ecef_runs:
        append_history(history_path, out_doc)
        print(f"Appended {history_path}")

    if args.record_baseline:
        rc_rec = record_baseline(results_path, baselines_path)
        if rc_rec != 0:
            return rc_rec
    if args.check or args.check_slos:
        return check_baselines(results_path, baselines_path, history_path=history_path,
                               min_runs=args.min_runs, alpha=args.alpha, window=args.window,
                               cujs_path=cujs_path, strict_slos=args.check_slos)

    if run_h2h and h2h_regs and not args.no_fail:
        print(f"Head-to-head REGRESSIONS vs chrome: {', '.join(h2h_regs)}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
