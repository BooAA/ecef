#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Self-contained Wayland ScreenCast Portal E2E verification for ecef-host.

Verifies against real headless gnome-shell + PipeWire + WirePlumber +
xdg-desktop-portal + xdg-desktop-portal-gnome (and xdg-desktop-portal-gtk
for the negative case):

  Case A1 (native --wayland):
    Real xdg-desktop-portal + xdg-desktop-portal-gnome (GTK4 dialog driven via
    org.gnome.Mutter.RemoteDesktop) -> real PipeWire video frames with
    videoWidth > 0, videoHeight > 0, and expected #ff3b00 pixels.
  Case A2 (X11-under-Xwayland on a private display with WAYLAND_DISPLAY + XDG_SESSION_TYPE=wayland):
    Same real portal + PipeWire capture -> real video frames with expected #ff3b00 pixels.
  Case B1 (negative repro, native --wayland):
    xdg-desktop-portal + xdg-desktop-portal-gtk ONLY (no ScreenCast backend) ->
    getDisplayMedia rejects with NotAllowedError, no desktop_media prompt,
    emits ECEF_EVT_UI_REQUEST(kind="desktop_media_unavailable", message, detail)
    and ECEF_EVT_CONSOLE(level="error").
  Case B2 (negative repro, X11-under-Xwayland on a private display):
    Same negative assertions under Xwayland.

Hard isolation:
  - Everything lives under a per-run /tmp/ecef-portal-e2e-XXXXXX temp dir.
  - Overrides HOME, XDG_CONFIG_HOME, XDG_DATA_HOME, XDG_CACHE_HOME,
    XDG_STATE_HOME, XDG_RUNTIME_DIR, GSETTINGS_BACKEND=memory,
    MESA_SHADER_CACHE_DIR, and DBUS_SESSION_BUS_ADDRESS (via dbus-run-session
    with an isolated bus.conf).
  - Uses only a private X display in :190-:199; never touches the user's live
    desktop display or ambient $DISPLAY.
  - Tracks and cleans up every child PID/pgid; never calls pkill or killall.
  - Built-in Home-Hygiene Guard snapshots real ~/.config, ~/.local/share,
    ~/.local/state, and ~/.cache (top 2 levels) before and after and fails if
    anything changed.
"""

import argparse
import ctypes
import http.server
import json
import os
import select
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import test_isolation  # noqa: E402

# Wire constants matching protocol/ecef_proto.h
ECEF_HEADER_FMT = "<IHHII"
ECEF_HEADER_SIZE = 16

ECEF_MSG_HELLO = 1
ECEF_MSG_HELLO_REPLY = 2
ECEF_MSG_SHUTDOWN = 5

ECEF_CMD_CREATE_VIEW = 100
ECEF_CMD_DESTROY_VIEW = 101
ECEF_CMD_REPARENT = 102
ECEF_CMD_RESIZE = 103
ECEF_CMD_SET_VISIBLE = 104
ECEF_CMD_SET_FOCUS = 105
ECEF_CMD_EXEC_JS = 120
ECEF_CMD_UI_REPLY = 131
ECEF_CMD_CLICK = 136

ECEF_EVT_TITLE = 500
ECEF_EVT_LOAD_STATE = 503
ECEF_EVT_XWINDOW = 506
ECEF_EVT_JS_RESULT = 509
ECEF_EVT_UI_REQUEST = 511
ECEF_EVT_CONSOLE = 522

DEFAULT_HOST = os.environ.get(
    "ECEF_TEST_HOST",
    os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "build", "host", "ecef-host"),
)
DEFAULT_DISPLAY = ":198"

# Known concurrent background paths outside this script's control (live user
# desktop Chrome flushes its profile periodically; interactive shells update
# zoxide history; concurrent release gate writes under .cache/ecef/release-gate).
HOME_HYGIENE_IGNORE_PREFIXES = (
    ".cache/ecef/release-gate",
    ".config/google-chrome",
    ".cache/google-chrome",
    ".local/share/zoxide",
)

SHARE_HTML = """<!doctype html>
<html>
<head>
<meta charset="utf-8">
<title>ECEF_PORTAL_E2E_ORANGE</title>
<style>
  html, body {
    margin: 0; padding: 0; width: 100vw; height: 100vh;
    overflow: hidden; background: #ff3b00;
  }
  #sharebtn {
    position: fixed; top: 8px; left: 8px; width: 120px; height: 36px;
    background: #ff3b00; color: #ff3b00; border: none; cursor: pointer;
  }
  #dst {
    position: fixed; bottom: 0; right: 0; width: 64px; height: 48px;
    opacity: 0.01; pointer-events: none;
  }
</style>
</head>
<body>
<button id="sharebtn" onclick="window.startShare()">Share</button>
<video id="dst" autoplay muted playsinline></video>
<canvas id="probe" width="160" height="100" style="display:none;"></canvas>
<script>
(function() {
  const video = document.getElementById('dst');
  const canvas = document.getElementById('probe');
  const ctx = canvas.getContext('2d', { willReadFrequently: true });
  let stream = null, track = null, rvfcCount = 0, running = false;

  function onFrame() {
    rvfcCount++;
    if (running && video.requestVideoFrameCallback) {
      video.requestVideoFrameCallback(onFrame);
    }
  }

  window.stopShare = function() {
    running = false;
    if (stream) {
      try { for (const t of stream.getTracks()) t.stop(); } catch (e) {}
      stream = null;
    }
    if (video) {
      try { video.pause(); } catch (e) {}
      video.srcObject = null;
    }
    track = null;
    return true;
  };

  window.startShare = async function() {
    window.stopShare();
    rvfcCount = 0;
    const res = { done: false, ok: false, errName: '', errMsg: '' };
    window.__share = res;
    try {
      stream = await navigator.mediaDevices.getDisplayMedia({ video: true, audio: false });
      track = stream.getVideoTracks()[0] || null;
      video.srcObject = stream;
      await video.play();
      running = true;
      if (video.requestVideoFrameCallback) {
        video.requestVideoFrameCallback(onFrame);
      }
      const deadline = Date.now() + 12000;
      while (Date.now() < deadline) {
        if (video.videoWidth > 0 && video.videoHeight > 0 && rvfcCount >= 2) {
          break;
        }
        await new Promise(r => setTimeout(r, 50));
      }
      res.ok = true;
    } catch (e) {
      res.errName = (e && e.name) ? e.name : 'Error';
      res.errMsg = (e && e.message) ? e.message : String(e);
    } finally {
      res.done = true;
    }
  };

  window.__shareStats = function() {
    const W = canvas.width, H = canvas.height;
    const vw = video.videoWidth || 0;
    const vh = video.videoHeight || 0;
    const pbq = video.getVideoPlaybackQuality ? video.getVideoPlaybackQuality() : null;
    const pbFrames = pbq ? (pbq.totalVideoFrames || 0) : 0;
    const frameCount = Math.max(rvfcCount, pbFrames);
    const readyState = track ? track.readyState : 'none';
    let orange = 0, nonBlack = 0, sr = 0, sg = 0, sb = 0;
    const total = W * H;
    if (vw > 0 && vh > 0 && video.readyState >= 2) {
      ctx.drawImage(video, 0, 0, W, H);
      const data = ctx.getImageData(0, 0, W, H).data;
      for (let i = 0; i < data.length; i += 4) {
        const r = data[i], g = data[i + 1], b = data[i + 2];
        sr += r; sg += g; sb += b;
        if (r > 15 || g > 15 || b > 15) nonBlack++;
        // Target color #ff3b00 (255, 59, 0), allow YUV/sRGB tolerance
        if (r >= 200 && g >= 20 && g <= 110 && b <= 45) orange++;
      }
    }
    const pct = n => Math.round((n * 10000) / total) / 100;
    return {
      readyState,
      videoWidth: vw,
      videoHeight: vh,
      winWidth: window.innerWidth,
      winHeight: window.innerHeight,
      frameCount,
      rvfcCount,
      pbFrames,
      orangePct: pct(orange),
      nonBlackPct: pct(nonBlack),
      meanR: Math.round((sr / total) * 10) / 10,
      meanG: Math.round((sg / total) * 10) / 10,
      meanB: Math.round((sb / total) * 10) / 10,
    };
  };
})();
</script>
</body>
</html>
"""


def validate_display(disp: str) -> str:
    if not disp.startswith(":") or not disp[1:].isdigit():
        raise ValueError(f"Invalid display format: {disp!r}")
    num = int(disp[1:])
    if num in (0, 20) or not (190 <= num <= 199):
        raise ValueError(f"Display {disp!r} outside allowed private range (:190-:199)")
    amb = os.environ.get("DISPLAY", "").split(".")[0]
    if amb and amb == disp:
        raise ValueError(f"Refusing ambient DISPLAY {disp!r}")
    return disp


def snapshot_home(real_home: str) -> dict:
    """Snapshot (rel_path -> mtime_ns) for top 2 levels of real XDG home dirs."""
    snap = {}
    roots = (".config", ".local/share", ".local/state", ".cache")
    for rel_root in roots:
        base = os.path.join(real_home, rel_root)
        if not os.path.isdir(base):
            continue
        try:
            st = os.lstat(base)
            snap[rel_root] = st.st_mtime_ns
        except OSError:
            continue
        try:
            lvl1 = list(os.scandir(base))
        except OSError:
            continue
        for e1 in lvl1:
            r1 = f"{rel_root}/{e1.name}"
            if any(r1.startswith(p) for p in HOME_HYGIENE_IGNORE_PREFIXES):
                continue
            try:
                snap[r1] = e1.stat(follow_symlinks=False).st_mtime_ns
            except OSError:
                continue
            if e1.is_dir(follow_symlinks=False):
                try:
                    lvl2 = list(os.scandir(e1.path))
                except OSError:
                    continue
                for e2 in lvl2:
                    r2 = f"{r1}/{e2.name}"
                    if any(r2.startswith(p) for p in HOME_HYGIENE_IGNORE_PREFIXES):
                        continue
                    try:
                        snap[r2] = e2.stat(follow_symlinks=False).st_mtime_ns
                    except OSError:
                        continue
    return snap


def diff_home_snapshots(before: dict, after: dict) -> list:
    diffs = []
    for k in sorted(set(after) - set(before)):
        diffs.append(f"ADDED: ~/{k}")
    for k in sorted(set(before) - set(after)):
        diffs.append(f"REMOVED: ~/{k}")
    for k in sorted(set(before) & set(after)):
        if before[k] != after[k]:
            diffs.append(f"MODIFIED: ~/{k} (mtime {before[k]} -> {after[k]})")
    return diffs


class PageHandler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = SHARE_HTML.encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


class X11ParentWindow:
    """Minimal real X11 parent window using libX11 via ctypes."""

    def __init__(self, display_name: str, w: int = 1200, h: int = 740, x: int = 20, y: int = 20):
        self.lib = ctypes.CDLL("libX11.so.6")
        self.lib.XOpenDisplay.restype = ctypes.c_void_p
        self.lib.XOpenDisplay.argtypes = [ctypes.c_char_p]
        self.lib.XDefaultScreen.argtypes = [ctypes.c_void_p]
        self.lib.XRootWindow.restype = ctypes.c_ulong
        self.lib.XRootWindow.argtypes = [ctypes.c_void_p, ctypes.c_int]
        self.lib.XBlackPixel.restype = ctypes.c_ulong
        self.lib.XBlackPixel.argtypes = [ctypes.c_void_p, ctypes.c_int]
        self.lib.XWhitePixel.restype = ctypes.c_ulong
        self.lib.XWhitePixel.argtypes = [ctypes.c_void_p, ctypes.c_int]
        self.lib.XCreateSimpleWindow.restype = ctypes.c_ulong
        self.lib.XCreateSimpleWindow.argtypes = [
            ctypes.c_void_p, ctypes.c_ulong,
            ctypes.c_int, ctypes.c_int, ctypes.c_uint, ctypes.c_uint,
            ctypes.c_uint, ctypes.c_ulong, ctypes.c_ulong,
        ]
        self.lib.XSelectInput.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.c_long]
        self.lib.XMapWindow.argtypes = [ctypes.c_void_p, ctypes.c_ulong]
        self.lib.XDestroyWindow.argtypes = [ctypes.c_void_p, ctypes.c_ulong]
        self.lib.XSync.argtypes = [ctypes.c_void_p, ctypes.c_int]
        self.lib.XCloseDisplay.argtypes = [ctypes.c_void_p]

        self.dpy = self.lib.XOpenDisplay(display_name.encode())
        if not self.dpy:
            raise RuntimeError(f"XOpenDisplay({display_name}) failed")
        scr = self.lib.XDefaultScreen(self.dpy)
        root = self.lib.XRootWindow(self.dpy, scr)
        black = self.lib.XBlackPixel(self.dpy, scr)
        white = self.lib.XWhitePixel(self.dpy, scr)
        self.win = self.lib.XCreateSimpleWindow(self.dpy, root, x, y, w, h, 0, black, white)
        self.lib.XSelectInput(self.dpy, self.win, (1 << 0) | (1 << 17))
        self.lib.XMapWindow(self.dpy, self.win)
        self.lib.XSync(self.dpy, 0)

    def close(self):
        if self.win and self.dpy:
            self.lib.XDestroyWindow(self.dpy, self.win)
            self.lib.XSync(self.dpy, 0)
            self.win = 0
        if self.dpy:
            self.lib.XCloseDisplay(self.dpy)
            self.dpy = None


class HostClient:
    """Minimal ecef-host IPC client inheriting the already-isolated environment."""

    def __init__(self, host_bin: str, base_env: dict, log_path: str, wayland: bool, display: str = ""):
        self.sock_parent, sock_child = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
        env = base_env.copy()
        if wayland:
            env.pop("DISPLAY", None)
        else:
            env["DISPLAY"] = display

        child_fd = sock_child.fileno()
        os.set_inheritable(child_fd, True)
        cmd = [host_bin, "--fd", str(child_fd), "--ppid", str(os.getpid()), "--debug"]
        if wayland:
            cmd.append("--wayland")

        self._log_fh = open(log_path, "wb")
        self.proc = subprocess.Popen(
            cmd,
            pass_fds=(child_fd,),
            env=env,
            stdout=self._log_fh,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )
        sock_child.close()
        self.sock_parent.setblocking(False)
        self.rx_buf = bytearray()
        self.events = []

    def send(self, msg_type: int, view_id: int = 0, payload=None, serial: int = 0, flags: int = 0):
        data = b"" if payload is None else json.dumps(payload).encode("utf-8")
        hdr = struct.pack(ECEF_HEADER_FMT, len(data), msg_type, flags, view_id, serial)
        self.sock_parent.setblocking(True)
        self.sock_parent.sendall(hdr + data)
        self.sock_parent.setblocking(False)

    def _poll_once(self, timeout: float):
        r, _, _ = select.select([self.sock_parent], [], [], timeout)
        if not r:
            return
        try:
            chunk = self.sock_parent.recv(65536)
        except BlockingIOError:
            return
        if not chunk:
            raise EOFError("ecef-host closed IPC socket")
        self.rx_buf.extend(chunk)
        while len(self.rx_buf) >= ECEF_HEADER_SIZE:
            plen, mtype, flags, vid, serial = struct.unpack(ECEF_HEADER_FMT, self.rx_buf[:ECEF_HEADER_SIZE])
            if len(self.rx_buf) < ECEF_HEADER_SIZE + plen:
                break
            raw = bytes(self.rx_buf[ECEF_HEADER_SIZE:ECEF_HEADER_SIZE + plen])
            del self.rx_buf[:ECEF_HEADER_SIZE + plen]
            obj = json.loads(raw.decode("utf-8")) if raw else {}
            self.events.append((mtype, flags, vid, serial, obj))

    def wait_event(self, predicate, timeout: float = 15.0, start_idx: int = 0):
        deadline = time.monotonic() + timeout
        idx = start_idx
        while True:
            while idx < len(self.events):
                ev = self.events[idx]
                idx += 1
                if predicate(ev):
                    return ev
            rem = deadline - time.monotonic()
            if rem <= 0:
                raise TimeoutError(f"Timed out waiting for event; seen {len(self.events)} events")
            self._poll_once(min(0.1, rem))

    def drain(self, duration: float = 0.2):
        end = time.monotonic() + duration
        while time.monotonic() < end:
            self._poll_once(max(0.01, end - time.monotonic()))

    def exec_js(self, view_id: int, code: str, serial: int, timeout: float = 10.0):
        idx = len(self.events)
        self.send(ECEF_CMD_EXEC_JS, view_id, {"code": code, "world": 0}, serial=serial)
        ev = self.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == serial, timeout=timeout, start_idx=idx)
        return ev[4].get("value")

    def shutdown(self):
        try:
            self.send(ECEF_MSG_SHUTDOWN, 0, {})
            self.proc.wait(timeout=8)
        except Exception:
            pass
        self.close()

    def close(self):
        try:
            self.sock_parent.close()
        except OSError:
            pass
        if self.proc.poll() is None:
            try:
                os.killpg(self.proc.pid, signal.SIGTERM)
            except OSError:
                self.proc.terminate()
            try:
                self.proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                try:
                    os.killpg(self.proc.pid, signal.SIGKILL)
                except OSError:
                    self.proc.kill()
                self.proc.wait()
        try:
            self._log_fh.close()
        except OSError:
            pass


class ProcessGroupRig:
    """Tracks every spawned child process group and cleans them all up on exit."""

    def __init__(self, log_dir: str):
        self.log_dir = log_dir
        self.procs = []
        self.fhs = []

    def spawn(self, name: str, cmd: list, env: dict):
        fh = open(os.path.join(self.log_dir, f"{name}.log"), "wb")
        self.fhs.append(fh)
        p = subprocess.Popen(
            cmd,
            env=env,
            stdout=fh,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )
        self.procs.append((name, p))
        return p

    def cleanup(self):
        for _, p in reversed(self.procs):
            if p.poll() is None:
                try:
                    os.killpg(p.pid, signal.SIGTERM)
                except OSError:
                    try:
                        p.terminate()
                    except OSError:
                        pass
        deadline = time.monotonic() + 2.0
        for _, p in reversed(self.procs):
            rem = max(0.0, deadline - time.monotonic())
            if p.poll() is None:
                try:
                    p.wait(timeout=rem)
                except subprocess.TimeoutExpired:
                    pass
        for _, p in reversed(self.procs):
            if p.poll() is None:
                try:
                    os.killpg(p.pid, signal.SIGKILL)
                except OSError:
                    try:
                        p.kill()
                    except OSError:
                        pass
                try:
                    p.wait(timeout=1.0)
                except Exception:
                    pass
        for fh in self.fhs:
            try:
                fh.close()
            except OSError:
                pass


def accept_gnome_portal_dialog(stop_event: threading.Event, delay: float = 1.2):
    """Drive the real xdg-desktop-portal-gnome GTK4 ScreenCast dialog via Mutter RemoteDesktop.

    When Chromium calls ScreenCast.Start(), xdg-desktop-portal-gnome opens the
    centered 660x500 AdwWindow on the 1280x800 virtual monitor. Clicking the
    monitor tile at (640, 420) enables the _Share button, and Alt+S (with
    pointer-click fallback at (925, 175)) accepts the dialog.
    """
    import gi
    gi.require_version("Gio", "2.0")
    from gi.repository import Gio, GLib

    time.sleep(delay)
    if stop_event.is_set():
        return
    conn = Gio.bus_get_sync(Gio.BusType.SESSION, None)
    rd = Gio.DBusProxy.new_sync(
        conn, Gio.DBusProxyFlags.NONE, None,
        "org.gnome.Mutter.RemoteDesktop", "/org/gnome/Mutter/RemoteDesktop",
        "org.gnome.Mutter.RemoteDesktop", None,
    )
    sess_path = rd.call_sync("CreateSession", GLib.Variant("(b)", (False,)), 0, 5000, None).unpack()[0]
    sess = Gio.DBusProxy.new_sync(
        conn, Gio.DBusProxyFlags.NONE, None,
        "org.gnome.Mutter.RemoteDesktop", sess_path,
        "org.gnome.Mutter.RemoteDesktop.Session", None,
    )
    sess.call_sync("Start", None, 0, 5000, None)
    try:
        for attempt in range(3):
            if stop_event.is_set():
                break
            # Reset pointer to (0, 0), move to center of monitor preview (640, 420), click
            sess.call_sync("NotifyPointerMotionRelative", GLib.Variant("(dd)", (-2000.0, -2000.0)), 0, 2000, None)
            time.sleep(0.05)
            sess.call_sync("NotifyPointerMotionRelative", GLib.Variant("(dd)", (640.0, 420.0)), 0, 2000, None)
            time.sleep(0.08)
            sess.call_sync("NotifyPointerButton", GLib.Variant("(ib)", (0x110, True)), 0, 2000, None)
            time.sleep(0.05)
            sess.call_sync("NotifyPointerButton", GLib.Variant("(ib)", (0x110, False)), 0, 2000, None)
            time.sleep(0.25)

            # Press Alt+S (_Share mnemonic: KEY_LEFTALT=56, KEY_S=31)
            sess.call_sync("NotifyKeyboardKeycode", GLib.Variant("(ub)", (56, True)), 0, 2000, None)
            time.sleep(0.03)
            sess.call_sync("NotifyKeyboardKeycode", GLib.Variant("(ub)", (31, True)), 0, 2000, None)
            time.sleep(0.05)
            sess.call_sync("NotifyKeyboardKeycode", GLib.Variant("(ub)", (31, False)), 0, 2000, None)
            time.sleep(0.03)
            sess.call_sync("NotifyKeyboardKeycode", GLib.Variant("(ub)", (56, False)), 0, 2000, None)
            if stop_event.wait(1.5):
                break

            # Fallback: click Share button directly at top-right of centered 660x500 dialog
            sess.call_sync("NotifyPointerMotionRelative", GLib.Variant("(dd)", (-2000.0, -2000.0)), 0, 2000, None)
            time.sleep(0.05)
            sess.call_sync("NotifyPointerMotionRelative", GLib.Variant("(dd)", (925.0, 175.0)), 0, 2000, None)
            time.sleep(0.08)
            sess.call_sync("NotifyPointerButton", GLib.Variant("(ib)", (0x110, True)), 0, 2000, None)
            time.sleep(0.05)
            sess.call_sync("NotifyPointerButton", GLib.Variant("(ib)", (0x110, False)), 0, 2000, None)
            if stop_event.wait(1.0):
                break
    finally:
        try:
            sess.call_sync("Stop", None, 0, 2000, None)
        except Exception:
            pass


def wait_for_mutter_screencast(timeout: float = 15.0):
    import gi
    gi.require_version("Gio", "2.0")
    from gi.repository import Gio, GLib

    conn = Gio.bus_get_sync(Gio.BusType.SESSION, None)
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            r = conn.call_sync(
                "org.gnome.Mutter.ScreenCast", "/org/gnome/Mutter/ScreenCast",
                "org.freedesktop.DBus.Properties", "Get",
                GLib.Variant("(ss)", ("org.gnome.Mutter.ScreenCast", "Version")),
                None, 0, 2000, None,
            )
            return r.unpack()[0]
        except Exception:
            time.sleep(0.2)
    raise TimeoutError("Timed out waiting for org.gnome.Mutter.ScreenCast")


def wait_for_dbus_name(bus_name: str, timeout: float = 20.0):
    """Wait until BUS_NAME has an owner on the private session D-Bus."""
    import gi
    gi.require_version("Gio", "2.0")
    from gi.repository import Gio, GLib

    conn = Gio.bus_get_sync(Gio.BusType.SESSION, None)
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            owned = conn.call_sync(
                "org.freedesktop.DBus", "/org/freedesktop/DBus",
                "org.freedesktop.DBus", "NameHasOwner",
                GLib.Variant("(s)", (bus_name,)),
                None, 0, 2000, None,
            ).unpack()[0]
            if owned:
                return
        except Exception:
            pass
        time.sleep(0.1)
    raise TimeoutError(f"Timed out waiting for D-Bus name {bus_name!r}")


def wait_for_portal(expect_screencast: bool, timeout: float = 20.0):
    import gi
    gi.require_version("Gio", "2.0")
    from gi.repository import Gio, GLib

    conn = Gio.bus_get_sync(Gio.BusType.SESSION, None)
    deadline = time.monotonic() + timeout
    last_ver = None
    while time.monotonic() < deadline:
        try:
            owned = conn.call_sync(
                "org.freedesktop.DBus", "/org/freedesktop/DBus",
                "org.freedesktop.DBus", "NameHasOwner",
                GLib.Variant("(s)", ("org.freedesktop.portal.Desktop",)),
                None, 0, 2000, None,
            ).unpack()[0]
            if not owned:
                time.sleep(0.15)
                continue
            try:
                ver = conn.call_sync(
                    "org.freedesktop.portal.Desktop", "/org/freedesktop/portal/desktop",
                    "org.freedesktop.DBus.Properties", "Get",
                    GLib.Variant("(ss)", ("org.freedesktop.portal.ScreenCast", "version")),
                    None, 0, 2000, None,
                ).unpack()[0]
                last_ver = ver
                if expect_screencast:
                    # WHY: xdg-desktop-portal can expose ScreenCast version=0
                    # if queried before the backend implementation is bound.
                    if isinstance(ver, int) and ver >= 1:
                        return ver
                    time.sleep(0.15)
                    continue
                if isinstance(ver, int) and ver >= 1:
                    raise AssertionError(f"Expected NO ScreenCast portal, but got version={ver}")
                return 0
            except GLib.Error:
                if not expect_screencast:
                    return 0
                time.sleep(0.2)
        except AssertionError:
            raise
        except Exception:
            time.sleep(0.2)
    raise TimeoutError(
        f"Timed out waiting for portal (expect_screencast={expect_screencast}, last_ver={last_ver})"
    )


def start_xwayland(rig: ProcessGroupRig, display: str, env: dict):
    rig.spawn(
        "xwayland",
        ["Xwayland", display, "-geometry", "1280x800", "-dpi", "100", "-nolisten", "tcp", "-noreset"],
        env,
    )
    xw_env = env.copy()
    xw_env["DISPLAY"] = display
    for _ in range(100):
        r = subprocess.run(["xdpyinfo"], env=xw_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if r.returncode == 0:
            return
        time.sleep(0.1)
    raise RuntimeError(f"Xwayland failed to start on {display}")


def run_inner_session(mode: str, host_bin: str, display: str, work_dir: str):
    """Runs inside an isolated dbus-run-session."""
    rt = os.environ["XDG_RUNTIME_DIR"]
    wl = os.environ["WAYLAND_DISPLAY"]
    env = os.environ.copy()

    rig = ProcessGroupRig(work_dir)
    def _on_term(_signum, _frame):
        raise SystemExit(143)
    signal.signal(signal.SIGTERM, _on_term)
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), PageHandler)
    port = srv.server_address[1]
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    base_url = f"http://127.0.0.1:{port}/share.html"

    try:
        # 1. PipeWire + WirePlumber
        rig.spawn("pipewire", ["pipewire"], env)
        for _ in range(60):
            if os.path.exists(os.path.join(rt, "pipewire-0")):
                break
            time.sleep(0.1)
        assert os.path.exists(os.path.join(rt, "pipewire-0")), "pipewire-0 socket not created"
        rig.spawn("wireplumber", ["wireplumber"], env)

        # 2. Headless gnome-shell
        rig.spawn(
            "gnome-shell",
            ["gnome-shell", "--headless", "--wayland", "--no-x11",
             "--virtual-monitor", "1280x800", "--wayland-display", wl],
            env,
        )
        for _ in range(150):
            if os.path.exists(os.path.join(rt, wl)):
                break
            time.sleep(0.1)
        assert os.path.exists(os.path.join(rt, wl)), f"Wayland socket {wl} not created"
        mutter_ver = wait_for_mutter_screencast(15.0)
        print(f"  [{mode}] gnome-shell ready (WAYLAND_DISPLAY={wl}, Mutter.ScreenCast v{mutter_ver})", flush=True)

        # 3. Portal backend + xdg-desktop-portal
        # WHY: Wait for the backend to own its D-Bus name before starting
        # xdg-desktop-portal (fontconfig scanning in an empty XDG_CACHE_HOME
        # can exceed a fixed sleep, causing xdg-desktop-portal to see no
        # ScreenCast backend and expose version=0).
        if mode == "case_a1":
            rig.spawn("xdg-desktop-portal-gnome", ["/usr/libexec/xdg-desktop-portal-gnome", "-v"], env)
            wait_for_dbus_name("org.freedesktop.impl.portal.desktop.gnome", timeout=20.0)
            rig.spawn("xdg-desktop-portal", ["/usr/libexec/xdg-desktop-portal", "-v"], env)
            sc_ver = wait_for_portal(expect_screencast=True, timeout=20.0)
            print(f"  [case_a1] xdg-desktop-portal + xdg-desktop-portal-gnome ready (ScreenCast v{sc_ver})", flush=True)
            run_case_a_variant(host_bin, env, work_dir, base_url, wayland=True, display="")
        elif mode == "case_a2":
            start_xwayland(rig, display, env)
            rig.spawn("xdg-desktop-portal-gnome", ["/usr/libexec/xdg-desktop-portal-gnome", "-v"], env)
            wait_for_dbus_name("org.freedesktop.impl.portal.desktop.gnome", timeout=20.0)
            rig.spawn("xdg-desktop-portal", ["/usr/libexec/xdg-desktop-portal", "-v"], env)
            sc_ver = wait_for_portal(expect_screencast=True, timeout=20.0)
            print(f"  [case_a2] xdg-desktop-portal + xdg-desktop-portal-gnome + Xwayland({display}) ready (ScreenCast v{sc_ver})", flush=True)
            run_case_a_variant(host_bin, env, work_dir, base_url, wayland=False, display=display)
        elif mode == "case_b":
            rig.spawn("xdg-desktop-portal-gtk", ["/usr/libexec/xdg-desktop-portal-gtk", "-v"], env)
            wait_for_dbus_name("org.freedesktop.impl.portal.desktop.gtk", timeout=20.0)
            rig.spawn("xdg-desktop-portal", ["/usr/libexec/xdg-desktop-portal", "-v"], env)
            sc_ver = wait_for_portal(expect_screencast=False, timeout=20.0)
            print(f"  [case_b] xdg-desktop-portal + xdg-desktop-portal-gtk ready (ScreenCast v{sc_ver} = absent)", flush=True)
            run_case_b_variant(host_bin, env, work_dir, base_url, wayland=True, display="")
            start_xwayland(rig, display, env)
            run_case_b_variant(host_bin, env, work_dir, base_url, wayland=False, display=display)
        else:
            raise ValueError(f"Unknown mode: {mode}")
    except Exception:
        dump_logs_on_error(work_dir)
        raise
    finally:
        srv.shutdown()
        rig.cleanup()


def run_case_a_variant(host_bin: str, env: dict, work_dir: str, url: str, wayland: bool, display: str):
    label = "A1 (native --wayland)" if wayland else f"A2 (X11-under-Xwayland {display})"
    tag = "a1_wl" if wayland else "a2_xw"
    parent_win = None
    stop_driver = None
    driver_t = None
    client = HostClient(host_bin, env, os.path.join(work_dir, f"host_{tag}.log"), wayland=wayland, display=display)
    try:
        client.send(ECEF_MSG_HELLO, 0, {"version": 1}, serial=1)
        ev_hi = client.wait_event(lambda e: e[0] == ECEF_MSG_HELLO_REPLY, timeout=20.0)
        assert ev_hi[4].get("ok") is True, f"{label}: bad hello: {ev_hi}"
        expected_plat = "wayland" if wayland else "x11"
        assert ev_hi[4].get("platform") == expected_plat, f"{label}: expected platform={expected_plat}, got {ev_hi[4]}"

        if wayland:
            client.send(ECEF_CMD_CREATE_VIEW, 1, {
                "url": url, "toplevel": True, "title": "ECEF_PORTAL_E2E_ORANGE",
                "w": 1200, "h": 740,
            })
            client.wait_event(lambda e: e[0] == ECEF_EVT_XWINDOW and e[2] == 1, timeout=15.0)
            client.send(ECEF_CMD_RESIZE, 1, {"x": 0, "y": 0, "w": 1200, "h": 740})
            client.send(ECEF_CMD_SET_VISIBLE, 1, {"visible": True})
        else:
            parent_win = X11ParentWindow(display, w=1200, h=740, x=20, y=20)
            client.send(ECEF_CMD_CREATE_VIEW, 1, {"url": url, "toplevel": False})
            client.send(ECEF_CMD_REPARENT, 1, {"parent": parent_win.win, "outer": parent_win.win})
            client.send(ECEF_CMD_RESIZE, 1, {"x": 0, "y": 0, "w": 1200, "h": 740})
            client.send(ECEF_CMD_SET_VISIBLE, 1, {"visible": True})

        client.wait_event(
            lambda e: e[0] == ECEF_EVT_LOAD_STATE and e[2] == 1 and e[4].get("state") == "succeeded",
            timeout=15.0,
        )
        client.send(ECEF_CMD_SET_FOCUS, 1, {"focused": True})
        client.drain(0.5)

        ev_idx = len(client.events)
        # Click the button to provide transient user activation and invoke getDisplayMedia()
        client.send(ECEF_CMD_CLICK, 1, {"x": 40.0, "y": 24.0, "button": 1})

        ev_req = client.wait_event(
            lambda e: e[0] == ECEF_EVT_UI_REQUEST and e[2] == 1 and e[4].get("kind") == "desktop_media",
            timeout=15.0, start_idx=ev_idx,
        )
        assert ev_req[4].get("wayland_portal") is True, f"{label}: expected wayland_portal=True, got {ev_req[4]}"
        req_serial = ev_req[3]

        # Accept the ecef desktop_media prompt AND drive the real xdg-desktop-portal-gnome dialog!
        stop_driver = threading.Event()
        driver_t = threading.Thread(target=accept_gnome_portal_dialog, args=(stop_driver, 1.2), daemon=True)
        driver_t.start()
        client.send(ECEF_CMD_UI_REPLY, 1, {"accepted": True, "value": {"type": "screen", "index": 0}}, serial=req_serial)

        deadline = time.monotonic() + 20.0
        sh_res = None
        serial_seq = 100
        while time.monotonic() < deadline:
            serial_seq += 1
            sh_res = client.exec_js(1, "window.__share || null", serial=serial_seq, timeout=5.0)
            if isinstance(sh_res, dict) and sh_res.get("done") is True:
                break
            time.sleep(0.25)
        stop_driver.set()
        driver_t.join(timeout=3.0)

        assert isinstance(sh_res, dict) and sh_res.get("ok") is True, f"{label}: getDisplayMedia failed: {sh_res}"
        time.sleep(0.5)
        stats = client.exec_js(1, "window.__shareStats()", serial=serial_seq + 1, timeout=5.0)
        assert isinstance(stats, dict), f"{label}: bad stats: {stats}"
        assert stats["readyState"] == "live", f"{label}: track not live: {stats}"
        assert stats["videoWidth"] > 0 and stats["videoHeight"] > 0, f"{label}: zero video dims: {stats}"
        assert stats["frameCount"] >= 2, f"{label}: too few frames: {stats}"
        assert stats["nonBlackPct"] >= 25.0, f"{label}: video appears black: {stats}"
        assert stats["orangePct"] >= 5.0, f"{label}: expected #ff3b00 window pixels, got: {stats}"

        client.exec_js(1, "window.stopShare()", serial=serial_seq + 2, timeout=5.0)
        print(
            f"[PASS] Case {label}: real xdg-desktop-portal-gnome + PipeWire frames "
            f"{stats['videoWidth']}x{stats['videoHeight']} frames={stats['frameCount']} "
            f"orange={stats['orangePct']}% nonBlack={stats['nonBlackPct']}% "
            f"mean=({stats['meanR']},{stats['meanG']},{stats['meanB']})",
            flush=True,
        )
    finally:
        if stop_driver is not None:
            stop_driver.set()
        if driver_t is not None:
            driver_t.join(timeout=3.0)
        client.shutdown()
        if parent_win:
            parent_win.close()


def dump_logs_on_error(work_dir: str):
    for name in ("xdg-desktop-portal-gnome.log", "xdg-desktop-portal.log", "xwayland.log", "host_a1_wl.log", "host_a2_xw.log"):
        p = os.path.join(work_dir, name)
        if os.path.isfile(p):
            try:
                lines = open(p, errors="replace").read().splitlines()
                print(f"--- {name} (last 15 of {len(lines)}) ---", file=sys.stderr)
                for l in lines[-15:]:
                    print(" ", l, file=sys.stderr)
            except OSError:
                pass


def run_case_b_variant(host_bin: str, env: dict, work_dir: str, url: str, wayland: bool, display: str):
    label = "B1 (native --wayland)" if wayland else f"B2 (X11-under-Xwayland {display})"
    tag = "b1_wl" if wayland else "b2_xw"
    parent_win = None
    client = HostClient(host_bin, env, os.path.join(work_dir, f"host_{tag}.log"), wayland=wayland, display=display)
    try:
        client.send(ECEF_MSG_HELLO, 0, {"version": 1}, serial=1)
        ev_hi = client.wait_event(lambda e: e[0] == ECEF_MSG_HELLO_REPLY, timeout=20.0)
        assert ev_hi[4].get("ok") is True, f"{label}: bad hello: {ev_hi}"

        if wayland:
            client.send(ECEF_CMD_CREATE_VIEW, 1, {
                "url": url, "toplevel": True, "title": "ECEF_PORTAL_E2E_NEG",
            })
            client.wait_event(lambda e: e[0] == ECEF_EVT_XWINDOW and e[2] == 1, timeout=15.0)
            client.send(ECEF_CMD_RESIZE, 1, {"x": 0, "y": 0, "w": 800, "h": 600})
            client.send(ECEF_CMD_SET_VISIBLE, 1, {"visible": True})
        else:
            parent_win = X11ParentWindow(display, w=800, h=600, x=20, y=20)
            client.send(ECEF_CMD_CREATE_VIEW, 1, {"url": url, "toplevel": False})
            client.send(ECEF_CMD_REPARENT, 1, {"parent": parent_win.win, "outer": parent_win.win})
            client.send(ECEF_CMD_RESIZE, 1, {"x": 0, "y": 0, "w": 800, "h": 600})
            client.send(ECEF_CMD_SET_VISIBLE, 1, {"visible": True})

        client.wait_event(
            lambda e: e[0] == ECEF_EVT_LOAD_STATE and e[2] == 1 and e[4].get("state") == "succeeded",
            timeout=15.0,
        )
        client.send(ECEF_CMD_SET_FOCUS, 1, {"focused": True})
        client.drain(0.3)

        ev_idx = len(client.events)
        client.send(ECEF_CMD_CLICK, 1, {"x": 40.0, "y": 24.0, "button": 1})

        # Expect desktop_media_unavailable UI request
        ev_unavail = client.wait_event(
            lambda e: e[0] == ECEF_EVT_UI_REQUEST and e[2] == 1 and e[4].get("kind") == "desktop_media_unavailable",
            timeout=15.0, start_idx=ev_idx,
        )
        msg = ev_unavail[4].get("message", "")
        detail = ev_unavail[4].get("detail", "")
        assert isinstance(msg, str) and len(msg.strip()) > 0, f"{label}: empty message: {ev_unavail[4]}"
        assert isinstance(detail, str) and len(detail.strip()) > 0, f"{label}: empty detail: {ev_unavail[4]}"

        # Expect ECEF_EVT_CONSOLE error with refusal reason
        ev_cons = client.wait_event(
            lambda e: e[0] == ECEF_EVT_CONSOLE and e[2] == 1 and e[4].get("level") == "error",
            timeout=10.0, start_idx=ev_idx,
        )
        cmsg = ev_cons[4].get("message", "")
        assert "ScreenCast" in cmsg or "Screen sharing unavailable" in cmsg, f"{label}: unexpected console error: {ev_cons[4]}"

        # Verify getDisplayMedia rejected with NotAllowedError
        deadline = time.monotonic() + 10.0
        sh_res = None
        serial_seq = 200
        while time.monotonic() < deadline:
            serial_seq += 1
            sh_res = client.exec_js(1, "window.__share || null", serial=serial_seq, timeout=5.0)
            if isinstance(sh_res, dict) and sh_res.get("done") is True:
                break
            time.sleep(0.15)
        assert isinstance(sh_res, dict) and sh_res.get("ok") is False, f"{label}: expected rejection, got {sh_res}"
        assert sh_res.get("errName") == "NotAllowedError", f"{label}: expected NotAllowedError, got {sh_res}"

        # Assert NO desktop_media picker prompt was emitted
        dm_prompts = [
            e for e in client.events[ev_idx:]
            if e[0] == ECEF_EVT_UI_REQUEST and e[4].get("kind") == "desktop_media"
        ]
        assert not dm_prompts, f"{label}: unexpected desktop_media prompt emitted: {dm_prompts}"

        print(
            f"[PASS] Case {label}: rejected with {sh_res['errName']}, "
            f"no desktop_media prompt, desktop_media_unavailable(detail={detail!r}), "
            f"console error emitted",
            flush=True,
        )
    finally:
        client.shutdown()
        if parent_win:
            parent_win.close()


def launch_isolated_case(mode: str, host_bin: str, display: str, base_tmp: str):
    """Prepare isolated dirs + bus.conf and run inner worker under dbus-run-session."""
    sub = os.path.join(base_tmp, mode)
    rt = os.path.join(sub, "run")
    os.makedirs(rt, mode=0o700)
    for d in ("home", "config", "data", "cache", "state", "portals", "services", "mesa-cache"):
        os.makedirs(os.path.join(sub, d), exist_ok=True)

    portal_cfg_dir = os.path.join(sub, "config", "xdg-desktop-portal")
    os.makedirs(portal_cfg_dir, exist_ok=True)
    if mode in ("case_a1", "case_a2"):
        shutil.copy("/usr/share/xdg-desktop-portal/portals/gnome.portal", os.path.join(sub, "portals", "gnome.portal"))
        with open(os.path.join(portal_cfg_dir, "gnome-portals.conf"), "w") as f:
            f.write("[preferred]\ndefault=gnome\norg.freedesktop.impl.portal.ScreenCast=gnome\n")
    else:
        shutil.copy("/usr/share/xdg-desktop-portal/portals/gtk.portal", os.path.join(sub, "portals", "gtk.portal"))
        with open(os.path.join(portal_cfg_dir, "gnome-portals.conf"), "w") as f:
            f.write("[preferred]\ndefault=gtk\n")

    bus_conf = os.path.join(sub, "bus.conf")
    with open(bus_conf, "w") as f:
        f.write(
            '<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"\n'
            ' "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">\n'
            "<busconfig>\n"
            "  <type>session</type>\n"
            f"  <listen>unix:path={rt}/bus</listen>\n"
            f"  <servicedir>{sub}/services</servicedir>\n"
            "  <auth>EXTERNAL</auth>\n"
            '  <policy context="default">\n'
            '    <allow send_destination="*" eavesdrop="true"/>\n'
            '    <allow eavesdrop="true"/>\n'
            '    <allow own="*"/>\n'
            "  </policy>\n"
            "</busconfig>\n"
        )

    env = test_isolation.build_clean_env(
        overrides={
            "HOME": os.path.join(sub, "home"),
            "XDG_RUNTIME_DIR": rt,
            "XDG_CONFIG_HOME": os.path.join(sub, "config"),
            "XDG_DATA_HOME": os.path.join(sub, "data"),
            "XDG_CACHE_HOME": os.path.join(sub, "cache"),
            "XDG_STATE_HOME": os.path.join(sub, "state"),
            "GSETTINGS_BACKEND": "memory",
            "MESA_SHADER_CACHE_DIR": os.path.join(sub, "mesa-cache"),
            "XDG_CURRENT_DESKTOP": "GNOME",
            "XDG_SESSION_TYPE": "wayland",
            "WAYLAND_DISPLAY": f"ecef-wl-{os.getpid()}-{mode}",
            "XDG_DESKTOP_PORTAL_DIR": os.path.join(sub, "portals"),
            "PIPEWIRE_RUNTIME_DIR": rt,
            "PIPEWIRE_REMOTE": "pipewire-0",
            "NO_AT_BRIDGE": "1",
            "GTK_A11Y": "none",
            "GNOME_ACCESSIBILITY": "0",
        },
        inherit_private_audio=False,
    )

    cmd = [
        "dbus-run-session", f"--config-file={bus_conf}", "--",
        sys.executable, os.path.abspath(__file__),
        "--_inner", mode,
        "--host", host_bin,
        "--display", display,
        "--_workdir", sub,
    ]
    proc = subprocess.Popen(cmd, env=env)
    try:
        rc = proc.wait(timeout=120)
    except subprocess.TimeoutExpired:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait(timeout=5)
        raise RuntimeError(f"{mode} timed out after 120s")
    if rc != 0:
        raise RuntimeError(f"{mode} failed with exit code {rc}")


def main():
    ap = argparse.ArgumentParser(description="Wayland ScreenCast Portal E2E verification")
    ap.add_argument("--host", default=DEFAULT_HOST, help="Path to ecef-host binary")
    ap.add_argument("--display", default=DEFAULT_DISPLAY, help="Private Xwayland display (:190-:199)")
    ap.add_argument("--keep-tmp", action="store_true", help="Keep temporary directory for debugging")
    ap.add_argument("--_inner", default="", help=argparse.SUPPRESS)
    ap.add_argument("--_workdir", default="", help=argparse.SUPPRESS)
    args = ap.parse_args()

    if args._inner:
        run_inner_session(args._inner, args.host, args.display, args._workdir)
        return

    display = validate_display(args.display)
    if not os.path.isfile(args.host) or not os.access(args.host, os.X_OK):
        raise SystemExit(f"ERROR: ecef-host not executable: {args.host}")
    if os.path.exists(f"/tmp/.X{display[1:]}-lock") or os.path.exists(f"/tmp/.X11-unix/X{display[1:]}"):
        raise SystemExit(f"ERROR: display {display} is already in use")

    real_home = os.path.expanduser("~")
    home_before = snapshot_home(real_home)
    base_tmp = tempfile.mkdtemp(prefix="ecef-portal-e2e-")
    print(f"=== Wayland Portal E2E (host={args.host}, display={display}, tmp={base_tmp}) ===", flush=True)

    failed = False
    try:
        launch_isolated_case("case_a1", args.host, display, base_tmp)
        launch_isolated_case("case_a2", args.host, display, base_tmp)
        launch_isolated_case("case_b", args.host, display, base_tmp)
    except Exception as exc:
        failed = True
        print(f"[FAIL] {exc}", file=sys.stderr, flush=True)
    finally:
        if not args.keep_tmp:
            shutil.rmtree(base_tmp, ignore_errors=True)
        else:
            print(f"[INFO] kept tmp dir: {base_tmp}", flush=True)

    home_after = snapshot_home(real_home)
    diffs = diff_home_snapshots(home_before, home_after)
    if diffs:
        failed = True
        print("[FAIL] Home-Hygiene Guard detected changes in real $HOME:", file=sys.stderr)
        for d in diffs[:30]:
            print(f"  {d}", file=sys.stderr)
    else:
        print(f"[PASS] Home-Hygiene Guard: 0 changes across {len(home_before)} real $HOME entries", flush=True)

    if failed:
        sys.exit(1)
    print("=== ALL WAYLAND PORTAL E2E CHECKS PASSED ===", flush=True)


if __name__ == "__main__":
    main()
