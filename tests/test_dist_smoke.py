#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Relocated prebuilt tarball boot smoke test for ecef.

Verifies that a packaged ecef .tar.gz bundle extracted into a different path:
  1. Contains BUILD-MANIFEST and SHA256SUMS.
  2. Treats `make` as a no-op ("already built" / "nothing to do") without
     modifying `build/host/ecef-host` mtime.
  3. Passes `make check` (runtime libraries, SHA256SUMS, ecef-host --version).
  4. Launches GUI Emacs loading ONLY the extracted `lisp/` on a private GPU X
     display, serves a local HTTP page with a bright background + title + JS
     requestAnimationFrame paint marker, opens it via `ecef-open`, verifies:
       - extracted `ecef-module.so` and `ecef-host` are used
       - page title loaded and JS executed
       - first paint occurred (rAF fired + mapped X11 view + non-blank pixels)
       - clean exit of Emacs (exit 0) and zero leftover ecef-host/ecef-helper
         processes from this run.

Usage:
  tests/test_dist_smoke.py --tarball /path/to/ecef-v1.0.0.tar.gz --display :198
  tests/test_dist_smoke.py --make-dist --display :198
  tests/test_dist_smoke.py --self-test
"""

import argparse
import hashlib
import http.server
import json
import os
import shutil
import signal
import socketserver
import subprocess
import sys
import tarfile
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ECEF_ROOT = os.path.abspath(os.path.join(HERE, ".."))
DEFAULT_EMACS_CANDIDATE = os.path.abspath(
    os.path.join(ECEF_ROOT, "..", "build-notk", "src", "emacs")
)
if HERE not in sys.path:
    sys.path.insert(0, HERE)
import gpu_x  # noqa: E402
import test_isolation  # noqa: E402


def default_emacs() -> str:
    if os.path.isfile(DEFAULT_EMACS_CANDIDATE) and os.access(DEFAULT_EMACS_CANDIDATE, os.X_OK):
        return DEFAULT_EMACS_CANDIDATE
    return shutil.which("emacs") or "emacs"


def validate_display_arg(disp: str) -> str:
    """Validate display is in an allowed range and never :0, :20, or $DISPLAY."""
    return gpu_x.validate_display(disp)


def extract_tarball(tarball_path: str, dest_dir: str) -> str:
    """Extract TARBALL_PATH into DEST_DIR and return the bundle root directory."""
    os.makedirs(dest_dir, exist_ok=True)
    with tarfile.open(tarball_path, "r:*") as tf:
        try:
            tf.extractall(dest_dir, filter="data")
        except TypeError:
            # Python < 3.12 fallback
            tf.extractall(dest_dir)
    entries = [e for e in os.listdir(dest_dir) if not e.startswith(".")]
    if len(entries) == 1:
        only = os.path.join(dest_dir, entries[0])
        if os.path.isdir(only):
            return only
    return dest_dir


def verify_manifest_and_sums(bundle_dir: str) -> None:
    for req in ("BUILD-MANIFEST", "SHA256SUMS", "doc/ecef.info", "doc/ecef-dev.info"):
        p = os.path.join(bundle_dir, req)
        if not os.path.isfile(p):
            raise RuntimeError(f"missing required bundle file: {p}")


def verify_noop_make(bundle_dir: str) -> str:
    """Run `make` in BUNDLE_DIR; assert exit 0, no-op message, and unchanged host mtime."""
    host_bin = os.path.join(bundle_dir, "build", "host", "ecef-host")
    if not os.path.isfile(host_bin):
        raise RuntimeError(f"missing prebuilt host binary: {host_bin}")
    mtime_before = os.stat(host_bin).st_mtime_ns
    env = os.environ.copy()
    env.pop("CEF_ROOT", None)
    # WHY: Debian /bin/sh & make fail under LD_PRELOAD=libtsan.so from ctest.
    if any(s in env.get("LD_PRELOAD", "") for s in ("libtsan", "libasan")):
        env.pop("LD_PRELOAD", None)
    r = subprocess.run(
        ["make"],
        cwd=bundle_dir,
        env=env,
        capture_output=True,
        text=True,
        timeout=60,
    )
    if r.returncode != 0:
        raise RuntimeError(
            f"`make` failed (rc={r.returncode}) in {bundle_dir}\n"
            f"STDOUT:\n{r.stdout}\nSTDERR:\n{r.stderr}"
        )
    out_lower = r.stdout.lower()
    if "already built" not in out_lower or "nothing to do" not in out_lower:
        raise RuntimeError(
            f"`make` did not report prebuilt no-op in {bundle_dir}\nSTDOUT:\n{r.stdout}"
        )
    mtime_after = os.stat(host_bin).st_mtime_ns
    if mtime_after != mtime_before:
        raise RuntimeError(
            f"`make` modified {host_bin} mtime ({mtime_before} -> {mtime_after})"
        )
    return r.stdout


def verify_make_check(bundle_dir: str) -> str:
    """Run `make check` in BUNDLE_DIR and assert exit 0."""
    env = os.environ.copy()
    env.pop("CEF_ROOT", None)
    # WHY: Debian /bin/sh & make fail under LD_PRELOAD=libtsan.so from ctest.
    if any(s in env.get("LD_PRELOAD", "") for s in ("libtsan", "libasan")):
        env.pop("LD_PRELOAD", None)
    r = subprocess.run(
        ["make", "check"],
        cwd=bundle_dir,
        env=env,
        capture_output=True,
        text=True,
        timeout=120,
    )
    if r.returncode != 0:
        raise RuntimeError(
            f"`make check` failed (rc={r.returncode}) in {bundle_dir}\n"
            f"STDOUT:\n{r.stdout}\nSTDERR:\n{r.stderr}"
        )
    return r.stdout


SMOKE_HTML = """<!doctype html>
<html>
<head>
  <meta charset="utf-8">
  <title>ECEF Dist Smoke OK</title>
  <style>
    html, body {
      margin: 0;
      padding: 0;
      width: 100%;
      height: 100%;
      background: #ff3b00;
      color: #ffffff;
      font-family: sans-serif;
    }
    #badge {
      padding: 40px;
      font-size: 36px;
      font-weight: bold;
    }
  </style>
</head>
<body>
  <div id="badge">ECEF DIST SMOKE</div>
  <script>
    window.__smokeRafCount = 0;
    window.__smokePainted = false;
    function tick() {
      window.__smokeRafCount += 1;
      if (window.__smokeRafCount >= 2) {
        window.__smokePainted = true;
      } else {
        requestAnimationFrame(tick);
      }
    }
    requestAnimationFrame(tick);
  </script>
</body>
</html>
"""


class _QuietHandler(http.server.BaseHTTPRequestHandler):
    # URL path -> local file served verbatim (e.g. a native bundle);
    # every other path gets the smoke page.
    files: dict = {}

    def do_GET(self):
        path = self.files.get(self.path)
        if path:
            self.send_response(200)
            self.send_header("Content-Type", "application/gzip")
            self.send_header("Content-Length", str(os.path.getsize(path)))
            self.end_headers()
            with open(path, "rb") as f:
                shutil.copyfileobj(f, self.wfile)
            return
        body = SMOKE_HTML.encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format, *args):
        pass


class _LocalHttpServer:
    def __init__(self, files=None):
        handler = type("_Handler", (_QuietHandler,), {"files": dict(files or {})})
        self.httpd = socketserver.ThreadingTCPServer(("127.0.0.1", 0), handler)
        self.httpd.daemon_threads = True
        self.port = self.httpd.server_address[1]
        self.base = f"http://127.0.0.1:{self.port}"
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)

    def start(self) -> str:
        self.thread.start()
        return f"{self.base}/smoke.html"

    def stop(self) -> None:
        self.httpd.shutdown()
        self.httpd.server_close()
        self.thread.join(timeout=5)


def _find_tagged_pids(tag: str, names=("ecef-host", "ecef-helper")) -> list:
    """Return [(pid, comm)] for live processes carrying ECEF_DIST_SMOKE_TAG=TAG."""
    found = []
    marker = f"ECEF_DIST_SMOKE_TAG={tag}".encode("utf-8")
    for entry in os.listdir("/proc"):
        if not entry.isdigit():
            continue
        pid = int(entry)
        if pid == os.getpid():
            continue
        try:
            with open(f"/proc/{pid}/environ", "rb") as f:
                env_bytes = f.read()
            if marker not in env_bytes.split(b"\x00"):
                continue
            with open(f"/proc/{pid}/comm", "r", encoding="utf-8", errors="replace") as f:
                comm = f.read().strip()
        except OSError:
            continue
        if not names or any(comm.startswith(n) for n in names):
            found.append((pid, comm))
    return found


def _probe_ppm_orange(shot: str) -> tuple:
    with open(shot, "rb") as f:
        header_tokens = []
        while len(header_tokens) < 4:
            line = f.readline()
            if not line:
                break
            line = line.split(b"#", 1)[0].strip()
            if line:
                header_tokens.extend(line.split())
        pixels = f.read()

    if len(header_tokens) < 4 or header_tokens[0] != b"P6":
        return 0.0, 0, 0
    w, h = int(header_tokens[1]), int(header_tokens[2])
    total = max(1, w * h)
    stride = max(1, total // 10000) * 3
    orange_hits = 0
    sampled = 0
    for i in range(0, len(pixels) - 2, stride):
        r, g, b = pixels[i], pixels[i + 1], pixels[i + 2]
        sampled += 1
        if r >= 200 and g <= 100 and b <= 60:
            orange_hits += 1
    return orange_hits / max(1, sampled), w, h


def _check_nonblank_x11_paint(disp: str, xid: int, out_dir: str) -> tuple:
    """Verify the X11 window is mapped and (if ImageMagick `import` is present) non-blank."""
    env = test_isolation.build_clean_env(
        overrides={"DISPLAY": disp},
        inherit_private_audio=False,
    )

    info = subprocess.run(
        ["xwininfo", "-id", hex(xid)],
        env=env,
        capture_output=True,
        text=True,
        timeout=10,
    )
    mapped = (info.returncode == 0 and "IsViewable" in info.stdout)
    if not mapped:
        return False, f"xwininfo not IsViewable (rc={info.returncode})"

    if not shutil.which("import"):
        return True, "mapped IsViewable (import not installed, skipped pixel probe)"

    shot = os.path.join(out_dir, "smoke-view.ppm")
    last_detail = "no capture"
    deadline = time.monotonic() + 3.0
    while time.monotonic() < deadline:
        for target, threshold in ((hex(xid), 0.15), ("root", 0.05)):
            cap = subprocess.run(
                ["import", "-depth", "8", "-window", target, shot],
                env=env,
                capture_output=True,
                timeout=15,
            )
            if cap.returncode == 0 and os.path.isfile(shot):
                ratio, w, h = _probe_ppm_orange(shot)
                last_detail = f"target={target} {ratio:.1%} #ff3b00 ({w}x{h})"
                if ratio >= threshold:
                    return True, f"mapped IsViewable + {last_detail}"
        time.sleep(0.15)
    return False, f"expected bright #ff3b00 paint, last {last_detail}"


ELISP_DRIVER = r""";;; smoke-driver.el --- Dist smoke driver -*- lexical-binding: t; -*-
(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'ecef)

(let* ((url (getenv "ECEF_SMOKE_URL"))
       (out-json (getenv "ECEF_SMOKE_RESULT_JSON"))
       (probe-done (getenv "ECEF_SMOKE_PROBE_DONE"))
       (bundle-dir (file-truename (getenv "ECEF_SMOKE_BUNDLE_DIR")))
       (done nil)
       (js-done nil)
       (deadline (+ (float-time)
                    (string-to-number (or (getenv "ECEF_SMOKE_TIMEOUT") "45")))))

  (setq confirm-kill-processes nil
        use-dialog-box nil
        inhibit-startup-screen t)
  (set-frame-size (selected-frame) 100 35)

  (defun ecef-smoke--shutdown (code)
    (dolist (buf (buffer-list))
      (when (and (buffer-live-p buf)
                 (eq (buffer-local-value 'major-mode buf) 'ecef-mode))
        (ignore-errors (kill-buffer buf))))
    (ignore-errors (ecef-stop t))
    (run-with-timer 0.1 nil (lambda () (kill-emacs code))))

  (defun ecef-smoke--write-and-exit (plist code &optional wait-probe)
    (unless done
      (setq done t)
      (with-temp-file out-json
        (insert (json-encode plist)))
      (if (and wait-probe probe-done)
          (let ((probe-deadline (+ (float-time) 5.0)))
            (cl-labels ((wait-fn ()
                          (if (or (file-exists-p probe-done)
                                  (> (float-time) probe-deadline))
                              (ecef-smoke--shutdown code)
                            (run-with-timer 0.05 nil #'wait-fn))))
              (run-with-timer 0.05 nil #'wait-fn)))
        (ecef-smoke--shutdown code))))

  (defun ecef-smoke--poll ()
    (unless done
      (condition-case err
          (cond
           ((> (float-time) deadline)
            (ecef-smoke--write-and-exit
             (list :ok :json-false :error "timeout waiting for load/paint") 1))
           (t
            (let* ((buf (seq-find (lambda (b)
                                    (and (buffer-live-p b)
                                         (eq (buffer-local-value 'major-mode b) 'ecef-mode)))
                                  (buffer-list)))
                   (vid (and buf (buffer-local-value 'ecef--id buf)))
                   (xid (and buf (buffer-local-value 'ecef--xid buf))))
              (when (and vid xid (> xid 0) (not js-done))
                (setq js-done 'pending)
                (ecef--eval-js
                 vid
                 "JSON.stringify({title: document.title, raf: window.__smokeRafCount || 0, painted: !!window.__smokePainted})"
                 (lambda (v err)
                   (if (and (not err) (stringp v) (not (string-empty-p v)))
                       (let* ((parsed (json-parse-string v :object-type 'plist))
                              (painted (eq (plist-get parsed :painted) t))
                              (raf (or (plist-get parsed :raf) 0))
                              (title (or (plist-get parsed :title) "")))
                         (if (and painted (>= raf 2) (equal title "ECEF Dist Smoke OK"))
                             (let ((mod-path (file-truename ecef-module-file))
                                   (host-path (file-truename ecef-host-program)))
                               (ecef-smoke--write-and-exit
                                (list :ok t
                                      :title title
                                      :raf raf
                                      :painted t
                                      :xid xid
                                      :module mod-path
                                      :host host-path
                                      :module_in_bundle (if (string-prefix-p bundle-dir mod-path) t :json-false)
                                      :host_in_bundle (if (string-prefix-p bundle-dir host-path) t :json-false))
                                0 t))
                           (setq js-done nil)))
                     (setq js-done nil)))
                 0))
              (unless done
                (run-with-timer 0.2 nil #'ecef-smoke--poll)))))
        (error
         (ecef-smoke--write-and-exit
          (list :ok :json-false :error (format "poll-error: %S" err)) 1)))))

  (let ((kick (lambda ()
                (condition-case err
                    (progn
                      (ecef-open url)
                      (run-with-timer 0.3 nil #'ecef-smoke--poll))
                  (error
                   (ecef-smoke--write-and-exit
                    (list :ok :json-false :error (format "%S" err)) 1))))))
    (if after-init-time
        (run-with-timer 0.2 nil kick)
      (add-hook 'emacs-startup-hook (lambda () (run-with-timer 0.2 nil kick))))))
"""


def run_emacs_boot_smoke(
    bundle_dir: str,
    display: str,
    emacs_bin: str,
    work_dir: str,
    *,
    prelude_el: str = "",
    files=None,
    extra_env=None,
    timeout: float = 60.0,
) -> dict:
    """Boot GUI Emacs on DISPLAY, open a local page, verify paint & exit.

    By default Emacs loads BUNDLE_DIR/lisp.  With PRELUDE_EL, Emacs loads
    that file first instead (e.g. to activate an installed package); it
    sees the local server's base URL in $ECEF_SMOKE_BASE, which also
    serves FILES ({url_path: local_file}).  The binaries Emacs ends up
    using must lie under BUNDLE_DIR.
    """
    srv = _LocalHttpServer(files)
    url = srv.start()
    gpux = None
    audio_rig = None
    tag = f"dist-smoke-{os.getpid()}-{int(time.time())}"
    res_json = os.path.join(work_dir, "smoke-result.json")
    probe_done = os.path.join(work_dir, "probe-done")
    driver_el = os.path.join(work_dir, "smoke-driver.el")
    stderr_log = os.path.join(work_dir, "emacs.stderr")

    with open(driver_el, "w", encoding="utf-8") as f:
        f.write(ELISP_DRIVER)

    try:
        if not gpu_x.has_dri3(display):
            gpux = gpu_x.GpuX(display, "1280x1024").start()

        audio_env: dict = {}
        try:
            audio_rig = test_isolation.PrivateAudioRig()
            audio_env = audio_rig.start(reuse_existing=True)
        except Exception:
            audio_rig = None

        overrides = {
            "DISPLAY": display,
            "HOME": os.path.join(work_dir, "home"),
            "XDG_DATA_HOME": os.path.join(work_dir, "xdg", "data"),
            "XDG_CACHE_HOME": os.path.join(work_dir, "xdg", "cache"),
            "XDG_CONFIG_HOME": os.path.join(work_dir, "xdg", "config"),
            "XDG_STATE_HOME": os.path.join(work_dir, "xdg", "state"),
            "GSETTINGS_BACKEND": "memory",
            "ECEF_SMOKE_URL": url,
            "ECEF_SMOKE_RESULT_JSON": res_json,
            "ECEF_SMOKE_PROBE_DONE": probe_done,
            "ECEF_SMOKE_BUNDLE_DIR": os.path.realpath(bundle_dir),
            "ECEF_DIST_SMOKE_TAG": tag,
            "ECEF_SMOKE_BASE": srv.base,
            "ECEF_SMOKE_TIMEOUT": str(max(10, int(timeout) - 15)),
        }
        overrides.update(audio_env)
        overrides.update(extra_env or {})
        env = test_isolation.build_clean_env(
            overrides=overrides,
            preserve_xauth=True,
            inherit_private_audio=True,
        )
        for k in ("HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME", "XDG_CONFIG_HOME", "XDG_STATE_HOME"):
            os.makedirs(env[k], exist_ok=True)

        if prelude_el:
            cmd = [emacs_bin, "-Q", "-l", prelude_el, "-l", driver_el]
        else:
            cmd = [emacs_bin, "-Q", "-L", os.path.join(bundle_dir, "lisp"), "-l", driver_el]
        with open(stderr_log, "wb") as logf:
            proc = subprocess.Popen(
                cmd,
                cwd="/tmp",
                env=env,
                stdout=logf,
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )

        # Wait until driver writes result JSON (so we can inspect X11 pixels while mapped)
        # or Emacs exits.
        paint_checked = False
        paint_ok = False
        paint_detail = "not checked"
        deadline = time.monotonic() + timeout
        while proc.poll() is None and time.monotonic() < deadline:
            if not paint_checked and os.path.isfile(res_json):
                try:
                    with open(res_json, "r", encoding="utf-8") as f:
                        partial = json.load(f)
                    xid = int(partial.get("xid") or 0)
                    if xid > 0:
                        paint_ok, paint_detail = _check_nonblank_x11_paint(display, xid, work_dir)
                        paint_checked = True
                    with open(probe_done, "w", encoding="utf-8") as pf:
                        pf.write("ok\n")
                except (OSError, ValueError):
                    pass
            time.sleep(0.05)

        if proc.poll() is None:
            try:
                os.killpg(proc.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                proc.wait(timeout=5)
            raise RuntimeError(f"Emacs timed out after {timeout:.0f}s (see {stderr_log})")

        rc = proc.returncode
        if rc != 0:
            tail = ""
            try:
                with open(stderr_log, "r", encoding="utf-8", errors="replace") as f:
                    tail = f.read()[-1200:]
            except OSError:
                pass
            raise RuntimeError(f"Emacs exited with code {rc}\nSTDERR tail:\n{tail}")

        if not os.path.isfile(res_json):
            raise RuntimeError(f"Emacs exited 0 but did not write {res_json}")

        with open(res_json, "r", encoding="utf-8") as f:
            res = json.load(f)

        if not res.get("ok"):
            raise RuntimeError(f"Smoke driver failed: {res}")
        if not res.get("module_in_bundle") or not res.get("host_in_bundle"):
            raise RuntimeError(f"Loaded binaries outside extracted bundle: {res}")

        # If Emacs exited before our 50ms poll saw res_json, rAF >= 2 + xid > 0 still
        # proves first paint occurred, and we record that transparently.
        if not paint_checked:
            paint_ok = bool(res.get("painted")) and int(res.get("xid") or 0) > 0
            paint_detail = "rAF>=2 + mapped xid (window closed before external pixel probe)"

        if not paint_ok:
            raise RuntimeError(f"First-paint X11 verification failed: {paint_detail}")

        # Verify zero leftover ecef-host / ecef-helper PIDs from this run.
        leftover_deadline = time.monotonic() + 5.0
        leftovers = _find_tagged_pids(tag)
        while leftovers and time.monotonic() < leftover_deadline:
            time.sleep(0.1)
            leftovers = _find_tagged_pids(tag)
        if leftovers:
            for pid, _ in leftovers:
                try:
                    os.kill(pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            raise RuntimeError(f"Leftover host/helper processes after clean exit: {leftovers}")

        res["paint_detail"] = paint_detail
        return res
    finally:
        srv.stop()
        if audio_rig is not None:
            audio_rig.stop()
        if gpux is not None:
            gpux.stop()


def _sha256_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def assemble_native_package(native_tarball: str, lisp_src: str, root: str) -> str:
    """Lay out a package directory: LISP_SRC's Lisp in ROOT/lisp + the native bundle.

    Unpacks NATIVE_TARBALL into ROOT exactly as `ecef-install-native' does
    (its only top-level entry is build/), checks build/SHA256SUMS and the
    manifest, and returns ROOT.
    """
    lisp_dst = os.path.join(root, "lisp")
    os.makedirs(lisp_dst)
    for name in os.listdir(lisp_src):
        if name.endswith((".el", ".js")):
            shutil.copy2(os.path.join(lisp_src, name), lisp_dst)
    tops = subprocess.run(["tar", "-tzf", native_tarball], capture_output=True,
                          text=True, check=True).stdout.split()
    if {t.split("/", 1)[0] for t in tops} != {"build"}:
        raise RuntimeError(f"native bundle has top-level entries other than build/: {tops[:5]}")
    subprocess.run(["tar", "-xzf", native_tarball, "-C", root], check=True)
    build = os.path.join(root, "build")
    with open(os.path.join(build, "BUILD-MANIFEST"), encoding="utf-8") as f:
        if f.readline().strip() != "bundle_name: ecef-native":
            raise RuntimeError("native bundle BUILD-MANIFEST lacks 'bundle_name: ecef-native'")
    r = subprocess.run(["sha256sum", "--check", "--quiet", "--strict", "SHA256SUMS"],
                       cwd=build, capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(f"native bundle SHA256SUMS check failed:\n{r.stdout}{r.stderr}")
    return root


def verify_native_matches_full(native_root: str, full_bundle_dir: str) -> int:
    """Every binary in the native bundle is byte-identical to the full tarball's."""
    n = 0
    with open(os.path.join(native_root, "build", "SHA256SUMS"), encoding="utf-8") as f:
        for line in f:
            digest, rel = line.rstrip("\n").split("  ", 1)
            if rel == "BUILD-MANIFEST":
                continue
            full = os.path.join(full_bundle_dir, "build", rel)
            if not os.path.isfile(full) or _sha256_file(full) != digest:
                raise RuntimeError(f"build/{rel} differs between the native bundle and the full tarball")
            n += 1
    full_files = sum(len(fs) for _, _, fs in os.walk(os.path.join(full_bundle_dir, "build")))
    if full_files != n:
        raise RuntimeError(f"file count differs: full build/ has {full_files}, native bundle {n}")
    return n


def build_dist_tarball(work_dir: str) -> str:
    """Build a fresh dist tarball via `make dist DIST_OUT=...` into WORK_DIR."""
    dist_out = os.path.join(work_dir, "dist-out", "ecef-smoke")
    os.makedirs(os.path.dirname(dist_out), exist_ok=True)
    r = subprocess.run(
        ["make", "dist", f"DIST_OUT={dist_out}"],
        cwd=ECEF_ROOT,
        capture_output=True,
        text=True,
        timeout=600,
    )
    if r.returncode != 0:
        raise RuntimeError(
            f"`make dist` failed (rc={r.returncode})\nSTDOUT:\n{r.stdout}\nSTDERR:\n{r.stderr}"
        )
    tarball = f"{dist_out}.tar.gz"
    if not os.path.isfile(tarball):
        raise RuntimeError(f"`make dist` did not produce {tarball}")
    return tarball


def build_arg_parser() -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(description="Relocated ecef tarball boot smoke test")
    src = ap.add_mutually_exclusive_group()
    src.add_argument("--tarball", default="", help="Path to ecef-*.tar.gz tarball")
    ap.add_argument(
        "--native-tarball",
        default="",
        help="Path to ecef-native-*.tar.gz: unpack it into a relocated package "
        "directory (Lisp from --tarball, else from this tree) and boot-smoke that",
    )
    src.add_argument(
        "--make-dist",
        action="store_true",
        help="Build a fresh tarball via `make dist DIST_OUT=...` in a temp dir",
    )
    ap.add_argument(
        "--display",
        default=":198",
        help="Private GPU X display (default :198; never :0, :20, or $DISPLAY)",
    )
    ap.add_argument("--emacs", default="", help="Path to Emacs binary")
    ap.add_argument("--keep", action="store_true", help="Keep temp extraction directory")
    ap.add_argument(
        "--self-test",
        action="store_true",
        help="Run fast hermetic self-test (no GPU, <2s)",
    )
    return ap


def run_self_test() -> int:
    t0 = time.monotonic()
    ap = build_arg_parser()

    # 1. CLI argument parsing checks
    a1 = ap.parse_args(["--tarball", "/tmp/foo.tar.gz", "--display", ":198", "--keep"])
    assert a1.tarball == "/tmp/foo.tar.gz" and a1.display == ":198" and a1.keep
    a2 = ap.parse_args(["--make-dist", "--display", ":199"])
    assert a2.make_dist and not a2.tarball and a2.display == ":199"
    a3 = ap.parse_args(["--tarball", "/tmp/a.tar.gz", "--native-tarball", "/tmp/n.tar.gz"])
    assert a3.native_tarball == "/tmp/n.tar.gz" and a3.tarball == "/tmp/a.tar.gz"

    # 2. Protected display rejection (:0, :20, $DISPLAY, out-of-range)
    for bad in (":0", ":20", ":0.0", ":20.0", ":1", ":99", "notadisp"):
        try:
            validate_display_arg(bad)
        except ValueError:
            pass
        else:
            raise AssertionError(f"validate_display_arg failed to reject {bad!r}")

    old_disp = os.environ.get("DISPLAY")
    try:
        os.environ["DISPLAY"] = ":198"
        try:
            validate_display_arg(":198")
        except ValueError:
            pass
        else:
            raise AssertionError("validate_display_arg failed to reject $DISPLAY")
    finally:
        if old_disp is None:
            os.environ.pop("DISPLAY", None)
        else:
            os.environ["DISPLAY"] = old_disp

    assert validate_display_arg(":198") == ":198"
    assert validate_display_arg(":199") == ":199"
    print("[PASS] CLI args + protected display validation")

    # 3. Mock tarball extraction + manifest/sums + no-op `make` mtime check
    with tempfile.TemporaryDirectory(prefix="ecef-dist-selftest-") as tmp:
        mock_src = os.path.join(tmp, "src", "ecef-mock")
        os.makedirs(os.path.join(mock_src, "build", "host"), exist_ok=True)
        os.makedirs(os.path.join(mock_src, "doc"), exist_ok=True)
        with open(os.path.join(mock_src, "BUILD-MANIFEST"), "w", encoding="utf-8") as f:
            f.write("bundle_name: ecef\n")
        with open(os.path.join(mock_src, "SHA256SUMS"), "w", encoding="utf-8") as f:
            f.write("")
        for info_name in ("ecef.info", "ecef-dev.info"):
            with open(os.path.join(mock_src, "doc", info_name), "w", encoding="utf-8") as f:
                f.write("mock info\n")
        host_src = os.path.join(mock_src, "build", "host", "ecef-host")
        with open(host_src, "w", encoding="utf-8") as f:
            f.write("#!/bin/sh\necho ecef-host mock\n")
        os.chmod(host_src, 0o755)
        with open(os.path.join(mock_src, "Makefile"), "w", encoding="utf-8") as f:
            f.write(
                ".PHONY: all check\n"
                "all:\n"
                "\t@echo 'ecef is already built (prebuilt matches tree pin), nothing to do.'\n"
                "check:\n"
                "\t@echo 'check OK'\n"
            )

        tar_path = os.path.join(tmp, "ecef-mock.tar.gz")
        with tarfile.open(tar_path, "w:gz") as tf:
            tf.add(mock_src, arcname="ecef-mock")

        reloc_dir = os.path.join(tmp, "reloc", "sub")
        bundle_dir = extract_tarball(tar_path, reloc_dir)
        assert os.path.isdir(bundle_dir) and bundle_dir.endswith("ecef-mock")
        verify_manifest_and_sums(bundle_dir)
        verify_noop_make(bundle_dir)
        verify_make_check(bundle_dir)

        # Negative check: `make` that mutates ecef-host mtime must fail!
        with open(os.path.join(bundle_dir, "Makefile"), "w", encoding="utf-8") as f:
            f.write(
                ".PHONY: all\n"
                "all:\n"
                "\t@sleep 0.02; touch build/host/ecef-host\n"
                "\t@echo 'ecef is already built, nothing to do.'\n"
            )
        try:
            verify_noop_make(bundle_dir)
        except RuntimeError as exc:
            assert "mtime" in str(exc), f"unexpected error: {exc}"
        else:
            raise AssertionError("verify_noop_make failed to detect mtime mutation")

    dt = time.monotonic() - t0
    print(f"[PASS] mock tarball extraction + manifest + no-op make + mtime guard ({dt:.2f}s)")
    print("=== DIST SMOKE SELF-TEST PASSED ===")
    return 0


def run_native_smoke(native_tarball: str, full_bundle_dir: str, disp: str,
                     emacs_bin: str, work_dir: str) -> None:
    """Relocated package layout from the native bundle: checks + boot smoke."""
    native_tarball = os.path.abspath(native_tarball)
    if not os.path.isfile(native_tarball):
        raise RuntimeError(f"native tarball not found: {native_tarball}")
    lisp_src = os.path.join(full_bundle_dir or ECEF_ROOT, "lisp")
    root = os.path.join(work_dir, "native-reloc", "sub", "ecef")
    print(f">> [dist-smoke] unpacking {native_tarball} -> {root}/build")
    assemble_native_package(native_tarball, lisp_src, root)
    print("[PASS] native bundle: only build/, ecef-native manifest, SHA256SUMS OK")
    if full_bundle_dir:
        n = verify_native_matches_full(root, full_bundle_dir)
        print(f"[PASS] native bundle: {n} files byte-identical to the full tarball's build/")
    smoke_dir = os.path.join(work_dir, "native-smoke")
    os.makedirs(smoke_dir)
    res = run_emacs_boot_smoke(root, disp, emacs_bin, smoke_dir)
    print(
        f"[PASS] native bundle boot smoke on {disp}: title={res.get('title')!r} "
        f"raf={res.get('raf')} {res.get('paint_detail')}"
    )


def main(argv=None) -> int:
    ap = build_arg_parser()
    args = ap.parse_args(argv)

    if args.self_test:
        return run_self_test()

    if not args.tarball and not args.make_dist and not args.native_tarball:
        ap.error("must specify --tarball PATH, --native-tarball PATH or --make-dist (or --self-test)")

    disp = validate_display_arg(args.display)
    emacs_bin = args.emacs or default_emacs()
    if not shutil.which(emacs_bin) and not (os.path.isfile(emacs_bin) and os.access(emacs_bin, os.X_OK)):
        print(f"error: emacs not found: {emacs_bin}", file=sys.stderr)
        return 2

    work_dir = tempfile.mkdtemp(prefix=f"ecef-dist-smoke-{os.getpid()}-")
    t0 = time.monotonic()
    try:
        if args.make_dist:
            tarball = build_dist_tarball(work_dir)
        elif args.tarball:
            tarball = os.path.abspath(args.tarball)
        else:
            tarball = ""
        if tarball and not os.path.isfile(tarball):
            raise RuntimeError(f"tarball not found: {tarball}")
        if not tarball:
            run_native_smoke(args.native_tarball, "", disp, emacs_bin, work_dir)
            print(f"=== DIST SMOKE PASSED ({time.monotonic() - t0:.1f}s) ===")
            return 0

        reloc_dir = os.path.join(work_dir, "reloc", "sub")
        print(f">> [dist-smoke] extracting {tarball} -> {reloc_dir}")
        bundle_dir = extract_tarball(tarball, reloc_dir)

        verify_manifest_and_sums(bundle_dir)
        print("[PASS] BUILD-MANIFEST and SHA256SUMS present")

        verify_noop_make(bundle_dir)
        print("[PASS] `make` was a no-op and build/host/ecef-host mtime unchanged")

        verify_make_check(bundle_dir)
        print("[PASS] `make check` exited 0")

        res = run_emacs_boot_smoke(bundle_dir, disp, emacs_bin, work_dir)
        print(
            f"[PASS] Emacs boot smoke on {disp}: title={res.get('title')!r} "
            f"raf={res.get('raf')} {res.get('paint_detail')}, "
            f"clean exit, 0 leftover host/helper PIDs"
        )
        if args.native_tarball:
            run_native_smoke(args.native_tarball, bundle_dir, disp, emacs_bin, work_dir)
        print(f"=== DIST SMOKE PASSED ({time.monotonic() - t0:.1f}s) ===")
        return 0
    finally:
        if args.keep:
            print(f">> [dist-smoke] kept temp dir: {work_dir}")
        else:
            shutil.rmtree(work_dir, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
