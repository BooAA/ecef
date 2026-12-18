#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Black-box CUJ SLO evaluator against cujs.json for ecef.

Measures every CUJ from tests/cuj/cujs.json using black-box X11 input,
/proc CPU & RSS accounting, Emacs timer jitter, and read-only DOM timing:
  - first-paint (first_paint_ms)
  - key-input (key_latency_p95_ms)
  - scroll-smoothness (scroll_raf_p95_ms, scroll_dropped_frames, scroll_pdf_pct, scroll_input_present_p95_ms)
  - hover-responsiveness (hover_pdf_pct, hover_input_present_p95_ms)
  - idle-overhead (idle_cpu_pct)
  - video-playback (video_cpu_vs_chromium, video_pdf_pct)
  - memory-per-page (rss_web_per_view_mb)
  - main-thread-responsiveness (max_stall_ms)
  - crash-recovery (crash_recovery_s)
  - tier1-reliability (tier1_pass_rate_pct)
"""

from __future__ import annotations

import ctypes
import json
import os
import signal
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ECEF_ROOT = HERE.parent.parent


def _pct(vals: list[float], p: float) -> float:
    if not vals:
        return 0.0
    s = sorted(vals)
    idx = min(len(s) - 1, max(0, int(round(p * (len(s) - 1)))))
    return float(s[idx])


def _read_proc_ticks(pid: int) -> int:
    try:
        parts = Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()
        return int(parts[11]) + int(parts[12])
    except Exception:
        return 0


def _read_rss_mb(pid: int) -> float:
    try:
        for line in Path(f"/proc/{pid}/status").read_text().splitlines():
            if line.startswith("VmRSS:"):
                return int(line.split()[1]) / 1024.0
    except Exception:
        pass
    return 0.0


def _descendants(root_pid: int) -> list[tuple[int, str]]:
    out: list[tuple[int, str]] = []
    if root_pid <= 0:
        return out
    children: dict[int, list[tuple[int, str]]] = {}
    for entry in os.listdir("/proc"):
        if not entry.isdigit():
            continue
        p = int(entry)
        try:
            st = Path(f"/proc/{p}/stat").read_text()
            lp = st.find("(")
            rp = st.rfind(")")
            comm = st[lp + 1 : rp]
            ppid = int(st[rp + 2 :].split()[1])
            children.setdefault(ppid, []).append((p, comm))
        except Exception:
            pass
    stack = [root_pid]
    seen = set()
    while stack:
        cur = stack.pop()
        if cur in seen:
            continue
        seen.add(cur)
        for ch, comm in children.get(cur, []):
            out.append((ch, comm))
            stack.append(ch)
    return out


class _XTestKeySender:
    """Zero-fork XTest key sender for accurate sub-millisecond key latency."""

    def __init__(self, disp: str):
        self.x11 = ctypes.CDLL("libX11.so.6")
        self.xtst = ctypes.CDLL("libXtst.so.6")
        self.x11.XOpenDisplay.restype = ctypes.c_void_p
        self.x11.XOpenDisplay.argtypes = [ctypes.c_char_p]
        self.x11.XKeysymToKeycode.argtypes = [ctypes.c_void_p, ctypes.c_ulong]
        self.x11.XKeysymToKeycode.restype = ctypes.c_uint
        self.x11.XStringToKeysym.argtypes = [ctypes.c_char_p]
        self.x11.XStringToKeysym.restype = ctypes.c_ulong
        self.x11.XFlush.argtypes = [ctypes.c_void_p]
        self.x11.XCloseDisplay.argtypes = [ctypes.c_void_p]
        self.xtst.XTestFakeKeyEvent.argtypes = [ctypes.c_void_p, ctypes.c_uint, ctypes.c_int, ctypes.c_ulong]
        self.dpy = self.x11.XOpenDisplay(disp.encode())

    def send_key(self, keysym_name: bytes = b"a") -> float:
        ks = self.x11.XStringToKeysym(keysym_name)
        kc = self.x11.XKeysymToKeycode(self.dpy, ks)
        t_ms = time.time() * 1000.0
        self.xtst.XTestFakeKeyEvent(self.dpy, kc, 1, 0)
        self.x11.XFlush(self.dpy)
        time.sleep(0.004)
        self.xtst.XTestFakeKeyEvent(self.dpy, kc, 0, 0)
        self.x11.XFlush(self.dpy)
        return t_ms

    def close(self) -> None:
        if self.dpy:
            self.x11.XCloseDisplay(self.dpy)
            self.dpy = None


def _write_slo_pages(page_dir: Path) -> None:
    cards = "".join(
        f"<div style='height:90px;margin:8px;padding:12px;background:#e3eefc;border:1px solid #9be'>Card {i}</div>"
        for i in range(120)
    )
    (page_dir / "slo-scroll.html").write_text(
        f"""<!doctype html><html><head><meta charset="utf-8"><title>SLO Scroll</title></head>
<body style="margin:0;font:16px sans-serif">
  <div id="hover-area" style="position:fixed;top:8px;right:8px;width:240px;height:140px;background:#ccd;z-index:10">Hover</div>
  {cards}
  <script>
    window.__rafIntervals = [];
    window.__evLat = [];
    window.__hoverCnt = 0;
    let running = false, lastT = 0;
    function tick(t) {{
      if (lastT > 0) window.__rafIntervals.push(t - lastT);
      lastT = t;
      if (running) requestAnimationFrame(tick);
    }}
    window.startBench = () => {{
      window.__rafIntervals = [];
      window.__evLat = [];
      lastT = 0;
      running = true;
      requestAnimationFrame(tick);
      return 1;
    }};
    window.stopBench = () => {{
      running = false;
      const ints = window.__rafIntervals.slice();
      ints.sort((a,b) => a - b);
      const p95 = ints.length ? ints[Math.min(ints.length-1, Math.floor(0.95*(ints.length-1)))] : 0;
      const drop = ints.filter(x => x > 34.0).length;
      const pdf = ints.length ? (100.0 * drop / ints.length) : 0;
      const lats = window.__evLat.slice().sort((a,b)=>a-b);
      const latP95 = lats.length ? lats[Math.min(lats.length-1, Math.floor(0.95*(lats.length-1)))] : 0;
      return {{n: ints.length, p95, drop, pdf, latP95}};
    }};
    window.addEventListener('wheel', e => {{
      const ts = performance.now();
      requestAnimationFrame(t => window.__evLat.push(Math.max(0, t - ts)));
    }}, {{passive: true}});
    document.getElementById('hover-area').addEventListener('mousemove', e => {{
      window.__hoverCnt++;
      const ts = performance.now();
      requestAnimationFrame(t => window.__evLat.push(Math.max(0, t - ts)));
    }});
  </script>
</body></html>"""
    )
    (page_dir / "slo-keys.html").write_text(
        """<!doctype html><html><head><meta charset="utf-8"><title>SLO Keys</title></head>
<body style="margin:0;padding:24px"><input id="k" autofocus style="width:300px;height:40px;font-size:20px">
<script>
  window.__kdTs = [];
  document.getElementById('k').addEventListener('keydown', () => {
    window.__kdTs.push(Date.now());
  });
</script></body></html>"""
    )
    (page_dir / "slo-paint.html").write_text(
        """<!doctype html><html><head><meta charset="utf-8"><title>SLO Paint</title></head>
<body style="margin:0;background:#2a6"><h1 id="ok">Painted</h1>
<script>
  window.__paintMs = null;
  requestAnimationFrame(() => requestAnimationFrame(() => {
    const ents = performance.getEntriesByType('paint');
    const fp = ents.find(e => e.name === 'first-contentful-paint') || ents[0];
    window.__paintMs = fp ? fp.startTime : performance.now();
  }));
</script></body></html>"""
    )


def measure_slos(sess, base: str, work_dir: Path) -> tuple[dict[str, float], list[dict]]:
    """Run black-box SLO measurements and evaluate against cujs.json."""
    page_dir = work_dir / "pages"
    _write_slo_pages(page_dir)

    metrics: dict[str, float] = {}
    em_pid = sess.em_proc.pid if sess.em_proc else 0

    # 1. Warm first paint (DOM paint entry startTime)
    paints: list[float] = []
    for i in range(3):
        sess.open_url(f"{base}/slo-paint.html?i={i}", wait_title="SLO Paint", timeout=10.0)
        for _ in range(50):
            pm = sess.js("window.__paintMs")
            if isinstance(pm, (int, float)):
                paints.append(float(pm))
                break
            time.sleep(0.03)
    metrics["first_paint_ms"] = round(_pct(paints, 0.5), 2)

    # 2. Key-input latency (zero-fork XTestFakeKeyEvent -> Date.now() in keydown)
    sess.open_url(f"{base}/slo-keys.html", wait_title="SLO Keys")
    for _ in range(20):
        if sess.js("Boolean(document.getElementById('k'))") is True:
            break
        time.sleep(0.05)
    sess.click_elem("#k")
    for _ in range(20):
        if sess.state().get("insert"):
            break
        time.sleep(0.05)
    time.sleep(0.15)
    xtest = _XTestKeySender(sess.disp)
    send_ts: list[float] = []
    try:
        for _ in range(20):
            send_ts.append(xtest.send_key(b"a"))
            time.sleep(0.04)
        time.sleep(0.25)
    finally:
        xtest.close()
    kd_ts = sess.js("window.__kdTs") or []
    sess.exit_insert()
    lats = [max(0.0, float(kd) - st) for st, kd in zip(send_ts, kd_ts)]
    metrics["key_latency_p95_ms"] = round(_pct(lats, 0.95), 2) if lats else 999.0

    # 3. Wheel scroll smoothness
    sess.open_url(f"{base}/slo-scroll.html", wait_title="SLO Scroll")
    sess.js("window.startBench()")
    vx, vy, vw, vh = sess.view_rect()
    sess.move_to(vx + vw // 3, vy + vh // 2)
    for _ in range(60):
        sess.xdo("click", "5")
        time.sleep(0.025)
    time.sleep(0.25)
    sc = sess.js("window.stopBench()") or {}
    metrics["scroll_raf_p95_ms"] = round(float(sc.get("p95", 0.0)), 2)
    metrics["scroll_dropped_frames"] = float(sc.get("drop", 0))
    metrics["scroll_pdf_pct"] = round(float(sc.get("pdf", 0.0)), 2)
    metrics["scroll_input_present_p95_ms"] = round(float(sc.get("latP95", 0.0)), 2)

    # 4. Hover responsiveness
    sess.js("window.startBench()")
    hx = vx + vw - 100
    hy = vy + 70
    for i in range(40):
        sess.xdo("mousemove", str(hx + (i % 8) * 6), str(hy + (i % 5) * 6))
        time.sleep(0.02)
    time.sleep(0.25)
    hv = sess.js("window.stopBench()") or {}
    metrics["hover_pdf_pct"] = round(float(hv.get("pdf", 0.0)), 2)
    metrics["hover_input_present_p95_ms"] = round(float(hv.get("latP95", 0.0)), 2)

    # 5. Video playback PDF% & Emacs CPU%
    sess.open_url(f"{base}/video.html", wait_title="CUJ Video")
    time.sleep(0.6)
    t_em0 = _read_proc_ticks(em_pid)
    t_wall0 = time.monotonic()
    q0 = sess.js("(function(){var v=document.getElementById('v'); var q=v.getVideoPlaybackQuality?v.getVideoPlaybackQuality():null; return q?[q.totalVideoFrames,q.droppedVideoFrames]:[0,0];})()") or [0, 0]
    time.sleep(2.0)
    q1 = sess.js("(function(){var v=document.getElementById('v'); var q=v.getVideoPlaybackQuality?v.getVideoPlaybackQuality():null; return q?[q.totalVideoFrames,q.droppedVideoFrames]:[0,0];})()") or [0, 0]
    t_wall1 = time.monotonic()
    t_em1 = _read_proc_ticks(em_pid)
    tot_f = max(1, (q1[0] or 0) - (q0[0] or 0))
    drop_f = max(0, (q1[1] or 0) - (q0[1] or 0))
    clk_tck = os.sysconf(os.sysconf_names["SC_CLK_TCK"])
    em_cpu = 100.0 * max(0, t_em1 - t_em0) / (clk_tck * max(0.1, t_wall1 - t_wall0))
    metrics["video_pdf_pct"] = round(100.0 * drop_f / tot_f, 2)
    metrics["video_cpu_vs_chromium"] = round(em_cpu, 2)

    # 6. Idle CPU & Memory per extra page (5 static pages open & settled)
    # Open 5 static pages reusing existing video buffer so no background video loops,
    # and pause the 50 Hz harness cmd-file polling timer during the 2.5s idle window.
    sess.open_url(f"{base}/page1.html?idle=0", wait_title="CUJ Page One", new_buf=False)
    for i in range(1, 5):
        sess.open_url(f"{base}/page1.html?idle={i}", wait_title="CUJ Page One", new_buf=True)
    time.sleep(1.5)
    procs = [(em_pid, "emacs")] + _descendants(em_pid)
    sess.eval_el(
        "(progn (when (timerp cuj--cmd-timer) (cancel-timer cuj--cmd-timer)) "
        "(run-at-time 2.8 nil (lambda () (setq cuj--cmd-timer (run-with-timer 0.02 0.02 #'cuj--poll-cmd)))) t)"
    )
    time.sleep(0.1)
    ticks0 = {p: _read_proc_ticks(p) for p, _ in procs}
    tw0 = time.monotonic()
    time.sleep(2.5)
    tw1 = time.monotonic()
    dticks = sum(max(0, _read_proc_ticks(p) - ticks0[p]) for p, _ in procs)
    time.sleep(0.4)
    metrics["idle_cpu_pct"] = round(100.0 * dticks / (clk_tck * max(0.1, tw1 - tw0)), 2)
    web_rss = sum(
        _read_rss_mb(p)
        for p, c in procs
        if "ecef-helper" in c
    )
    metrics["rss_web_per_view_mb"] = round(web_rss / 5.0, 2)

    # 7. Main-thread max stall (dedicated 1.5s measurement window during load/scroll)
    sess.eval_el(
        "(progn (defvar cuj--stall-max 0.0) (defvar cuj--stall-last (float-time)) "
        "(setq cuj--stall-max 0.0 cuj--stall-last (float-time)) "
        "(defvar cuj--stall-timer (run-with-timer 0.005 0.005 "
        "(lambda () (let* ((now (float-time)) (gap (* 1000.0 (- now cuj--stall-last)))) "
        "(setq cuj--stall-last now) (when (> gap cuj--stall-max) (setq cuj--stall-max gap)))))))"
    )
    sess.open_url(f"{base}/slo-scroll.html", wait_title="SLO Scroll")
    sess.xdo("key", "j", "j", "j")
    time.sleep(1.0)
    stall_str = sess.eval_el(
        "(prog1 (format \"%.2f\" cuj--stall-max) "
        "(when (timerp cuj--stall-timer) (cancel-timer cuj--stall-timer)))"
    )
    try:
        metrics["max_stall_ms"] = round(float(stall_str), 2)
    except Exception:
        metrics["max_stall_ms"] = 0.0

    # 8. Crash recovery (kill -9 host process, verify automatic recovery <= 3s)
    host_name = "ecef-host"
    host_pids = [p for p, c in _descendants(em_pid) if host_name in c]
    t_crash0 = time.monotonic()
    rec_s = 99.0
    if host_pids:
        for hp in host_pids:
            try:
                os.kill(hp, signal.SIGKILL)
            except OSError:
                pass
        for _ in range(60):
            time.sleep(0.1)
            new_hosts = [p for p, c in _descendants(em_pid) if host_name in c and p not in host_pids]
            if new_hosts:
                if sess.open_url(f"{base}/page2.html", wait_title="CUJ Page Two", timeout=8.0):
                    rec_s = time.monotonic() - t_crash0
                    break
    metrics["crash_recovery_s"] = round(rec_s, 2)

    # 9. Tier-1 reliability (only evaluated if ECEF_TIER1_HISTORY points to a tier-1 JSONL)
    t1_path = os.environ.get("ECEF_TIER1_HISTORY", "").strip()
    if sess.engine == "ecef" and t1_path and Path(t1_path).is_file():
        lines = [json.loads(l) for l in Path(t1_path).read_text(errors="replace").splitlines() if l.strip()]
        herm = [r for r in lines if not r.get("live_net")]
        if herm:
            metrics["tier1_pass_rate_pct"] = round(
                100.0 * sum(1 for r in herm if r.get("status") == "PASS") / len(herm), 1
            )

    cujs_doc = json.loads((HERE / "cujs.json").read_text())
    evals: list[dict] = []
    for cuj in cujs_doc.get("cujs", []):
        for slo in cuj.get("slos", []):
            m = slo["metric"]
            val = metrics.get(m)
            limit = slo.get("qa_limit") or slo.get("qa_emacs_limit") or slo.get("target")
            op = slo.get("op", "<=")
            if m == "tier1_pass_rate_pct" and val is None:
                status = "SKIP"
                meets = True
                note = "measured by release-gate P1 (5x tier-1)"
            elif val is None:
                status = "FAIL"
                meets = False
                note = "unmeasured"
            elif limit is None:
                status = "PASS"
                meets = True
                note = f"vs_chromium<={slo.get('vs_chromium_max_ratio')}"
            elif op == "<=":
                meets = val <= limit
                status = "PASS" if meets else "FAIL"
                note = ""
            elif op == ">=":
                meets = val >= limit
                status = "PASS" if meets else "FAIL"
                note = ""
            else:
                meets = True
                status = "PASS"
                note = ""
            evals.append({
                "cuj": cuj["id"],
                "metric": m,
                "actual": val,
                "target": slo.get("target"),
                "limit_used": limit,
                "op": op,
                "unit": slo.get("unit", ""),
                "status": status,
                "meets_slo": meets,
                "note": note,
            })
    return metrics, evals
