#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Screen-share (getDisplayMedia) end-to-end test for ecef-host.

Runs a private GNOME Wayland session (session.sh: D-Bus, PipeWire,
headless gnome-shell, Xwayland, xdg-desktop-portal with the dialog-less
fake_screencast.py backend) and drives ecef-host over its IPC socket:

  wayland  ecef-host --wayland (EWM path): Chromium must capture through the
           xdg-desktop-portal ScreenCast + PipeWire path; the test checks that
           the fake portal's Start() was called and that frames arrive.
  x11      ecef-host on Xwayland (reparent/EXWM path): Chromium's X11
           capturer; frames must arrive.

Default modes: wayland x11.

The host runs with its default Chromium switches (ECEF_CHROMIUM_FLAGS
unset) unless --flags is given.  Exit 0 = pass, 77 = skipped (no
gnome-shell/pipewire/portal or no GPU), 1 = fail.

  tests/screencast/screencast_test.py [--display :178] [--modes wayland x11]
                                      [--host build/host/ecef-host] [--flags FLAGS]
"""
import argparse
import functools
import http.server
import json
import os
import select
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ECEF_ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))

_HEADER_FMT = "<IHHII"
_HEADER_SIZE = 16


class _Proto:
    ECEF_MSG_HELLO = 1
    ECEF_MSG_HELLO_REPLY = 2
    ECEF_MSG_SHUTDOWN = 5
    ECEF_CMD_CREATE_VIEW = 100
    ECEF_CMD_EXEC_JS = 120
    ECEF_CMD_UI_REPLY = 131
    ECEF_CMD_CLICK = 136
    ECEF_EVT_LOAD_STATE = 503
    ECEF_EVT_JS_RESULT = 509
    ECEF_EVT_UI_REQUEST = 511

    class HostClient:
        def __init__(self, host_bin: str, display: str, extra_env=None, wayland: bool = False):
            self.sock_parent, sock_child = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
            self._xdg_dir = tempfile.TemporaryDirectory(prefix="ecef-host-xdg-")
            env = os.environ.copy()
            home_dir = os.path.join(self._xdg_dir.name, "home")
            os.makedirs(home_dir, exist_ok=True)
            if not wayland and "XAUTHORITY" not in env:
                xauth = os.path.join(env.get("HOME", ""), ".Xauthority")
                if xauth and os.path.exists(xauth):
                    env["XAUTHORITY"] = xauth
            env["HOME"] = home_dir
            for var, sub in (("XDG_DATA_HOME", "data"), ("XDG_CACHE_HOME", "cache"), ("XDG_CONFIG_HOME", "config")):
                p = os.path.join(self._xdg_dir.name, sub)
                os.makedirs(p, exist_ok=True)
                env[var] = p
            if not wayland:
                env["DISPLAY"] = display
                env.pop("WAYLAND_DISPLAY", None)
            if extra_env:
                for k, v in extra_env.items():
                    if v is None:
                        env.pop(k, None)
                    else:
                        env[k] = v
            child_fd = sock_child.fileno()
            os.set_inheritable(child_fd, True)
            cmd = [host_bin, "--fd", str(child_fd), "--ppid", str(os.getpid()), "--debug"]
            if wayland:
                cmd.append("--wayland")
            self.proc = subprocess.Popen(cmd, pass_fds=(child_fd,), env=env)
            sock_child.close()
            self.sock_parent.setblocking(False)
            self.rx_buf = bytearray()
            self.events = []

        def send(self, msg_type: int, view_id: int = 0, payload=None, serial: int = 0, flags: int = 0):
            if payload is None:
                data = b""
            elif isinstance(payload, (bytes, bytearray)):
                data = bytes(payload)
            else:
                data = json.dumps(payload).encode("utf-8")
            hdr = struct.pack(_HEADER_FMT, len(data), msg_type, flags, view_id, serial)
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
            while len(self.rx_buf) >= _HEADER_SIZE:
                plen, mtype, flags, vid, serial = struct.unpack(_HEADER_FMT, self.rx_buf[:_HEADER_SIZE])
                if len(self.rx_buf) < _HEADER_SIZE + plen:
                    break
                raw = bytes(self.rx_buf[_HEADER_SIZE:_HEADER_SIZE + plen])
                del self.rx_buf[:_HEADER_SIZE + plen]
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

        def close(self):
            try:
                self.sock_parent.close()
            except OSError:
                pass
            if self.proc.poll() is None:
                self.proc.terminate()
                try:
                    self.proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    self.proc.kill()
                    self.proc.wait()
            try:
                self._xdg_dir.cleanup()
            except OSError:
                pass


th = _Proto

PAGE = """<!doctype html><html><head><meta charset="utf-8"><title>share</title></head>
<body style="margin:0">
<button id="b" style="position:absolute;left:0;top:0;width:300px;height:120px">Share</button>
<script>
window.__dm = null;
document.getElementById('b').onclick = async () => {
  window.__dm = {started: true};
  try {
    const s = await navigator.mediaDevices.getDisplayMedia({video: true, audio: false});
    const t = s.getVideoTracks()[0];
    const v = document.createElement('video');
    v.muted = true; v.srcObject = s; document.body.appendChild(v); await v.play();
    let n = 0;
    const cb = () => { n++; v.requestVideoFrameCallback(cb); };
    v.requestVideoFrameCallback(cb);
    await new Promise(r => setTimeout(r, 2000));
    const st = t.getSettings();
    window.__dm = {ok: true, frames: n, width: st.width, height: st.height,
                   surface: st.displaySurface || '', label: t.label};
    s.getTracks().forEach(x => x.stop());
  } catch (e) {
    window.__dm = {ok: false, err: e.name + ': ' + e.message};
  }
};
</script></body></html>"""


def serve(directory):
    with open(os.path.join(directory, "share.html"), "w") as f:
        f.write(PAGE)
    handler = functools.partial(http.server.SimpleHTTPRequestHandler, directory=directory)
    handler.log_message = lambda *a: None
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv


def session_env(env_sh):
    env = {}
    with open(env_sh) as f:
        for line in f:
            if line.startswith("export "):
                k, v = line[len("export "):].strip().split("=", 1)
                env[k] = v
    return env


def portal_starts(sdir):
    try:
        with open(os.path.join(sdir, "fakescreencast.log")) as f:
            return f.read().count("PipeWire node")
    except OSError:
        return 0


def run_mode(mode, host, sdir, senv, url, flags):
    extra = dict(senv)
    extra["ECEF_CHROMIUM_FLAGS"] = flags  # None = host defaults
    extra["ECEF_HW_VIDEO_DECODE"] = None
    if mode == "x11":
        extra["WAYLAND_DISPLAY"] = None
    starts0 = portal_starts(sdir)
    cl = th.HostClient(host, senv["DISPLAY"], extra_env=extra, wayland=(mode == "wayland"))
    res = {"mode": mode}
    try:
        cl.send(th.ECEF_MSG_HELLO, 0, {"version": 1}, serial=1)
        hello = cl.wait_event(lambda e: e[0] == th.ECEF_MSG_HELLO_REPLY)[4]
        res["platform"] = hello.get("platform")
        cl.send(th.ECEF_CMD_CREATE_VIEW, 1, {"url": url, "toplevel": True})
        cl.wait_event(lambda e: e[0] == th.ECEF_EVT_LOAD_STATE and e[2] == 1
                      and e[4].get("state") == "succeeded", timeout=30)
        time.sleep(1.0)
        idx = len(cl.events)
        cl.send(th.ECEF_CMD_CLICK, 1, {"x": 100.0, "y": 50.0})
        # The host asks Emacs to pick a source; pick the first screen.
        ev = cl.wait_event(lambda e: e[0] == th.ECEF_EVT_UI_REQUEST and e[2] == 1
                           and e[4].get("kind") in ("desktop_media", "permission"),
                           timeout=20, start_idx=idx)
        res["ui"] = []
        while True:
            kind = ev[4].get("kind")
            res["ui"].append(kind if kind != "permission" else "permission:" + str(ev[4].get("permission")))
            if kind == "desktop_media":
                res["screens"] = len(ev[4].get("screens") or [])
                cl.send(th.ECEF_CMD_UI_REPLY, 1,
                        {"accepted": True, "value": {"type": "screen", "index": 0}}, serial=ev[3])
            else:
                cl.send(th.ECEF_CMD_UI_REPLY, 1, {"accepted": True}, serial=ev[3])
            idx = len(cl.events)
            try:
                ev = cl.wait_event(lambda e: e[0] == th.ECEF_EVT_UI_REQUEST and e[2] == 1,
                                   timeout=4, start_idx=idx)
            except Exception:
                break
        deadline = time.monotonic() + 20
        dm = None
        while time.monotonic() < deadline:
            cl.send(th.ECEF_CMD_EXEC_JS, 1, {"code": "JSON.stringify(window.__dm)", "world": 0},
                    serial=900)
            r = cl.wait_event(lambda e: e[0] == th.ECEF_EVT_JS_RESULT and e[3] == 900,
                              start_idx=len(cl.events) - 1 if cl.events else 0)
            val = r[4].get("value")
            res["last"] = val
            if isinstance(val, str) and ('"ok"' in val):
                import json
                dm = json.loads(val)
                break
            time.sleep(0.5)
        res["result"] = dm
        res["portal_starts"] = portal_starts(sdir) - starts0
        cl.send(th.ECEF_MSG_SHUTDOWN, 0, {})
        cl.proc.wait(timeout=10)
    finally:
        cl.close()
    ok = bool(dm and dm.get("ok") and dm.get("frames", 0) > 0)
    if mode == "wayland":
        ok = ok and res["portal_starts"] > 0
    res["pass"] = ok
    return res


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--display", default=os.environ.get("ECEF_SCREENCAST_DISPLAY", ":178"))
    ap.add_argument("--modes", nargs="+", default=["wayland", "x11"])
    ap.add_argument("--host", default=os.path.join(ECEF_ROOT, "build", "host", "ecef-host"))
    ap.add_argument("--flags", default=None, help="ECEF_CHROMIUM_FLAGS (default: host defaults)")
    args = ap.parse_args()
    if args.display in (":0", ":20") or args.display == os.environ.get("DISPLAY"):
        sys.exit("refusing to use a protected display")
    for tool in ("gnome-shell", "pipewire", "wireplumber", "dbus-daemon", "Xwayland", "xdpyinfo"):
        if not shutil.which(tool):
            print(f"SKIP: {tool} not found")
            sys.exit(77)
    if not os.path.exists("/usr/libexec/xdg-desktop-portal"):
        print("SKIP: xdg-desktop-portal not found")
        sys.exit(77)
    sdir = tempfile.mkdtemp(prefix="ecef-screencast-")
    pages = tempfile.mkdtemp(prefix="ecef-screencast-pages-")
    srv = serve(pages)
    url = f"http://127.0.0.1:{srv.server_address[1]}/share.html"
    results = []
    try:
        out = subprocess.run(["bash", os.path.join(HERE, "session.sh"), "start", sdir, args.display],
                             capture_output=True, text=True, timeout=90)
        if "READY" not in out.stdout:
            print("SKIP: could not start the private GNOME session:", out.stdout[-300:], out.stderr[-300:])
            sys.exit(77)
        senv = session_env(os.path.join(sdir, "env.sh"))
        for mode in args.modes:
            r = run_mode(mode, args.host, sdir, senv, url, args.flags)
            results.append(r)
            print(("[PASS] " if r["pass"] else "[FAIL] ") + f"screencast-{mode}: {r}", flush=True)
    finally:
        subprocess.run(["bash", os.path.join(HERE, "session.sh"), "stop", sdir], timeout=30)
        srv.shutdown()
        shutil.rmtree(pages, ignore_errors=True)
        if results and all(r["pass"] for r in results):
            shutil.rmtree(sdir, ignore_errors=True)
        else:
            print(f"logs kept in {sdir}")
    sys.exit(0 if results and all(r["pass"] for r in results) else 1)


if __name__ == "__main__":
    main()
