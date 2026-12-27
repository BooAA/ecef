#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Black-box CUJ runner for ecef.

Drives ONLY through user-visible means:
  - real X11 input via xdotool (mouse clicks, drag-select, wheel, keyboard)
  - Emacs user key sequences / commands (and ewm-headless-key in EWM mode)
Observes ONLY user-visible outcomes:
  - real X11 window pixels (XGetImage on root window / PPM screenshots in EWM)
  - Emacs buffer names, titles, mode-line, kill-ring, downloaded files
  - PipeWire/PulseAudio monitor audio recording (FFT + RMS on 440Hz tone)
  - page DOM state ONLY as a secondary read-only oracle

Usage:
  tests/cuj/runner.py --engine ecef --wm xfwm4 --display :135
  tests/cuj/runner.py --engine ecef --wm exwm --display :135
  tests/cuj/runner.py --engine ecef --wm ewm
  tests/cuj/runner.py --engine ecef --wm xfwm4 --hidpi 2 --display :135
  tests/cuj/runner.py --engine ecef --wm xfwm4 --slos --display :135
"""

from __future__ import annotations

import argparse
import ctypes
import json
import math
import os
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from PIL import Image

HERE = Path(__file__).resolve().parent
ECEF_ROOT = HERE.parent.parent
ROOT_DIR = ECEF_ROOT.parent
_CAND_EMACS = ROOT_DIR / "build-notk" / "src" / "emacs"
DEFAULT_EMACS = _CAND_EMACS if _CAND_EMACS.is_file() else Path(shutil.which("emacs") or str(_CAND_EMACS))
def _find_cached_emacs(variant: str) -> Path:
    base = Path(os.environ.get("ECEF_EWM_EMACS_DIR") or (Path.home() / ".cache" / "ecef-test-emacs"))
    return base / variant / "bin" / "emacs"


DEFAULT_PGTK_EMACS = _find_cached_emacs("pgtk")
DEFAULT_PWAYL_EMACS = _find_cached_emacs("pwayl")
DEFAULT_EWM_SRC = Path(os.environ.get("ECEF_EWM_CACHE") or (Path.home() / ".cache" / "ecef-test-elpa" / "ewm")) / "src"

sys.path.insert(0, str(ECEF_ROOT / "tests"))
from gpu_x import GpuX, validate_display  # noqa: E402
import test_isolation  # noqa: E402
import video_pixels  # noqa: E402

sys.path.insert(0, str(ECEF_ROOT / "tests" / "vaapi"))
import stripe_detector  # noqa: E402

sys.path.insert(0, str(HERE))
from fixtures import FixtureServer, write_fixtures  # noqa: E402
import slos  # noqa: E402
import ewm_cuj  # noqa: E402


# ---------------------------------------------------------------------------
# X11 pixel sampling, screenshots, audio monitor FFT, and /dev/video10 guard
# ---------------------------------------------------------------------------

def _x11_lib():
    lib = ctypes.CDLL("libX11.so.6")
    lib.XOpenDisplay.restype = ctypes.c_void_p
    lib.XOpenDisplay.argtypes = [ctypes.c_char_p]
    lib.XDefaultScreen.argtypes = [ctypes.c_void_p]
    lib.XRootWindow.restype = ctypes.c_ulong
    lib.XRootWindow.argtypes = [ctypes.c_void_p, ctypes.c_int]
    lib.XDisplayWidth.argtypes = [ctypes.c_void_p, ctypes.c_int]
    lib.XDisplayHeight.argtypes = [ctypes.c_void_p, ctypes.c_int]
    lib.XGetImage.restype = ctypes.c_void_p
    lib.XGetImage.argtypes = [
        ctypes.c_void_p, ctypes.c_ulong, ctypes.c_int, ctypes.c_int,
        ctypes.c_uint, ctypes.c_uint, ctypes.c_ulong, ctypes.c_int,
    ]
    lib.XGetPixel.restype = ctypes.c_ulong
    lib.XGetPixel.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_int]
    lib.XDestroyImage.argtypes = [ctypes.c_void_p]
    lib.XCloseDisplay.argtypes = [ctypes.c_void_p]
    return lib


def sample_rgb(disp: str, x: int, y: int) -> tuple[int, int, int]:
    lib = _x11_lib()
    dpy = lib.XOpenDisplay(disp.encode())
    if not dpy:
        return (0, 0, 0)
    try:
        root = lib.XRootWindow(dpy, lib.XDefaultScreen(dpy))
        img = lib.XGetImage(dpy, root, int(x), int(y), 1, 1, 0xFFFFFFFF, 2)
        if not img:
            return (0, 0, 0)
        px = lib.XGetPixel(img, 0, 0)
        lib.XDestroyImage(img)
        return ((px >> 16) & 0xFF, (px >> 8) & 0xFF, px & 0xFF)
    finally:
        lib.XCloseDisplay(dpy)


def capture_region_png(disp: str, out_png: Path, rect: tuple[int, int, int, int]) -> bool:
    """Capture a root-window rectangle via XGetImage/import and save PNG."""
    rx, ry, rw, rh = [int(v) for v in rect]
    if rw <= 0 or rh <= 0:
        return False
    if shutil.which("import"):
        r = subprocess.run(
            ["import", "-window", "root", "-crop", f"{rw}x{rh}+{rx}+{ry}", "+repage", str(out_png)],
            env={**os.environ, "DISPLAY": disp},
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10,
        )
        if r.returncode == 0 and out_png.exists():
            return True
    lib = _x11_lib()
    dpy = lib.XOpenDisplay(disp.encode())
    if not dpy:
        return False
    try:
        root = lib.XRootWindow(dpy, lib.XDefaultScreen(dpy))
        ximg = lib.XGetImage(dpy, root, rx, ry, rw, rh, 0xFFFFFFFF, 2)
        if not ximg:
            return False
        im = Image.new("RGB", (rw, rh))
        pix = im.load()
        for py in range(rh):
            for px in range(rw):
                v = lib.XGetPixel(ximg, px, py)
                pix[px, py] = ((v >> 16) & 0xFF, (v >> 8) & 0xFF, v & 0xFF)
        lib.XDestroyImage(ximg)
        im.save(out_png)
        return True
    finally:
        lib.XCloseDisplay(dpy)


def record_audio_rms_and_440(monitor_src: str, secs: float = 0.8,
                             audio_env: dict[str, str] | None = None) -> tuple[float, float]:
    """Record specified PipeWire/Pulse monitor source via parec and return (rms, mag_440hz)."""
    if not shutil.which("parec"):
        return (0.0, 0.0)
    rate = 16000
    n_bytes = int(rate * 2 * secs)
    rec_env = test_isolation.build_clean_env(
        overrides=audio_env,
        inherit_private_audio=audio_env is None,
    )
    p = subprocess.Popen(
        ["parec", "-d", monitor_src, "--format=s16le", f"--rate={rate}", "--channels=1"],
        env=rec_env, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
    )
    buf = bytearray()
    deadline = time.monotonic() + secs + 1.5
    try:
        while len(buf) < n_bytes and time.monotonic() < deadline:
            chunk = p.stdout.read(min(4096, n_bytes - len(buf)))
            if not chunk:
                break
            buf.extend(chunk)
    finally:
        p.terminate()
        try:
            p.wait(timeout=2)
        except Exception:
            p.kill()
    n = len(buf) // 2
    if n < 100:
        return (0.0, 0.0)
    samples = struct.unpack(f"<{n}h", buf[: n * 2])
    rms = math.sqrt(sum(s * s for s in samples) / n) / 32768.0
    omega = 2.0 * math.pi * 440.0 / rate
    coeff = 2.0 * math.cos(omega)
    q1 = q2 = 0.0
    for s in samples:
        q0 = coeff * q1 - q2 + (s / 32768.0)
        q2, q1 = q1, q0
    mag440 = math.sqrt(max(0.0, q1 * q1 + q2 * q2 - q1 * q2 * coeff)) / (n / 2.0)
    return (round(rms, 4), round(mag440, 4))


def video10_busy() -> str:
    """Return non-empty owner PIDs string if /dev/video10 is currently held open (fuser)."""
    if not os.path.exists("/dev/video10"):
        return "missing"
    for _ in range(15):
        r = subprocess.run(["fuser", "/dev/video10"], capture_output=True, text=True)
        pids = r.stdout.strip()
        if r.returncode != 0 or not pids:
            return ""
        time.sleep(0.2)
    r = subprocess.run(["fuser", "/dev/video10"], capture_output=True, text=True)
    return r.stdout.strip()


# ---------------------------------------------------------------------------
# Per-run PipeWire/Pulse isolation (output null-sink + virtual mic sink/source)
# ---------------------------------------------------------------------------

class IsolatedAudio:
    """Per-run private PipeWire + WirePlumber + pipewire-pulse rig for CUJs.

    Uses test_isolation.PrivateAudioRig so audio playback/capture never touches
    the user's real desktop PipeWire/PulseAudio stack.
    """

    def __init__(self):
        self.uid = f"{os.getpid()}_{int(time.time() * 1000) % 100000}"
        self.out_sink = f"cuj_out_{self.uid}"
        self.mic_sink = f"cuj_mic_{self.uid}"
        self.mic_src = f"cuj_micsrc_{self.uid}"
        self.modules: list[str] = []
        self.env: dict[str, str] = {}
        self.rig: test_isolation.PrivateAudioRig | None = None
        self.tone_proc: subprocess.Popen | None = None

    def start(self) -> dict[str, str]:
        if not shutil.which("pactl"):
            return {}
        try:
            self.rig = test_isolation.PrivateAudioRig(
                null_sink=self.out_sink,
                mic_sink=self.mic_sink,
                null_source=self.mic_src,
            )
            self.env = self.rig.start(reuse_existing=False)
            self.modules = ["private-rig"]
            return dict(self.env)
        except Exception:
            self.stop()
            return {}

    def start_mic_tone(self) -> None:
        if self.tone_proc and self.tone_proc.poll() is None:
            return
        overrides = dict(self.env)
        overrides["PULSE_SINK"] = self.mic_sink
        env = test_isolation.build_clean_env(overrides=overrides, inherit_private_audio=False)
        self.tone_proc = subprocess.Popen(
            ["ffmpeg", "-nostdin", "-loglevel", "error", "-re",
             "-f", "lavfi", "-i", "sine=f=440:r=48000",
             "-f", "pulse", self.mic_sink],
            env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
        time.sleep(0.3)

    def stop_mic_tone(self) -> None:
        if self.tone_proc and self.tone_proc.poll() is None:
            self.tone_proc.terminate()
            try:
                self.tone_proc.wait(timeout=2)
            except Exception:
                self.tone_proc.kill()
        self.tone_proc = None

    def stop(self) -> None:
        self.stop_mic_tone()
        if self.rig is not None:
            self.rig.stop()
            self.rig = None
        self.modules.clear()
        self.env.clear()


# ---------------------------------------------------------------------------
# Engine-agnostic Emacs + X11 WM session
# ---------------------------------------------------------------------------

def _find_elpa_dir(cache_base: Path | None) -> str:
    """Return the first ELPA cache directory containing EXWM, or empty string."""
    if not cache_base:
        return ""
    for name in ("ecef-test-elpa",):
        cand = cache_base / name
        if cand.is_dir() and any(cand.glob("exwm-*")):
            return str(cand)
    return ""


def _isolate_home_and_xdg(env: dict[str, str], base_dir: Path, preserve_xauth: bool = False) -> None:
    """Isolate HOME and XDG paths so tests never touch ~/.pki/nssdb or user state."""
    orig_home = env.get("HOME", "")
    orig_cache = env.get("XDG_CACHE_HOME", "")
    if preserve_xauth and not env.get("XAUTHORITY") and orig_home:
        xauth = Path(orig_home) / ".Xauthority"
        if xauth.is_file():
            env["XAUTHORITY"] = str(xauth)
    if not env.get("ECEF_TEST_ELPA"):
        cache_base = Path(orig_cache) if orig_cache else (Path(orig_home) / ".cache" if orig_home else None)
        found = _find_elpa_dir(cache_base)
        if found:
            env["ECEF_TEST_ELPA"] = found
    home_dir = base_dir / "home"
    home_dir.mkdir(parents=True, exist_ok=True)
    env["HOME"] = str(home_dir)
    xdg = base_dir / "xdg"
    for sub in ("data", "cache", "config", "state"):
        (xdg / sub).mkdir(parents=True, exist_ok=True)
    env["XDG_DATA_HOME"] = str(xdg / "data")
    env["XDG_CACHE_HOME"] = str(xdg / "cache")
    env["XDG_CONFIG_HOME"] = str(xdg / "config")
    env["XDG_STATE_HOME"] = str(xdg / "state")


class CujSession:
    def __init__(self, engine: str, disp: str, wm: str, hidpi: int, emacs_bin: Path,
                 work_dir: Path, extra_env: dict | None = None):
        self.engine = engine
        self.disp = disp
        self.wm = wm
        self.hidpi = hidpi
        self.emacs_bin = emacs_bin
        self.work_dir = work_dir
        self.work_dir.mkdir(parents=True, exist_ok=True)
        self.extra_env = extra_env or {}
        self.cmd_file = work_dir / "cmd.el"
        self.ack_file = work_dir / "ack.txt"
        self.dl_dir = work_dir / "downloads"
        self.dl_dir.mkdir(parents=True, exist_ok=True)
        self.wm_proc = None
        self.em_proc = None
        self.tag = f"cuj-{engine}-{os.getpid()}-{int(time.time())}"
        # Resolve ELPA dir before scrubbing HOME/XDG_CACHE_HOME.
        elpa_dir = os.environ.get("ECEF_TEST_ELPA", "")
        if not elpa_dir:
            orig_cache = os.environ.get("XDG_CACHE_HOME", "")
            orig_home = os.environ.get("HOME", "")
            cache_base = Path(orig_cache) if orig_cache else (Path(orig_home) / ".cache" if orig_home else None)
            elpa_dir = _find_elpa_dir(cache_base)
        overrides: dict[str, str | None] = {
            "DISPLAY": disp,
            "CUJ_TAG": self.tag,
            "CUJ_ECEF_ROOT": str(ECEF_ROOT),
            "GSETTINGS_BACKEND": "memory",
        }
        if elpa_dir:
            overrides["ECEF_TEST_ELPA"] = elpa_dir
        if os.environ.get("ECEF_TEST_KEEP_WAYLAND") and os.environ.get("WAYLAND_DISPLAY"):
            overrides["WAYLAND_DISPLAY"] = os.environ["WAYLAND_DISPLAY"]
        overrides.update(self.extra_env)
        self.env = test_isolation.build_clean_env(
            overrides=overrides,
            preserve_xauth=True,
            inherit_private_audio=True,
        )
        _isolate_home_and_xdg(self.env, work_dir, preserve_xauth=False)

    def start(self, initial_url: str, search_tmpl: str = "") -> None:
        if self.wm in ("xfwm4", "mutter-like"):
            xf = Path(self.env["XDG_CONFIG_HOME"]) / "xfce4" / "xfconf" / "xfce-perchannel-xml"
            xf.mkdir(parents=True, exist_ok=True)
            if self.wm == "mutter-like":
                (xf / "xfwm4.xml").write_text(
                    '<?xml version="1.0" encoding="UTF-8"?>\n'
                    '<channel name="xfwm4" version="1.0"><property name="general" type="empty">'
                    '<property name="click_to_focus" type="bool" value="true"/>'
                    '<property name="raise_on_click" type="bool" value="true"/>'
                    '<property name="raise_on_focus" type="bool" value="true"/>'
                    '<property name="raise_with_any_button" type="bool" value="true"/>'
                    '<property name="focus_new" type="bool" value="true"/>'
                    '<property name="activate_action" type="string" value="bring"/>'
                    '<property name="prevent_focus_stealing" type="bool" value="false"/>'
                    '<property name="use_compositing" type="bool" value="false"/>'
                    '</property></channel>\n'
                )
            else:
                (xf / "xfwm4.xml").write_text(
                    '<?xml version="1.0" encoding="UTF-8"?>\n'
                    '<channel name="xfwm4" version="1.0"><property name="general" type="empty">'
                    '<property name="click_to_focus" type="bool" value="true"/>'
                    '<property name="raise_on_click" type="bool" value="true"/>'
                    '<property name="raise_on_focus" type="bool" value="true"/>'
                    '<property name="focus_new" type="bool" value="true"/>'
                    '<property name="use_compositing" type="bool" value="false"/>'
                    '</property></channel>\n'
                )
            self.wm_proc = subprocess.Popen(
                ["xfwm4", "--compositor=off", "--replace", "--sm-client-disable"],
                env=self.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
            for _ in range(50):
                r = subprocess.run(["xprop", "-root", "_NET_SUPPORTING_WM_CHECK"],
                                   env=self.env, capture_output=True, text=True)
                if "window id #" in r.stdout:
                    break
                time.sleep(0.1)
        if self.hidpi == 2:
            subprocess.run(["xrdb", "-merge"], input=b"Xft.dpi: 192\n", env=self.env, check=True)
            time.sleep(0.15)

        adapter = HERE / "adapters" / f"{self.engine}_adapter.el"
        exwm_init = ""
        if self.wm == "exwm":
            exwm_init = """
(dolist (elpa (delq nil (list (getenv "ECEF_TEST_ELPA")
                              (expand-file-name "~/.cache/ecef-test-elpa"))))
  (when (file-directory-p elpa)
    (dolist (d (directory-files elpa t "\\\\`\\\\(xelb\\\\|exwm\\\\)-"))
      (when (file-directory-p d) (add-to-list 'load-path d)))))
(when (require 'exwm nil t)
  (when (fboundp 'exwm-wm-mode) (exwm-wm-mode 1)))
"""
        frame_w, frame_h = (1920, 1200) if self.hidpi == 2 else (960, 720)
        toplevel_cfg = "(setq ecef-embed-mode 'toplevel)" if (self.wm == "exwm" and self.engine == "ecef") else ""
        scale_cfg = f"(cuj-adapter-set-scale {float(self.hidpi)})" if self.hidpi == 2 else ""
        search_cfg = f"(cuj-adapter-set-search-url {json.dumps(search_tmpl)})" if search_tmpl else ""
        init_el = self.work_dir / "init.el"
        init_el.write_text(
            f"""(setq user-emacs-directory {json.dumps(str(self.work_dir / 'emacs.d') + '/')}
      inhibit-startup-screen t use-dialog-box nil confirm-kill-processes nil
      make-backup-files nil auto-save-list-file-prefix nil)
(make-directory user-emacs-directory t)
{exwm_init}
(load {json.dumps(str(adapter))} nil t)
{toplevel_cfg}
{scale_cfg}
(cuj-adapter-set-download-dir {json.dumps(str(self.dl_dir))})
{search_cfg}
(unless (equal {json.dumps(self.wm)} "exwm")
  (set-frame-position (selected-frame) 20 40)
  (set-frame-size (selected-frame) {frame_w} {frame_h} t))
(cuj-adapter-open {json.dumps(initial_url)} t)
(defvar cuj--cmd-file {json.dumps(str(self.cmd_file))})
(defvar cuj--ack-file {json.dumps(str(self.ack_file))})
(defun cuj--poll-cmd ()
  (when (file-exists-p cuj--cmd-file)
    (let* ((txt (with-temp-buffer (insert-file-contents cuj--cmd-file) (buffer-string)))
           (_ (ignore-errors (delete-file cuj--cmd-file)))
           (res (condition-case err (format "%s" (eval (read txt))) (error (format "ERR:%S" err)))))
      ;; Write-then-rename: the runner polls for this file every 15 ms and
      ;; must never read it half-written (an empty read made `state' return an
      ;; empty dict and clicks fall back to a default view rectangle).
      (let ((tmp (concat cuj--ack-file ".tmp")))
        (write-region res nil tmp nil 'silent)
        (rename-file tmp cuj--ack-file t)))))
(defvar cuj--cmd-timer (run-with-timer 0.02 0.02 #'cuj--poll-cmd))
"""
        )
        logf = open(self.work_dir / f"{self.engine}.stderr", "wb")
        self.em_proc = subprocess.Popen(
            [str(self.emacs_bin), "-Q", "-l", str(init_el)],
            env=self.env, stdout=logf, stderr=subprocess.STDOUT, start_new_session=True,
        )
        deadline = time.monotonic() + 25.0
        while time.monotonic() < deadline:
            if self.em_proc.poll() is not None:
                err_tail = (self.work_dir / f"{self.engine}.stderr").read_text(errors="replace")[-400:]
                raise RuntimeError(f"emacs exited rc={self.em_proc.returncode}: {err_tail.strip()}")
            st = self.state()
            if st and st.get("buf_count", 0) >= 1 and st.get("view_rect", [0, 0, 0, 0])[2] > 100:
                break
            time.sleep(0.15)
        time.sleep(0.6)

    def eval_el(self, expr: str, timeout: float = 10.0) -> str:
        if self.ack_file.exists():
            self.ack_file.unlink()
        tmp = self.work_dir / "cmd.tmp"
        tmp.write_text(expr)
        tmp.rename(self.cmd_file)
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if self.ack_file.exists():
                txt = self.ack_file.read_text()
                self.ack_file.unlink()
                return txt
            time.sleep(0.015)
        return ""

    def state(self) -> dict:
        raw = self.eval_el("(cuj-adapter-state)", timeout=5.0)
        try:
            return json.loads(raw)
        except Exception:
            return {}

    def js(self, code: str, world: int = 0, timeout: float = 8.0, title_substr: str = ""):
        """Secondary DOM oracle (read-only assertions only)."""
        wrapped = f"JSON.stringify((function(){{ var __r = ({code}); return __r === undefined ? null : __r; }})())"
        self.eval_el(
            f"(cuj-adapter-eval-js-start {json.dumps(wrapped)} {world} {json.dumps(title_substr)})",
            timeout=5.0,
        )
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            raw = self.eval_el("(cuj-adapter-eval-js-poll)", timeout=4.0)
            try:
                obj = json.loads(raw)
                if obj.get("done"):
                    res = obj.get("res")
                    if isinstance(res, str):
                        try:
                            val = json.loads(res)
                            if isinstance(val, str) and (
                                (val.startswith('"') and val.endswith('"'))
                                or val.startswith("[")
                                or val.startswith("{")
                                or val in ("true", "false", "null")
                                or val.replace(".", "", 1).lstrip("-").isdigit()
                            ):
                                try:
                                    return json.loads(val)
                                except Exception:
                                    return val
                            return val
                        except Exception:
                            return res
                    return res
            except Exception:
                pass
            time.sleep(0.04)
        return None

    def xdo(self, *args: str) -> None:
        subprocess.run(["xdotool", *args], env=self.env, check=False, timeout=15)

    def move_to(self, x: int, y: int) -> None:
        """Move pointer without triggering xdotool --sync hang when already at (x, y)."""
        self.xdo("mousemove", str(max(0, x - 3)), str(max(0, y - 3)))
        self.xdo("mousemove", "--sync", str(x), str(y))
        time.sleep(0.02)

    def view_rect(self) -> tuple[int, int, int, int]:
        st = self.state()
        r = st.get("view_rect", [20, 40, 900, 650])
        return (int(r[0]), int(r[1]), int(r[2]), int(r[3]))

    def click_rel(self, rx: int, ry: int, rect: tuple[int, int, int, int] | None = None) -> None:
        vx, vy, _, _ = rect or self.view_rect()
        self.move_to(vx + rx, vy + ry)
        time.sleep(0.05)
        self.xdo("click", "1")

    def click_elem(self, selector: str, title_substr: str = "", rect_override: tuple[int, int, int, int] | None = None) -> bool:
        """Read-only bounding box query, then REAL xdotool mouse click!"""
        rect = self.js(
            f"(function(){{ var e = document.querySelector({json.dumps(selector)}); "
            f"if (!e) return null; var r = e.getBoundingClientRect(); "
            f"return [Math.round(r.left + r.width/2), Math.round(r.top + r.height/2), Math.round(r.width), Math.round(r.height)]; }})()",
            title_substr=title_substr,
        )
        if not rect or rect[2] <= 0 or rect[3] <= 0:
            return False
        dpr = self.js("window.devicePixelRatio", title_substr=title_substr) or 1.0
        self.click_rel(int(rect[0] * dpr), int(rect[1] * dpr), rect=rect_override)
        return True

    def open_url(self, url: str, wait_title: str = "", new_buf: bool = False, timeout: float = 20.0) -> bool:
        st0 = self.state()
        old_title = st0.get("title", "")
        if not new_buf and st0.get("buf_count", 0) >= 1:
            self.js("(window.__cujOld = 1)", timeout=2.0)
        self.eval_el(f"(cuj-adapter-open {json.dumps(url)} {'t' if new_buf else 'nil'})")
        is_local = url.startswith("http://127.0.0.1")
        commit_js = (
            f"!window.__cujOld && ({'location.href.includes(' + json.dumps(url) + ')' if is_local else 'true'}) "
            "&& document.readyState === 'complete'"
        )
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            st = self.state()
            cur_title = st.get("title", "")
            matched = False
            if wait_title:
                matched = (wait_title in cur_title or wait_title in st.get("buf_name", "")) and (
                    url.startswith("about:") or url in st.get("url", "")
                )
            else:
                matched = bool(
                    st.get("url", "")
                    and (url.split("?")[0] in st.get("url", ""))
                    and cur_title
                    and cur_title != "about:blank"
                    and (cur_title != old_title or time.monotonic() > deadline - timeout + 2.0)
                )
            if matched and self.js(commit_js, timeout=2.0) is True:
                return True
            time.sleep(0.12)
        return False

    def ensure_emacs_focus(self) -> None:
        """If exit_insert didn't leave X focus on Emacs (e.g. EXWM line-mode), focus frame outer XID."""
        self.exit_insert()
        st = self.state()
        xo = st.get("x_outer", 0)
        if xo and self.wm != "exwm":
            try:
                cur = int(subprocess.check_output(["xdotool", "getwindowfocus"], env=self.env, text=True).strip())
                if cur != xo:
                    self.xdo("windowfocus", "--sync", str(xo))
                    time.sleep(0.05)
            except Exception:
                pass

    def exit_insert(self) -> None:
        if self.state().get("insert"):
            self.xdo("key", "ctrl+g")
            time.sleep(0.2)

    def stop(self) -> None:
        if self.hidpi == 2:
            subprocess.run(["xrdb", "-remove"], env=self.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        pids = set()
        needle = f"CUJ_TAG={self.tag}".encode()
        for name in os.listdir("/proc"):
            if not name.isdigit():
                continue
            p = int(name)
            if p == os.getpid():
                continue
            try:
                if needle in open(f"/proc/{p}/environ", "rb").read().split(b"\0"):
                    pids.add(p)
            except OSError:
                pass
        for proc in (self.em_proc, self.wm_proc):
            if proc and proc.poll() is None:
                pids.add(proc.pid)
        for sig in (signal.SIGTERM, signal.SIGKILL):
            alive = []
            for p in pids:
                try:
                    os.kill(p, sig)
                    alive.append(p)
                except OSError:
                    pass
            if not alive:
                break
            time.sleep(0.4 if sig == signal.SIGTERM else 0.1)
        for proc in (self.em_proc, self.wm_proc):
            if proc and proc.poll() is None:
                try:
                    proc.wait(timeout=2)
                except Exception:
                    pass


# ---------------------------------------------------------------------------
# EWM headless session (PGTK/pwayl + real headless EWM compositor)
# ---------------------------------------------------------------------------

def run_ewm_cuj(engine: str, base: str, work_dir: Path, emacs_override: str = "") -> list[dict]:
    """Run black-box CUJs inside real headless EWM using ewm-headless-key & ewm-headless-screenshot."""
    results: list[dict] = []

    def rec(name: str, ok: bool, detail: str, dur: float = 0.0):
        status = "SKIP" if detail.startswith("SKIP ") else ("PASS" if ok else "FAIL")
        print(f"[{status}] {engine}/ewm/scale1 {name:<24} ({dur:4.1f}s) {detail}", flush=True)
        results.append({
            "cuj": name, "engine": engine, "wm": "ewm",
            "hidpi": 1, "status": status, "dur": round(dur, 2), "detail": detail,
        })

    emacs_cand = None
    for c in [emacs_override, os.environ.get("ECEF_TEST_EMACS_PGTK", ""), str(DEFAULT_PGTK_EMACS),
              os.environ.get("ECEF_TEST_EMACS_PWAYL", ""), str(DEFAULT_PWAYL_EMACS)]:
        if c and Path(c).is_file() and os.access(c, os.X_OK):
            feat = subprocess.run(
                [c, "-Q", "--batch", "--eval", "(princ system-configuration-features)"],
                capture_output=True, text=True,
            ).stdout
            if "MODULES" in feat and ("PGTK" in feat or "PWAYL" in feat):
                emacs_cand = c
                break
    so_path = DEFAULT_EWM_SRC / "compositor" / "target" / "debug" / "libewm_core.so"
    if not emacs_cand or not so_path.exists():
        rec("ewm_suite", True, f"SKIP missing PGTK/pwayl Emacs or EWM at {so_path}")
        return results

    emacsclient = str(Path(emacs_cand).parent / "emacsclient")
    if not os.path.exists(emacsclient):
        emacsclient = shutil.which("emacsclient") or "emacsclient"

    ewm_dir = work_dir / "ewm-run"
    ewm_dir.mkdir(parents=True, exist_ok=True)
    os.chmod(ewm_dir, 0o700)
    sock = f"cuj-ewm-{engine}-{os.getpid()}"
    env = test_isolation.build_clean_env(
        overrides={
            "XDG_RUNTIME_DIR": str(ewm_dir),
            "GSETTINGS_BACKEND": "memory",
            "EWM_BACKEND": "headless",
            "EWM_HEADLESS_EXIT": "1",
            "EWM_MODULE_PATH": str(so_path),
            "CUJ_ECEF_ROOT": str(ECEF_ROOT),
            "ECEF_BACKEND": "wayland",
        },
        inherit_private_audio=True,
    )
    _isolate_home_and_xdg(env, ewm_dir, preserve_xauth=False)

    adapter = HERE / "adapters" / f"{engine}_adapter.el"
    log_path = ewm_dir / f"{engine}-ewm.log"
    proc = subprocess.Popen(
        [emacs_cand, "-Q", f"--fg-daemon={sock}",
         "-L", str(DEFAULT_EWM_SRC / "lisp"), "-l", "ewm", "-l", str(adapter),
         "-f", "ewm-start-module"],
        env=env, stdout=open(log_path, "wb"), stderr=subprocess.STDOUT,
        start_new_session=True,
    )
    sock_path = str(ewm_dir / "emacs" / sock)

    def ec(expr: str, timeout: float = 15.0) -> str:
        r = subprocess.run([emacsclient, "-s", sock_path, "--eval", expr],
                           env=env, capture_output=True, text=True, timeout=timeout)
        return r.stdout.strip()

    try:
        ready = False
        for _ in range(100):
            if proc.poll() is not None:
                break
            try:
                out = ec("(and (bound-and-true-p ewm-mode) "
                         "(seq-some (lambda (f) (memq (frame-live-p f) '(pgtk pwayl))) (frame-list)) t)", 3.0)
                if out == "t":
                    ready = True
                    break
            except Exception:
                pass
            time.sleep(0.2)
        if not ready:
            rec("ewm_daemon_start", False, f"EWM did not become ready (log={log_path})")
            return results

        # Run EWM black-box CUJs via ewm-headless-key + ewm-headless-screenshot (PPM)
        t0 = time.monotonic()
        el_check = f"""
(let ((res nil))
  (when-let* ((f (seq-find (lambda (x) (memq (frame-live-p x) '(pgtk pwayl))) (frame-list))))
    (select-frame f))
  (cuj-adapter-open {json.dumps(f"{base}/tab-red.html")} t)
  (let ((deadline (+ (float-time) 20.0)) (ok nil))
    (while (and (not ok) (< (float-time) deadline))
      (accept-process-output nil 0.05) (redisplay) (sleep-for 0.05)
      (let* ((st (json-parse-string (cuj-adapter-state) :object-type 'plist)))
        (when (and (>= (plist-get st :buf_count) 1)
                   (string-search "Tab Red" (plist-get st :title)))
          (setq ok t))))
    (push (list :load ok) res))
  (sleep-for 0.4)
  (when (fboundp 'ewm-headless-screenshot)
    (ignore-errors (ewm-headless-screenshot {json.dumps(str(ewm_dir / "red.ppm"))})))
  ;; Open second tab and switch via real evdev C-x b RET or J/K
  (cuj-adapter-open {json.dumps(f"{base}/tab-blue.html")} t)
  (let ((deadline (+ (float-time) 20.0)) (ok2 nil))
    (while (and (not ok2) (< (float-time) deadline))
      (accept-process-output nil 0.05) (redisplay) (sleep-for 0.05)
      (let* ((st (json-parse-string (cuj-adapter-state) :object-type 'plist)))
        (when (string-search "Tab Blue" (plist-get st :title))
          (setq ok2 t))))
    (push (list :blue ok2) res))
  (sleep-for 0.4)
  (when (fboundp 'ewm-headless-screenshot)
    (ignore-errors (ewm-headless-screenshot {json.dumps(str(ewm_dir / "blue.ppm"))})))
  ;; Inject real evdev 'J' (previous-buffer, keycode 36) inside EWM compositor
  (when (fboundp 'ewm-headless-key)
    (run-at-time 0.10 nil (lambda () (ewm-headless-key 36 t)))
    (run-at-time 0.14 nil (lambda () (ewm-headless-key 36 nil)))
    (run-at-time 0.60 nil #'exit-recursive-edit)
    (recursive-edit))
  (let ((st (json-parse-string (cuj-adapter-state) :object-type 'plist)))
    (push (list :back_title (plist-get st :title)) res))
  ;; Zoom in via z i (keycodes 44, 23) + reset via = (keycode 13)
  (when (fboundp 'ewm-headless-key)
    (run-at-time 0.10 nil (lambda () (ewm-headless-key 44 t)))
    (run-at-time 0.14 nil (lambda () (ewm-headless-key 44 nil)))
    (run-at-time 0.25 nil (lambda () (ewm-headless-key 23 t)))
    (run-at-time 0.29 nil (lambda () (ewm-headless-key 23 nil)))
    (run-at-time 0.70 nil #'exit-recursive-edit)
    (recursive-edit))
  (cuj-adapter-eval-js-start "String(window.innerWidth)" 0)
  (let ((deadline (+ (float-time) 5.0)) (iw nil))
    (while (and (not iw) (< (float-time) deadline))
      (accept-process-output nil 0.04)
      (let ((p (json-parse-string (cuj-adapter-eval-js-poll) :object-type 'plist)))
        (when (eq (plist-get p :done) t)
          (setq iw (plist-get p :res)))))
    (push (list :zoom_iw iw) res))
  (json-serialize (nreverse res)))
"""
        raw = ec(el_check, timeout=45.0)
        # emacsclient prints a quoted JSON string
        try:
            data = json.loads(json.loads(raw)) if raw.startswith('"') else json.loads(raw)
        except Exception:
            data = []
        dmap = {}
        for item in data:
            if isinstance(item, dict):
                dmap.update(item)
        red_ok = False
        blue_ok = False
        for tag, path, want in [("red", ewm_dir / "red.ppm", "r"), ("blue", ewm_dir / "blue.ppm", "b")]:
            if path.exists():
                im = Image.open(path).convert("RGB")
                r, g, b = im.getpixel((im.width // 2, im.height // 2))
                if want == "r":
                    red_ok = r > 150 and b < 80
                else:
                    blue_ok = b > 150 and r < 80
        dur = time.monotonic() - t0
        ok = bool(dmap.get("load")) and bool(dmap.get("blue")) and red_ok and blue_ok and ("Tab Red" in str(dmap.get("back_title", "")))
        rec("ewm_nav_switch_pixels", ok, f"red_px={red_ok} blue_px={blue_ok} data={dmap}", dur)
    finally:
        try:
            ec("(kill-emacs)", timeout=3.0)
        except Exception:
            pass
        proc.terminate()
        try:
            proc.wait(timeout=3)
        except Exception:
            proc.kill()
    return results


# ---------------------------------------------------------------------------
# Private fcitx5 + chewing IME sub-runner (black-box XIM input)
# ---------------------------------------------------------------------------

def run_ime_cuj(engine: str, disp: str, wm: str, hidpi: int, emacs_bin: Path,
                base: str, work_dir: Path) -> tuple[bool, str]:
    if not (shutil.which("fcitx5") and shutil.which("fcitx5-remote") and shutil.which("dbus-daemon")):
        return True, "SKIP fcitx5/dbus-daemon not installed"

    ime_dir = work_dir / "ime"
    for d in (ime_dir / "config" / "fcitx5" / "conf", ime_dir / "data", ime_dir / "cache"):
        d.mkdir(parents=True, exist_ok=True)
    (ime_dir / "config" / "fcitx5" / "profile").write_text(
        "[Groups/0]\nName=Default\nDefault Layout=us\nDefaultIM=chewing\n\n"
        "[Groups/0/Items/0]\nName=keyboard-us\nLayout=\n\n"
        "[Groups/0/Items/1]\nName=chewing\nLayout=\n\n[GroupOrder]\n0=Default\n"
    )
    (ime_dir / "config" / "fcitx5" / "conf" / "xim.conf").write_text("UseOnTheSpot=True\n")
    (ime_dir / "session.conf").write_text(
        '<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN" '
        '"http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">\n'
        '<busconfig><type>session</type><listen>unix:tmpdir=/tmp</listen><auth>EXTERNAL</auth>'
        '<policy context="default"><allow send_destination="*" eavesdrop="true"/>'
        '<allow eavesdrop="true"/><allow own="*"/></policy></busconfig>\n'
    )

    dbus_proc = subprocess.Popen(
        ["dbus-daemon", f"--config-file={ime_dir / 'session.conf'}", "--nofork", "--print-address"],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, start_new_session=True,
    )
    fcitx_proc = None
    sess = None
    try:
        dbus_addr = dbus_proc.stdout.readline().strip()
        if not dbus_addr:
            return False, "failed to start private dbus-daemon"
        elpa_real = os.environ.get("ECEF_TEST_ELPA") or _find_elpa_dir(Path.home() / ".cache")
        ime_env = {
            "HOME": str(ime_dir),
            "XDG_CONFIG_HOME": str(ime_dir / "config"),
            "XDG_DATA_HOME": str(ime_dir / "data"),
            "XDG_CACHE_HOME": str(ime_dir / "cache"),
            "DBUS_SESSION_BUS_ADDRESS": dbus_addr,
            # WHY: CujSession runs under an allowlisted env (no ambient
            # GTK_IM_MODULE), and EXWM intentionally omits XMODIFIERS so Emacs
            # skips XIM; set GTK_IM_MODULE explicitly so ecef-host's
            # GtkIMContext talks to the private fcitx5 over DBus.
            "GTK_IM_MODULE": "fcitx",
            "QT_IM_MODULE": "fcitx",
        }
        if elpa_real:
            ime_env["ECEF_TEST_ELPA"] = elpa_real
        if wm != "exwm":
            ime_env["XMODIFIERS"] = "@im=fcitx"
        fcitx_overrides = {
            "HOME": ime_env["HOME"],
            "XDG_CONFIG_HOME": ime_env["XDG_CONFIG_HOME"],
            "XDG_DATA_HOME": ime_env["XDG_DATA_HOME"],
            "XDG_CACHE_HOME": ime_env["XDG_CACHE_HOME"],
            "DBUS_SESSION_BUS_ADDRESS": dbus_addr,
            "DISPLAY": disp,
        }
        fcitx_env = test_isolation.build_clean_env(overrides=fcitx_overrides)
        with open(ime_dir / "fcitx5.log", "wb") as fcitx_log:
            fcitx_proc = subprocess.Popen(
                ["fcitx5", "--disable=wayland,waylandim,kimpanel,notificationitem"],
                env=fcitx_env, stdout=fcitx_log, stderr=subprocess.STDOUT, start_new_session=True,
            )
        fcitx_ready = False
        for _ in range(150):
            if fcitx_proc.poll() is not None:
                break
            r = subprocess.run(["fcitx5-remote"], env=fcitx_env, capture_output=True, text=True)
            if r.returncode == 0 and r.stdout.strip() in ("0", "1", "2"):
                xp = subprocess.run(["xprop", "-root", "XIM_SERVERS"], env=fcitx_env,
                                    capture_output=True, text=True)
                if xp.returncode == 0 and "@server=fcitx" in xp.stdout:
                    fcitx_ready = True
                    break
            time.sleep(0.1)
        if not fcitx_ready:
            tail = (ime_dir / "fcitx5.log").read_text(errors="replace")[-300:].strip()
            r_last = subprocess.run(["fcitx5-remote"], env=fcitx_env, capture_output=True, text=True)
            xp_last = subprocess.run(["xprop", "-root", "XIM_SERVERS"], env=fcitx_env, capture_output=True, text=True)
            return False, (
                f"fcitx5 not ready on {disp} (rc={fcitx_proc.poll()}, "
                f"remote={r_last.returncode}:{r_last.stdout.strip()!r}, "
                f"xprop={xp_last.returncode}:{xp_last.stdout.strip()!r}): {tail}"
            )
        time.sleep(0.4)

        sess = CujSession(engine, disp, wm, hidpi, emacs_bin, ime_dir / "sess", extra_env=ime_env)
        sess.start(f"{base}/page1.html")
        sess.open_url(f"{base}/page1.html", wait_title="CUJ Page One")
        sess.click_elem("#txt-in")
        time.sleep(0.3)
        # Activate chewing via real Ctrl+Space (or fcitx5-remote -o fallback)
        sess.xdo("key", "ctrl+space")
        time.sleep(0.3)
        st_im = subprocess.run(["fcitx5-remote"], env=fcitx_env,
                               capture_output=True, text=True).stdout.strip()
        if st_im != "2":
            subprocess.run(["fcitx5-remote", "-o"], env=fcitx_env)
            time.sleep(0.2)
        # Type bopomofo for "中文" ('5j/' + space, 'jp6' + space) + Return to commit
        sess.xdo("type", "--delay", "60", "5j/ ")
        time.sleep(0.15)
        sess.xdo("key", "Return")
        time.sleep(0.2)
        sess.xdo("type", "--delay", "60", "jp6 ")
        time.sleep(0.15)
        sess.xdo("key", "Return")
        time.sleep(0.3)

        val = sess.js("document.getElementById('txt-in').value") or ""
        evs = sess.js("window.__imeEvents") or []
        has_cjk = any("\u4e00" <= ch <= "\u9fff" for ch in val)
        has_comp = any(str(e).startswith("composition") for e in evs)
        # Exit insert with C-g
        sess.xdo("key", "ctrl+g")
        time.sleep(0.2)
        ins_after = sess.state().get("insert")
        ok = has_cjk and (not ins_after)
        return ok, f"val={val!r} cjk={has_cjk} comp={has_comp} ins_after={ins_after}"
    finally:
        if sess:
            sess.stop()
        for p in (fcitx_proc, dbus_proc):
            if p and p.poll() is None:
                p.terminate()
                try:
                    p.wait(timeout=2)
                except Exception:
                    p.kill()


# ---------------------------------------------------------------------------
# All Black-Box CUJs (engine-agnostic)
# ---------------------------------------------------------------------------

def _hint_label_for(sess: CujSession, selector: str) -> str:
    """Read-only visual query of the rendered hint label text for SELECTOR."""
    js_code = f"""(function(){{
      const el = document.querySelector({json.dumps(selector)});
      if (!el) return '';
      const r = el.getBoundingClientRect();
      let best = '', bd = 1e9;
      const nodes = document.querySelectorAll('[data-ecef-hint-box] > div, div[style*="2147483647"] > div');
      for (const h of nodes) {{
        const hr = h.getBoundingClientRect();
        const d = Math.hypot(hr.left - r.left, hr.top - r.top);
        if (d < bd) {{ bd = d; best = (h.textContent || '').trim().toLowerCase(); }}
      }}
      return best;
    }})()"""
    for w in (0, 1):
        lbl = sess.js(js_code, world=w)
        if isinstance(lbl, str) and lbl:
            return lbl
    return ""


def _informational_stripe_check(sess: "CujSession", work_dir: Path, tag: str) -> str:
    """Capture view pixels and run stripe_detector purely informationally for live sites."""
    try:
        vx, vy, vw, vh = sess.view_rect()
        if vw < 64 or vh < 36:
            return "stripes=unavailable(small-view)"
        shot = work_dir / f"{tag}-stripes.png"
        if not capture_region_png(sess.disp, shot, (vx, vy, vw, vh)):
            return "stripes=unavailable(capture-failed)"
        res = stripe_detector.analyze_file(shot)
        return (
            f"stripes=(ok={res.get('ok')} corr={res.get('adj_row_corr')} "
            f"h_ratio={res.get('horiz_period_ratio')} v_ratio={res.get('vert_period_ratio')} "
            f"diag={res.get('diag_stride_gain')})"
        )
    except Exception as exc:
        return f"stripes=err({exc})"


def run_cuj(name: str, sess: CujSession, base: str, work_dir: Path, audio: IsolatedAudio) -> tuple[bool, str]:
    sess.ensure_emacs_focus()

    if name == "open_and_nav":
        sess.eval_el("(setq cuj--read-string-answer nil cuj--completing-answer nil)")
        # 1. Open URL via real 'o' minibuffer command
        sess.xdo("key", "o")
        time.sleep(0.25)
        sess.xdo("type", "--delay", "15", f"{base}/page1.html")
        sess.xdo("key", "Return")
        ok_url = False
        for _ in range(50):
            if "CUJ Page One" in sess.state().get("title", ""):
                ok_url = True
                break
            time.sleep(0.1)
        # 2. Search via real 'o' minibuffer command -> search.html?q=...
        sess.ensure_emacs_focus()
        sess.xdo("key", "o")
        time.sleep(0.25)
        sess.xdo("type", "--delay", "15", "cujsearch")
        sess.xdo("key", "Return")
        ok_search = False
        for _ in range(50):
            st = sess.state()
            if "CUJ Search" in st.get("title", ""):
                q = sess.js("window.__searchQuery")
                if q == "cujsearch":
                    ok_search = True
                    break
            time.sleep(0.1)
        # 3. Open page1, click link to page2, Back (H), Forward (L), Reload (r)
        ok1 = sess.open_url(f"{base}/page1.html", wait_title="CUJ Page One")
        nonce1 = sess.js("window.__nonce")
        clicked = sess.click_elem("#link2")
        ok2 = False
        for _ in range(40):
            if "Page Two" in sess.state().get("title", ""):
                ok2 = True
                break
            time.sleep(0.1)
        sess.ensure_emacs_focus()
        sess.xdo("key", "H")
        ok_back = False
        for _ in range(40):
            if "Page One" in sess.state().get("title", ""):
                ok_back = True
                break
            time.sleep(0.1)
        sess.xdo("key", "L")
        ok_fwd = False
        for _ in range(40):
            if "Page Two" in sess.state().get("title", ""):
                ok_fwd = True
                break
            time.sleep(0.1)
        sess.xdo("key", "H")
        for _ in range(40):
            if "Page One" in sess.state().get("title", ""):
                break
            time.sleep(0.1)
        sess.xdo("key", "r")
        ok_reload = False
        for _ in range(40):
            time.sleep(0.1)
            n2 = sess.js("window.__nonce")
            if n2 and n2 != nonce1:
                ok_reload = True
                break
        ok = ok_url and ok_search and ok1 and clicked and ok2 and ok_back and ok_fwd and ok_reload
        return ok, f"url={ok_url} search={ok_search} click={clicked} p2={ok2} back={ok_back} fwd={ok_fwd} reload={ok_reload}"

    if name == "mouse_menus_dropdowns":
        sess.open_url(f"{base}/menus.html", wait_title="CUJ Menus")
        sess.click_elem("#menu-btn")
        time.sleep(0.25)
        opened = sess.js("window.__menuOpen") is True
        blurs_after_open = sess.js("window.__blurs")
        sess.click_elem("#menu-item")
        time.sleep(0.25)
        clicks = sess.js("window.__itemClicked")
        blurs = sess.js("window.__blurs")
        rect = sess.js("(function(){var r=document.getElementById('hover-btn').getBoundingClientRect();return [Math.round(r.left+r.width/2),Math.round(r.top+r.height/2)];})()")
        if rect:
            dpr = sess.js("window.devicePixelRatio") or 1.0
            vx, vy, _, _ = sess.view_rect()
            sess.move_to(vx + int(rect[0] * dpr), vy + int(rect[1] * dpr))
            time.sleep(0.2)
        hovered = sess.js("window.__hovered") is True
        ok = opened and clicks == 1 and blurs == 0 and hovered
        return ok, f"open={opened} clicks={clicks} blurs={blurs}/{blurs_after_open} hover={hovered}"

    if name == "hints":
        # 1. Follow link with 'f'
        sess.open_url(f"{base}/page1.html", wait_title="CUJ Page One")
        sess.ensure_emacs_focus()
        sess.xdo("key", "f")
        time.sleep(0.45)
        lbl = _hint_label_for(sess, "#link2")
        follow_ok = False
        if lbl:
            sess.xdo("type", "--delay", "40", lbl)
            for _ in range(30):
                if "Page Two" in sess.state().get("title", ""):
                    follow_ok = True
                    break
                time.sleep(0.1)
        else:
            sess.xdo("key", "ctrl+g")

        # 2. New buffer with 'F' on #back1
        sess.ensure_emacs_focus()
        n0 = sess.state().get("buf_count", 1)
        sess.xdo("key", "F")
        time.sleep(0.45)
        lbl2 = _hint_label_for(sess, "#back1")
        newbuf_ok = False
        if lbl2:
            sess.xdo("type", "--delay", "40", lbl2)
            for _ in range(30):
                if sess.state().get("buf_count", 0) > n0:
                    newbuf_ok = True
                    break
                time.sleep(0.1)
            # Close extra buffer via 'x'
            sess.ensure_emacs_focus()
            sess.xdo("key", "x")
            time.sleep(0.25)
        else:
            sess.xdo("key", "ctrl+g")

        # 3. Copy link with 'y f'
        sess.open_url(f"{base}/page1.html", wait_title="CUJ Page One")
        sess.ensure_emacs_focus()
        sess.eval_el("(setq kill-ring nil)")
        sess.xdo("key", "y", "f")
        time.sleep(0.45)
        lbl3 = _hint_label_for(sess, "#link2")
        copy_ok = False
        if lbl3:
            sess.xdo("type", "--delay", "40", lbl3)
            for _ in range(25):
                kh = sess.state().get("kill_head", "")
                if "page2.html" in kh:
                    copy_ok = True
                    break
                time.sleep(0.1)
        else:
            sess.xdo("key", "ctrl+g")

        # 4. Hover with 'g h' on menus.html #hover-btn
        sess.open_url(f"{base}/menus.html", wait_title="CUJ Menus")
        sess.ensure_emacs_focus()
        sess.xdo("key", "g", "h")
        time.sleep(0.45)
        lbl4 = _hint_label_for(sess, "#hover-btn")
        hover_ok = False
        if lbl4:
            sess.xdo("type", "--delay", "40", lbl4)
            for _ in range(25):
                if sess.js("window.__hovered") is True:
                    hover_ok = True
                    break
                time.sleep(0.1)
        else:
            sess.xdo("key", "ctrl+g")

        ok = follow_ok and newbuf_ok and copy_ok and hover_ok
        return ok, f"follow={follow_ok}({lbl}) newbuf={newbuf_ok}({lbl2}) copy={copy_ok}({lbl3}) hover={hover_ok}({lbl4})"

    if name == "keyboard_scroll_inner":
        sess.open_url(f"{base}/scroll.html", wait_title="CUJ Scroll")
        sess.ensure_emacs_focus()
        sess.xdo("key", "j", "j", "j")
        time.sleep(0.25)
        y1 = sess.js("document.getElementById('main').scrollTop") or 0
        sess.xdo("key", "5", "j")
        time.sleep(0.25)
        y2 = sess.js("document.getElementById('main').scrollTop") or 0
        sess.xdo("key", "k")
        time.sleep(0.25)
        y3 = sess.js("document.getElementById('main').scrollTop") or 0
        sess.xdo("key", "d")
        time.sleep(0.25)
        yd = sess.js("document.getElementById('main').scrollTop") or 0
        sess.xdo("key", "u")
        time.sleep(0.25)
        yu = sess.js("document.getElementById('main').scrollTop") or 0
        # Horizontal scroll: l, h
        sess.xdo("key", "l", "l", "l")
        time.sleep(0.25)
        x1 = sess.js("document.getElementById('main').scrollLeft") or 0
        sess.xdo("key", "h")
        time.sleep(0.25)
        x2 = sess.js("document.getElementById('main').scrollLeft") or 0
        # Mouse wheel over #main and over #left
        vx, vy, vw, vh = sess.view_rect()
        sess.move_to(vx + vw // 2, vy + vh // 2)
        for _ in range(4):
            sess.xdo("click", "5")
            time.sleep(0.05)
        time.sleep(0.25)
        y4 = sess.js("document.getElementById('main').scrollTop") or 0
        sess.move_to(vx + 80, vy + vh // 2)
        for _ in range(4):
            sess.xdo("click", "5")
            time.sleep(0.05)
        time.sleep(0.25)
        yleft = sess.js("document.getElementById('left').scrollTop") or 0
        ok = (y1 > 0) and (y2 > y1) and (y3 < y2) and (yd > y3) and (yu < yd) and (x1 > 0) and (x2 < x1) and (y4 > yu) and (yleft > 0)
        return ok, f"y={y1}/{y2}/{y3}/d={yd}/u={yu}/w={y4} x={x1}->{x2} left={yleft}"

    if name == "text_input_copy_paste":
        sess.open_url(f"{base}/page1.html", wait_title="CUJ Page One")
        sess.ensure_emacs_focus()
        sess.click_elem("#txt-in")
        for _ in range(20):
            if sess.state().get("insert") is True and sess.js("document.activeElement && document.activeElement.id") == "txt-in":
                break
            time.sleep(0.1)
        time.sleep(0.15)
        ins_ml = sess.state().get("mode_line", "")
        sess.xdo("type", "--delay", "25", "hello-cuj")
        for _ in range(15):
            if sess.js("document.getElementById('txt-in').value") == "hello-cuj":
                break
            time.sleep(0.1)
        v1 = sess.js("document.getElementById('txt-in').value")
        sess.xdo("key", "ctrl+g")
        time.sleep(0.2)
        ins_after = sess.state().get("insert")
        sess.xdo("type", "--delay", "25", "qqq")
        time.sleep(0.2)
        v2 = sess.js("document.getElementById('txt-in').value")
        sess.xdo("key", "ctrl+g")
        for _ in range(20):
            if not sess.state().get("insert"):
                break
            time.sleep(0.05)
        # Drag-select #drag-src + M-w (copy selection) -> C-y (paste) into #txt-in2
        rect = sess.js("(function(){var r=document.getElementById('drag-src').getBoundingClientRect();return [Math.round(r.left+4),Math.round(r.top+r.height/2),Math.round(r.left+300),Math.round(r.top+r.height/2)];})()")
        sel_txt = ""
        kh = ""
        pasted = ""
        if rect:
            dpr = sess.js("window.devicePixelRatio") or 1.0
            vx, vy, _, _ = sess.view_rect()
            x0 = vx + int(rect[0] * dpr)
            y0 = vy + int(rect[1] * dpr)
            x1 = vx + int(rect[2] * dpr)
            y1 = vy + int(rect[3] * dpr)
            sess.move_to(x0, y0)
            sess.xdo("mousedown", "1")
            time.sleep(0.05)
            sess.move_to((x0 + x1) // 2, (y0 + y1) // 2)
            time.sleep(0.04)
            sess.move_to(x1, y1)
            time.sleep(0.05)
            sess.xdo("mouseup", "1")
            for _ in range(15):
                sel_txt = sess.js("window.getSelection().toString()") or ""
                if "DRAG" in sel_txt:
                    break
                time.sleep(0.06)
            sess.ensure_emacs_focus()
            sess.eval_el("(setq kill-ring nil kill-ring-yank-pointer nil)")
            time.sleep(0.05)
            sess.xdo("key", "--clearmodifiers", "alt+w")
            for _ in range(25):
                kh = sess.state().get("kill_head", "")
                if "DRAGSELECT" in kh:
                    break
                time.sleep(0.1)
            # Click #txt-in2, await DOM focus + insert mode, exit insert mode, then C-y yanks from kill-ring
            sess.click_elem("#txt-in2")
            for _ in range(20):
                if sess.state().get("insert") is True and sess.js("document.activeElement && document.activeElement.id") == "txt-in2":
                    break
                time.sleep(0.05)
            sess.exit_insert()
            for _ in range(20):
                if not sess.state().get("insert"):
                    break
                time.sleep(0.05)
            sess.ensure_emacs_focus()
            sess.xdo("key", "--clearmodifiers", "ctrl+y")
            for _ in range(15):
                pasted = sess.js("document.getElementById('txt-in2').value") or ""
                if "DRAGSELECT" in pasted:
                    break
                time.sleep(0.08)
        ok = (
            (v1 == "hello-cuj")
            and (not ins_after)
            and (v2 == "hello-cuj")
            and ("DRAG" in sel_txt)
            and ("DRAGSELECT" in kh)
            and ("DRAGSELECT" in pasted)
        )
        return ok, f"v1={v1!r} ml={ins_ml!r} ins_after={ins_after} v2={v2!r} kh={kh!r} pasted={pasted!r}"

    if name == "ime_input":
        return run_ime_cuj(sess.engine, sess.disp, sess.wm, sess.hidpi, sess.emacs_bin, base, work_dir)

    if name == "pickers_select_date":
        sess.open_url(f"{base}/forms.html", wait_title="CUJ Forms")
        try:
            sess.eval_el('(setq cuj--completing-answer "Beta")')
            sess.click_elem("#sel")
            sel_val = ""
            for _ in range(25):
                sel_val = sess.js("document.getElementById('sel').value")
                if sel_val == "beta":
                    break
                time.sleep(0.1)
            sess.eval_el('(setq cuj--read-string-answer "2026-12-25")')
            sess.click_elem("#dt")
            dt_val = ""
            for _ in range(25):
                dt_val = sess.js("document.getElementById('dt').value")
                if dt_val == "2026-12-25":
                    break
                time.sleep(0.1)
        finally:
            sess.eval_el("(setq cuj--completing-answer nil cuj--read-string-answer nil)")
        ok = (sel_val == "beta") and (dt_val == "2026-12-25")
        return ok, f"select={sel_val!r} date={dt_val!r}"

    if name == "file_upload_download":
        sess.open_url(f"{base}/forms.html", wait_title="CUJ Forms")
        up_file = work_dir / "upload-me.txt"
        up_file.write_text("upload-payload\n")
        dl_target = sess.dl_dir / "cuj-download.txt"
        try:
            sess.eval_el(f"(setq cuj--file-answer {json.dumps(str(up_file))})")
            sess.click_elem("#up")
            time.sleep(0.6)
            fname = sess.js("(function(){var f=document.getElementById('up').files; return f && f[0] ? f[0].name : '';})()")
            if dl_target.exists():
                dl_target.unlink()
            sess.eval_el(f"(setq cuj--file-answer {json.dumps(str(dl_target))})")
            sess.click_elem("#dl")
            dl_ok = False
            for _ in range(40):
                if dl_target.exists() and "ecef-cuj-download-payload-ok" in dl_target.read_text(errors="replace"):
                    dl_ok = True
                    break
                time.sleep(0.15)
        finally:
            sess.eval_el("(setq cuj--file-answer nil)")
        ok = (fname == "upload-me.txt") and dl_ok
        return ok, f"upload={fname!r} dl_ok={dl_ok}"

    if name == "find_and_zoom":
        sess.open_url(f"{base}/page1.html", wait_title="CUJ Page One")
        sess.ensure_emacs_focus()
        sess.eval_el("(setq cuj--read-string-answer nil cuj--completing-answer nil)")
        # 1. Find in page: '/', 'needle-alpha-42', Return, n, N, C-g
        sess.xdo("key", "slash")
        time.sleep(0.25)
        sess.xdo("type", "--delay", "20", "needle-alpha-42")
        time.sleep(0.35)
        sess.xdo("key", "Return")
        time.sleep(0.25)
        sess.xdo("key", "n")
        time.sleep(0.25)
        echo_n = sess.state().get("echo", "")
        find_sel = sess.js("window.getSelection().toString()") or ""
        sess.xdo("key", "N")
        time.sleep(0.25)
        echo_prev = sess.state().get("echo", "")
        sess.xdo("key", "ctrl+g")
        time.sleep(0.2)
        # 2. Zoom: +, +, -, =
        w0 = sess.js("window.innerWidth") or 0
        sess.xdo("key", "plus")
        time.sleep(0.25)
        sess.xdo("key", "plus")
        time.sleep(0.3)
        w1 = sess.js("window.innerWidth") or 0
        sess.xdo("key", "minus")
        time.sleep(0.3)
        w2 = sess.js("window.innerWidth") or 0
        sess.xdo("key", "equal")
        time.sleep(0.3)
        w3 = sess.js("window.innerWidth") or 0
        find_ok = ("needle-alpha-42" in find_sel) or ("2/2" in echo_n) or ("1/2" in echo_prev) or ("needle-alpha-42" in echo_n)
        zoom_ok = (w0 > 0) and (w1 < w0) and (w2 > w1) and (abs(w3 - w0) <= 5)
        ok = find_ok and zoom_ok
        return ok, f"find={find_sel!r} echo={echo_n!r}/{echo_prev!r} innerWidth={w0}->{w1}->{w2}->{w3}"

    if name == "video_pixels_local":
        sess.open_url(f"{base}/video.html", wait_title="CUJ Video")
        time.sleep(0.9)
        ct = sess.js("document.getElementById('v').currentTime") or 0
        vf = sess.js("window.__vf") or 0
        vx, vy, vw, vh = sess.view_rect()
        p1 = work_dir / "v1.png"
        p2 = work_dir / "v2.png"
        c1 = capture_region_png(sess.disp, p1, (vx, vy, vw, vh))
        time.sleep(0.35)
        c2 = capture_region_png(sess.disp, p2, (vx, vy, vw, vh))
        r1 = video_pixels.verify_image(str(p1)) if c1 else {"ok": False}
        r2 = video_pixels.verify_image(str(p2)) if c2 else {"ok": False}
        bc1 = r1.get("barcode")
        bc2 = r2.get("barcode")
        tl = tuple(int(x) for x in r1.get("quads", {}).get("TL", {}).get("mean", [0, 0, 0]))
        tr = tuple(int(x) for x in r1.get("quads", {}).get("TR", {}).get("mean", [0, 0, 0]))
        bl = tuple(int(x) for x in r1.get("quads", {}).get("BL", {}).get("mean", [0, 0, 0]))
        br = tuple(int(x) for x in r1.get("quads", {}).get("BR", {}).get("mean", [0, 0, 0]))
        ok = (ct > 0.2) and bool(r1.get("ok")) and bool(r2.get("ok")) and (bc1 != bc2)
        return ok, f"ct={ct:.2f} vf={vf} bc={bc1}->{bc2} TL={tl} TR={tr} BL={bl} BR={br} fail={r1.get('failures')}"

    if name == "audio_audible_mute":
        sess.open_url(f"{base}/audio.html", wait_title="CUJ Audio")
        sess.click_elem("#play-tone")
        time.sleep(0.4)
        mon = f"{audio.out_sink}.monitor" if audio.modules else "auto_null.monitor"
        rms1, m440_1 = record_audio_rms_and_440(mon, 0.7, audio_env=audio.env)
        mute_sup = bool(sess.state().get("mute_supported"))
        if mute_sup:
            sess.eval_el("(cuj-adapter-toggle-mute)")
            time.sleep(0.3)
            ml_muted = "[MUTE]" in sess.state().get("mode_line", "")
            rms2, m440_2 = record_audio_rms_and_440(mon, 0.7, audio_env=audio.env)
            sess.eval_el("(cuj-adapter-toggle-mute)")
            ok = (rms1 > 0.02 and m440_1 > 0.02 and rms2 < rms1 * 0.25 and ml_muted)
            return ok, f"unmuted=(rms={rms1},440Hz={m440_1}) muted=(rms={rms2},440Hz={m440_2},ml={ml_muted})"
        ok = (rms1 > 0.02 and m440_1 > 0.02)
        return ok, f"audible=(rms={rms1},440Hz={m440_1}) mute=unsupported({sess.engine})"

    if name == "camera_v4l2_pixels":
        busy = video10_busy()
        if busy:
            return True, f"SKIP /dev/video10 unavailable ({busy})"
        ff = subprocess.Popen(
            ["ffmpeg", "-nostdin", "-loglevel", "error", "-re",
             "-f", "lavfi", "-i", "color=c=0xdc14dc:s=1280x720:r=30",
             "-pix_fmt", "yuyv422", "-c:v", "rawvideo", "-f", "v4l2", "/dev/video10"],
            start_new_session=True,
        )
        try:
            time.sleep(1.2)
            sess.eval_el("(cuj-adapter-clear-permissions)")
            sess.eval_el("(setq cuj--yn-answer t)")
            sess.open_url(f"{base}/media.html", wait_title="CUJ Media")
            sess.click_elem("#btn-cam")
            for _ in range(40):
                if (sess.js("window.__camFrames") or 0) >= 5:
                    break
                time.sleep(0.15)
            st_cam = sess.js("window.__cam")
            frames = sess.js("window.__camFrames") or 0
            vx, vy, vw, vh = sess.view_rect()
            rgb = sample_rgb(sess.disp, vx + vw // 2, vy + vh // 2)
            pix_ok = rgb[0] > 140 and rgb[1] < 90 and rgb[2] > 140
            ok = (st_cam == "ok") and (frames >= 5) and pix_ok
            return ok, f"cam={st_cam} frames={frames} center_rgb={rgb}"
        finally:
            ff.terminate()
            try:
                ff.wait(timeout=3)
            except Exception:
                ff.kill()
            time.sleep(0.3)

    if name == "mic_tone_analyser":
        audio.start_mic_tone()
        try:
            sess.eval_el("(cuj-adapter-clear-permissions)")
            sess.eval_el("(setq cuj--yn-answer t)")
            sess.open_url(f"{base}/media.html?t=mic", wait_title="CUJ Media")
            sess.click_elem("#btn-mic")
            for _ in range(35):
                st = sess.js("window.__mic")
                if st and st not in ("pending", "idle"):
                    break
                time.sleep(0.15)
            st_mic = sess.js("window.__mic")
            peak = sess.js("window.__micPeak") or 0
            m440 = sess.js("window.__mic440") or 0
            ok = (st_mic == "ok") and (peak >= 5) and (m440 >= 100)
            return ok, f"mic={st_mic} peak={peak} bin440={m440}"
        finally:
            audio.stop_mic_tone()

    if name == "screen_share":
        sess.open_url(f"{base}/media.html?t=scr", wait_title="CUJ Media")
        try:
            sess.eval_el("(setq cuj--yn-answer t cuj--completing-answer t)")
            sess.click_elem("#btn-scr")
            for _ in range(30):
                st = sess.js("window.__scr")
                if st and st not in ("pending", "idle"):
                    break
                time.sleep(0.15)
            st_scr = sess.js("window.__scr")
            scr_w = sess.js("window.__scrW") or 0
        finally:
            sess.eval_el("(setq cuj--completing-answer nil)")
        ok = isinstance(st_scr, str) and st_scr.startswith("ok:") and scr_w > 0
        return ok, f"screen={st_scr} videoWidth={scr_w}"

    if name == "notifications":
        sess.open_url(f"{base}/media.html?t=ntf", wait_title="CUJ Media")
        sess.eval_el("(setq cuj--yn-answer t cuj--notifications nil)")
        sess.click_elem("#btn-ntf")
        for _ in range(30):
            st = sess.js("window.__ntf")
            if st and st not in ("pending", "idle"):
                break
            time.sleep(0.15)
        st_ntf = sess.js("window.__ntf")
        cnt = sess.state().get("notif_count", 0)
        ok = (st_ntf == "granted") and (cnt >= 1)
        return ok, f"ntf={st_ntf} emacs_notif_events={cnt}"

    if name == "permissions_revoke":
        sess.eval_el("(cuj-adapter-clear-permissions)")
        sess.eval_el("(setq cuj--yn-answer nil cuj--yn-count 0)")
        sess.open_url(f"{base}/media.html?t=perm1", wait_title="CUJ Media")
        sess.click_elem("#btn-ntf")
        for _ in range(30):
            st_p = sess.js("window.__ntf")
            if st_p and st_p not in ("pending", "idle"):
                break
            time.sleep(0.15)
        c1 = sess.state().get("yn_count", 0)
        sess.eval_el("(cuj-adapter-clear-permissions)")
        sess.eval_el("(setq cuj--yn-answer t)")
        sess.open_url(f"{base}/media.html?t=perm2", wait_title="CUJ Media")
        sess.click_elem("#btn-ntf")
        for _ in range(30):
            st_p2 = sess.js("window.__ntf")
            if st_p2 and st_p2 not in ("pending", "idle"):
                break
            time.sleep(0.15)
        c2 = 0
        for _ in range(10):
            st2 = sess.state()
            if st2 and "yn_count" in st2:
                c2 = st2["yn_count"]
                if c2 > c1:
                    break
            time.sleep(0.1)
        st_ntf = sess.js("window.__ntf")
        ok = (c1 >= 1 and c2 > c1 and st_ntf == "granted")
        return ok, f"prompts={c1}->{c2} ntf={st_ntf}"

    if name == "fullscreen_esc_cg":
        sess.open_url(f"{base}/fullscreen.html", wait_title="CUJ Fullscreen")
        sess.click_elem("#fs")
        fs1 = False
        for _ in range(25):
            if sess.state().get("fullscreen") is True:
                fs1 = True
                break
            time.sleep(0.1)
        time.sleep(0.2)
        rgb_bot = sample_rgb(sess.disp, 640, 990)
        sess.xdo("key", "ctrl+g")
        fs_after_cg = True
        for _ in range(20):
            if sess.state().get("fullscreen") is False:
                fs_after_cg = False
                break
            time.sleep(0.1)
        sess.click_elem("#fs")
        fs2 = False
        for _ in range(25):
            if sess.state().get("fullscreen") is True:
                fs2 = True
                break
            time.sleep(0.1)
        sess.xdo("key", "Escape")
        fs_after_esc = True
        for _ in range(20):
            if sess.state().get("fullscreen") is False:
                fs_after_esc = False
                break
            time.sleep(0.1)
        ok = (fs1 is True) and (fs_after_cg is False) and (fs2 is True) and (fs_after_esc is False)
        return ok, f"fs1={fs1} bot_rgb={rgb_bot} after_cg={fs_after_cg} fs2={fs2} after_esc={fs_after_esc}"

    if name == "oauth_popup_close":
        sess.open_url(f"{base}/oauth.html", wait_title="CUJ OAuth")
        n0 = sess.state().get("buf_count", 1)
        sess.click_elem("#oauth-btn")
        pop_rect = None
        pop_ok = False
        for _ in range(40):
            st = sess.state()
            if st.get("buf_count", 0) > n0:
                for b in st.get("bufs", []):
                    if "OAuth Popup" in b.get("title", "") and b.get("visible"):
                        r = b.get("view_rect", [0, 0, 0, 0])
                        if r[2] > 20 and r[3] > 20:
                            pop_rect = (int(r[0]), int(r[1]), int(r[2]), int(r[3]))
                            pop_ok = True
                            break
            if pop_ok:
                break
            time.sleep(0.15)
        time.sleep(0.25)
        if pop_rect:
            sess.click_elem("#auth-ok", title_substr="OAuth Popup", rect_override=pop_rect)
        closed = False
        for _ in range(40):
            if sess.state().get("buf_count", 0) <= n0:
                closed = True
                break
            time.sleep(0.15)
        time.sleep(0.3)
        tok = sess.js("window.__oauthToken", title_substr="CUJ OAuth")
        ok = pop_ok and closed and (tok == "oauth-ok-777")
        return ok, f"popup={pop_ok} closed={closed} token={tok!r}"

    if name == "tab_buffer_switch":
        sess.open_url(f"{base}/tab-red.html", wait_title="Tab Red")
        vx, vy, vw, vh = sess.view_rect()
        rgb_red = (0, 0, 0)
        for _ in range(15):
            rgb_red = sample_rgb(sess.disp, vx + vw // 2, vy + vh // 2)
            if rgb_red[0] > 170 and rgb_red[2] < 80:
                break
            time.sleep(0.1)
        sess.open_url(f"{base}/tab-blue.html", wait_title="Tab Blue", new_buf=True)
        rgb_blue = (0, 0, 0)
        for _ in range(15):
            rgb_blue = sample_rgb(sess.disp, vx + vw // 2, vy + vh // 2)
            if rgb_blue[2] > 170 and rgb_blue[0] < 80:
                break
            time.sleep(0.1)
        # Switch back via C-x b RET, then K / J
        sess.ensure_emacs_focus()
        sess.xdo("key", "ctrl+x", "b")
        for _ in range(15):
            if sess.state().get("minibuffer_active"):
                break
            time.sleep(0.1)
        sess.xdo("key", "Return")
        for _ in range(20):
            if "Tab Red" in sess.state().get("title", ""):
                break
            time.sleep(0.1)
        time.sleep(0.3)
        rgb_back = sample_rgb(sess.disp, vx + vw // 2, vy + vh // 2)
        b_red = sess.state().get("buf_name", "")
        sess.xdo("key", "K")
        rgb_next = (0, 0, 0)
        next_ok = False
        for _ in range(20):
            time.sleep(0.15)
            rgb_next = sample_rgb(sess.disp, vx + vw // 2, vy + vh // 2)
            if rgb_next[2] > 170 and "Tab Blue" in sess.state().get("title", ""):
                next_ok = True
                break
        sess.xdo("key", "J")
        rgb_prev = (0, 0, 0)
        prev_ok = False
        for _ in range(20):
            time.sleep(0.15)
            rgb_prev = sample_rgb(sess.disp, vx + vw // 2, vy + vh // 2)
            if rgb_prev[0] > 170 and "Tab Red" in sess.state().get("title", ""):
                prev_ok = True
                break
        red_ok = rgb_red[0] > 170 and rgb_red[2] < 80
        blue_ok = rgb_blue[2] > 170 and rgb_blue[0] < 80
        back_ok = rgb_back[0] > 170 and rgb_back[2] < 80
        jk_ok = next_ok and prev_ok
        ok = red_ok and blue_ok and back_ok and ("Tab Red" in b_red) and jk_ok
        return ok, f"red={rgb_red} blue={rgb_blue} back={rgb_back} buf={b_red!r} jk={jk_ok}"

    if name == "youtube_live":
        sess.open_url("https://www.youtube.com/watch?v=aqz-KE-bpKQ&hl=en&gl=US", timeout=25.0)
        time.sleep(3.0)
        sess.js("(function(){ window.__ytBlurs=0; window.addEventListener('blur',()=>window.__ytBlurs++); return 1; })()")
        clicked_search = (
            sess.click_elem("input[name='search_query']")
            or sess.click_elem("input.ytSearchboxComponentInput")
            or sess.click_elem("yt-searchbox input")
        )
        if clicked_search:
            time.sleep(0.3)
            sess.xdo("type", "--delay", "40", "big buck bunny 1080p")
            sess.xdo("key", "Return")
            time.sleep(3.5)
            clicked_res = (
                sess.click_elem("ytd-video-renderer a#video-title")
                or sess.click_elem("a#video-title")
            )
            time.sleep(3.5)
        else:
            clicked_res = True
        t1 = sess.js("(function(){ var v=document.querySelector('#movie_player video, video'); return v ? v.currentTime : -1; })()") or -1
        time.sleep(2.5)
        t2 = sess.js("(function(){ var v=document.querySelector('#movie_player video, video'); return v ? v.currentTime : -1; })()") or -1
        blurs = sess.js("window.__ytBlurs") or 0
        stripe_info = _informational_stripe_check(sess, work_dir, "youtube_live")
        ok = (t2 > t1 and t2 > 0.2) and (blurs <= 2)
        return ok, f"search={clicked_search} res={clicked_res} t1={t1} t2={t2} blurs={blurs} {stripe_info}"

    if name == "bilibili_live":
        bili_url = os.environ.get("ECEF_TEST_BILIBILI_URL") or "https://www.bilibili.com/video/BV1GJ411x7h7"
        sess.open_url(bili_url, timeout=25.0)
        time.sleep(4.0)
        t1 = sess.js("(function(){ var v=document.querySelector('video'); return v ? v.currentTime : -1; })()") or -1
        time.sleep(2.5)
        t2 = sess.js("(function(){ var v=document.querySelector('video'); return v ? v.currentTime : -1; })()") or -1
        stripe_info = _informational_stripe_check(sess, work_dir, "bilibili_live")
        ok = (t2 > t1 and t2 > 0.2)
        return ok, f"t1={t1} t2={t2} {stripe_info}"

    if name == "meet_live":
        ff = None
        if not video10_busy():
            ff = subprocess.Popen(
                ["ffmpeg", "-nostdin", "-loglevel", "error", "-re",
                 "-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30",
                 "-pix_fmt", "yuyv422", "-c:v", "rawvideo", "-f", "v4l2", "/dev/video10"],
                start_new_session=True,
            )
            time.sleep(1.0)
        try:
            sess.eval_el("(setq cuj--yn-answer t)")
            sess.open_url("https://meet.google.com", timeout=20.0)
            time.sleep(2.5)
            sess.js("(function(){ window.__mBlurs=0; window.addEventListener('blur',()=>window.__mBlurs++); return 1; })()")
            rect = sess.js(
                "(function(){ for (const b of document.querySelectorAll('button')) { "
                "if (/new meeting/i.test(b.innerText||'')) { const r=b.getBoundingClientRect(); "
                "if (r.width>0 && r.height>0) return [Math.round(r.left+r.width/2), Math.round(r.top+r.height/2)]; } } return null; })()"
            )
            if not rect:
                url_now = sess.state().get("url", "")
                if any(h in url_now for h in ("workspace.google.com", "accounts.google.com")):
                    return True, f"SKIP unauthenticated Meet wall (url={url_now})"
                return False, f"New meeting button not found (url={url_now})"
            dpr = sess.js("window.devicePixelRatio") or 1.0
            sess.click_rel(int(rect[0] * dpr), int(rect[1] * dpr))
            time.sleep(0.8)
            blurs1 = sess.js("window.__mBlurs") or 0
            rect2 = sess.js(
                "(function(){ for (const el of document.querySelectorAll('li,[role=menuitem],button,span')) { "
                "if (/start an instant meeting/i.test(el.innerText||'')) { const r=el.getBoundingClientRect(); "
                "if (r.width>0 && r.height>0) return [Math.round(r.left+r.width/2), Math.round(r.top+r.height/2)]; } } return null; })()"
            )
            if not rect2:
                return False, f"instant meeting menu item not visible (blurs={blurs1})"
            sess.click_rel(int(rect2[0] * dpr), int(rect2[1] * dpr))
            time.sleep(3.5)
            url_after = sess.state().get("url", "")
            blurs2 = sess.js("window.__mBlurs") or 0
            landed = ("meet.google.com/" in url_after and url_after.rstrip("/") != "https://meet.google.com") or ("accounts.google.com" in url_after)
            ok = landed and (blurs2 <= 2)
            return ok, f"url={url_after} blurs={blurs1}->{blurs2}"
        finally:
            if ff:
                ff.terminate()
                try:
                    ff.wait(timeout=3)
                except Exception:
                    ff.kill()

    return False, f"unknown CUJ: {name}"


ALL_HERMETIC_CUJS = [
    "open_and_nav",
    "mouse_menus_dropdowns",
    "hints",
    "keyboard_scroll_inner",
    "text_input_copy_paste",
    "ime_input",
    "pickers_select_date",
    "file_upload_download",
    "find_and_zoom",
    "video_pixels_local",
    "audio_audible_mute",
    "camera_v4l2_pixels",
    "mic_tone_analyser",
    "screen_share",
    "notifications",
    "permissions_revoke",
    "fullscreen_esc_cg",
    "oauth_popup_close",
    "tab_buffer_switch",
]
LIVE_CUJS = ["youtube_live", "meet_live"]


def _display_active(disp: str) -> bool:
    env = os.environ.copy()
    env["DISPLAY"] = disp
    r = subprocess.run(["xdpyinfo"], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return r.returncode == 0


class _NullCtx:
    def __enter__(self):
        return self

    def __exit__(self, *_args):
        return False


class _RetryGpuX:
    def __init__(self, disp: str, geom: str):
        self.disp = disp
        self.geom = geom
        self._g = None

    def __enter__(self):
        last_exc = None
        for _ in range(2):
            g = GpuX(self.disp, self.geom)
            try:
                g.start()
                self._g = g
                return g
            except RuntimeError as exc:
                last_exc = exc
                g.stop()
                time.sleep(0.6)
        raise last_exc

    def __exit__(self, *args):
        if self._g:
            self._g.stop()
        return False


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--engine", choices=["ecef"], default="ecef")
    ap.add_argument("--wm", choices=["none", "xfwm4", "mutter-like", "exwm", "ewm", "ewm-pgtk", "ewm-pwayl"], default="xfwm4")
    ap.add_argument("--hidpi", type=int, choices=[1, 2], default=1)
    ap.add_argument("--display", default=":135")
    ap.add_argument("--emacs", default=str(DEFAULT_EMACS))
    ap.add_argument("--include-live", action="store_true", help="Include live-network YouTube & Meet CUJs")
    ap.add_argument("--slos", action="store_true", help="Also run cujs.json SLO benchmarks")
    ap.add_argument("--cuj", nargs="*", help="Specific CUJs to run")
    ap.add_argument("--json", default="", help="Write JSON results to path")
    args = ap.parse_args()

    work = Path(tempfile.mkdtemp(prefix=f"ecef-cuj-{args.engine}-"))
    srv = None
    try:
        page_dir = work / "pages"
        write_fixtures(page_dir)
        # Reuse tests/video_pixels.py clip generator for pattern.webm (with 8-bit frame barcode!)
        vp_res = video_pixels.generate_clip("vp9-1080p", page_dir, {"libvpx-vp9"})
        if vp_res.get("status") == "ok":
            shutil.move(vp_res["path"], page_dir / "pattern.webm")
        srv = FixtureServer(page_dir)
        if args.wm in ("ewm", "ewm-pgtk", "ewm-pwayl"):
            variants = ["pgtk", "pwayl"] if args.wm == "ewm" else [args.wm.split("-", 1)[1]]
            results = []
            em_override = "" if args.emacs == str(DEFAULT_EMACS) else args.emacs
            for var in variants:
                results.extend(
                    ewm_cuj.run_ewm_suite(
                        args.engine, var, srv.base_url, work,
                        IsolatedAudio(), video_pixels, record_audio_rms_and_440,
                        emacs_override=em_override,
                    )
                )
            n_pass = sum(1 for r in results if r["status"] == "PASS")
            n_skip = sum(1 for r in results if r["status"] == "SKIP")
            n_fail = sum(1 for r in results if r["status"] == "FAIL")
            print(f"\nCUJ Summary ({args.engine}, wm={args.wm}, scale=1): {n_pass} PASS, {n_skip} SKIP, {n_fail} FAIL", flush=True)
            if args.json:
                Path(args.json).parent.mkdir(parents=True, exist_ok=True)
                Path(args.json).write_text(json.dumps({
                    "engine": args.engine, "wm": args.wm, "hidpi": 1, "results": results,
                }, indent=2) + "\n")
            if n_fail == 0 and n_pass == 0 and n_skip > 0:
                return 77
            return 0 if n_fail == 0 else 1

        disp = validate_display(args.display)
        cujs = args.cuj if args.cuj else (ALL_HERMETIC_CUJS + (LIVE_CUJS if args.include_live else []))
        geom = "2560x1600" if args.hidpi == 2 else "1280x1024"

        audio = IsolatedAudio()
        extra_env = audio.start()
        results = []
        slo_evals = []
        try:
            disp_ctx = _NullCtx() if _display_active(disp) else _RetryGpuX(disp, geom)
            with disp_ctx:
                non_ime_cujs = [c for c in cujs if c != "ime_input"]
                if non_ime_cujs or args.slos:
                    sess = CujSession(args.engine, disp, args.wm, args.hidpi, Path(args.emacs), work / "main", extra_env)
                    try:
                        sess.start(f"{srv.base_url}/page1.html", search_tmpl=f"{srv.base_url}/search.html?q=%s")
                        if args.hidpi == 2:
                            sess.open_url(f"{srv.base_url}/page1.html?hidpi=1", wait_title="CUJ Page One")
                            dpr = 1.0
                            for _ in range(30):
                                dpr = sess.js("window.devicePixelRatio") or 1.0
                                if dpr >= 1.5:
                                    break
                                time.sleep(0.1)
                            ok_dpr = dpr >= 1.5
                            print(f"[{'PASS' if ok_dpr else 'FAIL'}] {args.engine}/{args.wm}/scale2 hidpi_dpr                ( 0.1s) dpr={dpr}", flush=True)
                            results.append({"cuj": "hidpi_dpr", "engine": args.engine, "wm": args.wm, "hidpi": 2,
                                            "status": "PASS" if ok_dpr else "FAIL", "dur": 0.1, "detail": f"dpr={dpr}"})
                        for name in non_ime_cujs:
                            t0 = time.monotonic()
                            try:
                                ok, detail = run_cuj(name, sess, srv.base_url, work, audio)
                            except Exception as exc:
                                ok, detail = False, f"exception: {exc}"
                            dur = round(time.monotonic() - t0, 2)
                            status = "SKIP" if detail.startswith("SKIP ") else ("PASS" if ok else "FAIL")
                            print(f"[{status}] {args.engine}/{args.wm}/scale{args.hidpi} {name:<24} ({dur:4.1f}s) {detail}", flush=True)
                            results.append({
                                "cuj": name, "engine": args.engine, "wm": args.wm,
                                "hidpi": args.hidpi, "status": status, "dur": dur, "detail": detail,
                            })
                        if args.slos:
                            _, slo_evals = slos.measure_slos(sess, srv.base_url, work)
                            for e in slo_evals:
                                st_s = e.get("status") or ("PASS" if e["meets_slo"] else "FAIL")
                                note = f" [{e['note']}]" if e.get("note") else ""
                                print(f"[{st_s}] {args.engine}/{args.wm}/scale{args.hidpi} slo:{e['cuj']}/{e['metric']:<26} "
                                      f"actual={e['actual']}{e['unit']} ({e['op']} {e['limit_used']}{e['unit']}){note}", flush=True)
                                results.append({
                                    "cuj": f"slo:{e['cuj']}/{e['metric']}", "engine": args.engine,
                                    "wm": args.wm, "hidpi": args.hidpi, "status": st_s,
                                    "dur": 0.0, "detail": f"actual={e['actual']} target={e['target']} limit={e['limit_used']} {e['unit']} {e.get('note', '')}".strip(),
                                })
                    finally:
                        sess.stop()
                if "ime_input" in cujs:
                    t0 = time.monotonic()
                    try:
                        ok, detail = run_ime_cuj(args.engine, disp, args.wm, args.hidpi, Path(args.emacs), srv.base_url, work)
                    except Exception as exc:
                        ok, detail = False, f"exception: {exc}"
                    dur = round(time.monotonic() - t0, 2)
                    status = "SKIP" if detail.startswith("SKIP ") else ("PASS" if ok else "FAIL")
                    print(f"[{status}] {args.engine}/{args.wm}/scale{args.hidpi} {'ime_input':<24} ({dur:4.1f}s) {detail}", flush=True)
                    results.append({
                        "cuj": "ime_input", "engine": args.engine, "wm": args.wm,
                        "hidpi": args.hidpi, "status": status, "dur": dur, "detail": detail,
                    })
        finally:
            audio.stop()
    finally:
        if srv is not None:
            srv.stop()
        shutil.rmtree(work, ignore_errors=True)

    n_pass = sum(1 for r in results if r["status"] == "PASS")
    n_skip = sum(1 for r in results if r["status"] == "SKIP")
    n_fail = sum(1 for r in results if r["status"] == "FAIL")
    print(f"\nCUJ Summary ({args.engine}, wm={args.wm}, scale={args.hidpi}): {n_pass} PASS, {n_skip} SKIP, {n_fail} FAIL", flush=True)
    if args.json:
        Path(args.json).parent.mkdir(parents=True, exist_ok=True)
        Path(args.json).write_text(json.dumps({
            "engine": args.engine, "wm": args.wm, "hidpi": args.hidpi,
            "results": results, "slos": slo_evals,
        }, indent=2) + "\n")
    return 0 if n_fail == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
