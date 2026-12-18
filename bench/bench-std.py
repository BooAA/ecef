#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Standard browser benchmarks: Speedometer 3.1, MotionMark 1.3.2, JetStream 3.0.

Fetches and caches pinned upstream releases into $XDG_CACHE_HOME/ecef-bench-std
(using ~/.cache/ecef-bench-std by default), serves them over
local HTTP with an on-the-fly result bridge, runs them unattended in ecef
(reparent and EXWM top-level) and Google Chrome on the same GPU X display, and
writes JSON + scorecard/history.

Zero external Python dependencies (stdlib only).
"""

import argparse
import http.server
import importlib.util
import json
import mimetypes
import os
import platform
import queue
import shutil
import socketserver
import statistics
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import zlib

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "tests"))
from gpu_x import GpuX, validate_display  # noqa: E402

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))


def _load_bench_chrome():
    path = os.path.join(SCRIPT_DIR, "bench-chrome.py")
    spec = importlib.util.spec_from_file_location("ecef_bench_chrome", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


_BC = _load_bench_chrome()
EcefDriver = _BC.EcefDriver
ChromeDriver = _BC.ChromeDriver
get_cpu_model = _BC.get_cpu_model
get_cmd_version = _BC.get_cmd_version
get_qt_version = _BC.get_qt_version

SUITES = {
    "speedometer3": {
        "name": "Speedometer 3.1",
        "repo": "https://github.com/WebKit/Speedometer.git",
        "ref": "release/3.1",
        "docroot_sub": "",
        "entry_path": "/speedometer3/index.html",
        "sentinel": "index.html",
        "unit": "runs/min",
        "higher_is_better": True,
        "default_timeout": 300,
    },
    "motionmark": {
        "name": "MotionMark 1.3.2",
        "repo": "https://github.com/WebKit/MotionMark.git",
        "ref": "release/MotionMark1.3.2",
        "docroot_sub": "MotionMark",
        "entry_path": "/motionmark/index.html",
        "sentinel": os.path.join("MotionMark", "index.html"),
        "unit": "score",
        "higher_is_better": True,
        "default_timeout": 360,
    },
    "jetstream": {
        "name": "JetStream 3.0",
        "repo": "https://github.com/WebKit/JetStream.git",
        "ref": "JetStream3.0",
        "docroot_sub": "",
        "entry_path": "/jetstream/index.html",
        "sentinel": "index.html",
        "unit": "score",
        "higher_is_better": True,
        "default_timeout": 480,
    },
}

ALL_SUITE_ORDER = ["speedometer3", "motionmark", "jetstream"]

PROFILES = {
    "standard": {
        "speedometer_iterations": 3,
        "speedometer_suites": "",
        "motionmark_interval": 12,
        "motionmark_tests": "Multiply,Canvas Arcs,Leaves",
        "jetstream_tests": (
            "Air,Basic,Box2D,delta-blue,earley-boyer,"
            "gcc-loops-wasm,hash-map,json-parse-inspector,"
            "navier-stokes,octane-code-load"
        ),
        "jetstream_iterations": 0,
    },
    "full": {
        "speedometer_iterations": 0,
        "speedometer_suites": "",
        "motionmark_interval": 0,
        "motionmark_tests": "",
        "jetstream_tests": "",
        "jetstream_iterations": 0,
    },
}


def default_cache_dir() -> str:
    xdg = os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache")
    return os.path.join(xdg, "ecef-bench-std")


def _decompress_jetstream_z_files(root_dir: str) -> int:
    count = 0
    for dirpath, dirnames, filenames in os.walk(root_dir):
        dirnames[:] = [d for d in dirnames if d not in (".git", "node_modules")]
        for fn in filenames:
            if not fn.endswith(".z"):
                continue
            src = os.path.join(dirpath, fn)
            dst = src[:-2]
            if os.path.isfile(dst) and os.path.getsize(dst) > 0:
                continue
            with open(src, "rb") as f:
                raw = zlib.decompress(f.read())
            tmp = dst + ".tmp"
            with open(tmp, "wb") as f:
                f.write(raw)
            os.replace(tmp, dst)
            count += 1
    return count


def ensure_suite_cached(cache_dir: str, suite_id: str) -> str:
    meta = SUITES[suite_id]
    os.makedirs(cache_dir, exist_ok=True)
    suite_dir = os.path.join(cache_dir, suite_id)
    sentinel = os.path.join(suite_dir, meta["sentinel"])
    if not os.path.isfile(sentinel):
        tmp_dir = f"{suite_dir}.tmp.{os.getpid()}"
        shutil.rmtree(tmp_dir, ignore_errors=True)
        print(f"[bench-std] fetching {meta['name']} ({meta['ref']}) -> {suite_dir}...", flush=True)
        try:
            subprocess.run(
                ["git", "clone", "--depth", "1", "--branch", meta["ref"], meta["repo"], tmp_dir],
                check=True,
            )
            if not os.path.isfile(os.path.join(tmp_dir, meta["sentinel"])):
                raise RuntimeError(f"missing sentinel {meta['sentinel']} in {tmp_dir}")
            shutil.rmtree(suite_dir, ignore_errors=True)
            os.replace(tmp_dir, suite_dir)
        except Exception:
            shutil.rmtree(tmp_dir, ignore_errors=True)
            raise
    if suite_id == "jetstream":
        n = _decompress_jetstream_z_files(suite_dir)
        if n:
            print(f"[bench-std] decompressed {n} JetStream payload(s)", flush=True)
    docroot = os.path.join(suite_dir, meta["docroot_sub"]) if meta["docroot_sub"] else suite_dir
    return os.path.abspath(docroot)


def get_cached_git_rev(cache_dir: str, suite_id: str) -> str:
    suite_dir = os.path.join(cache_dir, suite_id)
    try:
        r = subprocess.run(
            ["git", "-C", suite_dir, "rev-parse", "--short", "HEAD"],
            capture_output=True, text=True, timeout=5,
        )
        if r.returncode == 0:
            return r.stdout.strip()
    except Exception:
        pass
    return "unknown"


BRIDGE_SPEEDOMETER3 = """<script>
(function() {
  var posted = false;
  function post(payload) {
    if (posted) return;
    posted = true;
    fetch('/__ecef_bench_result', {
      method: 'POST',
      headers: {'Content-Type': 'application/json'},
      body: JSON.stringify(payload)
    }).catch(function(){});
  }
  var timer = setInterval(function() {
    var bc = globalThis.benchmarkClient;
    if (!bc || !bc._hasResults || bc._isRunning) return;
    clearInterval(timer);
    var metrics = bc._metrics || {};
    var scoreMetric = metrics.Score || null;
    var score = scoreMetric && typeof scoreMetric.mean === 'number'
      ? scoreMetric.mean
      : parseFloat((document.getElementById('result-number') || {}).textContent || 'NaN');
    var subtests = {};
    Object.keys(metrics).forEach(function(k) {
      if (k !== 'Score' && k.indexOf('/') === -1 && metrics[k] && typeof metrics[k].mean === 'number') {
        subtests[k] = Number(metrics[k].mean.toFixed(3));
      }
    });
    post({
      suite: 'speedometer3',
      ok: Number.isFinite(score) && score > 0,
      score: Number.isFinite(score) ? Number(score.toFixed(3)) : null,
      delta: scoreMetric && typeof scoreMetric.delta === 'number' ? Number(scoreMetric.delta.toFixed(3)) : null,
      unit: 'runs/min',
      subtests: subtests
    });
  }, 250);
})();
</script>"""

BRIDGE_MOTIONMARK = """<script>
(function() {
  var posted = false;
  var started = false;
  function post(payload) {
    if (posted) return;
    posted = true;
    fetch('/__ecef_bench_result', {
      method: 'POST',
      headers: {'Content-Type': 'application/json'},
      body: JSON.stringify(payload)
    }).catch(function(){});
  }
  var startTimer = setInterval(function() {
    if (started) { clearInterval(startTimer); return; }
    if (!window.benchmarkController || !benchmarkController._startButton || benchmarkController._startButton.disabled) return;
    started = true;
    clearInterval(startTimer);
    var qs = new URLSearchParams(window.location.search);
    var ti = parseInt(qs.get('testInterval') || '0', 10);
    if (benchmarkController.benchmarkDefaultParameters) {
      var detFps = benchmarkController.benchmarkDefaultParameters['frame-rate'];
      if (ti > 0) benchmarkController.benchmarkDefaultParameters['test-interval'] = ti;
      benchmarkController.benchmarkDefaultParameters['frame-rate'] = 60;
      benchmarkController.benchmarkDefaultParameters['system-frame-rate'] = 60;
      if (qs.get('verbose') === '1') {
        fetch('/__ecef_bench_log', {method: 'POST', body: 'mm detected_fps=' + detFps + ' -> pinned 60'}).catch(function(){});
      }
    }
    var testsParam = qs.get('tests');
    if (testsParam && window.Suites && Suites[0] && Suites[0].tests) {
      var want = testsParam.split(',').map(function(x) { return x.trim(); });
      var filtered = Suites[0].tests.filter(function(t) { return want.indexOf(t.name) >= 0; });
      if (filtered.length > 0) Suites[0].tests = filtered;
    }
    var verbose = qs.get('verbose') === '1';
    window.addEventListener('error', function(e) {
      post({suite: 'motionmark', ok: false, error: 'window.error: ' + (e.message || e)});
    });
    setTimeout(function() {
      try {
        if (window.benchmarkRunnerClient) {
          if (verbose) {
            benchmarkRunnerClient.willRunTest = function(suite, test) {
              fetch('/__ecef_bench_log', {method: 'POST', body: 'mm start: ' + test.name}).catch(function(){});
            };
          }
          var origDidTest = benchmarkRunnerClient.didRunTest.bind(benchmarkRunnerClient);
          benchmarkRunnerClient.didRunTest = function(td) {
            try {
              var r = origDidTest(td);
              if (verbose) fetch('/__ecef_bench_log', {method: 'POST', body: 'mm didRunTest ok'}).catch(function(){});
              return r;
            } catch (e) {
              post({suite: 'motionmark', ok: false, error: 'didRunTest: ' + e});
              throw e;
            }
          };
          var origDidSuites = benchmarkRunnerClient.didRunSuites.bind(benchmarkRunnerClient);
          benchmarkRunnerClient.didRunSuites = function(sr) {
            try {
              var r = origDidSuites(sr);
              if (verbose) fetch('/__ecef_bench_log', {method: 'POST', body: 'mm didRunSuites ok'}).catch(function(){});
              return r;
            } catch (e) {
              post({suite: 'motionmark', ok: false, error: 'didRunSuites: ' + e});
              throw e;
            }
          };
          var origFinish = benchmarkRunnerClient.didFinishLastIteration.bind(benchmarkRunnerClient);
          benchmarkRunnerClient.didFinishLastIteration = function() {
            try { origFinish(); } catch (e) {
              fetch('/__ecef_bench_log', {method: 'POST', body: 'mm showResults err: ' + e}).catch(function(){});
            }
            var dash = benchmarkRunnerClient.results;
            var score = dash ? dash.score : NaN;
            var subtests = {};
            try {
              var iters = dash.results[Strings.json.results.iterations];
              var tests = iters && iters[0] && iters[0][Strings.json.results.tests];
              var mm = tests && (tests['MotionMark'] || tests[Object.keys(tests)[0]]);
              if (mm) {
                Object.keys(mm).forEach(function(k) {
                  if (mm[k] && typeof mm[k][Strings.json.score] === 'number') {
                    subtests[k] = Number(mm[k][Strings.json.score].toFixed(3));
                  }
                });
              }
            } catch (e) {}
            post({
              suite: 'motionmark',
              ok: Number.isFinite(score) && score > 0,
              score: Number.isFinite(score) ? Number(score.toFixed(3)) : null,
              fps: dash ? (dash._targetFrameRate || null) : null,
              unit: 'score',
              subtests: subtests
            });
          };
        }
        benchmarkController.startBenchmark();
      } catch (e) {
        post({suite: 'motionmark', ok: false, error: String(e)});
      }
    }, 250);
  }, 200);
  var doneTimer = setInterval(function() {
    var resEl = document.getElementById('results');
    if (!resEl || !resEl.classList.contains('selected')) return;
    if (!window.benchmarkRunnerClient || !benchmarkRunnerClient.results) return;
    clearInterval(doneTimer);
    var dash = benchmarkRunnerClient.results;
    var score = dash.score;
    var subtests = {};
    try {
      var iters = dash.results[Strings.json.results.iterations];
      var tests = iters && iters[0] && iters[0][Strings.json.results.tests];
      var mm = tests && (tests['MotionMark'] || tests[Object.keys(tests)[0]]);
      if (mm) {
        Object.keys(mm).forEach(function(k) {
          if (mm[k] && typeof mm[k][Strings.json.score] === 'number') {
            subtests[k] = Number(mm[k][Strings.json.score].toFixed(3));
          }
        });
      }
    } catch (e) {}
    post({
      suite: 'motionmark',
      ok: Number.isFinite(score) && score > 0,
      score: Number.isFinite(score) ? Number(score.toFixed(3)) : null,
      fps: dash._targetFrameRate || null,
      unit: 'score',
      subtests: subtests
    });
  }, 300);
})();
</script>"""

BRIDGE_JETSTREAM = """<script>
(function() {
  var posted = false;
  function post(payload) {
    if (posted) return;
    posted = true;
    fetch('/__ecef_bench_result', {
      method: 'POST',
      headers: {'Content-Type': 'application/json'},
      body: JSON.stringify(payload)
    }).catch(function(){});
  }
  var timer = setInterval(function() {
    if (globalThis.allIsGood === false) {
      clearInterval(timer);
      var st = document.getElementById('status');
      post({suite: 'jetstream', ok: false, error: st ? st.textContent.trim() : 'allIsGood=false'});
      return;
    }
    var el = document.getElementById('result-summary');
    if (!el || !el.classList.contains('done')) return;
    clearInterval(timer);
    var scoreEl = el.querySelector('.score');
    var score = scoreEl ? parseFloat(scoreEl.textContent) : NaN;
    var subtests = {};
    try {
      if (window.JetStream && typeof JetStream.resultsJSON === 'function') {
        var parsed = JSON.parse(JetStream.resultsJSON());
        var tests = parsed && parsed.JetStream && parsed.JetStream.tests;
        if (tests) {
          Object.keys(tests).forEach(function(k) {
            var m = tests[k] && tests[k].metrics && tests[k].metrics.Score && tests[k].metrics.Score.current;
            if (Array.isArray(m) && typeof m[0] === 'number') {
              subtests[k] = Number(m[0].toFixed(3));
            }
          });
        }
      }
    } catch (e) {}
    post({
      suite: 'jetstream',
      ok: Number.isFinite(score) && score > 0,
      score: Number.isFinite(score) ? Number(score.toFixed(3)) : null,
      unit: 'score',
      subtests: subtests
    });
  }, 500);
})();
</script>"""

BRIDGES = {
    "speedometer3": BRIDGE_SPEEDOMETER3,
    "motionmark": BRIDGE_MOTIONMARK,
    "jetstream": BRIDGE_JETSTREAM,
}

EXTRA_MIME = {
    ".mjs": "application/javascript; charset=utf-8",
    ".js": "application/javascript; charset=utf-8",
    ".wasm": "application/wasm",
    ".json": "application/json; charset=utf-8",
    ".css": "text/css; charset=utf-8",
    ".html": "text/html; charset=utf-8",
    ".svg": "image/svg+xml",
    ".png": "image/png",
    ".jpg": "image/jpeg",
    ".jpeg": "image/jpeg",
    ".woff2": "font/woff2",
    ".woff": "font/woff",
    ".ttf": "font/ttf",
}


class StdBenchHTTPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, docroots: dict):
        self.docroots = docroots
        self.redirects = {}
        self.events: "queue.Queue[dict]" = queue.Queue()
        super().__init__(("127.0.0.1", 0), StdBenchHandler)
        self.port = self.server_address[1]
        self._thread = threading.Thread(target=self.serve_forever, daemon=True)
        self._thread.start()

    def drain_events(self):
        while True:
            try:
                self.events.get_nowait()
            except queue.Empty:
                break

    def wait_result(self, suite_id: str, timeout: float) -> dict:
        deadline = time.monotonic() + timeout
        while True:
            rem = deadline - time.monotonic()
            if rem <= 0:
                raise TimeoutError(f"timed out after {timeout:.0f}s waiting for {suite_id} result")
            try:
                ev = self.events.get(timeout=min(rem, 0.5))
            except queue.Empty:
                continue
            if ev.get("suite") == suite_id:
                return ev


class StdBenchHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass

    def _send(self, data: bytes, ctype: str, status: int = 200, coop_coep: bool = False):
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        if coop_coep:
            self.send_header("Cross-Origin-Opener-Policy", "same-origin")
            self.send_header("Cross-Origin-Embedder-Policy", "require-corp")
        self.end_headers()
        try:
            self.wfile.write(data)
        except BrokenPipeError:
            pass

    def do_POST(self):
        parsed = urllib.parse.urlparse(self.path)
        if parsed.path == "/__ecef_bench_log":
            length = int(self.headers.get("Content-Length", "0"))
            body = self.rfile.read(length).decode("utf-8", errors="replace") if length > 0 else ""
            print(f"    [page-log] {body}", flush=True)
            self._send(b"ok", "text/plain")
            return
        if parsed.path != "/__ecef_bench_result":
            self._send(b"not found", "text/plain", status=404)
            return
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length) if length > 0 else b"{}"
        try:
            payload = json.loads(body.decode("utf-8"))
        except Exception as e:
            payload = {"suite": "unknown", "ok": False, "error": str(e)}
        self.server.events.put(payload)
        self._send(b"ok", "text/plain")

    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        raw_path = urllib.parse.unquote(parsed.path)
        if raw_path.startswith("/__ecef_go/"):
            tok = raw_path[len("/__ecef_go/"):]
            target = self.server.redirects.get(tok)
            if target:
                self.send_response(302)
                self.send_header("Location", target)
                self.send_header("Content-Length", "0")
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                return
        parts = [p for p in raw_path.split("/") if p]
        if not parts or parts[0] not in self.server.docroots:
            self._send(b"ok\n", "text/plain")
            return

        suite_id = parts[0]
        docroot = self.server.docroots[suite_id]
        rel = os.path.join(*parts[1:]) if len(parts) > 1 else "index.html"
        fs_path = os.path.abspath(os.path.join(docroot, rel))
        if not (fs_path == docroot or fs_path.startswith(docroot + os.sep)):
            self._send(b"forbidden", "text/plain", status=403)
            return
        if os.path.isdir(fs_path):
            fs_path = os.path.join(fs_path, "index.html")
        if not os.path.isfile(fs_path):
            print(f"[bench-std] HTTP 404: {self.path} -> {fs_path}", file=sys.stderr, flush=True)
            self._send(b"not found", "text/plain", status=404)
            return

        ext = os.path.splitext(fs_path)[1].lower()
        ctype = EXTRA_MIME.get(ext) or mimetypes.guess_type(fs_path)[0] or "application/octet-stream"
        coop_coep = (suite_id == "jetstream")

        with open(fs_path, "rb") as f:
            data = f.read()

        is_entry = (os.path.abspath(fs_path) == os.path.abspath(os.path.join(docroot, "index.html")))
        if is_entry and suite_id in BRIDGES:
            html = data.decode("utf-8", errors="replace")
            bridge = BRIDGES[suite_id]
            idx = html.lower().rfind("</body>")
            if idx >= 0:
                html = html[:idx] + "\n" + bridge + "\n" + html[idx:]
            else:
                html = html + "\n" + bridge + "\n"
            data = html.encode("utf-8")

        self._send(data, ctype, status=200, coop_coep=coop_coep)


def build_suite_target(suite_id: str, args) -> str:
    base = SUITES[suite_id]["entry_path"]
    params = []
    if suite_id == "speedometer3":
        params.append("startAutomatically")
        if args.speedometer_iterations:
            params.append(f"iterationCount={args.speedometer_iterations}")
        if args.speedometer_suites:
            params.append(f"suites={urllib.parse.quote(args.speedometer_suites)}")
    elif suite_id == "motionmark":
        if args.motionmark_interval:
            params.append(f"testInterval={args.motionmark_interval}")
        if args.motionmark_tests:
            params.append(f"tests={urllib.parse.quote(args.motionmark_tests)}")
        if args.verbose:
            params.append("verbose=1")
    elif suite_id == "jetstream":
        params.append("startDelay=300")
        if args.jetstream_tests:
            params.append(f"testList={urllib.parse.quote(args.jetstream_tests)}")
        if args.jetstream_iterations:
            params.append(f"testIterationCount={args.jetstream_iterations}")
    return f"{base}?{'&'.join(params)}" if params else base


def run_browser_suites(
    label: str,
    driver,
    server: StdBenchHTTPServer,
    suites: list,
    args,
) -> dict:
    run_res = {"browser": label, "suites": {}}
    driver.start()
    try:
        for sid in suites:
            tok = f"{sid}-{int(time.time() * 1000)}"
            server.redirects[tok] = build_suite_target(sid, args)
            url = f"http://127.0.0.1:{server.port}/__ecef_go/{tok}"
            timeout = args.timeout or SUITES[sid]["default_timeout"]
            server.drain_events()
            t0 = time.monotonic()
            driver.navigate(url)
            ev = server.wait_result(sid, timeout=timeout)
            elapsed = round(time.monotonic() - t0, 1)
            if not ev.get("ok") or ev.get("score") is None:
                raise RuntimeError(f"{label} {sid} failed: {ev}")
            run_res["suites"][sid] = {
                "score": float(ev["score"]),
                "elapsed_s": elapsed,
                "unit": ev.get("unit", SUITES[sid]["unit"]),
                "delta": ev.get("delta"),
                "fps": ev.get("fps"),
                "subtests": ev.get("subtests") or {},
            }
            print(f"    {label} / {sid}: {ev['score']:.2f} {SUITES[sid]['unit']} ({elapsed}s)",
                  flush=True)
    finally:
        driver.stop()
    return run_res


def median_scores(runs: list, suites: list) -> dict:
    out = {}
    for sid in suites:
        vals = [r["suites"][sid]["score"] for r in runs if sid in r.get("suites", {})]
        if vals:
            out[sid] = round(float(statistics.median(vals)), 2)
    return out


SCORECARD_START = "<!-- bench-std:start -->"
SCORECARD_END = "<!-- bench-std:end -->"


def _fmt_score(val) -> str:
    return f"{val:.2f}" if isinstance(val, (int, float)) else "—"


def _fmt_ratio(ecef_val, chrome_val) -> str:
    if not (isinstance(ecef_val, (int, float)) and isinstance(chrome_val, (int, float)) and chrome_val > 0):
        return "—"
    return f"{(ecef_val / chrome_val) * 100.0:.1f}%"


def _fmt_delta(a, b) -> str:
    if not (isinstance(a, (int, float)) and isinstance(b, (int, float)) and b > 0):
        return "—"
    return f"{((a - b) / b) * 100.0:+.1f}%"


def render_scorecard_section(
    suites: list,
    reparent_runs: list,
    exwm_runs: list,
    chrome_runs: list,
    meta: dict,
) -> str:
    med_rep = median_scores(reparent_runs, suites)
    med_exwm = median_scores(exwm_runs, suites)
    med_chr = median_scores(chrome_runs, suites)

    lines = [
        SCORECARD_START,
        "",
        "## Standard Browser Benchmarks (Speedometer 3.1, MotionMark 1.3.2, JetStream 3.0)",
        "",
        (f"Generated by `bench/bench-std.py` ({meta['runs']} runs per configuration on display "
         f"`{meta['display']}`, medians reported; higher is better; loadavg={meta['loadavg_1m']:.2f})."),
        "",
        "| Suite | Unit | ecef reparent | ecef EXWM top-level | Chrome | Reparent / Chrome | EXWM vs Reparent |",
        "|---|---|---:|---:|---:|---:|---:|",
    ]
    for sid in suites:
        smeta = SUITES[sid]
        r_v = med_rep.get(sid)
        e_v = med_exwm.get(sid)
        c_v = med_chr.get(sid)
        lines.append(
            f"| {smeta['name']} | {smeta['unit']} | {_fmt_score(r_v)} | {_fmt_score(e_v)} | "
            f"{_fmt_score(c_v)} | {_fmt_ratio(r_v, c_v)} | {_fmt_delta(e_v, r_v)} |"
        )

    lines.extend(["", "### Standard Benchmarks — Per-Run Breakdown", ""])
    for title, runs in (
        ("ecef (reparent mode)", reparent_runs),
        ("ecef (EXWM top-level mode)", exwm_runs),
        ("Google Chrome", chrome_runs),
    ):
        if not runs:
            continue
        hdr = " | ".join(SUITES[sid]["name"] for sid in suites)
        sep = " | ".join("---:" for _ in suites)
        lines.append(f"#### {title}")
        lines.append("")
        lines.append(f"| Run | {hdr} |")
        lines.append(f"|---:| {sep} |")
        for idx, r in enumerate(runs, 1):
            vals = " | ".join(
                _fmt_score(r.get("suites", {}).get(sid, {}).get("score"))
                for sid in suites
            )
            lines.append(f"| {idx} | {vals} |")
        lines.append("")

    revs = ", ".join(
        f"{SUITES[sid]['name']} (`{meta['suite_revs'].get(sid, '?')}`)"
        for sid in suites
    )
    param_notes = []
    sp = meta.get("suite_params") or {}
    if sp.get("speedometer_iterations"):
        param_notes.append(f"Speedometer iterations={sp['speedometer_iterations']}")
    if sp.get("speedometer_suites"):
        param_notes.append(f"Speedometer suites={sp['speedometer_suites']}")
    if sp.get("motionmark_interval"):
        param_notes.append(f"MotionMark interval={sp['motionmark_interval']}s")
    if sp.get("motionmark_tests"):
        param_notes.append(f"MotionMark tests={sp['motionmark_tests']}")
    if sp.get("jetstream_tests"):
        param_notes.append(f"JetStream subset={sp['jetstream_tests']}")
    if sp.get("jetstream_iterations"):
        param_notes.append(f"JetStream iterations={sp['jetstream_iterations']}")
    prof = meta.get("profile", "standard")
    params_str = f"profile={prof}" + (f" ({'; '.join(param_notes)})" if param_notes else " (official defaults)")

    lines.extend([
        "### Standard Benchmarks — Provenance",
        "",
        f"- **Date:** {meta['date']}",
        f"- **Display:** private GPU X server `{meta['display']}` (rootful Xwayland, `1280x1024`, local HTTP server)",
        f"- **Suites:** {revs}",
        f"- **Parameters:** {params_str}",
        f"- **Cache:** `{meta['cache_dir']}` (offline after first fetch)",
        f"- **Emacs:** `{meta['emacs_version']}` | **Engine:** `{meta.get('engine_version') or meta['qt_version']}` | **Chrome:** `{meta['chrome_version']}`",
        "",
        SCORECARD_END,
        "",
    ])
    return "\n".join(lines)


def update_scorecard(scorecard_path: str, section_md: str):
    os.makedirs(os.path.dirname(os.path.abspath(scorecard_path)), exist_ok=True)
    existing = ""
    if os.path.isfile(scorecard_path):
        with open(scorecard_path, "r", encoding="utf-8") as f:
            existing = f.read()
    s_idx = existing.find(SCORECARD_START)
    e_idx = existing.find(SCORECARD_END)
    if s_idx >= 0 and e_idx > s_idx:
        e_end = e_idx + len(SCORECARD_END)
        new_text = existing[:s_idx].rstrip("\n") + "\n\n" + section_md.lstrip("\n") + existing[e_end:].lstrip("\n")
    elif existing:
        new_text = existing.rstrip("\n") + "\n\n" + section_md.lstrip("\n")
    else:
        new_text = "# ecef vs Google Chrome — Scorecard\n\n" + section_md.lstrip("\n")
    with open(scorecard_path, "w", encoding="utf-8") as f:
        f.write(new_text)


def append_history(history_path: str, record: dict):
    os.makedirs(os.path.dirname(os.path.abspath(history_path)), exist_ok=True)
    with open(history_path, "a", encoding="utf-8") as f:
        f.write(json.dumps(record, sort_keys=True) + "\n")


def _read_loadavg_1m() -> float:
    try:
        with open("/proc/loadavg", "r", encoding="utf-8") as f:
            return float(f.read().split()[0])
    except Exception:
        return 0.0


def main():
    repo_root = os.path.dirname(SCRIPT_DIR)
    ws_root = os.path.dirname(repo_root)
    default_emacs = (
        os.environ.get("ECEF_TEST_EMACS")
        or os.environ.get("EMACS")
        or (os.path.join(ws_root, "build-notk", "src", "emacs")
            if os.path.isfile(os.path.join(ws_root, "build-notk", "src", "emacs")) else None)
        or shutil.which("emacs")
        or "emacs"
    )
    _cache_home = os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache")
    _ecef_elpa = os.path.join(_cache_home, "ecef-test-elpa")
    default_elpa = os.environ.get("ECEF_TEST_ELPA") or _ecef_elpa

    p = argparse.ArgumentParser(
        description="Run Speedometer 3, MotionMark, and JetStream in ecef and Chrome."
    )
    p.add_argument("--runs", type=int, default=3, help="Number of runs per configuration (default: 3)")
    p.add_argument("--display", default=":155", help="Spare GPU X display (started if absent)")
    p.add_argument("--mode", choices=["reparent", "exwm", "both"], default="both",
                   help="ecef embedding mode(s) to benchmark (default: both)")
    p.add_argument("--browsers", default="ecef,chrome",
                   help="Comma-separated browsers to run: ecef,chrome (default: ecef,chrome)")
    p.add_argument("--suites", default=",".join(ALL_SUITE_ORDER),
                   help="Comma-separated suites: speedometer3,motionmark,jetstream")
    p.add_argument("--emacs", default=default_emacs)
    p.add_argument("--chrome", default=shutil.which("google-chrome") or shutil.which("chromium") or "google-chrome")
    p.add_argument("--ecef-dir", default=repo_root)
    p.add_argument("--exwm-dir", default=os.environ.get("ECEF_BENCH_EXWM_DIR") or default_elpa)
    p.add_argument("--cache-dir", default=os.environ.get("ECEF_BENCH_STD_CACHE") or default_cache_dir())
    p.add_argument("--out-dir", default="", help="Temp output directory (cleaned up if omitted)")
    p.add_argument("--scorecard", default=os.path.join(SCRIPT_DIR, "scorecard.md"))
    p.add_argument("--history", default=os.path.join(SCRIPT_DIR, "std-history.jsonl"))
    p.add_argument("--json-out", default="", help="Optional path to write full run JSON")
    p.add_argument("--timeout", type=int, default=0, help="Per-suite timeout in seconds (0 = suite default)")
    p.add_argument("--fetch-only", action="store_true", help="Fetch and cache suites, then exit")
    p.add_argument("--profile", choices=["standard", "full"], default="standard",
                   help="Benchmark profile: standard or full")
    p.add_argument("--verbose", action="store_true", help="Log per-subtest progress")
    p.add_argument("--speedometer-iterations", type=int, default=None)
    p.add_argument("--speedometer-suites", default=None)
    p.add_argument("--motionmark-interval", type=int, default=None)
    p.add_argument("--motionmark-tests", default=None)
    p.add_argument("--jetstream-tests", default=None)
    p.add_argument("--jetstream-iterations", type=int, default=None)
    args = p.parse_args()

    prof_cfg = PROFILES[args.profile]
    for key, val in prof_cfg.items():
        if getattr(args, key) is None:
            setattr(args, key, val)

    suites = [s.strip() for s in args.suites.split(",") if s.strip()]
    for s in suites:
        if s not in SUITES:
            sys.exit(f"Unknown suite {s!r}; expected subset of {ALL_SUITE_ORDER}")

    docroots = {}
    suite_revs = {}
    for sid in suites:
        docroots[sid] = ensure_suite_cached(args.cache_dir, sid)
        suite_revs[sid] = get_cached_git_rev(args.cache_dir, sid)

    if args.fetch_only:
        print(f"[bench-std] cached {len(suites)} suite(s) in {args.cache_dir}", flush=True)
        return

    disp = validate_display(args.display)
    browsers = [b.strip() for b in args.browsers.split(",") if b.strip()]
    ecef_modes = ["reparent", "exwm"] if args.mode == "both" else [args.mode]

    auto_tmp = not bool(args.out_dir)
    out_dir = args.out_dir or tempfile.mkdtemp(prefix="ecef-bench-std-")
    os.makedirs(out_dir, exist_ok=True)

    gpux = None
    env_d = os.environ.copy()
    env_d["DISPLAY"] = disp
    if subprocess.run(["xdpyinfo"], env=env_d, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode != 0:
        for _att in range(2):
            try:
                gpux = GpuX(disp, "1280x1024").start(timeout=60.0)
                break
            except RuntimeError:
                if _att == 1:
                    raise
                time.sleep(1.0)

    server = StdBenchHTTPServer(docroots)
    reparent_runs = []
    exwm_runs = []
    chrome_runs = []
    loadavg_start = _read_loadavg_1m()

    try:
        for r in range(args.runs):
            if "ecef" in browsers:
                for emode in ecef_modes:
                    label = f"ecef-{emode}"
                    print(f"[bench-std] {label} run {r + 1}/{args.runs}...", flush=True)
                    drv = EcefDriver(args.emacs, args.ecef_dir, disp, out_dir,
                                    r, mode=emode, exwm_dir=args.exwm_dir)
                    res = run_browser_suites(label, drv, server, suites, args)
                    if emode == "exwm":
                        exwm_runs.append(res)
                    else:
                        reparent_runs.append(res)

            if "chrome" in browsers:
                if not shutil.which(args.chrome):
                    print(f"[bench-std] skipping chrome: {args.chrome} not found", file=sys.stderr)
                    continue
                print(f"[bench-std] chrome run {r + 1}/{args.runs}...", flush=True)
                drv = ChromeDriver(args.chrome, disp, out_dir, r)
                res = run_browser_suites("chrome", drv, server, suites, args)
                chrome_runs.append(res)
    finally:
        server.shutdown()
        server.server_close()
        if gpux is not None:
            gpux.stop()
        if auto_tmp:
            shutil.rmtree(out_dir, ignore_errors=True)

    meta = {
        "date": time.strftime("%Y-%m-%d %H:%M %Z"),
        "timestamp": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "runs": args.runs,
        "suites": suites,
        "profile": args.profile,
        "mode": args.mode,
        "display": disp,
        "loadavg_1m": loadavg_start,
        "cpu": get_cpu_model(),
        "nproc": os.cpu_count() or 1,
        "kernel": platform.release(),
        "emacs_version": get_cmd_version([args.emacs, "--version"]),
        "chrome_version": get_cmd_version([args.chrome, "--version"]),
        "qt_version": get_qt_version(args.ecef_dir),
        "cache_dir": args.cache_dir,
        "suite_revs": suite_revs,
        "suite_params": {
            "speedometer_iterations": args.speedometer_iterations or None,
            "speedometer_suites": args.speedometer_suites or None,
            "motionmark_interval": args.motionmark_interval or None,
            "motionmark_tests": args.motionmark_tests or None,
            "jetstream_tests": args.jetstream_tests or None,
            "jetstream_iterations": args.jetstream_iterations or None,
        },
    }

    medians = {
        "ecef_reparent": median_scores(reparent_runs, suites) if reparent_runs else None,
        "ecef_exwm": median_scores(exwm_runs, suites) if exwm_runs else None,
        "chrome": median_scores(chrome_runs, suites) if chrome_runs else None,
    }

    record = {
        "timestamp": meta["timestamp"],
        "meta": meta,
        "medians": medians,
        "runs": {
            "ecef_reparent": reparent_runs,
            "ecef_exwm": exwm_runs,
            "chrome": chrome_runs,
        },
    }

    if args.scorecard:
        section_md = render_scorecard_section(suites, reparent_runs, exwm_runs, chrome_runs, meta)
        update_scorecard(args.scorecard, section_md)
        print(f"[bench-std] updated {args.scorecard}", flush=True)

    if args.history:
        append_history(args.history, record)
        print(f"[bench-std] appended {args.history}", flush=True)

    if args.json_out:
        os.makedirs(os.path.dirname(os.path.abspath(args.json_out)), exist_ok=True)
        with open(args.json_out, "w", encoding="utf-8") as f:
            json.dump(record, f, indent=2)
        print(f"[bench-std] wrote {args.json_out}", flush=True)

    print("[bench-std] medians:", json.dumps(medians), flush=True)


if __name__ == "__main__":
    main()
