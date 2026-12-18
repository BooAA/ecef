#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""End-to-end HTML5 fullscreen test under real EXWM.

Verifies:
1. Entering HTML5 fullscreen under EXWM covers the full monitor (1280x900,
   pixel-checks bottom row y=895 to prove no mode-line/echo-area strip).
2. Pressing C-g ONCE in EXWM char-mode during fullscreen exits BOTH char-mode
   and HTML5/EXWM fullscreen and restores tiled window geometry.
3. Pressing Escape exits HTML5/EXWM fullscreen and restores tiled geometry.
"""

import ctypes
import http.server
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ECEF_ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
sys.path.insert(0, os.path.join(ECEF_ROOT, "tests"))

from gpu_x import GpuX  # noqa: E402

HTML = b"""<!doctype html><html><head><title>DarkFS-EXWM</title>
<style>html,body{margin:0;padding:0;width:100%;height:100%;background:#102030;overflow:hidden;}
button{position:fixed;left:20px;top:20px;width:160px;height:60px;background:#102030;color:#fff;border:0;}</style>
</head><body>
<button id="fs" onclick="document.documentElement.requestFullscreen()">FS</button>
</body></html>"""


class _Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.send_header("Content-Length", str(len(HTML)))
        self.end_headers()
        self.wfile.write(HTML)

    def log_message(self, *args):
        pass


def _find_emacsclient(emacs_bin: str) -> str:
    cands = [
        os.path.join(os.path.dirname(os.path.dirname(emacs_bin)), "lib-src", "emacsclient"),
        os.path.join(os.path.dirname(emacs_bin), "emacsclient"),
        shutil.which("emacsclient") or "emacsclient",
    ]
    for c in cands:
        if c and os.path.isfile(c) and os.access(c, os.X_OK):
            return c
    return cands[-1]


def sample_root_rgb(disp: str, x: int, y: int):
    lib = ctypes.CDLL("libX11.so.6")
    lib.XOpenDisplay.restype = ctypes.c_void_p
    lib.XOpenDisplay.argtypes = [ctypes.c_char_p]
    lib.XDefaultScreen.argtypes = [ctypes.c_void_p]
    lib.XRootWindow.restype = ctypes.c_ulong
    lib.XRootWindow.argtypes = [ctypes.c_void_p, ctypes.c_int]
    lib.XGetImage.restype = ctypes.c_void_p
    lib.XGetImage.argtypes = [
        ctypes.c_void_p, ctypes.c_ulong, ctypes.c_int, ctypes.c_int,
        ctypes.c_uint, ctypes.c_uint, ctypes.c_ulong, ctypes.c_int,
    ]
    lib.XGetPixel.restype = ctypes.c_ulong
    lib.XGetPixel.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_int]
    lib.XDestroyImage.argtypes = [ctypes.c_void_p]
    lib.XCloseDisplay.argtypes = [ctypes.c_void_p]

    dpy = lib.XOpenDisplay(disp.encode())
    assert dpy, f"XOpenDisplay({disp}) failed"
    try:
        scr = lib.XDefaultScreen(dpy)
        root = lib.XRootWindow(dpy, scr)
        img = lib.XGetImage(dpy, root, x, y, 1, 1, 0xFFFFFFFF, 2)
        assert img, "XGetImage failed"
        px = lib.XGetPixel(img, 0, 0)
        lib.XDestroyImage(img)
        return ((px >> 16) & 0xFF, (px >> 8) & 0xFF, px & 0xFF)
    finally:
        lib.XCloseDisplay(dpy)


def x11_get_geom(disp: str, xid: int):
    lib = ctypes.CDLL("libX11.so.6")
    lib.XOpenDisplay.restype = ctypes.c_void_p
    lib.XOpenDisplay.argtypes = [ctypes.c_char_p]
    lib.XGetGeometry.argtypes = [
        ctypes.c_void_p, ctypes.c_ulong,
        ctypes.POINTER(ctypes.c_ulong),
        ctypes.POINTER(ctypes.c_int), ctypes.POINTER(ctypes.c_int),
        ctypes.POINTER(ctypes.c_uint), ctypes.POINTER(ctypes.c_uint),
        ctypes.POINTER(ctypes.c_uint), ctypes.POINTER(ctypes.c_uint),
    ]
    lib.XCloseDisplay.argtypes = [ctypes.c_void_p]
    dpy = lib.XOpenDisplay(disp.encode())
    assert dpy, f"XOpenDisplay({disp}) failed"
    try:
        root = ctypes.c_ulong()
        x, y = ctypes.c_int(), ctypes.c_int()
        w, h, bw, depth = ctypes.c_uint(), ctypes.c_uint(), ctypes.c_uint(), ctypes.c_uint()
        ok = lib.XGetGeometry(
            dpy, xid, ctypes.byref(root), ctypes.byref(x), ctypes.byref(y),
            ctypes.byref(w), ctypes.byref(h), ctypes.byref(bw), ctypes.byref(depth),
        )
        assert ok, f"XGetGeometry failed for {hex(xid)}"
        return (x.value, y.value, w.value, h.value)
    finally:
        lib.XCloseDisplay(dpy)


def find_exwm_dirs():
    home = os.path.expanduser("~")
    cands = [
        os.environ.get("ECEF_TEST_ELPA", ""),
        os.path.join(home, ".cache", "ecef-test-elpa"),
    ]
    exwm_dir = xelb_dir = None
    for elpa in cands:
        if not elpa or not os.path.isdir(elpa):
            continue
        for name in sorted(os.listdir(elpa)):
            full = os.path.join(elpa, name)
            if os.path.isdir(full):
                if name.startswith("exwm-"):
                    exwm_dir = full
                elif name.startswith("xelb-"):
                    xelb_dir = full
        if exwm_dir and xelb_dir:
            break
    return exwm_dir, xelb_dir


def main():
    exwm_dir, xelb_dir = find_exwm_dirs()
    if not (exwm_dir and xelb_dir):
        print("SKIP: EXWM/XELB not found in ECEF_TEST_ELPA or ~/.cache/ecef-test-elpa")
        sys.exit(77)

    disp = os.environ.get("ECEF_TEST_DISPLAY", ":125")
    cand_emacs = os.path.abspath(os.path.join(ECEF_ROOT, "..", "build-notk", "src", "emacs"))
    default_emacs = cand_emacs if os.path.isfile(cand_emacs) else (shutil.which("emacs") or cand_emacs)
    emacs_bin = os.environ.get("ECEF_TEST_EMACS", default_emacs)
    emacsclient_bin = _find_emacsclient(emacs_bin)
    mod_path = os.environ.get(
        "ECEF_TEST_MODULE", os.path.join(ECEF_ROOT, "build", "module", "ecef-module.so")
    )
    host_path = os.environ.get(
        "ECEF_TEST_HOST", os.path.join(ECEF_ROOT, "build", "host", "ecef-host")
    )

    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), _Handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    url = f"http://127.0.0.1:{srv.server_address[1]}/dark.html"

    tmp = tempfile.TemporaryDirectory(prefix="ecef-fs-exwm-")
    sock = os.path.join(tmp.name, "emacs-srv")

    def eclient(expr: str) -> str:
        return subprocess.check_output(
            [emacsclient_bin, "-s", sock, "--eval", expr], text=True, timeout=15
        ).strip()

    def xdo(env, *args):
        subprocess.run(["xdotool", *args], env=env, check=True, timeout=10)

    # Note: GpuX starts headless gnome-shell + rootful Xwayland; Xwayland itself
    # has NO X11 WM until one connects, so EXWM becomes the X11 window manager!
    with GpuX(disp, "1280x900"):
        env = os.environ.copy()
        env["DISPLAY"] = disp
        env.pop("WAYLAND_DISPLAY", None)
        env["XDG_CACHE_HOME"] = os.path.join(tmp.name, "xdg-cache")
        env["XDG_STATE_HOME"] = os.path.join(tmp.name, "xdg-state")
        os.makedirs(env["XDG_CACHE_HOME"], exist_ok=True)
        os.makedirs(env["XDG_STATE_HOME"], exist_ok=True)
        em = subprocess.Popen(
            [
                emacs_bin, "-Q",
                "--eval", f"(setq server-name {json.dumps(sock)})",
                "--eval", "(server-start)",
                "--eval", f"(add-to-list 'load-path {json.dumps(xelb_dir)})",
                "--eval", f"(add-to-list 'load-path {json.dumps(exwm_dir)})",
                "--eval", f"(add-to-list 'load-path {json.dumps(os.path.join(ECEF_ROOT, 'lisp'))})",
                "--eval", "(require 'exwm)",
                "--eval", "(exwm-wm-mode 1)",
                "--eval", f"(setq ecef-module-file {json.dumps(mod_path)})",
                "--eval", f"(setq ecef-host-program {json.dumps(host_path)})",
                "--eval", "(require 'ecef)",
            ],
            env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        try:
            for _ in range(100):
                if os.path.exists(sock):
                    break
                time.sleep(0.1)
            # Wait for EXWM to finish window-setup-hook init
            for _ in range(100):
                if eclient("(and (bound-and-true-p exwm--connection) t)") == "t":
                    break
                time.sleep(0.1)
            eclient("(split-window-right)")
            eclient(f"(ecef {json.dumps(url)})")
            # Wait for EXWM pairing (exwm-mode + ecef-page-mode + DarkFS-EXWM title)
            ready = "nil"
            for _ in range(120):
                ready = eclient(
                    "(let ((b (car (hash-table-values ecef--views))))"
                    "  (and (buffer-live-p b)"
                    "       (with-current-buffer b"
                    "         (and (derived-mode-p 'exwm-mode)"
                    "              (bound-and-true-p ecef-page-mode)"
                    "              (equal ecef--title \"DarkFS-EXWM\")"
                    "              (integerp exwm--id)))))"
                )
                if ready == "t":
                    break
                time.sleep(0.15)
            assert ready == "t", "EXWM buffer did not pair with ecef view"
            time.sleep(0.5)

            xid = int(eclient("(with-current-buffer (car (hash-table-values ecef--views)) exwm--id)"))
            g0 = x11_get_geom(disp, xid)
            assert g0[2] < 900, f"Expected tiled pre-fullscreen EXWM window, got {g0}"

            # 1. Enter char-mode, click FS button -> verify full 1280x900 + dark bottom row
            eclient("(with-current-buffer (car (hash-table-values ecef--views)) (ecef-insert-mode))")
            time.sleep(0.25)
            xdo(env, "mousemove", "--window", hex(xid), "80", "45", "click", "1")
            st = "nil"
            for _ in range(50):
                st = eclient(
                    "(with-current-buffer (car (hash-table-values ecef--views))"
                    "  (and (eq ecef--fullscreen-state 'toplevel) (exwm-layout--fullscreen-p) t))"
                )
                if st == "t":
                    break
                time.sleep(0.1)
            assert st == "t", "EXWM did not enter fullscreen"

            g_fs = g0
            rgb_bot = (255, 255, 255)
            for _ in range(40):
                g_fs = x11_get_geom(disp, xid)
                rgb_bot = sample_root_rgb(disp, 640, 895)
                if g_fs[2] == 1280 and g_fs[3] == 900 and rgb_bot[0] < 40 and rgb_bot[1] < 60 and rgb_bot[2] < 80:
                    break
                time.sleep(0.1)
            assert g_fs[2] == 1280 and g_fs[3] == 900, f"EXWM fullscreen geom not 1280x900: {g_fs}"
            assert rgb_bot[0] < 40 and rgb_bot[1] < 60 and rgb_bot[2] < 80, f"EXWM bottom strip: {rgb_bot}"

            # 2. Single C-g in char-mode exits BOTH char-mode AND fullscreen + restores tiled geom
            xdo(env, "key", "ctrl+g")
            st1 = ""
            for _ in range(50):
                st1 = eclient(
                    "(with-current-buffer (car (hash-table-values ecef--views))"
                    "  (format \"%S\" (list :mode exwm--input-mode :fs ecef--fullscreen-state :exwm-fs (and (exwm-layout--fullscreen-p) t))))"
                )
                if ":mode line-mode :fs nil :exwm-fs nil" in st1:
                    break
                time.sleep(0.1)
            assert ":mode line-mode :fs nil :exwm-fs nil" in st1, f"1x C-g in char-mode failed: {st1}"
            g1 = g_fs
            for _ in range(30):
                g1 = x11_get_geom(disp, xid)
                if abs(g1[2] - g0[2]) <= 4 and abs(g1[3] - g0[3]) <= 4:
                    break
                time.sleep(0.1)
            assert abs(g1[2] - g0[2]) <= 4 and abs(g1[3] - g0[3]) <= 4, f"EXWM geom not restored after C-g: {g0} -> {g1}"

            # 3. Re-enter fullscreen and exit with Escape
            eclient("(with-current-buffer (car (hash-table-values ecef--views)) (ecef-insert-mode))")
            time.sleep(0.25)
            xdo(env, "mousemove", "--window", hex(xid), "80", "45", "click", "1")
            for _ in range(50):
                if eclient("(with-current-buffer (car (hash-table-values ecef--views)) (and (eq ecef--fullscreen-state 'toplevel) (exwm-layout--fullscreen-p) t))") == "t":
                    break
                time.sleep(0.1)
            time.sleep(0.3)
            xdo(env, "key", "Escape")
            st2 = ""
            for _ in range(50):
                st2 = eclient(
                    "(with-current-buffer (car (hash-table-values ecef--views))"
                    "  (format \"%S\" (list :fs ecef--fullscreen-state :exwm-fs (and (exwm-layout--fullscreen-p) t))))"
                )
                if ":fs nil :exwm-fs nil" in st2:
                    break
                time.sleep(0.1)
            assert ":fs nil :exwm-fs nil" in st2, f"Escape in EXWM failed: {st2}"
            g2 = g_fs
            for _ in range(30):
                g2 = x11_get_geom(disp, xid)
                if abs(g2[2] - g0[2]) <= 4 and abs(g2[3] - g0[3]) <= 4:
                    break
                time.sleep(0.1)
            assert abs(g2[2] - g0[2]) <= 4 and abs(g2[3] - g0[3]) <= 4, f"EXWM geom not restored after Escape: {g0} -> {g2}"
            print(f"[PASS] EXWM fullscreen e2e (fs={g_fs}, rgb_bot={rgb_bot}, tiled={g0}=={g1}=={g2})")
        finally:
            em.terminate()
            try:
                em.wait(timeout=3)
            except Exception:
                em.kill()
            srv.shutdown()
            tmp.cleanup()


if __name__ == "__main__":
    main()
