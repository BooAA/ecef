#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""End-to-end integration test for ecef-host on a private GPU X display (and Wayland)."""

import base64
import ctypes
import http.server
import json
import os
import select
import socket
import ssl
import struct
import subprocess
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ECEF_ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
ECEF_TESTS = os.path.abspath(os.path.join(ECEF_ROOT, "tests"))
sys.path.insert(0, ECEF_TESTS)

from gpu_x import GpuX, validate_display  # noqa: E402

# Wire constants matching protocol/ecef_proto.h
ECEF_HEADER_FMT = "<IHHII"
ECEF_HEADER_SIZE = 16

ECEF_FLAG_NONE = 0x0000
ECEF_FLAG_HIGH_PRIORITY = 0x0001
ECEF_FLAG_ESSENTIAL = 0x0002
ECEF_FLAG_COALESCABLE = 0x0004

ECEF_MSG_HELLO = 1
ECEF_MSG_HELLO_REPLY = 2
ECEF_MSG_PING = 3
ECEF_MSG_PONG = 4
ECEF_MSG_SHUTDOWN = 5

ECEF_CMD_CREATE_VIEW = 100
ECEF_CMD_DESTROY_VIEW = 101
ECEF_CMD_REPARENT = 102
ECEF_CMD_RESIZE = 103
ECEF_CMD_SET_VISIBLE = 104
ECEF_CMD_SET_FOCUS = 105
ECEF_CMD_LOAD_URL = 110
ECEF_CMD_NAVIGATE = 111
ECEF_CMD_SET_ZOOM = 112
ECEF_CMD_FIND_TEXT = 113
ECEF_CMD_EXEC_JS = 120
ECEF_CMD_USER_SCRIPT = 121
ECEF_CMD_SET_KEYS = 130
ECEF_CMD_UI_REPLY = 131
ECEF_CMD_DOWNLOAD_ACTION = 132
ECEF_CMD_CLIPBOARD = 133
ECEF_CMD_SET_USER_AGENT = 135
ECEF_CMD_CLICK = 136
ECEF_CMD_SET_AUDIO_MUTED = 138
ECEF_CMD_SET_SETTINGS = 139
ECEF_CMD_DIAG = 140

ECEF_EVT_TITLE = 500
ECEF_EVT_URL = 501
ECEF_EVT_LOAD_PROGRESS = 502
ECEF_EVT_LOAD_STATE = 503
ECEF_EVT_FIND_RESULT = 505
ECEF_EVT_XWINDOW = 506
ECEF_EVT_FOCUS_CHANGED = 507
ECEF_EVT_KEY = 508
ECEF_EVT_JS_RESULT = 509
ECEF_EVT_UI_REQUEST = 511
ECEF_EVT_NEW_VIEW = 512
ECEF_EVT_DOWNLOAD = 513
ECEF_EVT_FULLSCREEN = 514
ECEF_EVT_RENDER_CRASH = 515
ECEF_EVT_GPU_FAILED = 516
ECEF_EVT_NOTIFICATION = 517
ECEF_EVT_AUDIO_STATE = 518
ECEF_EVT_CLOSE_REQUESTED = 519
ECEF_EVT_DIAG = 520
ECEF_VIEW_HOST_BIT = 0x80000000


class X11ParentWindow:
    """Minimal real X11 window using libX11 via ctypes."""

    def __init__(self, display_name: str, w: int = 900, h: int = 700, x: int = 0, y: int = 0):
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
        self.lib.XFlush.argtypes = [ctypes.c_void_p]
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

    def destroy(self):
        if self.win and self.dpy:
            self.lib.XDestroyWindow(self.dpy, self.win)
            self.lib.XSync(self.dpy, 0)
            self.win = 0

    def close(self):
        self.destroy()
        if self.dpy:
            self.lib.XCloseDisplay(self.dpy)
            self.dpy = None


DOWNLOAD_PAYLOAD = b"hello-ecef-download-" * 200

PAGES = {
    "/page1.html": """<!doctype html><html><head><title>Page One</title></head>
<body><h1>Page One</h1><input id="inp" type="text" autofocus/>
<button id="openbtn" style="display:block;width:120px;height:40px" onclick="window.open('/page2.html','_blank')">Open</button>
<p>needle one, needle two, NEEDLE three</p>
<script>
window._keys = [];
window.addEventListener('keydown', e => { window._keys.push(e.key); });
</script></body></html>""",
    "/page2.html": """<!doctype html><html><head><title>Page Two</title></head>
<body><h1>Page Two</h1></body></html>""",
    "/audio.html": """<!doctype html><html><head><title>Audio Test</title>
<style>html,body{margin:0;padding:0;} button{display:block;width:200px;height:80px;}</style>
</head><body>
<button id="playbtn" onclick="window.startTone()">Play</button>
<script>
window.startTone = function() {
  if (window._ac) return;
  const ac = new (window.AudioContext || window.webkitAudioContext)();
  const osc = ac.createOscillator();
  const gain = ac.createGain();
  osc.frequency.value = 440;
  gain.gain.value = 0.25;
  osc.connect(gain);
  gain.connect(ac.destination);
  osc.start();
  window._ac = ac;
  window._osc = osc;
};
window.stopTone = function() {
  if (window._osc) { try { window._osc.stop(); } catch (e) {} window._osc = null; }
  if (window._ac) { try { window._ac.close(); } catch (e) {} window._ac = null; }
};
</script></body></html>""",
    "/settings.html": """<!doctype html><html><head><title>Settings</title></head>
<body><div id="js-state">no-js</div><audio id="aud" preload="auto" src="/silence.wav"></audio>
<script>
document.getElementById('js-state').textContent = 'js-ran';
window.tryPlay = function() {
  window._playRes = "pending";
  const a = document.getElementById("aud");
  a.play().then(() => { window._playRes = "ok"; }, e => { window._playRes = "err:" + e.name; });
};
</script></body></html>""",
    "/cert.html": """<!doctype html><html><head><title>Self Signed OK</title></head>
<body><h1>Cert OK</h1></body></html>""",
    "/interactive.html": """<!doctype html><html><head><title>Interactive</title>
<style>html,body{margin:0;padding:0;} button,input,select{display:block;width:200px;height:60px;box-sizing:border-box;}</style>
</head><body>
<button id="fsbtn" onclick="document.documentElement.requestFullscreen()">Fullscreen</button>
<input id="fileinp" type="file"/>
<button id="screenbtn" onclick="window._screenPromise = navigator.mediaDevices.getDisplayMedia({video:true}).then(()=>'ok', e=>String(e))">Share</button>
<select id="sel" onchange="window._selChanged = this.value">
  <optgroup label="Fruits"><option value="a">Apple</option><option value="b">Banana</option></optgroup>
  <optgroup label="Veg"><option value="c">Carrot</option></optgroup>
</select>
<input id="dt" type="date" onchange="window._dtChanged = this.value"/>
<button id="plbtn" onclick="window._plRes = null; Promise.resolve(document.body.requestPointerLock()).then(() => { window._plRes = 'ok'; }, e => { window._plRes = String(e); })">PointerLock</button>
<button id="hidpibtn" onclick="window._hidpiClick = {x: event.clientX, y: event.clientY}">HiDPI</button>
</body></html>""",
    "/anim.html": """<!doctype html><html><head><title>Anim</title>
<style>
@keyframes spin { from { transform: rotate(0deg); } to { transform: rotate(360deg); } }
#box { width: 100px; height: 100px; background: #369; animation: spin 0.5s linear infinite; }
</style></head><body><div id="box"></div>
<script>
window._frames = 0;
function tick() { window._frames++; requestAnimationFrame(tick); }
requestAnimationFrame(tick);
</script></body></html>""",
    "/ime.html": """<!doctype html><html><head><title>IME Test</title>
<style>html,body{margin:0;padding:20px;} input{width:400px;height:40px;font-size:20px;}</style>
</head><body>
<input id="ime" type="text" autofocus/>
<script>
window._compEvents = [];
const el = document.getElementById('ime');
el.addEventListener('compositionstart', () => window._compEvents.push('start'));
el.addEventListener('compositionupdate', e => window._compEvents.push('update:' + e.data));
el.addEventListener('compositionend', e => window._compEvents.push('end:' + e.data));
</script></body></html>""",
    "/cam.html": """<!doctype html><html><head><title>Camera Test</title></head>
<body><video id="v" autoplay playsinline muted></video>
<script>
window._camResult = null;
window.startCam = async function() {
  try {
    const stream = await navigator.mediaDevices.getUserMedia({video: true});
    const v = document.getElementById('v');
    v.srcObject = stream;
    await v.play();
    const start = performance.now();
    while (v.videoWidth === 0 && performance.now() - start < 5000) {
      await new Promise(r => setTimeout(r, 50));
    }
    const res = { ok: true, w: v.videoWidth, h: v.videoHeight,
                  tracks: stream.getVideoTracks().length };
    stream.getTracks().forEach(t => t.stop());
    window._camResult = res;
    return res;
  } catch (e) {
    window._camResult = { ok: false, error: String(e) };
    return window._camResult;
  }
};
</script></body></html>""",
}


class PageHandler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/silence.wav":
            n = 1600
            wav = (b"RIFF" + struct.pack("<I", 36 + n) + b"WAVEfmt "
                   + struct.pack("<IHHIIHH", 16, 1, 1, 8000, 8000, 1, 8)
                   + b"data" + struct.pack("<I", n) + (b"\x80" * n))
            self.send_response(200)
            self.send_header("Content-Type", "audio/wav")
            self.send_header("Content-Length", str(len(wav)))
            self.end_headers()
            self.wfile.write(wav)
            return

        if self.path.startswith("/download.bin"):
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Disposition", 'attachment; filename="hello.txt"')
            self.send_header("Content-Length", str(len(DOWNLOAD_PAYLOAD)))
            self.end_headers()
            self.wfile.write(DOWNLOAD_PAYLOAD)
            return

        if self.path == "/ua":
            ua = self.headers.get("User-Agent", "")
            body = (f"<!doctype html><html><head><title>UA</title></head>"
                    f"<body><script>window._httpUA = {json.dumps(ua)};</script></body></html>").encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return

        if self.path == "/auth":
            expected = "Basic " + base64.b64encode(b"alice:secret").decode("ascii")
            if self.headers.get("Authorization") != expected:
                self.send_response(401)
                self.send_header("WWW-Authenticate", 'Basic realm="ecef-test"')
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            body = b"<!doctype html><html><head><title>Auth OK</title></head><body>OK</body></html>"
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return

        body = PAGES.get(self.path, "<html><title>404</title></html>").encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


class HostClient:
    def __init__(self, host_bin: str, display: str, extra_env=None, extra_args=None, wayland=False):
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
        if extra_args:
            cmd.extend(extra_args)

        self.proc = subprocess.Popen(
            cmd,
            pass_fds=(child_fd,),
            env=env,
        )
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


def xdo(display: str, *args):
    env = os.environ.copy()
    env["DISPLAY"] = display
    env.pop("WAYLAND_DISPLAY", None)
    subprocess.run(["xdotool", *args], env=env, check=True, timeout=10)


def xprop_get(display: str, xid: int, prop: str) -> str:
    env = os.environ.copy()
    env["DISPLAY"] = display
    env.pop("WAYLAND_DISPLAY", None)
    out = subprocess.run(
        ["xprop", "-id", hex(xid), prop],
        env=env, capture_output=True, text=True, check=True, timeout=10,
    )
    return out.stdout.strip()


def proc_tree_pids(root_pid: int):
    """Return all PIDs in the process tree rooted at root_pid."""
    children = {}
    for entry in os.listdir("/proc"):
        if not entry.isdigit():
            continue
        pid = int(entry)
        try:
            with open(f"/proc/{pid}/stat") as f:
                s = f.read()
            rparen = s.rfind(")")
            ppid = int(s[rparen + 2:].split()[1])
            children.setdefault(ppid, []).append(pid)
        except OSError:
            pass
    out = []
    stack = [root_pid]
    while stack:
        p = stack.pop()
        out.append(p)
        stack.extend(children.get(p, []))
    return out


def tree_cpu_ticks(root_pid: int) -> int:
    total = 0
    for pid in proc_tree_pids(root_pid):
        try:
            with open(f"/proc/{pid}/stat") as f:
                s = f.read()
            fields = s[s.rfind(")") + 2:].split()
            total += int(fields[11]) + int(fields[12])
        except OSError:
            pass
    return total


def start_https_server(tmp_dir: str):
    cert_path = os.path.join(tmp_dir, "cert.pem")
    key_path = os.path.join(tmp_dir, "key.pem")
    subprocess.run(
        [
            "openssl", "req", "-x509", "-newkey", "rsa:2048",
            "-keyout", key_path, "-out", cert_path,
            "-days", "1", "-nodes", "-subj", "/CN=127.0.0.1",
        ],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        check=True,
    )
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(certfile=cert_path, keyfile=key_path)

    class HttpsServer(http.server.ThreadingHTTPServer):
        def finish_request(self, request, client_address):
            try:
                tls_sock = ctx.wrap_socket(request, server_side=True)
            except OSError:
                return
            super().finish_request(tls_sock, client_address)

    srv = HttpsServer(("127.0.0.1", 0), PageHandler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv


def test_ime_fcitx5(host_bin: str, display: str, base: str, tmp_dir: str):
    """Test fcitx5 IME in embedded (reparented) mode inside a private DBus session."""
    ime_home = os.path.join(tmp_dir, "ime-home")
    os.makedirs(os.path.join(ime_home, "config", "fcitx5", "conf"), exist_ok=True)
    os.makedirs(os.path.join(ime_home, "data"), exist_ok=True)
    os.makedirs(os.path.join(ime_home, "cache"), exist_ok=True)
    with open(os.path.join(ime_home, "config", "fcitx5", "profile"), "w") as f:
        f.write(
            "[Groups/0]\nName=Default\nDefault Layout=us\nDefaultIM=chewing\n\n"
            "[Groups/0/Items/0]\nName=keyboard-us\nLayout=\n\n"
            "[Groups/0/Items/1]\nName=chewing\nLayout=\n\n"
            "[GroupOrder]\n0=Default\n"
        )
    bus_conf = os.path.join(ime_home, "session.conf")
    with open(bus_conf, "w") as f:
        f.write(
            '<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"\n'
            ' "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">\n'
            "<busconfig><type>session</type><listen>unix:tmpdir=/tmp</listen>"
            "<auth>EXTERNAL</auth><policy context=\"default\">"
            "<allow send_destination=\"*\" eavesdrop=\"true\"/>"
            "<allow eavesdrop=\"true\"/><allow own=\"*\"/></policy></busconfig>\n"
        )

    # Start private dbus-daemon
    dbus_proc = subprocess.Popen(
        ["dbus-daemon", f"--config-file={bus_conf}", "--print-address=1", "--nofork"],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
    )
    dbus_addr = dbus_proc.stdout.readline().strip()
    fcitx_proc = None
    parent_win = X11ParentWindow(display, 700, 500, x=80, y=60)
    ime_client = None
    try:
        ime_env = os.environ.copy()
        ime_env["DISPLAY"] = display
        ime_env["DBUS_SESSION_BUS_ADDRESS"] = dbus_addr
        ime_env["HOME"] = ime_home
        ime_env["XDG_CONFIG_HOME"] = os.path.join(ime_home, "config")
        ime_env["XDG_DATA_HOME"] = os.path.join(ime_home, "data")
        ime_env["XDG_CACHE_HOME"] = os.path.join(ime_home, "cache")
        ime_env.pop("WAYLAND_DISPLAY", None)

        fcitx_proc = subprocess.Popen(
            ["fcitx5", "--disable=wayland,waylandim,kimpanel,notificationitem"],
            env=ime_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        # Wait for fcitx5 to register on DBus
        for _ in range(50):
            r = subprocess.run(["fcitx5-remote"], env=ime_env, capture_output=True, text=True)
            if r.returncode == 0 and r.stdout.strip() in ("1", "2"):
                break
            time.sleep(0.1)

        # Launch ecef-host with XMODIFIERS=@im=fcitx and QT_IM_MODULE unset (verify auto-detection!)
        ime_client = HostClient(host_bin, display, extra_env={
            "DBUS_SESSION_BUS_ADDRESS": dbus_addr,
            "XMODIFIERS": "@im=fcitx",
            "GTK_IM_MODULE": None,
            "QT_IM_MODULE": None,
        })
        ime_client.send(ECEF_MSG_HELLO, 0, {"version": 1}, serial=1)
        ime_client.wait_event(lambda e: e[0] == ECEF_MSG_HELLO_REPLY)

        ime_client.send(ECEF_CMD_CREATE_VIEW, 1, {"url": f"{base}/ime.html", "toplevel": False})
        ime_client.send(ECEF_CMD_REPARENT, 1, {"parent": parent_win.win, "outer": parent_win.win})
        ime_client.send(ECEF_CMD_RESIZE, 1, {"x": 0, "y": 0, "w": 700, "h": 500})
        ime_client.send(ECEF_CMD_SET_VISIBLE, 1, {"visible": True})
        ime_client.wait_event(
            lambda e: e[0] == ECEF_EVT_LOAD_STATE and e[2] == 1 and e[4].get("state") == "succeeded"
        )
        ime_client.send(ECEF_CMD_SET_FOCUS, 1, {"focused": True})
        ime_client.drain(0.3)

        # Activate chewing IM via fcitx5-remote -o
        subprocess.run(["fcitx5-remote", "-o"], env=ime_env, check=True, timeout=5)
        time.sleep(0.2)
        # Type Zhuyin for "中" (5 j / <space>) then Return to commit
        xdo(display, "key", "5", "j", "slash", "space", "Return")
        ime_client.drain(0.4)

        ime_client.send(ECEF_CMD_EXEC_JS, 1, {
            "code": "({val: document.getElementById('ime').value, comp: window._compEvents})",
            "world": 0,
        }, serial=5)
        ev_res = ime_client.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == 5)
        res = ev_res[4].get("value") or {}
        val = res.get("val", "")
        comp = res.get("comp", [])
        has_non_ascii = any(ord(ch) > 127 for ch in val)
        assert has_non_ascii and len(comp) > 0, f"IME composition failed: val={val!r}, comp={comp!r}"

        # C-g and M-x escape during active fcitx5 preedit while Escape still reaches IME
        ime_client.send(ECEF_CMD_SET_KEYS, 0, {
            "unfocus": [{"key": "C-g"}, {"key": "<escape>"}],
            "forward": [{"key": "M-x"}],
        })
        ime_client.drain(0.1)
        ev_idx = len(ime_client.events)
        # Start a new Zhuyin preedit ("5 j" without committing)
        xdo(display, "key", "5", "j")
        ime_client.drain(0.25)
        # C-g must escape insert mode even with active preedit
        xdo(display, "key", "ctrl+g")
        ev_cg = ime_client.wait_event(
            lambda e: e[0] == ECEF_EVT_KEY and e[2] == 1 and e[4].get("unfocus") is True,
            timeout=5.0, start_idx=ev_idx,
        )
        assert not ev_cg[4].get("spec"), f"expected unfocus C-g without spec: {ev_cg}"

        # Re-focus, start preedit again, and verify M-x escapes and forwards
        ime_client.send(ECEF_CMD_SET_FOCUS, 1, {"focused": True})
        ime_client.drain(0.2)
        ev_idx = len(ime_client.events)
        xdo(display, "key", "5", "j")
        ime_client.drain(0.25)
        xdo(display, "key", "alt+x")
        ev_mx = ime_client.wait_event(
            lambda e: e[0] == ECEF_EVT_KEY and e[2] == 1
            and (e[4].get("forwarded") is True or e[4].get("spec") == "M-x"),
            timeout=5.0, start_idx=ev_idx,
        )
        assert ev_mx[4].get("unfocus") is True, f"expected unfocus on M-x: {ev_mx}"

        # Unfocus cleanly commits/resets IME
        ime_client.send(ECEF_CMD_SET_FOCUS, 1, {"focused": False})
        ime_client.drain(0.15)
        ime_client.send(ECEF_MSG_SHUTDOWN, 0, {})
        rc = ime_client.proc.wait(timeout=10)
        assert rc == 0, f"ime_client SHUTDOWN exit code={rc}"
        print(f"[PASS] 18. IME (GTK_IM_MODULE fcitx5 embedded): composed {val!r} ({len(comp)} comp events)")
    finally:
        if ime_client:
            ime_client.close()
        parent_win.close()
        if fcitx_proc and fcitx_proc.poll() is None:
            fcitx_proc.terminate()
            try:
                fcitx_proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                fcitx_proc.kill()
        if dbus_proc.poll() is None:
            dbus_proc.terminate()
            try:
                dbus_proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                dbus_proc.kill()


def test_wayland_toplevel(host_bin: str, base: str, tmp_dir: str):
    """Exercise QT_QPA_PLATFORM=wayland top-level mode against headless gnome-shell."""
    rt_dir = os.path.join(tmp_dir, "wl-runtime")
    os.makedirs(rt_dir, mode=0o700, exist_ok=True)
    bus_conf = os.path.join(tmp_dir, "wl-bus.conf")
    with open(bus_conf, "w") as f:
        f.write(
            '<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"\n'
            ' "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">\n'
            "<busconfig><type>session</type><listen>unix:tmpdir=/tmp</listen>"
            "<auth>EXTERNAL</auth><policy context=\"default\">"
            "<allow send_destination=\"*\" eavesdrop=\"true\"/>"
            "<allow eavesdrop=\"true\"/><allow own=\"*\"/></policy></busconfig>\n"
        )
    dbus_proc = subprocess.Popen(
        ["dbus-daemon", f"--config-file={bus_conf}", "--print-address=1", "--nofork"],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
    )
    dbus_addr = dbus_proc.stdout.readline().strip()
    gs_proc = None
    wl_client = None
    try:
        for sub in ("gs-config", "gs-data", "gs-cache"):
            os.makedirs(os.path.join(rt_dir, sub), exist_ok=True)
        gs_env = os.environ.copy()
        gs_env["XDG_RUNTIME_DIR"] = rt_dir
        gs_env["DBUS_SESSION_BUS_ADDRESS"] = dbus_addr
        gs_env["XDG_SESSION_TYPE"] = "wayland"
        gs_env["NO_AT_BRIDGE"] = "1"
        gs_env["GTK_A11Y"] = "none"
        gs_env["GNOME_ACCESSIBILITY"] = "0"
        gs_env["XDG_CONFIG_HOME"] = os.path.join(rt_dir, "gs-config")
        gs_env["XDG_DATA_HOME"] = os.path.join(rt_dir, "gs-data")
        gs_env["XDG_CACHE_HOME"] = os.path.join(rt_dir, "gs-cache")
        gs_env.pop("DISPLAY", None)
        gs_env.pop("WAYLAND_DISPLAY", None)
        gs_proc = subprocess.Popen(
            ["gnome-shell", "--headless", "--wayland", "--no-x11", "--virtual-monitor", "1280x900"],
            env=gs_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        wl_sock = None
        for _ in range(100):
            for name in os.listdir(rt_dir):
                if name.startswith("wayland-") and not name.endswith(".lock"):
                    wl_sock = name
                    break
            if wl_sock:
                break
            time.sleep(0.1)
        assert wl_sock, "headless gnome-shell did not create Wayland socket"

        wl_client = HostClient(host_bin, "", wayland=True, extra_env={
            "XDG_RUNTIME_DIR": rt_dir,
            "WAYLAND_DISPLAY": wl_sock,
            "DBUS_SESSION_BUS_ADDRESS": dbus_addr,
            "DISPLAY": None,
        })
        wl_client.send(ECEF_MSG_HELLO, 0, {"version": 1}, serial=1)
        ev = wl_client.wait_event(lambda e: e[0] == ECEF_MSG_HELLO_REPLY, timeout=25.0)
        assert ev[4].get("ok") is True and ev[4].get("platform") == "wayland", f"bad wl hello: {ev}"

        wl_client.send(ECEF_CMD_CREATE_VIEW, 1, {
            "url": f"{base}/page1.html",
            "toplevel": True,
            "title": "Wayland EWM",
            "scale": 1.5,
            "javascript_can_open_windows": True,
        })
        ev_xw = wl_client.wait_event(lambda e: e[0] == ECEF_EVT_XWINDOW and e[2] == 1)
        assert ev_xw[4].get("token") == "ecef-1", f"bad wayland token: {ev_xw}"
        wl_client.wait_event(
            lambda e: e[0] == ECEF_EVT_LOAD_STATE and e[2] == 1 and e[4].get("state") == "succeeded",
            timeout=15.0,
        )
        wl_client.send(ECEF_CMD_EXEC_JS, 1, {"code": "document.title", "world": 0}, serial=2)
        ev_js = wl_client.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == 2)
        assert ev_js[4].get("value") == "Page One"

        # Wayland top-level activation + ECEF_CMD_SET_FOCUS gives document.hasFocus()==true
        wl_client.send(ECEF_CMD_SET_FOCUS, 1, {"focused": True})
        wl_client.drain(0.2)
        wl_client.send(ECEF_CMD_EXEC_JS, 1, {"code": "document.hasFocus()", "world": 0}, serial=20)
        ev_foc = wl_client.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == 20)
        assert ev_foc[4].get("value") is True, f"expected document.hasFocus()==true on Wayland: {ev_foc}"
        wl_client.send(ECEF_CMD_SET_FOCUS, 1, {"focused": False})
        wl_client.drain(0.1)
        wl_client.send(ECEF_CMD_SET_FOCUS, 1, {"focused": True})
        wl_client.drain(0.15)
        wl_client.send(ECEF_CMD_EXEC_JS, 1, {"code": "document.hasFocus()", "world": 0}, serial=21)
        ev_foc2 = wl_client.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == 21)
        assert ev_foc2[4].get("value") is True, f"expected document.hasFocus()==true after refocus: {ev_foc2}"

        # Fast data: URL title before map still reports pairing token and emits title
        ev_idx2 = len(wl_client.events)
        wl_client.send(ECEF_CMD_CREATE_VIEW, 2, {
            "url": "data:text/html,<title>FastTitle</title><h1>Hi</h1>",
            "toplevel": True,
        })
        ev_xw2 = wl_client.wait_event(lambda e: e[0] == ECEF_EVT_XWINDOW and e[2] == 2, start_idx=ev_idx2)
        assert ev_xw2[4].get("token") == "ecef-2", f"bad fast-title wayland token: {ev_xw2}"
        wl_client.wait_event(
            lambda e: e[0] == ECEF_EVT_TITLE and e[2] == 2 and e[4].get("title") == "FastTitle",
            timeout=10.0, start_idx=ev_idx2,
        )
        wl_client.send(ECEF_CMD_DESTROY_VIEW, 2, {})

        # Wayland top-level popup inherits toplevel + scale, emits NEW_VIEW before XWINDOW(token)
        ev_idx = len(wl_client.events)
        wl_client.send(ECEF_CMD_EXEC_JS, 1, {
            "code": "(function(){var r=document.getElementById('openbtn').getBoundingClientRect();return [r.left+r.width/2,r.top+r.height/2];})()",
            "world": 0,
        }, serial=3)
        ev_pt = wl_client.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == 3)
        pt = ev_pt[4]["value"]
        wl_client.send(ECEF_CMD_CLICK, 1, {"x": float(pt[0]), "y": float(pt[1]), "button": 1})
        ev_nv = wl_client.wait_event(lambda e: e[0] == ECEF_EVT_NEW_VIEW, timeout=10.0, start_idx=ev_idx)
        popup_id = ev_nv[2]
        assert (popup_id & ECEF_VIEW_HOST_BIT) != 0 and ev_nv[4].get("opener") == 1, f"bad wl popup: {ev_nv}"
        nv_pos = wl_client.events.index(ev_nv, ev_idx)
        ev_pxw = wl_client.wait_event(
            lambda e: e[0] == ECEF_EVT_XWINDOW and e[2] == popup_id,
            timeout=10.0, start_idx=ev_idx,
        )
        xw_pos = wl_client.events.index(ev_pxw, ev_idx)
        assert xw_pos > nv_pos, f"Wayland popup XWINDOW arrived before NEW_VIEW: nv={nv_pos} xw={xw_pos}"
        assert ev_pxw[4].get("token") == f"ecef-{popup_id}", f"bad wl popup token: {ev_pxw}"
        assert (ev_pxw[1] & ECEF_FLAG_ESSENTIAL) != 0
        wl_client.wait_event(
            lambda e: e[0] == ECEF_EVT_TITLE and e[2] == popup_id and e[4].get("title") == "Page Two",
            timeout=10.0, start_idx=ev_idx,
        )
        wl_client.send(ECEF_CMD_EXEC_JS, popup_id, {"code": "window.devicePixelRatio", "world": 0}, serial=4)
        ev_pdpr = wl_client.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == 4)
        assert abs(float(ev_pdpr[4].get("value", 0)) - 1.5) < 0.1, f"bad wl popup scale: {ev_pdpr}"
        wl_client.send(ECEF_CMD_DESTROY_VIEW, popup_id, {})

        wl_client.send(ECEF_MSG_SHUTDOWN, 0, {})
        assert wl_client.proc.wait(timeout=10) == 0
        print(f"[PASS] 24. Wayland top-level mode (WAYLAND_DISPLAY={wl_sock}, app_id='org.gnu.emacs.ecef')")
    finally:
        if wl_client:
            wl_client.close()
        if gs_proc and gs_proc.poll() is None:
            gs_proc.terminate()
            try:
                gs_proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                gs_proc.kill()
        if dbus_proc.poll() is None:
            dbus_proc.terminate()
            try:
                dbus_proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                dbus_proc.kill()


def host_fd_and_rss(pid: int):
    non_shm4k = 0
    shm4k = 0
    fd_dir = f"/proc/{pid}/fd"
    for f in os.listdir(fd_dir):
        p = f"{fd_dir}/{f}"
        try:
            target = os.readlink(p)
            if "/dev/shm" in target and os.stat(p).st_size == 4096:
                shm4k += 1
            else:
                non_shm4k += 1
        except OSError:
            pass
    rss_kb = 0
    with open(f"/proc/{pid}/status") as f:
        for line in f:
            if line.startswith("VmRSS:"):
                rss_kb = int(line.split()[1])
                break
    return non_shm4k, shm4k, rss_kb // 1024


def test_view_churn_leak(host_bin: str, display: str, base: str):
    """Regression test for P4 soak FD/RSS leak: open/load/close 50 views."""
    pw = X11ParentWindow(display, 800, 600)
    cl = HostClient(host_bin, display)
    try:
        cl.send(ECEF_MSG_HELLO, 0, {"version": 1}, serial=1)
        cl.wait_event(lambda e: e[0] == ECEF_MSG_HELLO_REPLY)
        # Warm up 5 views so Chromium's one-time pools settle
        for i in range(1, 6):
            ev_idx = len(cl.events)
            cl.send(ECEF_CMD_CREATE_VIEW, i, {"url": f"{base}/page1.html"})
            cl.send(ECEF_CMD_REPARENT, i, {"parent": pw.win, "outer": pw.win})
            cl.send(ECEF_CMD_RESIZE, i, {"x": 0, "y": 0, "w": 600, "h": 400})
            cl.send(ECEF_CMD_SET_VISIBLE, i, {"visible": True})
            cl.wait_event(
                lambda e, v=i: e[0] == ECEF_EVT_LOAD_STATE and e[2] == v and e[4].get("state") == "succeeded",
                start_idx=ev_idx,
            )
            cl.send(ECEF_CMD_DESTROY_VIEW, i, {})
            cl.drain(0.03)
        cl.drain(0.5)
        b_non, b_shm4k, b_rss = host_fd_and_rss(cl.proc.pid)

        n_views = 50
        for i in range(6, 6 + n_views):
            ev_idx = len(cl.events)
            cl.send(ECEF_CMD_CREATE_VIEW, i, {"url": f"{base}/page1.html"})
            cl.send(ECEF_CMD_REPARENT, i, {"parent": pw.win, "outer": pw.win})
            cl.send(ECEF_CMD_RESIZE, i, {"x": 0, "y": 0, "w": 600, "h": 400})
            cl.send(ECEF_CMD_SET_VISIBLE, i, {"visible": True})
            cl.wait_event(
                lambda e, v=i: e[0] == ECEF_EVT_LOAD_STATE and e[2] == v and e[4].get("state") == "succeeded",
                start_idx=ev_idx,
            )
            cl.send(ECEF_CMD_DESTROY_VIEW, i, {})
            cl.drain(0.03)
        cl.drain(0.5)
        a_non, a_shm4k, a_rss = host_fd_and_rss(cl.proc.pid)
        non_delta = a_non - b_non
        shm4k_delta = a_shm4k - b_shm4k
        rss_delta = a_rss - b_rss
        # Strict check on all non-shm4k FDs (sockets, dmabufs, /dev/dri, pipes,
        # eventfds, eventpolls, regular files): must stay flat.
        assert non_delta <= 4, (
            f"Non-shm4k FD leak across {n_views} view churn: {b_non} -> {a_non} (delta={non_delta:+d})"
        )
        # Bound retained 4 KiB /dev/shm/.org.chromium.Chromium.* FDs in the
        # browser process after view destruction strictly at <= 1 per view.
        assert shm4k_delta <= n_views, (
            f"shm4k FD leak exceeded 1/view across {n_views} views: {b_shm4k} -> {a_shm4k} (delta={shm4k_delta:+d})"
        )
        assert rss_delta <= 40, f"RSS leak across {n_views} view churn: {b_rss} -> {a_rss} MB (delta={rss_delta:+d} MB)"
        cl.send(ECEF_MSG_SHUTDOWN, 0, {})
        assert cl.proc.wait(timeout=10) == 0
        print(
            f"[PASS] 26. {n_views}-view churn FD/RSS stability: "
            f"non_shm4k {b_non}->{a_non} ({non_delta:+d}), "
            f"shm4k {b_shm4k}->{a_shm4k} ({shm4k_delta:+d}, <=1/view), "
            f"rss {b_rss}->{a_rss} MB ({rss_delta:+d} MB)"
        )
    finally:
        cl.close()
        pw.close()


def host_rss_kb(pid: int) -> int:
    with open(f"/proc/{pid}/status") as f:
        for line in f:
            if line.startswith("VmRSS:"):
                return int(line.split()[1])
    return 0


def tree_rss_kb(root_pid: int) -> int:
    """Return total VmRSS (KiB) across root_pid and all descendant helper processes."""
    total = 0
    for pid in proc_tree_pids(root_pid):
        try:
            total += host_rss_kb(pid)
        except OSError:
            pass
    return total


def test_view_churn_rss_reclaim(host_bin: str, display: str, base: str):
    """Regression test: destroying 10 views reclaims >= 60% of peak-minus-base RSS within 5s."""
    pw = X11ParentWindow(display, 900, 700)
    cl = HostClient(host_bin, display)
    try:
        cl.send(ECEF_MSG_HELLO, 0, {"version": 1}, serial=1)
        cl.wait_event(lambda e: e[0] == ECEF_MSG_HELLO_REPLY)

        ev_idx = len(cl.events)
        cl.send(ECEF_CMD_CREATE_VIEW, 1, {"url": f"{base}/page1.html"})
        cl.send(ECEF_CMD_REPARENT, 1, {"parent": pw.win, "outer": pw.win})
        cl.send(ECEF_CMD_RESIZE, 1, {"x": 0, "y": 0, "w": 800, "h": 600})
        cl.send(ECEF_CMD_SET_VISIBLE, 1, {"visible": True})
        cl.wait_event(
            lambda e: e[0] == ECEF_EVT_LOAD_STATE and e[2] == 1 and e[4].get("state") == "succeeded",
            start_idx=ev_idx,
        )
        cl.drain(1.0)
        base_kb = tree_rss_kb(cl.proc.pid)

        ev_idx = len(cl.events)
        for vid in range(2, 12):
            cl.send(ECEF_CMD_CREATE_VIEW, vid, {"url": f"{base}/interactive.html"})
            cl.send(ECEF_CMD_REPARENT, vid, {"parent": pw.win, "outer": pw.win})
            cl.send(ECEF_CMD_RESIZE, vid, {"x": 0, "y": 0, "w": 800, "h": 600})
            cl.send(ECEF_CMD_SET_VISIBLE, vid, {"visible": True})
        for vid in range(2, 12):
            cl.wait_event(
                lambda e, v=vid: e[0] == ECEF_EVT_LOAD_STATE and e[2] == v and e[4].get("state") == "succeeded",
                timeout=20.0, start_idx=ev_idx,
            )
        cl.drain(1.0)
        peak_kb = tree_rss_kb(cl.proc.pid)
        peak_delta_kb = peak_kb - base_kb
        assert peak_delta_kb >= 5 * 1024, (
            f"unexpectedly small 10-view RSS delta: base={base_kb/1024:.1f}MB peak={peak_kb/1024:.1f}MB"
        )

        for vid in range(2, 12):
            cl.send(ECEF_CMD_DESTROY_VIEW, vid, {})

        best_reclaim_pct = 0.0
        after_kb = peak_kb
        deadline = time.monotonic() + 5.0
        while time.monotonic() < deadline:
            cl.drain(0.25)
            after_kb = tree_rss_kb(cl.proc.pid)
            reclaim_pct = 100.0 * (peak_kb - after_kb) / peak_delta_kb
            if reclaim_pct > best_reclaim_pct:
                best_reclaim_pct = reclaim_pct
            if reclaim_pct >= 60.0:
                break

        assert best_reclaim_pct >= 60.0, (
            f"ecef-host reclaimed only {best_reclaim_pct:.1f}% (< 60%) of 10-view RSS delta within 5s: "
            f"base={base_kb/1024:.1f}MB peak={peak_kb/1024:.1f}MB after={after_kb/1024:.1f}MB"
        )

        # Surviving base view remains responsive
        ev_idx = len(cl.events)
        cl.send(ECEF_CMD_EXEC_JS, 1, {"code": "document.title", "world": 0}, serial=42)
        ev_js = cl.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == 42, start_idx=ev_idx)
        assert ev_js[4].get("value") == "Page One", f"base view broken after churn: {ev_js}"

        cl.send(ECEF_MSG_SHUTDOWN, 0, {})
        assert cl.proc.wait(timeout=10) == 0
        print(
            f"[PASS] 30. 10-view churn RSS reclaim: base={base_kb/1024:.1f}MB "
            f"peak={peak_kb/1024:.1f}MB after={after_kb/1024:.1f}MB "
            f"reclaim={best_reclaim_pct:.1f}% (>= 60%)"
        )
    finally:
        cl.close()
        pw.close()


def test_burst_destroy_ping_latency(host_bin: str, display: str, base: str):
    """Regression test: destroying 10 views in a burst must not starve ECEF_MSG_PING/PONG."""
    pw = X11ParentWindow(display, 800, 600)
    cl = HostClient(host_bin, display)
    try:
        cl.send(ECEF_MSG_HELLO, 0, {"version": 1}, serial=1)
        cl.wait_event(lambda e: e[0] == ECEF_MSG_HELLO_REPLY)
        view_ids = list(range(1, 11))
        ev_idx = len(cl.events)
        for vid in view_ids:
            cl.send(ECEF_CMD_CREATE_VIEW, vid, {"url": f"{base}/anim.html", "toplevel": False})
            cl.send(ECEF_CMD_REPARENT, vid, {"parent": pw.win, "outer": pw.win})
            cl.send(ECEF_CMD_RESIZE, vid, {"x": 0, "y": 0, "w": 600, "h": 400})
            cl.send(ECEF_CMD_SET_VISIBLE, vid, {"visible": True})
        for vid in view_ids:
            cl.wait_event(
                lambda e, v=vid: e[0] == ECEF_EVT_LOAD_STATE and e[2] == v and e[4].get("state") == "succeeded",
                timeout=20.0, start_idx=ev_idx,
            )

        # Destroy all 10 views in a single burst, then immediately probe PING/PONG latency.
        for vid in view_ids:
            cl.send(ECEF_CMD_DESTROY_VIEW, vid, {})

        latencies_ms = []
        t_end = time.monotonic() + 1.2
        seq = 1
        while time.monotonic() < t_end or seq <= 25:
            ser = 1000 + seq
            ping_idx = len(cl.events)
            t0 = time.monotonic()
            cl.send(ECEF_MSG_PING, 0, {"seq": seq}, serial=ser, flags=ECEF_FLAG_HIGH_PRIORITY)
            ev = cl.wait_event(
                lambda e, s=ser: e[0] == ECEF_MSG_PONG and e[3] == s,
                timeout=2.0, start_idx=ping_idx,
            )
            dt_ms = (time.monotonic() - t0) * 1000.0
            assert ev[4].get("seq") == seq
            latencies_ms.append(dt_ms)
            seq += 1
            if time.monotonic() >= t_end and seq > 25:
                break
            time.sleep(0.02)

        max_ms = max(latencies_ms)
        assert max_ms < 300.0, f"Burst 10-view destroy starved PONG: max={max_ms:.1f}ms (all={[round(x, 1) for x in latencies_ms[:15]]})"
        cl.send(ECEF_MSG_SHUTDOWN, 0, {})
        assert cl.proc.wait(timeout=10) == 0
        print(f"[PASS] 27. Burst 10-view destroy PONG latency: max={max_ms:.1f}ms (< 300ms, n={len(latencies_ms)})")
    finally:
        cl.close()
        pw.close()


def test_hidpi_qt_scale_factor(host_bin: str, display: str, base: str):
    """Qt-only QT_SCALE_FACTOR test (N/A for CEF; X11 DPR covered by test #29)."""
    del host_bin, display, base
    print("[SKIP] 28. QT_SCALE_FACTOR N/A on CEF (X11 HiDPI uses Xft.dpi/XSETTINGS, covered in #29)")


def x11_get_geometry(display: str, xid: int):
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
    dpy = lib.XOpenDisplay(display.encode())
    assert dpy, f"XOpenDisplay({display}) failed"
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


def test_hidpi_exact_physical_geometry(host_bin: str, display: str, base: str):
    """Verify exact physical X11 geometry (0px error) at Xft.dpi=192 (DPR=2) and DPR=4 with odd edges."""
    env = os.environ.copy()
    env["DISPLAY"] = display
    env.pop("WAYLAND_DISPLAY", None)
    old_xrdb = subprocess.run(["xrdb", "-query"], env=env, capture_output=True, text=True).stdout
    subprocess.run(["xrdb", "-merge"], input="Xft.dpi: 192\n", text=True, env=env, check=True)
    try:
        for label, extra_env, rects in [
            ("DPR=2", {}, [(1, 3, 833, 601), (1, 3, 834, 601), (17, 5, 417, 303)]),
            ("DPR=4", {"QT_SCALE_FACTOR": "2"}, [(3, 5, 833, 601), (3, 5, 834, 601), (19, 7, 417, 303)]),
        ]:
            pw = X11ParentWindow(display, 1000, 750)
            cl = HostClient(host_bin, display, extra_env=extra_env)
            try:
                cl.send(ECEF_MSG_HELLO, 0, {"version": 1}, serial=1)
                cl.wait_event(lambda e: e[0] == ECEF_MSG_HELLO_REPLY)
                cl.send(ECEF_CMD_CREATE_VIEW, 1, {"url": f"{base}/page1.html"})
                cl.send(ECEF_CMD_REPARENT, 1, {"parent": pw.win, "outer": pw.win})
                r0 = rects[0]
                cl.send(ECEF_CMD_RESIZE, 1, {"x": r0[0], "y": r0[1], "w": r0[2], "h": r0[3]})
                cl.send(ECEF_CMD_SET_VISIBLE, 1, {"visible": True})
                ev_xw = cl.wait_event(lambda e: e[0] == ECEF_EVT_XWINDOW and e[2] == 1)
                xid = ev_xw[4]["xid"]
                cl.wait_event(
                    lambda e: e[0] == ECEF_EVT_LOAD_STATE and e[2] == 1 and e[4].get("state") == "succeeded"
                )
                cl.drain(0.3)
                assert x11_get_geometry(display, xid) == r0, f"{label} after load: {x11_get_geometry(display, xid)} != {r0}"

                cl.send(ECEF_CMD_SET_FOCUS, 1, {"focused": True})
                xdo(display, "mousemove", "200", "200", "click", "1")
                cl.drain(0.25)
                assert x11_get_geometry(display, xid) == r0, f"{label} after focus/click: {x11_get_geometry(display, xid)} != {r0}"

                for r in rects[1:]:
                    cl.send(ECEF_CMD_RESIZE, 1, {"x": r[0], "y": r[1], "w": r[2], "h": r[3]})
                    cl.drain(0.25)
                    assert x11_get_geometry(display, xid) == r, f"{label} resize {r}: {x11_get_geometry(display, xid)}"

                cl.send(ECEF_MSG_SHUTDOWN, 0, {})
                assert cl.proc.wait(timeout=10) == 0
            finally:
                cl.close()
                pw.close()
        print("[PASS] 29. HiDPI exact physical X11 geometry (0px error at Xft.dpi=192 DPR=2 & DPR=4 with odd edges)")
    finally:
        subprocess.run(["xrdb", "-load"], input=old_xrdb, text=True, env=env, check=False)


def _gpu_process_pids(root_pid: int):
    pids = []
    for p in proc_tree_pids(root_pid):
        if p == root_pid:
            continue
        try:
            with open(f"/proc/{p}/cmdline", "rb") as f:
                if b"--type=gpu-process" in f.read():
                    pids.append(p)
        except OSError:
            pass
    return pids


def test_gpu_crash(host_bin: str, display: str):
    """Exercise chrome://gpucrash (GPU subprocess respawn or GPU_FAILED/exit) + software-GL refusal."""
    c = HostClient(host_bin, display)
    try:
        c.send(ECEF_MSG_HELLO, 0, {"version": 1}, serial=1)
        c.wait_event(lambda e: e[0] == ECEF_MSG_HELLO_REPLY, timeout=20.0)
        # Phase 1: wait event-driven for initial view load so cold Chromium/GPU
        # startup time under heavy CPU load is not charged against the crash wait.
        c.send(ECEF_CMD_CREATE_VIEW, 1, {"url": "data:text/html,<title>gpu-pre</title>", "toplevel": True})
        c.send(ECEF_CMD_RESIZE, 1, {"x": 0, "y": 0, "w": 400, "h": 300})
        c.send(ECEF_CMD_SET_VISIBLE, 1, {"visible": True})
        c.wait_event(
            lambda e: e[0] == ECEF_EVT_LOAD_STATE and e[2] == 1 and e[4].get("state") == "succeeded",
            timeout=25.0,
        )
        gpu_before = _gpu_process_pids(c.proc.pid)
        assert gpu_before, "expected out-of-process --type=gpu-process child before chrome://gpucrash"

        # Phase 2: trigger chrome://gpucrash and observe GPU_FAILED, host exit, or
        # out-of-process GPU crash & respawn with the view remaining responsive.
        seen = len(c.events)
        c.send(ECEF_CMD_LOAD_URL, 1, {"url": "chrome://gpucrash"})
        deadline = time.monotonic() + 25.0
        outcome = "timeout"
        while time.monotonic() < deadline:
            rc = c.proc.poll()
            if rc is not None:
                outcome = f"host-exited({rc})"
                break
            rem = max(0.05, min(0.25, deadline - time.monotonic()))
            try:
                c._poll_once(rem)
            except (EOFError, ConnectionResetError):
                rc = c.proc.wait(timeout=10)
                outcome = f"host-exited({rc})"
                break
            while seen < len(c.events):
                ev = c.events[seen]
                seen += 1
                if ev[0] == ECEF_EVT_GPU_FAILED:
                    outcome = f"GPU_FAILED({ev[4]})"
                    break
            if outcome != "timeout":
                break
            gpu_now = _gpu_process_pids(c.proc.pid)
            if gpu_now and gpu_now != gpu_before:
                js_idx = len(c.events)
                c.send(ECEF_CMD_EXEC_JS, 1, {"code": "document.title", "world": 0}, serial=901)
                ev_js = c.wait_event(
                    lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == 901,
                    timeout=5.0, start_idx=js_idx,
                )
                assert ev_js[4].get("value") == "gpu-pre", f"view broken after GPU respawn: {ev_js}"
                outcome = f"gpu-respawned({gpu_before[0]}->{gpu_now[0]})"
                break
        assert outcome != "timeout", "chrome://gpucrash had no effect"
        if c.proc.poll() is None:
            c.send(ECEF_MSG_SHUTDOWN, 0, {})
            assert c.proc.wait(timeout=10) == 0
    finally:
        c.close()

    # Phase 3: GPU-only product policy refuses LIBGL_ALWAYS_SOFTWARE=1 and emits ECEF_EVT_GPU_FAILED.
    c_sw = HostClient(host_bin, display, extra_env={"LIBGL_ALWAYS_SOFTWARE": "1"})
    try:
        rc_sw = c_sw.proc.wait(timeout=10)
        try:
            while True:
                c_sw._poll_once(0.1)
        except (EOFError, ConnectionResetError, OSError):
            pass
        assert rc_sw != 0, f"expected non-zero exit with LIBGL_ALWAYS_SOFTWARE=1, got {rc_sw}"
        gpu_ev = [e for e in c_sw.events if e[0] == ECEF_EVT_GPU_FAILED]
        assert gpu_ev, f"expected ECEF_EVT_GPU_FAILED under LIBGL_ALWAYS_SOFTWARE=1, got {c_sw.events}"
        print(f"[PASS] 25. GPU crash ({outcome}) + software-GL refusal (GPU_FAILED rc={rc_sw})")
    finally:
        c_sw.close()


def test_audio_mute_and_audible(host_bin: str, display: str, base: str):
    """Verify ECEF_CMD_SET_AUDIO_MUTED and ECEF_EVT_AUDIO_STATE (audible + muted)."""
    cl = HostClient(host_bin, display)
    try:
        cl.send(ECEF_MSG_HELLO, 0, {"version": 1}, serial=1)
        cl.wait_event(lambda e: e[0] == ECEF_MSG_HELLO_REPLY)
        cl.send(ECEF_CMD_CREATE_VIEW, 1, {"url": f"{base}/audio.html", "toplevel": True})
        cl.send(ECEF_CMD_RESIZE, 1, {"x": 0, "y": 0, "w": 400, "h": 300})
        cl.send(ECEF_CMD_SET_VISIBLE, 1, {"visible": True})
        cl.wait_event(
            lambda e: e[0] == ECEF_EVT_LOAD_STATE and e[2] == 1 and e[4].get("state") == "succeeded",
            timeout=15.0,
        )
        cl.drain(0.3)

        # 1. Mute -> emits coalescable ECEF_EVT_AUDIO_STATE with muted=True
        idx = len(cl.events)
        cl.send(ECEF_CMD_SET_AUDIO_MUTED, 1, {"muted": True})
        ev_m1 = cl.wait_event(
            lambda e: e[0] == ECEF_EVT_AUDIO_STATE and e[2] == 1 and e[4].get("muted") is True,
            timeout=5.0, start_idx=idx,
        )
        assert (ev_m1[1] & ECEF_FLAG_COALESCABLE) != 0, f"expected COALESCABLE flag: {ev_m1}"
        assert ev_m1[4].get("audible") is False, f"expected audible=False: {ev_m1}"

        # 2. Unmute -> emits ECEF_EVT_AUDIO_STATE with muted=False
        idx = len(cl.events)
        cl.send(ECEF_CMD_SET_AUDIO_MUTED, 1, {"muted": False})
        ev_m0 = cl.wait_event(
            lambda e: e[0] == ECEF_EVT_AUDIO_STATE and e[2] == 1 and e[4].get("muted") is False,
            timeout=5.0, start_idx=idx,
        )
        assert (ev_m0[1] & ECEF_FLAG_COALESCABLE) != 0, f"expected COALESCABLE flag: {ev_m0}"

        # 3. Play audio via trusted click -> emits ECEF_EVT_AUDIO_STATE with audible=True
        idx = len(cl.events)
        cl.send(ECEF_CMD_CLICK, 1, {"x": 50.0, "y": 40.0})
        ev_aud = cl.wait_event(
            lambda e: e[0] == ECEF_EVT_AUDIO_STATE and e[2] == 1 and e[4].get("audible") is True,
            timeout=10.0, start_idx=idx,
        )
        assert ev_aud[4].get("muted") is False, f"expected muted=False while audible: {ev_aud}"

        # 4. Mute while audible -> muted=True
        idx = len(cl.events)
        cl.send(ECEF_CMD_SET_AUDIO_MUTED, 1, {"muted": True})
        ev_am = cl.wait_event(
            lambda e: e[0] == ECEF_EVT_AUDIO_STATE and e[2] == 1 and e[4].get("muted") is True,
            timeout=5.0, start_idx=idx,
        )
        assert (ev_am[1] & ECEF_FLAG_COALESCABLE) != 0, f"expected COALESCABLE flag: {ev_am}"

        cl.send(ECEF_CMD_EXEC_JS, 1, {"code": "window.stopTone()", "world": 0}, serial=2)
        cl.send(ECEF_MSG_SHUTDOWN, 0, {})
        assert cl.proc.wait(timeout=10) == 0
        print("[PASS] 32. Audio mute toggle + recentlyAudible -> ECEF_EVT_AUDIO_STATE")
    finally:
        cl.close()


def test_hello_pipeline_flags(host_bin: str, display: str):
    """Verify HELLO_REPLY reports hw_accel=False/vaapi_requested=False when --disable-gpu is set."""
    cl = HostClient(
        host_bin,
        display,
        extra_env={"ECEF_CHROMIUM_FLAGS": "--disable-gpu --enable-features=WebRTCPipeWireCapturer"},
    )
    try:
        cl.send(ECEF_MSG_HELLO, 0, {"version": 1}, serial=1)
        ev = cl.wait_event(lambda e: e[0] == ECEF_MSG_HELLO_REPLY)
        d = ev[4]
        assert d.get("ok") is True and d.get("platform") == "x11", f"bad hello: {d}"
        assert d.get("hw_accel") is False, f"expected hw_accel=False with --disable-gpu: {d}"
        assert d.get("vaapi_requested") is False, f"expected vaapi_requested=False with --disable-gpu: {d}"
        assert d.get("pipewire") is True, f"expected pipewire=True with WebRTCPipeWireCapturer: {d}"
        cl.send(ECEF_MSG_SHUTDOWN, 0, {})
        assert cl.proc.wait(timeout=10) == 0
        print("[PASS] 31. HELLO_REPLY pipeline detection (--disable-gpu -> hw_accel=False, vaapi_requested=False, pipewire=True)")
    finally:
        cl.close()


def test_hw_video_decode_and_diag(host_bin: str, display: str, tmp_dir: str):
    """Hardware decode opt-in (--hw-video-decode), DIAG facts, and the host log file."""
    log = os.path.join(tmp_dir, "state", "ecef", "host.log")
    for opt_in in (False, True):
        args = ["--log-file=" + log] + (["--hw-video-decode"] if opt_in else [])
        cl = HostClient(host_bin, display, extra_env={"ECEF_CHROMIUM_FLAGS": None,
                                                     "ECEF_HW_VIDEO_DECODE": None},
                        extra_args=args)
        try:
            cl.send(ECEF_MSG_HELLO, 0, {"version": 1}, serial=1)
            hello = cl.wait_event(lambda e: e[0] == ECEF_MSG_HELLO_REPLY)[4]
            assert "vaapi" not in hello, f"old 'vaapi' key still sent: {hello}"
            # With VA-API enabled the opt-in adds the feature.
            assert hello.get("vaapi_requested") is (opt_in and hello.get("hw_accel") is True), (
                f"opt_in={opt_in}: {hello}")
            cl.send(ECEF_CMD_DIAG, 0, {}, serial=77)
            diag = cl.wait_event(lambda e: e[0] == ECEF_EVT_DIAG and e[3] == 77, timeout=15)[4]
            flags = diag.get("chromium", {}).get("flags", "")
            assert "--disable-software-rasterizer" in flags, f"flags: {flags}"
            toks = flags.split()
            en_feats = ",".join(t.split("=", 1)[1] for t in toks if t.startswith("--enable-features=")).split(",")
            dis_feats = ",".join(t.split("=", 1)[1] for t in toks if t.startswith("--disable-features=")).split(",")
            if hello.get("vaapi_requested"):
                assert "AcceleratedVideoDecodeLinuxGL" in en_feats, flags
                assert "--disable-accelerated-video-decode" not in toks, flags
            else:
                assert "--disable-accelerated-video-decode" in toks, flags
                assert "AcceleratedVideoDecodeLinuxGL" in dis_feats, flags
            assert "ZeroCopy" not in flags and "ignore-gpu-blocklist" not in flags, flags
            assert diag.get("gl", {}).get("renderer"), f"no GL renderer: {diag.get('gl')}"
            assert isinstance(diag.get("drm"), list) and diag["drm"], f"no DRM nodes: {diag}"
            assert diag["drm"][0].get("driver"), f"no DRM driver: {diag['drm']}"
            assert diag.get("vaapi", {}).get("status"), f"no VA-API status: {diag.get('vaapi')}"
            assert diag.get("x11", {}).get("vendor"), f"no X vendor: {diag.get('x11')}"
            assert diag.get("chromium", {}).get("chromium", "").count(".") == 3, diag.get("chromium")
            cl.send(ECEF_MSG_SHUTDOWN, 0, {})
            assert cl.proc.wait(timeout=10) == 0
        finally:
            cl.close()
        print(f"[PASS] 33{'b' if opt_in else 'a'}. hw-video-decode={opt_in}: "
              f"vaapi_requested={hello.get('vaapi_requested')} gl={diag['gl'].get('renderer')!r} "
              f"drm={diag['drm'][0].get('driver')} vaapi={diag['vaapi'].get('status')} "
              f"{diag['vaapi'].get('vendor', '')!r}")
    with open(log, encoding="utf-8", errors="replace") as f:
        text = f.read()
    assert text.count("==== ecef-host") == 2, f"host log header missing: {text[:400]}"
    assert (os.stat(log).st_mode & 0o777) == 0o600, oct(os.stat(log).st_mode)
    print(f"[PASS] 33c. host stderr -> {os.path.basename(log)} ({len(text)} bytes, 2 sessions)")


def run_tests(host_bin: str, display: str):
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), PageHandler)
    port = srv.server_address[1]
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{port}"

    tmp_dir_obj = tempfile.TemporaryDirectory(prefix="ecef-host-test-")
    tmp_dir = tmp_dir_obj.name
    https_srv = start_https_server(tmp_dir)
    https_base = f"https://127.0.0.1:{https_srv.server_address[1]}"

    parent_win = X11ParentWindow(display, 900, 700)
    client = HostClient(host_bin, display, extra_env={"ECEF_FREEZE_DELAY_MS": "100"})
    ffmpeg_proc = None

    try:
        # 1. Handshake & Heartbeat
        client.send(ECEF_MSG_HELLO, 0, {"version": 1}, serial=1)
        ev = client.wait_event(lambda e: e[0] == ECEF_MSG_HELLO_REPLY)
        assert ev[4].get("ok") is True and ev[4].get("backend") == "cef", f"bad hello: {ev}"
        assert ev[4].get("platform") == "x11", f"expected platform=x11 in HELLO_REPLY: {ev[4]}"
        assert ev[4].get("hw_accel") is True, f"expected hw_accel=True in HELLO_REPLY: {ev[4]}"
        # Chrome-equivalent default: VA-API decode only when requested.
        want_vaapi = "AcceleratedVideoDecodeLinuxGL" in os.environ.get("ECEF_CHROMIUM_FLAGS", "")
        assert ev[4].get("vaapi_requested") is want_vaapi, f"expected vaapi_requested={want_vaapi}: {ev[4]}"
        assert ev[4].get("pipewire") is True, f"expected pipewire=True in HELLO_REPLY: {ev[4]}"
        assert ev[4].get("nofile_soft", 0) > 0 and ev[4].get("nofile_soft") == ev[4].get("nofile_hard"), (
            f"RLIMIT_NOFILE soft != hard in HELLO_REPLY: {ev[4]}"
        )
        print(
            f"[PASS] 1a. HELLO / HELLO_REPLY (platform={ev[4]['platform']} "
            f"hw_accel={ev[4]['hw_accel']} vaapi_requested={ev[4]['vaapi_requested']} pipewire={ev[4]['pipewire']} "
            f"nofile={ev[4]['nofile_soft']}/{ev[4]['nofile_hard']})"
        )

        client.send(ECEF_MSG_PING, 0, {"seq": 7}, serial=2, flags=ECEF_FLAG_HIGH_PRIORITY)
        ev = client.wait_event(lambda e: e[0] == ECEF_MSG_PONG and e[3] == 2)
        assert (ev[1] & ECEF_FLAG_HIGH_PRIORITY) != 0 and ev[4].get("seq") == 7, f"bad pong: {ev}"
        print("[PASS] 1b. PING / PONG (high-priority)")

        # 2. Create view, reparent, resize, visible -> XWINDOW
        client.send(ECEF_CMD_CREATE_VIEW, 1, {"url": f"{base}/page1.html", "toplevel": False})
        client.send(ECEF_CMD_REPARENT, 1, {"parent": parent_win.win, "outer": parent_win.win})
        client.send(ECEF_CMD_RESIZE, 1, {"x": 10, "y": 10, "w": 800, "h": 600})
        client.send(ECEF_CMD_SET_VISIBLE, 1, {"visible": True})
        ev_xw = client.wait_event(lambda e: e[0] == ECEF_EVT_XWINDOW and e[2] == 1)
        view_xid = ev_xw[4]["xid"]
        assert view_xid > 0 and (ev_xw[1] & ECEF_FLAG_ESSENTIAL) != 0, f"bad xwindow: {ev_xw}"
        print(f"[PASS] 2. CREATE_VIEW + REPARENT + RESIZE + SET_VISIBLE -> XWINDOW 0x{view_xid:x}")

        # 3. Load local page -> TITLE, URL, LOAD_STATE succeeded
        ev_ls = client.wait_event(
            lambda e: e[0] == ECEF_EVT_LOAD_STATE and e[2] == 1 and e[4].get("state") == "succeeded"
        )
        assert (ev_ls[1] & ECEF_FLAG_ESSENTIAL) != 0
        ev_title = client.wait_event(lambda e: e[0] == ECEF_EVT_TITLE and e[2] == 1 and e[4].get("title") == "Page One")
        assert ev_title is not None
        print("[PASS] 3. Local page load -> TITLE / LOAD_STATE(succeeded)")

        # 4. USER_SCRIPT + EXEC_JS in isolated world 1 vs main world 0
        client.send(ECEF_CMD_USER_SCRIPT, 1, {
            "op": "add",
            "source": "window.__ecefIso = 42;",
            "world": 1,
            "point": "document_ready",
            "subframes": False,
        })
        ev_count = len(client.events)
        client.send(ECEF_CMD_NAVIGATE, 1, {"action": "reload"})
        client.wait_event(
            lambda e: e[0] == ECEF_EVT_LOAD_STATE and e[2] == 1 and e[4].get("state") == "succeeded",
            start_idx=ev_count,
        )
        client.send(ECEF_CMD_EXEC_JS, 1, {"code": "window.__ecefIso + 100", "world": 1}, serial=10)
        ev_js1 = client.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == 10)
        assert ev_js1[4].get("value") == 142 and ev_js1[4].get("error") is None, f"bad js1: {ev_js1}"

        client.send(ECEF_CMD_EXEC_JS, 1, {"code": "typeof window.__ecefIso", "world": 0}, serial=11)
        ev_js0 = client.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == 11)
        assert ev_js0[4].get("value") == "undefined", f"world isolation failed: {ev_js0}"
        print("[PASS] 4. USER_SCRIPT + EXEC_JS isolated world 1 (142) vs main world 0 (undefined)")

        # 5. Find in page (FIND_TEXT -> FIND_RESULT) + Zoom (SET_ZOOM)
        ev_idx = len(client.events)
        client.send(ECEF_CMD_FIND_TEXT, 1, {"query": "needle", "backward": False, "case_sensitive": False})
        ev_f1 = client.wait_event(lambda e: e[0] == ECEF_EVT_FIND_RESULT and e[2] == 1, start_idx=ev_idx)
        assert ev_f1[4].get("matches") == 3 and ev_f1[4].get("active") == 1, f"bad find1: {ev_f1}"
        assert (ev_f1[1] & ECEF_FLAG_COALESCABLE) != 0

        ev_idx = len(client.events)
        client.send(ECEF_CMD_FIND_TEXT, 1, {"query": "needle", "backward": False, "case_sensitive": True})
        ev_f2 = client.wait_event(lambda e: e[0] == ECEF_EVT_FIND_RESULT and e[2] == 1, start_idx=ev_idx)
        assert ev_f2[4].get("matches") == 2, f"bad find2: {ev_f2}"
        client.send(ECEF_CMD_FIND_TEXT, 1, {"query": "", "backward": False, "case_sensitive": False})

        client.send(ECEF_CMD_SET_ZOOM, 1, {"zoom": 1.5})
        client.drain(0.15)
        client.send(ECEF_CMD_EXEC_JS, 1, {"code": "window.devicePixelRatio", "world": 0}, serial=15)
        ev_z = client.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == 15)
        assert abs(float(ev_z[4].get("value", 0)) - 1.5) < 0.1, f"bad zoom dpr: {ev_z}"
        client.send(ECEF_CMD_SET_ZOOM, 1, {"zoom": 1.0})
        print("[PASS] 5. FIND_TEXT (3 ci / 2 cs) + SET_ZOOM (1.5x)")

        # 6. NAVIGATE back
        ev_count = len(client.events)
        client.send(ECEF_CMD_LOAD_URL, 1, {"url": f"{base}/page2.html"})
        client.wait_event(
            lambda e: e[0] == ECEF_EVT_LOAD_STATE and e[2] == 1 and e[4].get("state") == "succeeded"
            and "page2.html" in e[4].get("url", "")
        )
        client.send(ECEF_CMD_NAVIGATE, 1, {"action": "back"})
        client.wait_event(
            lambda e: e[0] == ECEF_EVT_LOAD_STATE and e[2] == 1 and e[4].get("state") == "succeeded"
            and "page1.html" in e[4].get("url", ""),
            start_idx=ev_count,
        )
        print("[PASS] 6. LOAD_URL + NAVIGATE back")

        # 7. JS Dialog (prompt) via UI_REQUEST / UI_REPLY
        client.send(ECEF_CMD_EXEC_JS, 1, {"code": "window.prompt('Enter name', 'def')", "world": 0}, serial=20)
        ev_dlg = client.wait_event(
            lambda e: e[0] == ECEF_EVT_UI_REQUEST and e[2] == 1 and e[4].get("kind") == "js_dialog"
        )
        assert ev_dlg[4].get("dialog_type") == "prompt" and ev_dlg[4].get("message") == "Enter name"
        assert (ev_dlg[1] & ECEF_FLAG_ESSENTIAL) != 0
        client.send(ECEF_CMD_UI_REPLY, 1, {"accepted": True, "value": "emacs"}, serial=ev_dlg[3])
        ev_js20 = client.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == 20)
        assert ev_js20[4].get("value") == "emacs", f"bad prompt result: {ev_js20}"
        print("[PASS] 7. JS dialog UI_REQUEST / UI_REPLY (prompt -> 'emacs')")

        # 8. Key forwarding (C-g unfocus, M-x forward) + unfocused key mask
        client.send(ECEF_CMD_SET_KEYS, 0, {
            "unfocus": [{"key": "C-g"}],
            "forward": [{"key": "M-x"}],
        })
        client.drain(0.1)
        client.send(ECEF_CMD_SET_FOCUS, 1, {"focused": False})
        client.drain(0.15)
        xdo(display, "mousemove", "200", "200")
        xdo(display, "key", "a")
        client.drain(0.2)
        client.send(ECEF_CMD_EXEC_JS, 1, {"code": "window._keys.slice()", "world": 0}, serial=30)
        ev_k0 = client.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == 30)
        assert "a" not in (ev_k0[4].get("value") or []), f"unfocused key leaked to page: {ev_k0}"

        client.send(ECEF_CMD_SET_FOCUS, 1, {"focused": True})
        client.drain(0.2)
        xdo(display, "key", "x")
        client.drain(0.15)
        ev_before_cg = len(client.events)
        xdo(display, "key", "ctrl+g")
        ev_cg = client.wait_event(
            lambda e: e[0] == ECEF_EVT_KEY and e[2] == 1,
            timeout=5.0, start_idx=ev_before_cg,
        )
        assert ev_cg[4].get("unfocus") is True and (ev_cg[1] & ECEF_FLAG_ESSENTIAL) != 0

        client.send(ECEF_CMD_EXEC_JS, 1, {"code": "window._keys.slice()", "world": 0}, serial=31)
        ev_k1 = client.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == 31)
        keys_seen = ev_k1[4].get("value") or []
        assert "x" in keys_seen and "g" not in keys_seen, f"bad keys_seen: {keys_seen}"

        client.send(ECEF_CMD_SET_FOCUS, 1, {"focused": True})
        client.drain(0.2)
        ev_before_mx = len(client.events)
        xdo(display, "key", "alt+x")
        ev_mx = client.wait_event(
            lambda e: e[0] == ECEF_EVT_KEY and e[2] == 1,
            timeout=5.0, start_idx=ev_before_mx,
        )
        assert ev_mx[4].get("unfocus") is True and (
            ev_mx[4].get("forwarded") is True or ev_mx[4].get("spec") == "M-x"
        ), f"unexpected M-x key event: {ev_mx}"
        print("[PASS] 8. Key routing (unfocused blocked, focused 'x' delivered, C-g unfocus, M-x forward)")

        # 8b. Click unfocused view -> exactly one FOCUS_CHANGED {focused:true, clicked:true}
        client.send(ECEF_CMD_SET_FOCUS, 1, {"focused": False})
        client.drain(0.15)
        ev_idx = len(client.events)
        xdo(display, "mousemove", "300", "300", "click", "1")
        ev_fc = client.wait_event(
            lambda e: e[0] == ECEF_EVT_FOCUS_CHANGED and e[2] == 1
            and e[4].get("focused") is True and e[4].get("clicked") is True,
            timeout=5.0, start_idx=ev_idx,
        )
        assert (ev_fc[1] & ECEF_FLAG_ESSENTIAL) != 0
        client.drain(0.12)
        fc_events = [
            e for e in client.events[ev_idx:]
            if e[0] == ECEF_EVT_FOCUS_CHANGED and e[2] == 1 and e[4].get("clicked") is True
        ]
        assert len(fc_events) == 1, f"duplicate click FOCUS_CHANGED events: {fc_events}"

        # 8c. Scroll wheel over unfocused view does NOT emit FOCUS_CHANGED
        client.drain(0.2)
        ev_wheel_idx = len(client.events)
        xdo(display, "click", "5")
        client.drain(0.15)
        wheel_fc = [
            e for e in client.events[ev_wheel_idx:]
            if e[0] == ECEF_EVT_FOCUS_CHANGED and e[2] == 1 and e[4].get("focused") is True
        ]
        assert not wheel_fc, f"wheel scroll spuriously focused view: {wheel_fc}"

        # 8d. Focus moved to another X11 window -> SET_FOCUS(false) does NOT steal focus back
        other_win = X11ParentWindow(display, w=200, h=200, x=0, y=0)
        try:
            client.send(ECEF_CMD_SET_FOCUS, 1, {"focused": True})
            client.drain(0.15)
            xdo(display, "windowfocus", "--sync", str(other_win.win))
            client.drain(0.15)
            client.send(ECEF_CMD_SET_FOCUS, 1, {"focused": False})
            client.drain(0.15)
            cur_focus = int(subprocess.check_output(
                ["xdotool", "getwindowfocus"],
                env={**os.environ, "DISPLAY": display}, text=True,
            ).strip())
            assert cur_focus == other_win.win, (
                f"SET_FOCUS(false) stole focus from 0x{other_win.win:x} to 0x{cur_focus:x}"
            )
        finally:
            other_win.close()
        print("[PASS] 8b-d. Click dedup (1 event), wheel no-focus, focus-out no-steal")

        # 9. Interactive flows: Fullscreen, File chooser, Desktop media, <select>, <input type=date>, Pointer lock, HiDPI
        ev_idx = len(client.events)
        client.send(ECEF_CMD_LOAD_URL, 1, {"url": f"{base}/interactive.html"})
        client.wait_event(
            lambda e: e[0] == ECEF_EVT_LOAD_STATE and e[2] == 1
            and e[4].get("state") == "succeeded" and "interactive.html" in e[4].get("url", ""),
            start_idx=ev_idx,
        )
        client.send(ECEF_CMD_SET_FOCUS, 1, {"focused": True})
        client.drain(0.15)

        # 9a. Fullscreen enter & leave (y=0..60 -> screen y=40)
        ev_idx = len(client.events)
        xdo(display, "mousemove", "60", "40", "click", "1")
        ev_fs1 = client.wait_event(
            lambda e: e[0] == ECEF_EVT_FULLSCREEN and e[2] == 1 and e[4].get("enter") is True,
            timeout=5.0, start_idx=ev_idx,
        )
        assert (ev_fs1[1] & ECEF_FLAG_ESSENTIAL) != 0
        ev_idx = len(client.events)
        client.send(ECEF_CMD_EXEC_JS, 1, {"code": "document.exitFullscreen()", "world": 0}, serial=35)
        ev_fs0 = client.wait_event(
            lambda e: e[0] == ECEF_EVT_FULLSCREEN and e[2] == 1 and e[4].get("enter") is False,
            timeout=5.0, start_idx=ev_idx,
        )
        assert (ev_fs0[1] & ECEF_FLAG_ESSENTIAL) != 0
        print("[PASS] 9a. Fullscreen enter / leave events")

        # 9b. File chooser (y=60..120 -> screen y=100)
        upload_file = os.path.join(tmp_dir, "sample-upload.txt")
        with open(upload_file, "w") as f:
            f.write("upload-content")
        ev_idx = len(client.events)
        xdo(display, "mousemove", "60", "100", "click", "1")
        ev_fd = client.wait_event(
            lambda e: e[0] == ECEF_EVT_UI_REQUEST and e[2] == 1 and e[4].get("kind") == "file_dialog",
            timeout=5.0, start_idx=ev_idx,
        )
        assert (ev_fd[1] & ECEF_FLAG_ESSENTIAL) != 0 and ev_fd[4].get("mode") == "open"
        client.send(ECEF_CMD_UI_REPLY, 1, {"accepted": True, "value": [upload_file]}, serial=ev_fd[3])
        client.drain(0.2)
        client.send(ECEF_CMD_EXEC_JS, 1, {"code": "document.getElementById('fileinp').files[0]?.name", "world": 0}, serial=36)
        ev_fn = client.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == 36)
        assert ev_fn[4].get("value") == "sample-upload.txt", f"file chooser failed: {ev_fn}"
        print("[PASS] 9b. File chooser UI_REQUEST / UI_REPLY -> 'sample-upload.txt'")

        # 9c. Desktop media picker (y=120..180 -> screen y=160)
        ev_idx = len(client.events)
        xdo(display, "mousemove", "60", "160", "click", "1")
        ev_dm = client.wait_event(
            lambda e: e[0] == ECEF_EVT_UI_REQUEST and e[2] == 1 and e[4].get("kind") == "desktop_media",
            timeout=8.0, start_idx=ev_idx,
        )
        assert (ev_dm[1] & ECEF_FLAG_ESSENTIAL) != 0
        assert isinstance(ev_dm[4].get("screens"), list) and isinstance(ev_dm[4].get("windows"), list)
        client.send(ECEF_CMD_UI_REPLY, 1, {"accepted": False}, serial=ev_dm[3])
        print(f"[PASS] 9c. Desktop media picker UI_REQUEST ({len(ev_dm[4]['screens'])} screens, {len(ev_dm[4]['windows'])} windows)")

        # 9d. <select> picker to Emacs (y=180..240 -> screen y=220)
        ev_idx = len(client.events)
        xdo(display, "mousemove", "60", "220", "click", "1")
        ev_sel = client.wait_event(
            lambda e: e[0] == ECEF_EVT_UI_REQUEST and e[2] == 1 and e[4].get("kind") == "select",
            timeout=5.0, start_idx=ev_idx,
        )
        opts = ev_sel[4].get("options", [])
        assert len(opts) == 3 and opts[0]["group"] == "Fruits" and opts[2]["group"] == "Veg", f"bad select: {ev_sel}"
        client.send(ECEF_CMD_UI_REPLY, 1, {"accepted": True, "value": 2}, serial=ev_sel[3])
        client.drain(0.2)
        client.send(ECEF_CMD_EXEC_JS, 1, {"code": "window._selChanged", "world": 0}, serial=37)
        ev_sv = client.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == 37)
        assert ev_sv[4].get("value") == "c", f"select apply failed: {ev_sv}"
        print("[PASS] 9d. <select> picker intercepted -> UI_REQUEST(select) / UI_REPLY -> 'c'")

        # 9e. <input type="date"> picker to Emacs (y=240..300 -> screen y=280)
        ev_idx = len(client.events)
        xdo(display, "mousemove", "60", "280", "click", "1")
        ev_dt = client.wait_event(
            lambda e: e[0] == ECEF_EVT_UI_REQUEST and e[2] == 1 and e[4].get("kind") == "datetime",
            timeout=5.0, start_idx=ev_idx,
        )
        assert ev_dt[4].get("input_type") == "date", f"bad datetime: {ev_dt}"
        client.send(ECEF_CMD_UI_REPLY, 1, {"accepted": True, "value": "2026-12-15"}, serial=ev_dt[3])
        client.drain(0.2)
        client.send(ECEF_CMD_EXEC_JS, 1, {"code": "window._dtChanged", "world": 0}, serial=38)
        ev_dv = client.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == 38)
        assert ev_dv[4].get("value") == "2026-12-15", f"datetime apply failed: {ev_dv}"
        print("[PASS] 9e. <input type='date'> picker intercepted -> UI_REQUEST(datetime) / UI_REPLY -> '2026-12-15'")

        # 9f. Pointer-lock permission (y=300..360 -> screen y=340) + Clipboard permission
        ev_idx = len(client.events)
        xdo(display, "mousemove", "60", "340", "click", "1")
        try:
            ev_pl = client.wait_event(
                lambda e: e[0] == ECEF_EVT_UI_REQUEST and e[2] == 1
                and e[4].get("kind") == "permission" and e[4].get("permission") == "pointer-lock",
                timeout=3.0, start_idx=ev_idx,
            )
            client.send(ECEF_CMD_UI_REPLY, 1, {"accepted": True}, serial=ev_pl[3])
            client.send(ECEF_CMD_EXEC_JS, 1, {"code": "document.exitPointerLock()", "world": 0}, serial=0)
            pl_status = "permission-granted"
        except TimeoutError:
            client.send(ECEF_CMD_EXEC_JS, 1, {"code": "({res: window._plRes, locked: !!document.pointerLockElement})", "world": 0}, serial=381)
            ev_plr = client.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == 381)
            pl_status = f"no-prompt({ev_plr[4].get('value')})"

        client.send(ECEF_CMD_CLIPBOARD, 0, {"text": "ecef-clip-ok"})
        client.drain(0.1)
        ev_idx = len(client.events)
        client.send(ECEF_CMD_EXEC_JS, 1, {
            "code": "window._clip = null; navigator.clipboard.readText().then(t => { window._clip = t; }, e => { window._clip = 'ERR:' + e; })",
            "world": 0,
        }, serial=0)
        try:
            ev_cb = client.wait_event(
                lambda e: e[0] == ECEF_EVT_UI_REQUEST and e[2] == 1
                and e[4].get("kind") == "permission" and e[4].get("permission") == "clipboard",
                timeout=3.0, start_idx=ev_idx,
            )
            client.send(ECEF_CMD_UI_REPLY, 1, {"accepted": True}, serial=ev_cb[3])
        except TimeoutError:
            pass
        client.drain(0.25)
        client.send(ECEF_CMD_EXEC_JS, 1, {"code": "window._clip", "world": 0}, serial=39)
        ev_cv = client.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == 39)
        assert ev_cv[4].get("value") == "ecef-clip-ok", f"clipboard perm failed: {ev_cv}"
        print(f"[PASS] 9f. Permissions: pointer-lock ({pl_status}) + clipboard readText -> 'ecef-clip-ok'")

        # 9g. Notifications: permission + presentNotification -> ECEF_EVT_NOTIFICATION
        ev_idx = len(client.events)
        client.send(ECEF_CMD_EXEC_JS, 1, {
            "code": "Notification.requestPermission().then(p => { if (p === 'granted') window.__n = new Notification('Hi Emacs', {body: 'From ecef', tag: 't1'}); })",
            "world": 0,
        }, serial=0)
        ev_np = client.wait_event(
            lambda e: e[0] == ECEF_EVT_UI_REQUEST and e[2] == 1
            and e[4].get("kind") == "permission" and e[4].get("permission") == "notifications",
            timeout=5.0, start_idx=ev_idx,
        )
        client.send(ECEF_CMD_UI_REPLY, 1, {"accepted": True}, serial=ev_np[3])
        ev_notif = client.wait_event(
            lambda e: e[0] == ECEF_EVT_NOTIFICATION,
            timeout=5.0, start_idx=ev_idx,
        )
        assert (ev_notif[1] & ECEF_FLAG_ESSENTIAL) != 0
        assert ev_notif[4].get("title") == "Hi Emacs" and ev_notif[4].get("body") == "From ecef" and ev_notif[4].get("tag") == "t1"
        # WHY: Close the test notification explicitly so Chromium's
        # NotificationPlatformBridgeLinux does not hold a 25 s default D-Bus
        # timeout across CefShutdown under a scrubbed session environment.
        client.send(ECEF_CMD_EXEC_JS, 1, {"code": "window.__n && window.__n.close(); 1", "world": 0}, serial=40)
        client.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == 40, timeout=5.0)
        print("[PASS] 9g. Notification permission + ECEF_EVT_NOTIFICATION ('Hi Emacs' / 'From ecef')")

        # 9h. HiDPI scale 1.5 and 2.0 (DPR + input coordinates)
        client.send(ECEF_CMD_RESIZE, 1, {"x": 10, "y": 10, "w": 800, "h": 600, "scale": 1.5})
        client.drain(0.15)
        client.send(ECEF_CMD_EXEC_JS, 1, {"code": "window.devicePixelRatio", "world": 0}, serial=41)
        ev_s15 = client.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == 41)
        assert abs(float(ev_s15[4].get("value", 0)) - 1.5) < 0.05, f"bad scale 1.5: {ev_s15}"

        client.send(ECEF_CMD_RESIZE, 1, {"x": 10, "y": 10, "w": 800, "h": 600, "scale": 2.0})
        client.drain(0.2)
        client.send(ECEF_CMD_EXEC_JS, 1, {"code": "window.devicePixelRatio", "world": 0}, serial=42)
        ev_s20 = client.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == 42)
        assert abs(float(ev_s20[4].get("value", 0)) - 2.0) < 0.05, f"bad scale 2.0: {ev_s20}"

        # Click at physical (10 + 100, 10 + 40) -> at scale=2.0 should map to CSS (50, 20) inside fsbtn? Use page coords via window._lastClick
        client.send(ECEF_CMD_EXEC_JS, 1, {
            "code": "window._lastClick = null; window.addEventListener('mousedown', e => { window._lastClick = {x: e.clientX, y: e.clientY}; }, {once: true});",
            "world": 0,
        }, serial=0)
        client.drain(0.1)
        xdo(display, "mousemove", "210", "110", "click", "1")
        client.drain(0.15)
        client.send(ECEF_CMD_EXEC_JS, 1, {"code": "window._lastClick", "world": 0}, serial=43)
        ev_clk = client.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == 43)
        clk = ev_clk[4].get("value") or {}
        # Physical offset in view = (200, 100) -> CSS at 2.0x = (100, 50)
        assert abs(clk.get("x", 0) - 100) <= 3 and abs(clk.get("y", 0) - 50) <= 3, f"bad HiDPI click: {clk}"
        client.send(ECEF_CMD_RESIZE, 1, {"x": 10, "y": 10, "w": 800, "h": 600, "scale": 1.0})
        print(f"[PASS] 9h. HiDPI scale 1.5 & 2.0 (dpr=2.0, phys (200,100) -> CSS ({clk['x']},{clk['y']}))")

        # 10. Downloads: stage + accept + move to target path, and cancel
        dl_target = os.path.join(tmp_dir, "saved-hello.txt")
        ev_idx = len(client.events)
        client.send(ECEF_CMD_LOAD_URL, 1, {"url": f"{base}/download.bin"})
        ev_dl_req = client.wait_event(
            lambda e: e[0] == ECEF_EVT_DOWNLOAD and e[4].get("state") == "requested",
            timeout=10.0, start_idx=ev_idx,
        )
        assert (ev_dl_req[1] & ECEF_FLAG_ESSENTIAL) != 0 and ev_dl_req[4].get("filename") == "hello.txt"
        dl_id = ev_dl_req[4]["id"]
        client.send(ECEF_CMD_DOWNLOAD_ACTION, 1, {"id": dl_id, "action": "accept", "path": dl_target})
        ev_dl_done = client.wait_event(
            lambda e: e[0] == ECEF_EVT_DOWNLOAD and e[4].get("id") == dl_id and e[4].get("state") == "completed",
            timeout=10.0, start_idx=ev_idx,
        )
        assert (ev_dl_done[1] & ECEF_FLAG_ESSENTIAL) != 0 and ev_dl_done[4].get("path") == dl_target
        with open(dl_target, "rb") as f:
            assert f.read() == DOWNLOAD_PAYLOAD, "downloaded file content mismatch"

        ev_idx = len(client.events)
        client.send(ECEF_CMD_LOAD_URL, 1, {"url": f"{base}/download.bin?cancel=1"})
        ev_dl_req2 = client.wait_event(
            lambda e: e[0] == ECEF_EVT_DOWNLOAD and e[4].get("state") == "requested",
            timeout=10.0, start_idx=ev_idx,
        )
        dl_id2 = ev_dl_req2[4]["id"]
        client.send(ECEF_CMD_DOWNLOAD_ACTION, 1, {"id": dl_id2, "action": "cancel"})
        client.wait_event(
            lambda e: e[0] == ECEF_EVT_DOWNLOAD and e[4].get("id") == dl_id2 and e[4].get("state") == "cancelled",
            timeout=10.0, start_idx=ev_idx,
        )
        print("[PASS] 10. Downloads (stage + accept/move + verify content, and cancel)")

        # 11. HTTP Basic Auth via UI_REQUEST / UI_REPLY
        ev_idx = len(client.events)
        client.send(ECEF_CMD_LOAD_URL, 1, {"url": f"{base}/auth"})
        ev_auth = client.wait_event(
            lambda e: e[0] == ECEF_EVT_UI_REQUEST and e[2] == 1 and e[4].get("kind") == "auth",
            timeout=10.0, start_idx=ev_idx,
        )
        assert (ev_auth[1] & ECEF_FLAG_ESSENTIAL) != 0 and ev_auth[4].get("realm") == "ecef-test"
        client.send(ECEF_CMD_UI_REPLY, 1, {
            "accepted": True,
            "value": {"user": "alice", "password": "secret"},
        }, serial=ev_auth[3])
        client.wait_event(
            lambda e: e[0] == ECEF_EVT_TITLE and e[2] == 1 and e[4].get("title") == "Auth OK",
            timeout=10.0, start_idx=ev_idx,
        )
        print("[PASS] 11. HTTP Basic Auth UI_REQUEST / UI_REPLY -> 'Auth OK'")

        # 12a. Self-signed HTTPS subresource must be rejected silently (no cert UI_REQUEST)
        ev_idx = len(client.events)
        client.send(ECEF_CMD_EXEC_JS, 1, {
            "code": f"(function(){{ window.__subCert = 'pending'; fetch('{https_base}/cert.html').then(function(){{ window.__subCert = 'ok'; }}, function(){{ window.__subCert = 'rejected'; }}); return 1; }})()",
            "world": 0,
        }, serial=43)
        client.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == 43)
        sub_res = "pending"
        for poll_i in range(40):
            client.drain(0.1)
            poll_ser = 430 + poll_i
            poll_idx = len(client.events)
            client.send(ECEF_CMD_EXEC_JS, 1, {"code": "window.__subCert", "world": 0}, serial=poll_ser)
            ev_sr = client.wait_event(
                lambda e, s=poll_ser: e[0] == ECEF_EVT_JS_RESULT and e[3] == s,
                start_idx=poll_idx,
            )
            sub_res = ev_sr[4].get("value")
            if sub_res != "pending":
                break
        cert_reqs = [
            e for e in client.events[ev_idx:]
            if e[0] == ECEF_EVT_UI_REQUEST and e[2] == 1 and e[4].get("kind") == "cert"
        ]
        assert sub_res == "rejected", f"self-signed subresource not rejected: {sub_res}"
        assert not cert_reqs, f"subresource cert error unexpectedly emitted UI_REQUEST: {cert_reqs}"
        print("[PASS] 12a. Self-signed HTTPS subresource rejected silently (no cert UI_REQUEST)")

        # 12b. Main-frame certificate error (deferred) via UI_REQUEST / UI_REPLY
        ev_idx = len(client.events)
        client.send(ECEF_CMD_LOAD_URL, 1, {"url": f"{https_base}/cert.html"})
        ev_cert = client.wait_event(
            lambda e: e[0] == ECEF_EVT_UI_REQUEST and e[2] == 1 and e[4].get("kind") == "cert",
            timeout=10.0, start_idx=ev_idx,
        )
        assert (ev_cert[1] & ECEF_FLAG_ESSENTIAL) != 0 and ev_cert[4].get("is_main_frame") is True
        client.send(ECEF_CMD_UI_REPLY, 1, {"accepted": True}, serial=ev_cert[3])
        client.wait_event(
            lambda e: e[0] == ECEF_EVT_TITLE and e[2] == 1 and e[4].get("title") == "Self Signed OK",
            timeout=10.0, start_idx=ev_idx,
        )
        print("[PASS] 12b. Certificate error (deferred) UI_REQUEST / UI_REPLY -> 'Self Signed OK'")

        # 13. SET_USER_AGENT (profile default + per-view override)
        client.send(ECEF_CMD_SET_USER_AGENT, 0, {"user_agent": "EcefProfileUA/1.0", "scope": "profile"})
        ev_idx = len(client.events)
        client.send(ECEF_CMD_LOAD_URL, 1, {"url": f"{base}/ua"})
        client.wait_event(
            lambda e: e[0] == ECEF_EVT_LOAD_STATE and e[2] == 1 and e[4].get("state") == "succeeded"
            and "/ua" in e[4].get("url", ""),
            start_idx=ev_idx,
        )
        client.send(ECEF_CMD_EXEC_JS, 1, {"code": "({http: window._httpUA, nav: navigator.userAgent})", "world": 0}, serial=44)
        ev_ua1 = client.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == 44)
        assert ev_ua1[4]["value"]["http"] == "EcefProfileUA/1.0" and ev_ua1[4]["value"]["nav"] == "EcefProfileUA/1.0"

        # Per-view override on view 3
        client.send(ECEF_CMD_CREATE_VIEW, 3, {"url": "", "toplevel": False})
        client.send(ECEF_CMD_SET_USER_AGENT, 3, {"user_agent": "EcefViewUA/2.0", "scope": "view"})
        ev_idx = len(client.events)
        client.send(ECEF_CMD_LOAD_URL, 3, {"url": f"{base}/ua"})
        client.wait_event(
            lambda e: e[0] == ECEF_EVT_LOAD_STATE and e[2] == 3 and e[4].get("state") == "succeeded"
            and "/ua" in e[4].get("url", ""),
            start_idx=ev_idx,
        )
        client.send(ECEF_CMD_EXEC_JS, 3, {"code": "({http: window._httpUA, nav: navigator.userAgent})", "world": 0}, serial=45)
        ev_ua3 = client.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == 45)
        assert ev_ua3[4]["value"]["http"] == "EcefViewUA/2.0" and ev_ua3[4]["value"]["nav"] == "EcefViewUA/2.0"
        client.send(ECEF_CMD_DESTROY_VIEW, 3, {})
        client.send(ECEF_CMD_SET_USER_AGENT, 0, {"user_agent": "", "scope": "profile"})
        ev_idx = len(client.events)
        client.send(ECEF_CMD_LOAD_URL, 1, {"url": f"{base}/ua"})
        client.wait_event(
            lambda e: e[0] == ECEF_EVT_LOAD_STATE and e[2] == 1 and e[4].get("state") == "succeeded"
            and "/ua" in e[4].get("url", ""),
            start_idx=ev_idx,
        )
        client.send(ECEF_CMD_EXEC_JS, 1, {"code": "({http: window._httpUA, nav: navigator.userAgent})", "world": 0}, serial=46)
        ev_ua0 = client.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == 46)
        assert (
            "Chrome/" in ev_ua0[4]["value"]["http"]
            and ev_ua0[4]["value"]["http"] == ev_ua0[4]["value"]["nav"]
        ), f"failed to reset UA to default: {ev_ua0}"
        print("[PASS] 13. SET_USER_AGENT (profile 'EcefProfileUA/1.0' + per-view 'EcefViewUA/2.0' + reset)")

        # 14. Camera permission on /dev/video10 + getUserMedia
        if os.path.exists("/dev/video10"):
            ffmpeg_proc = subprocess.Popen(
                [
                    "ffmpeg", "-nostdin", "-loglevel", "error", "-re",
                    "-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30",
                    "-pix_fmt", "yuyv422", "-f", "v4l2", "/dev/video10",
                ],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            time.sleep(1.5)
            ev_idx = len(client.events)
            client.send(ECEF_CMD_LOAD_URL, 1, {"url": f"{base}/cam.html"})
            client.wait_event(
                lambda e: e[0] == ECEF_EVT_LOAD_STATE and e[2] == 1
                and e[4].get("state") == "succeeded" and "cam.html" in e[4].get("url", ""),
                start_idx=ev_idx,
            )
            client.send(ECEF_CMD_EXEC_JS, 1, {"code": "window.startCam()", "world": 0}, serial=40)
            ev_perm = client.wait_event(
                lambda e: e[0] == ECEF_EVT_UI_REQUEST and e[2] == 1
                and e[4].get("kind") == "permission" and e[4].get("permission") == "camera",
                timeout=15.0, start_idx=ev_idx,
            )
            assert ev_perm[4].get("permission") == "camera" and (ev_perm[1] & ECEF_FLAG_ESSENTIAL) != 0
            client.send(ECEF_CMD_UI_REPLY, 1, {"accepted": True}, serial=ev_perm[3])

            cam_res = None
            for i in range(40):
                time.sleep(0.25)
                ser = 50 + i
                client.send(ECEF_CMD_EXEC_JS, 1, {"code": "window._camResult", "world": 0}, serial=ser)
                ev_r = client.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == ser)
                if ev_r[4].get("value") is not None:
                    cam_res = ev_r[4]["value"]
                    break
            assert cam_res and cam_res.get("ok") is True and cam_res.get("w", 0) > 0, f"camera failed: {cam_res}"
            print(f"[PASS] 14. Camera getUserMedia on /dev/video10 ({cam_res['w']}x{cam_res['h']}) granted via UI_REPLY")
        else:
            print("[SKIP] 14. /dev/video10 not available")

        # 15. EXWM top-level window mode (auto-maps with non-zero size, no RESIZE/SET_VISIBLE needed)
        ev_idx = len(client.events)
        client.send(ECEF_CMD_CREATE_VIEW, 2, {
            "url": f"{base}/page1.html",
            "toplevel": True,
            "title": "EXWM Init",
            "scale": 1.5,
            "javascript_can_open_windows": True,
        })
        ev_tl = client.wait_event(lambda e: e[0] == ECEF_EVT_XWINDOW and e[2] == 2, start_idx=ev_idx)
        tl_xid = ev_tl[4]["xid"]
        assert tl_xid > 0, f"bad top-level xid: {ev_tl}"
        client.wait_event(
            lambda e: e[0] == ECEF_EVT_TITLE and e[2] == 2 and e[4].get("title") == "Page One",
            start_idx=ev_idx,
        )
        client.drain(0.15)
        wm_class = xprop_get(display, tl_xid, "WM_CLASS")
        wm_name = xprop_get(display, tl_xid, "_NET_WM_NAME")
        assert '"ecef"' in wm_class and '"Ecef"' in wm_class, f"bad WM_CLASS: {wm_class}"
        assert "Page One" in wm_name, f"bad _NET_WM_NAME: {wm_name}"
        client.send(ECEF_CMD_EXEC_JS, 2, {"code": "[window.innerWidth, window.innerHeight]", "world": 0}, serial=86)
        ev_tl_sz = client.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == 86)
        tl_sz = ev_tl_sz[4].get("value")
        assert isinstance(tl_sz, list) and tl_sz[0] > 0 and tl_sz[1] > 0, f"bad tl viewport: {tl_sz}"
        client.send(ECEF_CMD_SET_FOCUS, 2, {"focused": True})
        client.drain(0.15)
        client.send(ECEF_CMD_EXEC_JS, 2, {"code": "document.hasFocus()", "world": 0}, serial=87)
        ev_tl_foc = client.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == 87)
        assert ev_tl_foc[4].get("value") is True, f"tl view did not gain focus: {ev_tl_foc}"

        # Top-level popup from view 2 inherits toplevel + scale, shows window, sets WM_CLASS, emits XWINDOW
        pop_idx = len(client.events)
        client.send(ECEF_CMD_EXEC_JS, 2, {
            "code": "(function(){var r=document.getElementById('openbtn').getBoundingClientRect();return [r.left+r.width/2,r.top+r.height/2];})()",
            "world": 0,
        }, serial=88)
        ev_tl_pt = client.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == 88)
        tl_pt = ev_tl_pt[4]["value"]
        client.send(ECEF_CMD_CLICK, 2, {"x": float(tl_pt[0]), "y": float(tl_pt[1]), "button": 1})
        ev_tl_nv = client.wait_event(lambda e: e[0] == ECEF_EVT_NEW_VIEW, timeout=10.0, start_idx=pop_idx)
        tl_pop_id = ev_tl_nv[2]
        assert (tl_pop_id & ECEF_VIEW_HOST_BIT) != 0 and ev_tl_nv[4].get("opener") == 2, f"bad tl popup: {ev_tl_nv}"
        ev_tl_pxw = client.wait_event(
            lambda e: e[0] == ECEF_EVT_XWINDOW and e[2] == tl_pop_id,
            timeout=10.0, start_idx=pop_idx,
        )
        tl_pop_xid = ev_tl_pxw[4]["xid"]
        assert tl_pop_xid > 0 and (ev_tl_pxw[1] & ECEF_FLAG_ESSENTIAL) != 0, f"bad tl popup xwindow: {ev_tl_pxw}"
        client.wait_event(
            lambda e: e[0] == ECEF_EVT_TITLE and e[2] == tl_pop_id and e[4].get("title") == "Page Two",
            timeout=10.0, start_idx=pop_idx,
        )
        client.drain(0.15)
        pop_wm_class = xprop_get(display, tl_pop_xid, "WM_CLASS")
        assert '"ecef"' in pop_wm_class and '"Ecef"' in pop_wm_class, f"bad popup WM_CLASS: {pop_wm_class}"
        client.send(ECEF_CMD_EXEC_JS, tl_pop_id, {"code": "window.devicePixelRatio", "world": 0}, serial=89)
        ev_tl_pdpr = client.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == 89)
        assert abs(float(ev_tl_pdpr[4].get("value", 0)) - 1.5) < 0.1, f"bad tl popup scale: {ev_tl_pdpr}"
        client.send(ECEF_CMD_DESTROY_VIEW, tl_pop_id, {})
        client.send(ECEF_CMD_DESTROY_VIEW, 2, {})
        print(f"[PASS] 15. EXWM top-level window (0x{tl_xid:x}, {wm_class}) + popup (0x{tl_pop_xid:x}, {pop_wm_class})")

        # 16. Background views: 10 hidden animated tabs -> freeze & measure idle CPU
        bg_ids = list(range(100, 110))
        ev_idx = len(client.events)
        for vid in bg_ids:
            client.send(ECEF_CMD_CREATE_VIEW, vid, {"url": f"{base}/anim.html", "toplevel": False})
            client.send(ECEF_CMD_REPARENT, vid, {"parent": parent_win.win, "outer": parent_win.win})
            client.send(ECEF_CMD_RESIZE, vid, {"x": 0, "y": 0, "w": 400, "h": 300})
            client.send(ECEF_CMD_SET_VISIBLE, vid, {"visible": True})
        for vid in bg_ids:
            client.wait_event(
                lambda e, v=vid: e[0] == ECEF_EVT_LOAD_STATE and e[2] == v and e[4].get("state") == "succeeded",
                timeout=20.0, start_idx=ev_idx,
            )
        # Hide view 1 and all 10 animated tabs -> triggers Frozen lifecycle state
        client.send(ECEF_CMD_SET_VISIBLE, 1, {"visible": False})
        for vid in bg_ids:
            client.send(ECEF_CMD_SET_VISIBLE, vid, {"visible": False})
        client.drain(0.8)  # allow freeze timer (100ms) + settle
        clk_tck = os.sysconf(os.sysconf_names["SC_CLK_TCK"])
        t0_ticks = tree_cpu_ticks(client.proc.pid)
        t0 = time.monotonic()
        client.drain(2.0)
        dt = time.monotonic() - t0
        t1_ticks = tree_cpu_ticks(client.proc.pid)
        cpu_pct = 100.0 * (t1_ticks - t0_ticks) / (clk_tck * dt)
        for vid in bg_ids:
            client.send(ECEF_CMD_DESTROY_VIEW, vid, {})
        client.send(ECEF_CMD_SET_VISIBLE, 1, {"visible": True})
        client.drain(0.2)
        assert cpu_pct < 15.0, f"10 hidden animated tabs used too much CPU: {cpu_pct:.2f}%"
        print(f"[PASS] 16. Background views: 10 hidden animated tabs frozen -> {cpu_pct:.2f}% total CPU")

        # 17. Popup NEW_VIEW + Reparent-to-root evacuation
        client.send(ECEF_CMD_SET_SETTINGS, 1, {"javascript_can_open_windows": True})
        client.send(ECEF_CMD_LOAD_URL, 1, {"url": f"{base}/page1.html"})
        client.wait_event(
            lambda e: e[0] == ECEF_EVT_LOAD_STATE and e[2] == 1 and e[4].get("state") == "succeeded"
            and "page1.html" in e[4].get("url", ""),
            timeout=10.0,
        )
        client.drain(0.2)
        ev_idx = len(client.events)
        client.send(ECEF_CMD_EXEC_JS, 1, {
            "code": "(function(){var r=document.getElementById('openbtn').getBoundingClientRect();return [r.left+r.width/2,r.top+r.height/2];})()",
            "world": 0,
        }, serial=90)
        ev_p17 = client.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == 90)
        p17 = ev_p17[4]["value"]
        client.send(ECEF_CMD_CLICK, 1, {"x": float(p17[0]), "y": float(p17[1]), "button": 1})
        ev_nv = client.wait_event(lambda e: e[0] == ECEF_EVT_NEW_VIEW, timeout=10.0, start_idx=ev_idx)
        popup_id = ev_nv[2]
        assert (popup_id & ECEF_VIEW_HOST_BIT) != 0 and ev_nv[4].get("opener") == 1, f"bad new_view: {ev_nv}"
        client.send(ECEF_CMD_DESTROY_VIEW, popup_id, {})

        client.send(ECEF_CMD_REPARENT, 1, {"parent": 0, "outer": 0})
        client.send(ECEF_CMD_SET_VISIBLE, 1, {"visible": False})
        client.drain(0.2)
        parent_win.destroy()
        client.drain(0.2)
        client.send(ECEF_MSG_PING, 0, {"seq": 99}, serial=99, flags=ECEF_FLAG_HIGH_PRIORITY)
        ev_p99 = client.wait_event(lambda e: e[0] == ECEF_MSG_PONG and e[3] == 99)
        assert ev_p99[4].get("seq") == 99
        print(f"[PASS] 17. Popup NEW_VIEW (0x{popup_id:x}) + reparent-to-root evacuation survived parent destroy")

        # Graceful shutdown of main client
        client.send(ECEF_MSG_SHUTDOWN, 0, {})
        rc = client.proc.wait(timeout=10)
        assert rc == 0, f"non-zero exit on SHUTDOWN: {rc}"

        # 18. IME (fcitx5 / GTK IM context in embedded window)
        test_ime_fcitx5(host_bin, display, base, tmp_dir)

        # 19. Renderer-unresponsive detection
        hb_client = HostClient(host_bin, display, extra_env={
            "ECEF_RENDER_HEARTBEAT_MS": "300",
            "ECEF_RENDER_HEARTBEAT_MISS": "2",
        })
        try:
            hb_client.send(ECEF_MSG_HELLO, 0, {"version": 1}, serial=1)
            hb_client.wait_event(lambda e: e[0] == ECEF_MSG_HELLO_REPLY)
            hb_client.send(ECEF_CMD_CREATE_VIEW, 1, {"url": f"{base}/page1.html", "toplevel": True})
            hb_client.send(ECEF_CMD_RESIZE, 1, {"x": 0, "y": 0, "w": 400, "h": 300})
            hb_client.send(ECEF_CMD_SET_VISIBLE, 1, {"visible": True})
            hb_client.wait_event(
                lambda e: e[0] == ECEF_EVT_LOAD_STATE and e[2] == 1 and e[4].get("state") == "succeeded"
            )
            ev_idx = len(hb_client.events)
            hb_client.send(ECEF_CMD_EXEC_JS, 1, {"code": "while(true){}", "world": 0}, serial=0)
            ev_rc = hb_client.wait_event(
                lambda e: e[0] == ECEF_EVT_RENDER_CRASH and e[2] == 1,
                timeout=10.0, start_idx=ev_idx,
            )
            assert ev_rc[4].get("status") == "unresponsive" and (ev_rc[1] & ECEF_FLAG_ESSENTIAL) != 0
            hb_client.send(ECEF_MSG_SHUTDOWN, 0, {})
            assert hb_client.proc.wait(timeout=10) == 0
            print("[PASS] 19. Renderer-unresponsive detection -> kill + RENDER_CRASH('unresponsive')")
        finally:
            hb_client.close()

        # 24. Wayland top-level mode
        test_wayland_toplevel(host_bin, base, tmp_dir)

        # 25. Forced GPU crash (chrome://gpucrash)
        test_gpu_crash(host_bin, display)

        # 26. 50-view open/close churn FD & RSS regression test
        test_view_churn_leak(host_bin, display, base)

        # 27. Burst 10-view destroy must not starve ECEF_MSG_PING/PONG
        test_burst_destroy_ping_latency(host_bin, display, base)

        # 28. X11 HiDPI QT_SCALE_FACTOR=1.5 with scale=0 (auto)
        test_hidpi_qt_scale_factor(host_bin, display, base)

        # 29. HiDPI exact physical X11 geometry at Xft.dpi=192 (DPR=2 & DPR=4, odd edges)
        test_hidpi_exact_physical_geometry(host_bin, display, base)

        # 30. 10-view churn RSS reclaim (>= 60% within 5s)
        test_view_churn_rss_reclaim(host_bin, display, base)

        # 31. HELLO_REPLY pipeline capability detection with --disable-gpu
        test_hello_pipeline_flags(host_bin, display)
        test_hw_video_decode_and_diag(host_bin, display, tmp_dir)

        # 32. Per-tab audio mute toggle and recentlyAudible event
        test_audio_mute_and_audible(host_bin, display, base)

        # 33. JS window.close() on popup emits ECEF_EVT_CLOSE_REQUESTED (519)
        test_window_close_requested(host_bin, display, base, tmp_dir)

        # 34. ECEF_CMD_SET_SETTINGS & initial CREATE_VIEW settings (JS + autoplay)
        test_settings_js_and_autoplay(host_bin, display, base)

        # 35. Rapid view create/destroy churn with in-flight focus/click/key events (ASan)
        test_view_churn_inflight_events(host_bin, display, base)

        # 36. Cross-origin iframe <select> + readOnly <textarea> focus tracker
        test_cross_origin_iframe_select_and_readonly_focus(host_bin, display, base)

        # 37. Async Wayland ScreenCast portal probe must not stall TID_UI / PING
        test_wayland_portal_probe_nonblocking(host_bin, display, tmp_dir)

    finally:
        if ffmpeg_proc and ffmpeg_proc.poll() is None:
            ffmpeg_proc.terminate()
            try:
                ffmpeg_proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                ffmpeg_proc.kill()
                ffmpeg_proc.wait()
        client.close()
        parent_win.close()
        https_srv.shutdown()
        srv.shutdown()
        tmp_dir_obj.cleanup()


def test_window_close_requested(host_bin: str, display: str, _base: str, tmp_dir: str):
    """Verify JS window.close() on a popup emits ECEF_EVT_CLOSE_REQUESTED (519)."""
    with open(os.path.join(tmp_dir, "autoclose.html"), "w", encoding="utf-8") as f:
        f.write(
            "<!doctype html><html><head><title>AutoClose</title></head>"
            "<body><script>setTimeout(()=>window.close(), 150);</script></body></html>"
        )
    with open(os.path.join(tmp_dir, "close_opener.html"), "w", encoding="utf-8") as f:
        f.write(
            "<!doctype html><html><head><title>CloseOpener</title></head>"
            "<body><h1>CloseOpener</h1>"
            "<button id='openbtn' style='position:fixed;left:0;top:0;width:120px;height:40px' "
            "onclick=\"window.open('/autoclose.html','_blank')\">Open</button></body></html>"
        )

    class _QuietHandler(http.server.SimpleHTTPRequestHandler):
        def __init__(self, *a, **kw):
            super().__init__(*a, directory=tmp_dir, **kw)

        def log_message(self, fmt, *a):
            pass

    close_srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), _QuietHandler)
    threading.Thread(target=close_srv.serve_forever, daemon=True).start()
    close_base = f"http://127.0.0.1:{close_srv.server_address[1]}"
    c = HostClient(host_bin, display)
    try:
        c.send(ECEF_MSG_HELLO, 0, {"version": 1}, serial=1)
        c.wait_event(lambda e: e[0] == ECEF_MSG_HELLO_REPLY)

        c.send(ECEF_CMD_CREATE_VIEW, 1, {
            "url": f"{close_base}/close_opener.html",
            "toplevel": True,
            "javascript_can_open_windows": True,
        }, flags=ECEF_FLAG_ESSENTIAL)
        c.send(ECEF_CMD_RESIZE, 1, {"x": 0, "y": 0, "w": 600, "h": 400})
        c.send(ECEF_CMD_SET_VISIBLE, 1, {"visible": True})
        c.wait_event(lambda e: e[0] == ECEF_EVT_XWINDOW and e[2] == 1, timeout=10.0)
        c.wait_event(
            lambda e: e[0] == ECEF_EVT_LOAD_STATE and e[2] == 1 and e[4].get("state") == "succeeded",
            timeout=15.0,
        )
        c.drain(0.2)
        idx = len(c.events)
        c.send(ECEF_CMD_CLICK, 1, {"x": 40.0, "y": 20.0, "button": 1})
        nv = c.wait_event(
            lambda e: e[0] == ECEF_EVT_NEW_VIEW and e[4].get("opener") == 1,
            timeout=10.0,
            start_idx=idx,
        )
        pop_vid = nv[2]
        assert pop_vid >= ECEF_VIEW_HOST_BIT, f"bad popup view id: {pop_vid}"
        c.send(ECEF_CMD_RESIZE, pop_vid, {"x": 0, "y": 0, "w": 400, "h": 300})
        c.send(ECEF_CMD_SET_VISIBLE, pop_vid, {"visible": True})
        c.wait_event(
            lambda e: e[0] == ECEF_EVT_CLOSE_REQUESTED and e[2] == pop_vid,
            timeout=10.0,
            start_idx=idx,
        )
        c.send(ECEF_CMD_DESTROY_VIEW, pop_vid, {}, flags=ECEF_FLAG_ESSENTIAL)
        c.send(ECEF_CMD_DESTROY_VIEW, 1, {}, flags=ECEF_FLAG_ESSENTIAL)
        print(f"[PASS] 33. JS window.close() emitted ECEF_EVT_CLOSE_REQUESTED for popup 0x{pop_vid:x}")
    finally:
        c.close()
        close_srv.shutdown()
        close_srv.server_close()


def test_settings_js_and_autoplay(host_bin: str, display: str, base: str):
    """Verify ECEF_CMD_CREATE_VIEW initial settings and ECEF_CMD_SET_SETTINGS (JS + autoplay)."""
    c = HostClient(host_bin, display)
    try:
        c.send(ECEF_MSG_HELLO, 0, {"version": 1}, serial=1)
        c.wait_event(lambda e: e[0] == ECEF_MSG_HELLO_REPLY)

        url = f"{base}/settings.html"
        # 1. Initial CREATE_VIEW with javascript=False, playback_requires_gesture=True
        c.send(ECEF_CMD_CREATE_VIEW, 1, {
            "url": url,
            "toplevel": True,
            "javascript": False,
            "playback_requires_gesture": True,
        }, flags=ECEF_FLAG_ESSENTIAL)
        c.send(ECEF_CMD_RESIZE, 1, {"x": 0, "y": 0, "w": 400, "h": 300})
        c.send(ECEF_CMD_SET_VISIBLE, 1, {"visible": True})
        c.wait_event(lambda e: e[0] == ECEF_EVT_LOAD_STATE and e[2] == 1 and e[4].get("state") == "succeeded")

        def eval_js(code, world, serial):
            idx = len(c.events)
            c.send(ECEF_CMD_EXEC_JS, 1, {"code": code, "world": world}, serial=serial)
            ev = c.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == serial, start_idx=idx)
            return ev[4].get("value")

        def reload_and_wait():
            idx = len(c.events)
            c.send(ECEF_CMD_NAVIGATE, 1, {"action": "reload"})
            c.wait_event(
                lambda e: e[0] == ECEF_EVT_LOAD_STATE and e[2] == 1 and e[4].get("state") == "succeeded",
                start_idx=idx,
            )

        def poll_play(base_serial):
            eval_js("window.tryPlay()", 0, base_serial)
            deadline = time.monotonic() + 5.0
            s = base_serial + 1
            while time.monotonic() < deadline:
                res = eval_js("window._playRes", 0, s)
                s += 1
                if res and res != "pending":
                    return res
                c.drain(0.05)
            return None

        st0 = eval_js("document.getElementById('js-state').textContent", 1, 10)
        assert st0 == "no-js", f"expected inline JS blocked on CREATE_VIEW(javascript=False), got {st0!r}"

        # 2. Enable JS independently; playback_requires_gesture must remain True
        c.send(ECEF_CMD_SET_SETTINGS, 1, {"javascript": True}, flags=ECEF_FLAG_ESSENTIAL)
        reload_and_wait()
        st1 = eval_js("document.getElementById('js-state').textContent", 1, 20)
        assert st1 == "js-ran", f"expected inline JS to run after javascript=True, got {st1!r}"
        play_denied = poll_play(30)
        assert play_denied == "err:NotAllowedError", (
            f"expected autoplay denied when playback_requires_gesture=True, got {play_denied!r}"
        )

        # 3. Allow autoplay independently; javascript must remain True
        c.send(ECEF_CMD_SET_SETTINGS, 1, {"playback_requires_gesture": False}, flags=ECEF_FLAG_ESSENTIAL)
        reload_and_wait()
        st2 = eval_js("document.getElementById('js-state').textContent", 1, 50)
        assert st2 == "js-ran", f"expected JS still enabled after updating autoplay, got {st2!r}"
        play_allowed = poll_play(60)
        assert play_allowed == "ok", (
            f"expected autoplay allowed when playback_requires_gesture=False, got {play_allowed!r}"
        )

        # 4. Disable JS again via ECEF_CMD_SET_SETTINGS
        c.send(ECEF_CMD_SET_SETTINGS, 1, {"javascript": False}, flags=ECEF_FLAG_ESSENTIAL)
        reload_and_wait()
        st3 = eval_js("document.getElementById('js-state').textContent", 1, 80)
        assert st3 == "no-js", f"expected inline JS blocked after javascript=False, got {st3!r}"

        c.send(ECEF_MSG_SHUTDOWN, 0, {})
        assert c.proc.wait(timeout=10) == 0
        print("[PASS] 34. ECEF_CMD_SET_SETTINGS + CREATE_VIEW settings (JS toggle + autoplay policy)")
    finally:
        c.close()


def test_view_churn_inflight_events(host_bin: str, display: str, base: str):
    """Rapidly create/destroy views while focus, click, and JS events are in flight."""
    c = HostClient(host_bin, display)
    try:
        c.send(ECEF_MSG_HELLO, 0, {"version": 1}, serial=1)
        ev = c.wait_event(lambda e: e[0] == ECEF_MSG_HELLO_REPLY)
        assert ev[4].get("ok") is True

        c.send(ECEF_CMD_SET_KEYS, 0, {"unfocus": ["C-g", "<escape>"], "forward": ["M-x", "C-x"]})

        url = f"{base}/settings.html"
        # Create a survivor view so we can verify host health after churn.
        c.send(ECEF_CMD_CREATE_VIEW, 1, {"url": url, "toplevel": True}, flags=ECEF_FLAG_ESSENTIAL)
        c.wait_event(lambda e: e[0] == ECEF_EVT_LOAD_STATE and e[2] == 1 and e[4].get("state") == "succeeded")

        # Rapidly create and destroy views while focus, click, and JS events are in flight.
        for vid in range(100, 112):
            c.send(ECEF_CMD_CREATE_VIEW, vid, {"url": url, "toplevel": True}, flags=ECEF_FLAG_ESSENTIAL)
            c.send(ECEF_CMD_SET_VISIBLE, vid, {"visible": True})
            c.send(ECEF_CMD_SET_FOCUS, vid, {"focused": True, "serial": vid})
            c.send(ECEF_CMD_CLICK, vid, {"x": 20, "y": 20, "button": 1})
            c.send(ECEF_CMD_EXEC_JS, vid, {"code": "1+1", "world": 0}, serial=vid)
            if vid % 2 == 0:
                c.drain(0.02)
            c.send(ECEF_CMD_DESTROY_VIEW, vid, {}, flags=ECEF_FLAG_ESSENTIAL)

        c.drain(0.25)

        # Survivor view must still execute JS cleanly and host must exit 0.
        idx = len(c.events)
        c.send(ECEF_CMD_EXEC_JS, 1, {"code": "21 + 21", "world": 0}, serial=999)
        ev = c.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == 999, start_idx=idx)
        assert ev[4].get("value") == 42, f"survivor JS failed after churn: {ev}"

        c.send(ECEF_MSG_SHUTDOWN, 0, {})
        assert c.proc.wait(timeout=10) == 0
        print("[PASS] 35. Rapid view create/destroy churn with in-flight events")
    finally:
        c.close()


def test_cross_origin_iframe_select_and_readonly_focus(host_bin: str, display: str, base: str):
    """Verify cross-origin iframe <select> updates via evalJsAllFrames and readOnly <textarea> does not focus."""
    class SubHandler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            body = (
                b"<!doctype html><html><body style='margin:0;padding:0'>"
                b"<select id='subsel' style='width:200px;height:40px' "
                b"onchange=\"window.top.postMessage('sel:' + this.value, '*')\">"
                b"<option value='x'>X</option>"
                b"<option value='y'>Y</option>"
                b"<option value='z'>Z</option>"
                b"</select></body></html>"
            )
            self.send_response(200)
            self.send_header("Content-Type", "text/html")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args):
            pass

    sub_srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), SubHandler)
    sub_port = sub_srv.server_address[1]
    threading.Thread(target=sub_srv.serve_forever, daemon=True).start()

    class MainHandler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            body = (
                f"<!doctype html><html><body style='margin:0;padding:0'>"
                f"<iframe id='fr' src='http://127.0.0.1:{sub_port}/sub.html' "
                f"style='display:block;border:0;width:240px;height:60px'></iframe>"
                f"<textarea id='ro' readonly style='display:block;width:200px;height:40px'>read only</textarea>"
                f"<textarea id='rw' style='display:block;width:200px;height:40px'></textarea>"
                f"<script>window.__msg = ''; "
                f"window.addEventListener('message', function(e){{ window.__msg = String(e.data); }});"
                f"</script></body></html>"
            ).encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/html")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args):
            pass

    main_srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), MainHandler)
    main_port = main_srv.server_address[1]
    threading.Thread(target=main_srv.serve_forever, daemon=True).start()

    c = HostClient(host_bin, display)
    try:
        c.send(ECEF_MSG_HELLO, 0, {"version": 1}, serial=1)
        c.wait_event(lambda e: e[0] == ECEF_MSG_HELLO_REPLY)

        c.send(ECEF_CMD_CREATE_VIEW, 1, {
            "url": f"http://127.0.0.1:{main_port}/",
            "toplevel": True,
        }, flags=ECEF_FLAG_ESSENTIAL)
        ev_xw = c.wait_event(lambda e: e[0] == ECEF_EVT_XWINDOW and e[2] == 1 and e[4].get("xid", 0) > 0)
        xid = ev_xw[4]["xid"]
        c.send(ECEF_CMD_RESIZE, 1, {"x": 0, "y": 0, "w": 640, "h": 480})
        c.send(ECEF_CMD_SET_VISIBLE, 1, {"visible": True})
        c.wait_event(lambda e: e[0] == ECEF_EVT_LOAD_STATE and e[2] == 1 and e[4].get("state") == "succeeded")
        c.drain(0.3)

        # 1. Click cross-origin iframe <select> -> UI_REQUEST(select) -> reply index 2 -> 'sel:z'
        idx = len(c.events)
        c.send(ECEF_CMD_CLICK, 1, {"x": 40, "y": 20, "button": 1})
        ev = c.wait_event(
            lambda e: e[0] == ECEF_EVT_UI_REQUEST and e[2] == 1 and e[4].get("kind") == "select",
            timeout=8.0,
            start_idx=idx,
        )
        c.send(ECEF_CMD_UI_REPLY, 1, {"accepted": True, "value": 2}, serial=ev[3], flags=ECEF_FLAG_ESSENTIAL)
        deadline = time.monotonic() + 5.0
        got = ""
        ser = 500
        while time.monotonic() < deadline:
            jidx = len(c.events)
            c.send(ECEF_CMD_EXEC_JS, 1, {"code": "window.__msg", "world": 0}, serial=ser)
            jev = c.wait_event(lambda e: e[0] == ECEF_EVT_JS_RESULT and e[3] == ser, start_idx=jidx)
            ser += 1
            got = jev[4].get("value") or ""
            if got == "sel:z":
                break
            c.drain(0.05)
        assert got == "sel:z", f"cross-origin iframe <select> did not update: got={got!r}"

        # 2. Clicking readOnly <textarea> must NOT emit ECEF_EVT_FOCUS_CHANGED(focused=True).
        idx_ro = len(c.events)
        xdo(display, "mousemove", "--window", str(xid), "--sync", "40", "80", "click", "1")
        c.drain(0.35)
        ro_focus = [
            e for e in c.events[idx_ro:]
            if e[0] == ECEF_EVT_FOCUS_CHANGED and e[2] == 1 and e[4].get("focused") is True
        ]
        assert not ro_focus, f"readOnly <textarea> unexpectedly emitted focused=True: {ro_focus}"

        # 3. Clicking writable <textarea> MUST emit ECEF_EVT_FOCUS_CHANGED(focused=True).
        idx_rw = len(c.events)
        xdo(display, "mousemove", "--window", str(xid), "--sync", "40", "120", "click", "1")
        c.wait_event(
            lambda e: e[0] == ECEF_EVT_FOCUS_CHANGED and e[2] == 1 and e[4].get("focused") is True,
            timeout=5.0,
            start_idx=idx_rw,
        )

        c.send(ECEF_MSG_SHUTDOWN, 0, {})
        assert c.proc.wait(timeout=10) == 0
        print("[PASS] 36. Cross-origin iframe <select> + readOnly <textarea> focus tracker")
    finally:
        c.close()
        main_srv.shutdown()
        main_srv.server_close()
        sub_srv.shutdown()
        sub_srv.server_close()


def test_wayland_portal_probe_nonblocking(host_bin: str, display: str, tmp_dir: str):
    """B3: A 2s slow ScreenCast D-Bus portal probe must not stall TID_UI / PING."""
    portal_test_bin = os.path.join(os.path.dirname(host_bin), "ecef-desktop-portal-test")
    if not (os.path.exists("/usr/bin/dbus-daemon") and os.access(portal_test_bin, os.X_OK)):
        print("[SKIP] 37. Wayland portal async test (dbus-daemon or ecef-desktop-portal-test missing)")
        return

    bus_dir = tempfile.mkdtemp(prefix="ecef-portal-bus-", dir=tmp_dir)
    bus_cfg = os.path.join(bus_dir, "bus.conf")
    with open(bus_cfg, "w") as f:
        f.write(
            '<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-BUS Bus Configuration 1.0//EN"\n'
            ' "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">\n'
            "<busconfig>\n"
            "  <type>session</type>\n"
            f"  <listen>unix:tmpdir={bus_dir}</listen>\n"
            '  <policy context="default">\n'
            '    <allow send_destination="*"/>\n'
            '    <allow eavesdrop="true"/>\n'
            '    <allow own="*"/>\n'
            '    <allow user="*"/>\n'
            "  </policy>\n"
            "</busconfig>\n"
        )

    dbus_proc = subprocess.Popen(
        [
            "/usr/bin/dbus-daemon",
            "--config-file", bus_cfg,
            "--nofork", "--nopidfile", "--print-address=1",
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
    )
    portal_proc = None
    srv = None
    c = None
    try:
        bus_addr = dbus_proc.stdout.readline().decode("utf-8").strip()
        assert bus_addr, "dbus-daemon failed to print session bus address"

        rfd, wfd = os.pipe()
        portal_env = os.environ.copy()
        portal_env["DBUS_SESSION_BUS_ADDRESS"] = bus_addr
        portal_proc = subprocess.Popen(
            [portal_test_bin, "--mock-portal", "4", str(wfd), "2000"],
            env=portal_env,
            pass_fds=(wfd,),
        )
        os.close(wfd)
        ready = os.read(rfd, 1)
        os.close(rfd)
        assert ready == b"1", f"mock portal failed to start: ready={ready!r}"

        page_html = (
            "<!doctype html><html><body style='margin:0'>"
            "<button id='dm' style='width:400px;height:300px'"
            " onclick='navigator.mediaDevices.getDisplayMedia({video:true}).catch(()=>{})'>"
            "Share</button></body></html>"
        ).encode()

        class PortalPageHandler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.end_headers()
                self.wfile.write(page_html)

            def log_message(self, fmt, *args):
                pass

        srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), PortalPageHandler)
        port = srv.server_address[1]
        threading.Thread(target=srv.serve_forever, daemon=True).start()

        c = HostClient(
            host_bin,
            display,
            extra_env={
                "DBUS_SESSION_BUS_ADDRESS": bus_addr,
                "XDG_SESSION_TYPE": "wayland",
                "WAYLAND_DISPLAY": "wayland-fake-ecef-test",
            },
        )
        c.send(ECEF_MSG_HELLO, 0, {"version": 1}, serial=1)
        c.wait_event(lambda e: e[0] == ECEF_MSG_HELLO_REPLY)
        c.send(ECEF_CMD_CREATE_VIEW, 1, {"url": f"http://127.0.0.1:{port}/", "toplevel": True},
               flags=ECEF_FLAG_ESSENTIAL)
        c.wait_event(lambda e: e[0] == ECEF_EVT_XWINDOW and e[2] == 1 and e[4].get("xid", 0) > 0)
        c.send(ECEF_CMD_RESIZE, 1, {"x": 0, "y": 0, "w": 400, "h": 300})
        c.send(ECEF_CMD_SET_VISIBLE, 1, {"visible": True})
        c.wait_event(
            lambda e: e[0] == ECEF_EVT_LOAD_STATE and e[2] == 1 and e[4].get("state") == "succeeded",
            timeout=15.0,
        )
        c.drain(0.3)

        # Trigger getDisplayMedia() with a trusted click; the mock portal delays 2000 ms.
        ev_idx = len(c.events)
        c.send(ECEF_CMD_CLICK, 1, {"x": 100.0, "y": 100.0, "button": 1})

        # While the 2 s D-Bus probe is in flight, TID_UI PING/PONG RTT must stay < 100 ms.
        max_rtt_ms = 0.0
        for i in range(6):
            time.sleep(0.15)
            p_idx = len(c.events)
            seq = 500 + i
            t0 = time.monotonic()
            c.send(ECEF_MSG_PING, 0, {"seq": seq}, serial=seq, flags=ECEF_FLAG_HIGH_PRIORITY)
            ev_p = c.wait_event(
                lambda e, s=seq: e[0] == ECEF_MSG_PONG and e[3] == s,
                timeout=5.0,
                start_idx=p_idx,
            )
            rtt_ms = (time.monotonic() - t0) * 1000.0
            max_rtt_ms = max(max_rtt_ms, rtt_ms)
            assert ev_p[4].get("seq") == seq
            assert rtt_ms < 100.0, (
                f"TID_UI stalled during ScreenCast portal probe: PING #{i} RTT={rtt_ms:.1f}ms >= 100ms"
            )

        # After the 2 s delay, desktop_media UI_REQUEST must still arrive cleanly.
        ev_dm = c.wait_event(
            lambda e: e[0] == ECEF_EVT_UI_REQUEST and e[2] == 1 and e[4].get("kind") == "desktop_media",
            timeout=6.0,
            start_idx=ev_idx,
        )
        assert ev_dm[4].get("wayland_portal") is True, f"expected wayland_portal=True: {ev_dm}"
        c.send(ECEF_CMD_UI_REPLY, 1, {"accepted": False}, serial=ev_dm[3])
        c.send(ECEF_MSG_SHUTDOWN, 0, {})
        assert c.proc.wait(timeout=10) == 0
        print(f"[PASS] 37. Async Wayland ScreenCast portal probe (2s delay, max PING RTT={max_rtt_ms:.1f}ms)")
    finally:
        if c is not None:
            c.close()
        if srv is not None:
            srv.shutdown()
            srv.server_close()
        if portal_proc is not None:
            portal_proc.terminate()
            try:
                portal_proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                portal_proc.kill()
        dbus_proc.terminate()
        try:
            dbus_proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            dbus_proc.kill()


def main():
    host_bin = sys.argv[1] if len(sys.argv) > 1 else os.path.join(ECEF_ROOT, "build", "host", "ecef-host")
    display = os.environ.get("ECEF_TEST_DISPLAY", ":183")
    try:
        display = validate_display(display)
    except ValueError as exc:
        raise SystemExit(f"Display {display} not in allowed test display ranges") from exc
    print(f"Starting private GPU X display {display} ...")
    with GpuX(display, "1280x900"):
        run_tests(host_bin, display)
    print("ALL TESTS PASSED")


if __name__ == "__main__":
    main()
