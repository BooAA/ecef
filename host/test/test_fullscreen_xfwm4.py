#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""End-to-end HTML5 fullscreen test in reparent mode under a real WM (xfwm4).

Verifies:
1. Entering HTML5 fullscreen covers the entire monitor (pixel-checks bottom rows
   to prove there is no 18-36 px white Emacs echo-area/minibuffer strip).
2. Pressing C-g ONCE while in insert mode during fullscreen exits BOTH insert
   mode and HTML5 fullscreen and restores the exact pre-fullscreen frame size.
3. Pressing Escape exits HTML5 fullscreen and restores the frame size.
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

HTML = b"""<!doctype html><html><head><title>DarkFS</title>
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


def main():
    disp = os.environ.get("ECEF_TEST_DISPLAY", ":125")
    wm_mode = os.environ.get("ECEF_TEST_WM", "xfwm4")  # "xfwm4" or "gnome-shell" (gpu_x's built-in WM)
    repeat = int(os.environ.get("ECEF_TEST_REPEAT", "1"))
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

    with GpuX(disp, "1280x900"):
        env = os.environ.copy()
        env["DISPLAY"] = disp
        env.pop("WAYLAND_DISPLAY", None)
        wm = None
        if wm_mode == "xfwm4":
            wm = subprocess.Popen(
                ["xfwm4", "--compositor=off"],
                env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            )
            time.sleep(0.8)
        try:
            for it in range(1, repeat + 1):
                tmp = tempfile.TemporaryDirectory(prefix="ecef-fs-wm-")
                sock = os.path.join(tmp.name, "emacs-srv")
                run_env = env.copy()
                run_env["XDG_CACHE_HOME"] = os.path.join(tmp.name, "xdg-cache")
                run_env["XDG_STATE_HOME"] = os.path.join(tmp.name, "xdg-state")
                os.makedirs(run_env["XDG_CACHE_HOME"], exist_ok=True)
                os.makedirs(run_env["XDG_STATE_HOME"], exist_ok=True)

                def eclient(expr: str) -> str:
                    return subprocess.check_output(
                        [emacsclient_bin, "-s", sock, "--eval", expr], text=True, timeout=15
                    ).strip()

                def xdo(env_, *args):
                    subprocess.run(["xdotool", *args], env=env_, check=True, timeout=10)

                em = subprocess.Popen(
                    [
                        emacs_bin, "-Q",
                        "--eval", f"(setq server-name {json.dumps(sock)})",
                        "--eval", "(server-start)",
                        "--eval", f"(add-to-list 'load-path {json.dumps(os.path.join(ECEF_ROOT, 'lisp'))})",
                        "--eval", f"(setq ecef-module-file {json.dumps(mod_path)})",
                        "--eval", f"(setq ecef-host-program {json.dumps(host_path)})",
                        "--eval", "(require 'ecef)",
                        "--eval", "(set-frame-size (selected-frame) 800 600 t)",
                        "--eval", f"(ecef {json.dumps(url)})",
                    ],
                    env=run_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                )
                try:
                    for _ in range(100):
                        if os.path.exists(sock):
                            break
                        time.sleep(0.1)
                    for _ in range(100):
                        if "DarkFS" in eclient("(with-current-buffer (car (hash-table-values ecef--views)) ecef--title)"):
                            break
                        time.sleep(0.15)
                    time.sleep(0.5)
                    sz0 = json.loads(
                        eclient("(let ((f (selected-frame))) (json-serialize (list :w (frame-text-width f) :h (frame-text-height f))))")
                        .strip('" ').replace('\\"', '"')
                    )
                    xid = int(eclient("(with-current-buffer (car (hash-table-values ecef--views)) ecef--xid)"))

                    # 1. Enter fullscreen in insert mode; verify bottom rows are dark page pixels (no echo-area strip)
                    eclient("(with-current-buffer (car (hash-table-values ecef--views)) (ecef-insert-mode))")
                    time.sleep(0.2)
                    xdo(run_env, "mousemove", "--window", hex(xid), "80", "45", "click", "1")
                    for _ in range(50):
                        if eclient("(with-current-buffer (car (hash-table-values ecef--views)) (not (null ecef--fullscreen-state)))") == "t":
                            break
                        time.sleep(0.1)
                    # Wait for event-driven placement to reach bottom of screen
                    rgb_bot = (255, 255, 255)
                    for _ in range(40):
                        rgb_bot = sample_root_rgb(disp, 640, 895)
                        if rgb_bot[0] < 40 and rgb_bot[1] < 60 and rgb_bot[2] < 80:
                            break
                        time.sleep(0.1)
                    assert rgb_bot[0] < 40 and rgb_bot[1] < 60 and rgb_bot[2] < 80, (
                        f"[{wm_mode} #{it}] Bottom echo-area strip detected at y=895: {rgb_bot}"
                    )

                    # 2. Single C-g in insert mode exits BOTH insert mode AND fullscreen + restores frame size
                    xdo(run_env, "key", "ctrl+g")
                    st = ""
                    for _ in range(50):
                        st = eclient("(with-current-buffer (car (hash-table-values ecef--views)) (format \"%S\" (list :ins ecef--insert :fs (not (null ecef--fullscreen-state)))))")
                        if ":ins nil :fs nil" in st:
                            break
                        time.sleep(0.1)
                    sz1 = {}
                    for _ in range(30):
                        sz1 = json.loads(
                            eclient("(let ((f (selected-frame))) (json-serialize (list :w (frame-text-width f) :h (frame-text-height f))))")
                            .strip('" ').replace('\\"', '"')
                        )
                        if abs(sz1["w"] - sz0["w"]) <= 4 and abs(sz1["h"] - sz0["h"]) <= 4:
                            break
                        time.sleep(0.1)
                    assert ":ins nil :fs nil" in st, f"[{wm_mode} #{it}] 1x C-g did not exit both: {st}"
                    assert abs(sz1["w"] - sz0["w"]) <= 4 and abs(sz1["h"] - sz0["h"]) <= 4, (
                        f"[{wm_mode} #{it}] Frame size not restored after C-g: {sz0} -> {sz1}"
                    )

                    # 3. Re-enter fullscreen and exit with Escape
                    eclient("(with-current-buffer (car (hash-table-values ecef--views)) (ecef-insert-mode))")
                    time.sleep(0.2)
                    xdo(run_env, "mousemove", "--window", hex(xid), "80", "45", "click", "1")
                    for _ in range(50):
                        if eclient("(with-current-buffer (car (hash-table-values ecef--views)) (not (null ecef--fullscreen-state)))") == "t":
                            break
                        time.sleep(0.1)
                    time.sleep(0.4)
                    xdo(run_env, "key", "Escape")
                    st2 = ""
                    for _ in range(50):
                        st2 = eclient("(with-current-buffer (car (hash-table-values ecef--views)) (format \"%S\" (list :fs (not (null ecef--fullscreen-state)))))")
                        if ":fs nil" in st2:
                            break
                        time.sleep(0.1)
                    sz2 = {}
                    for _ in range(30):
                        sz2 = json.loads(
                            eclient("(let ((f (selected-frame))) (json-serialize (list :w (frame-text-width f) :h (frame-text-height f))))")
                            .strip('" ').replace('\\"', '"')
                        )
                        if abs(sz2["w"] - sz0["w"]) <= 4 and abs(sz2["h"] - sz0["h"]) <= 4:
                            break
                        time.sleep(0.1)
                    assert ":fs nil" in st2, f"[{wm_mode} #{it}] Escape did not exit fullscreen: {st2}"
                    assert abs(sz2["w"] - sz0["w"]) <= 4 and abs(sz2["h"] - sz0["h"]) <= 4, (
                        f"[{wm_mode} #{it}] Frame size not restored after Escape: {sz0} -> {sz2}"
                    )
                    print(f"[PASS] {wm_mode} #{it}/{repeat}: rgb_bot={rgb_bot}, restored={sz1}=={sz0}", flush=True)
                finally:
                    em.terminate()
                    try:
                        em.wait(timeout=3)
                    except Exception:
                        em.kill()
                    tmp.cleanup()
        finally:
            if wm is not None:
                wm.terminate()
                try:
                    wm.wait(timeout=3)
                except Exception:
                    wm.kill()
            srv.shutdown()


if __name__ == "__main__":
    main()
