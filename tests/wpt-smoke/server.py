#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Local HTTP server and CDP WebDriver bridge for ecef WPT embedder smoke tests.

Serves vendored WPT files from tests/wpt-smoke/vendor/ on 127.0.0.1 (which
Chromium treats as a Secure Context for Clipboard, Permissions, getUserMedia,
WebAuthn, Pointer Lock, and Fullscreen APIs).

Endpoints:
  GET  /<path>        Serve vendored WPT file (supports .headers sidecars).
  POST /__wpt_report  Receive testharnessreport.js completion JSON.
  POST /__wpt_action  Bridge testdriver-vendor.js calls to Chromium CDP.
"""

from __future__ import annotations

import base64
import http.server
import json
import mimetypes
import os
import queue
import socket
import struct
import threading
import time
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any

WPT_DIR = Path(__file__).resolve().parent
VENDOR_DIR = WPT_DIR / "vendor"


class SimpleCDPClient:
    """Minimal pure-stdlib RFC 6455 WebSocket client for Chromium DevTools Protocol."""

    def __init__(self, ws_url: str, timeout: float = 10.0) -> None:
        parsed = urllib.parse.urlparse(ws_url)
        host = parsed.hostname or "127.0.0.1"
        port = parsed.port or 80
        path = parsed.path or "/"
        if parsed.query:
            path += "?" + parsed.query

        self._sock = socket.create_connection((host, port), timeout=timeout)
        self._sock.settimeout(timeout)
        self._buf = bytearray()
        self._next_id = 1
        self._lock = threading.Lock()

        key = base64.b64encode(os.urandom(16)).decode("ascii")
        req = (
            f"GET {path} HTTP/1.1\r\n"
            f"Host: {host}:{port}\r\n"
            "Upgrade: websocket\r\n"
            "Connection: Upgrade\r\n"
            f"Sec-WebSocket-Key: {key}\r\n"
            "Sec-WebSocket-Version: 13\r\n\r\n"
        )
        self._sock.sendall(req.encode("ascii"))
        resp = b""
        while b"\r\n\r\n" not in resp:
            chunk = self._sock.recv(4096)
            if not chunk:
                raise RuntimeError("CDP WebSocket handshake closed")
            resp += chunk
        head, rest = resp.split(b"\r\n\r\n", 1)
        if b" 101 " not in head.splitlines()[0]:
            raise RuntimeError(f"CDP WebSocket handshake failed: {head[:200]!r}")
        self._buf.extend(rest)

    def close(self) -> None:
        try:
            self._sock.close()
        except OSError:
            pass

    def _recv_exact(self, n: int) -> bytes:
        while len(self._buf) < n:
            chunk = self._sock.recv(65536)
            if not chunk:
                raise RuntimeError("CDP WebSocket EOF")
            self._buf.extend(chunk)
        out = bytes(self._buf[:n])
        del self._buf[:n]
        return out

    def _send_text(self, text: str) -> None:
        payload = text.encode("utf-8")
        mask = os.urandom(4)
        header = bytearray([0x81])
        length = len(payload)
        if length < 126:
            header.append(0x80 | length)
        elif length < 65536:
            header.append(0x80 | 126)
            header.extend(struct.pack("!H", length))
        else:
            header.append(0x80 | 127)
            header.extend(struct.pack("!Q", length))
        header.extend(mask)
        masked = bytes(b ^ mask[i & 3] for i, b in enumerate(payload))
        self._sock.sendall(bytes(header) + masked)

    def _recv_frame(self) -> tuple[int, bytes]:
        b1, b2 = self._recv_exact(2)
        opcode = b1 & 0x0F
        masked = bool(b2 & 0x80)
        length = b2 & 0x7F
        if length == 126:
            (length,) = struct.unpack("!H", self._recv_exact(2))
        elif length == 127:
            (length,) = struct.unpack("!Q", self._recv_exact(8))
        mask = self._recv_exact(4) if masked else b""
        data = self._recv_exact(length)
        if masked:
            data = bytes(b ^ mask[i & 3] for i, b in enumerate(data))
        return opcode, data

    def send(self, method: str, params: dict[str, Any] | None = None, timeout: float = 10.0) -> dict[str, Any]:
        with self._lock:
            self._sock.settimeout(timeout)
            msg_id = self._next_id
            self._next_id += 1
            body = json.dumps({"id": msg_id, "method": method, "params": params or {}})
            self._send_text(body)
            deadline = time.monotonic() + timeout
            while True:
                rem = max(0.1, deadline - time.monotonic())
                self._sock.settimeout(rem)
                opcode, data = self._recv_frame()
                if opcode == 0x8:
                    raise RuntimeError("CDP WebSocket closed by peer")
                if opcode == 0x9:
                    # Pong
                    self._sock.sendall(b"\x8a\x00")
                    continue
                if opcode != 0x1:
                    continue
                msg = json.loads(data.decode("utf-8"))
                if msg.get("id") == msg_id:
                    if "error" in msg:
                        raise RuntimeError(f"CDP {method} error: {msg['error']}")
                    return msg.get("result", {})


def find_cdp_page_ws(cdp_port: int, url_contains: str = "localhost") -> str | None:
    """Query http://127.0.0.1:<cdp_port>/json/list and return a matching page WS URL."""
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{cdp_port}/json/list", timeout=2) as r:
            targets = json.load(r)
    except Exception:
        return None
    for t in targets:
        if t.get("type") == "page" and url_contains in t.get("url", "") and t.get("webSocketDebuggerUrl"):
            return str(t["webSocketDebuggerUrl"])
    for t in targets:
        if t.get("type") == "page" and t.get("webSocketDebuggerUrl"):
            return str(t["webSocketDebuggerUrl"])
    return None


class CDPActionBridge:
    """Executes WPT testdriver-vendor.js actions via Chromium CDP."""

    def __init__(self, cdp_port: int) -> None:
        self.cdp_port = cdp_port
        self._lock = threading.Lock()
        self._client: SimpleCDPClient | None = None
        self._webauthn_enabled = False

    def reset(self) -> None:
        with self._lock:
            if self._client:
                self._client.close()
                self._client = None
            self._webauthn_enabled = False

    def _get_client(self) -> SimpleCDPClient:
        if self._client is None:
            ws = find_cdp_page_ws(self.cdp_port)
            if not ws:
                raise RuntimeError(f"no CDP page target on port {self.cdp_port}")
            self._client = SimpleCDPClient(ws)
        return self._client

    def _call(self, method: str, params: dict[str, Any] | None = None) -> dict[str, Any]:
        try:
            return self._get_client().send(method, params)
        except OSError:
            # Socket/connection dropped (e.g. target recreated); reconnect once.
            if self._client:
                self._client.close()
                self._client = None
            self._webauthn_enabled = False
            return self._get_client().send(method, params)

    def _ensure_webauthn(self) -> None:
        # Always ensure WebAuthn is enabled on the current CDP session;
        # Page.navigate / reconnect can reset the session's virtual authenticator state.
        self._call("WebAuthn.enable", {"enableUI": False})
        self._webauthn_enabled = True

    def execute(self, action: str, params: dict[str, Any], origin: str) -> Any:
        with self._lock:
            if action == "click":
                x = float(params.get("x", 20))
                y = float(params.get("y", 20))
                self._call("Input.dispatchMouseEvent", {"type": "mouseMoved", "x": x, "y": y})
                self._call(
                    "Input.dispatchMouseEvent",
                    {"type": "mousePressed", "x": x, "y": y, "button": "left", "clickCount": 1},
                )
                self._call(
                    "Input.dispatchMouseEvent",
                    {"type": "mouseReleased", "x": x, "y": y, "button": "left", "clickCount": 1},
                )
                return None

            if action == "send_keys":
                self._call("Page.bringToFront")
                keys = str(params.get("keys", ""))
                for ch in keys:
                    if ch == "\ue007" or ch == "\r" or ch == "\n":
                        self._call("Input.dispatchKeyEvent", {"type": "rawKeyDown", "key": "Enter", "code": "Enter", "windowsVirtualKeyCode": 13})
                        self._call("Input.dispatchKeyEvent", {"type": "char", "text": "\r"})
                        self._call("Input.dispatchKeyEvent", {"type": "keyUp", "key": "Enter", "code": "Enter", "windowsVirtualKeyCode": 13})
                    elif ch == "\ue00c":
                        self._call("Input.dispatchKeyEvent", {"type": "rawKeyDown", "key": "Escape", "code": "Escape", "windowsVirtualKeyCode": 27})
                        self._call("Input.dispatchKeyEvent", {"type": "keyUp", "key": "Escape", "code": "Escape", "windowsVirtualKeyCode": 27})
                    elif ch == "\ue004" or ch == "\t":
                        self._call("Input.dispatchKeyEvent", {"type": "rawKeyDown", "key": "Tab", "code": "Tab", "windowsVirtualKeyCode": 9})
                        self._call("Input.dispatchKeyEvent", {"type": "keyUp", "key": "Tab", "code": "Tab", "windowsVirtualKeyCode": 9})
                    else:
                        vk = ord(ch.upper()) if ch.isascii() and (ch.isalnum() or ch == " ") else 0
                        ev: dict[str, Any] = {"type": "keyDown", "key": ch, "text": ch}
                        if vk:
                            ev["windowsVirtualKeyCode"] = vk
                        self._call("Input.dispatchKeyEvent", ev)
                        up: dict[str, Any] = {"type": "keyUp", "key": ch}
                        if vk:
                            up["windowsVirtualKeyCode"] = vk
                        self._call("Input.dispatchKeyEvent", up)
                return None

            if action == "set_permission":
                desc = params.get("descriptor", {})
                state = params.get("state", "granted")
                cdp_perm: dict[str, Any] = {"name": desc.get("name", "")}
                if "allowWithoutSanitization" in desc:
                    cdp_perm["allowWithoutSanitization"] = bool(desc["allowWithoutSanitization"])
                if "panTiltZoom" in desc:
                    cdp_perm["panTiltZoom"] = bool(desc["panTiltZoom"])
                if "sysex" in desc:
                    cdp_perm["sysex"] = bool(desc["sysex"])
                if "userVisibleOnly" in desc:
                    cdp_perm["userVisibleOnly"] = bool(desc["userVisibleOnly"])
                self._call(
                    "Browser.setPermission",
                    {"permission": cdp_perm, "setting": state, "origin": origin},
                )
                return None

            if action == "action_sequence":
                self._call("Page.bringToFront")
                cur_x, cur_y = 20.0, 20.0
                for source in params.get("actions", []):
                    stype = source.get("type")
                    for act in source.get("actions", []):
                        atype = act.get("type")
                        if stype == "pointer":
                            if atype == "pointerMove":
                                cur_x = float(act.get("x", cur_x))
                                cur_y = float(act.get("y", cur_y))
                                self._call("Input.dispatchMouseEvent", {"type": "mouseMoved", "x": cur_x, "y": cur_y})
                            elif atype == "pointerDown":
                                btn = {0: "left", 1: "middle", 2: "right"}.get(act.get("button", 0), "left")
                                self._call("Input.dispatchMouseEvent", {"type": "mousePressed", "x": cur_x, "y": cur_y, "button": btn, "clickCount": 1})
                            elif atype == "pointerUp":
                                btn = {0: "left", 1: "middle", 2: "right"}.get(act.get("button", 0), "left")
                                self._call("Input.dispatchMouseEvent", {"type": "mouseReleased", "x": cur_x, "y": cur_y, "button": btn, "clickCount": 1})
                            elif atype == "pause":
                                time.sleep(min(0.5, float(act.get("duration", 0)) / 1000.0))
                        elif stype == "key":
                            val = str(act.get("value", ""))
                            special = {
                                "\ue00c": ("Escape", "Escape", 27),
                                "\ue007": ("Enter", "Enter", 13),
                                "\ue004": ("Tab", "Tab", 9),
                                "\ue003": ("Backspace", "Backspace", 8),
                            }
                            if val in special:
                                kname, kcode, vk = special[val]
                                if atype == "keyDown":
                                    self._call("Input.dispatchKeyEvent", {"type": "rawKeyDown", "key": kname, "code": kcode, "windowsVirtualKeyCode": vk})
                                elif atype == "keyUp":
                                    self._call("Input.dispatchKeyEvent", {"type": "keyUp", "key": kname, "code": kcode, "windowsVirtualKeyCode": vk})
                            elif atype == "keyDown" and val:
                                self._call("Input.dispatchKeyEvent", {"type": "keyDown", "key": val, "text": val if len(val) == 1 else ""})
                            elif atype == "keyUp" and val:
                                self._call("Input.dispatchKeyEvent", {"type": "keyUp", "key": val})
                return None

            if action == "add_virtual_authenticator":
                self._ensure_webauthn()
                raw_proto = str(params.get("protocol", "ctap2"))
                ctap2_ver = params.get("ctap2Version")
                if raw_proto in ("ctap2_0", "ctap2_1"):
                    proto = "ctap2"
                    ctap2_ver = raw_proto
                elif raw_proto == "ctap1/u2f":
                    proto = "u2f"
                else:
                    proto = raw_proto
                opts: dict[str, Any] = {
                    "protocol": proto,
                    "transport": params.get("transport", "usb"),
                    "hasResidentKey": bool(params.get("hasResidentKey", False)),
                    "hasUserVerification": bool(params.get("hasUserVerification", False)),
                    "isUserConsenting": bool(params.get("isUserConsenting", True)),
                    "isUserVerified": bool(params.get("isUserVerified", False)),
                }
                if ctap2_ver:
                    opts["ctap2Version"] = ctap2_ver
                res = self._call("WebAuthn.addVirtualAuthenticator", {"options": opts})
                return res.get("authenticatorId")

            if action == "remove_virtual_authenticator":
                self._ensure_webauthn()
                self._call("WebAuthn.removeVirtualAuthenticator", {"authenticatorId": params["authenticatorId"]})
                return None

            if action == "add_credential":
                self._ensure_webauthn()
                self._call("WebAuthn.addCredential", params)
                return None

            if action == "get_credentials":
                self._ensure_webauthn()
                res = self._call("WebAuthn.getCredentials", {"authenticatorId": params["authenticatorId"]})
                return res.get("credentials", [])

            if action == "remove_credential":
                self._ensure_webauthn()
                self._call("WebAuthn.removeCredential", params)
                return None

            if action == "remove_all_credentials":
                self._ensure_webauthn()
                self._call("WebAuthn.clearCredentials", {"authenticatorId": params["authenticatorId"]})
                return None

            if action == "set_user_verified":
                self._ensure_webauthn()
                self._call("WebAuthn.setUserVerified", params)
                return None

            raise ValueError(f"unsupported wpt action: {action}")


class WPTServer:
    """Threaded local HTTP server serving tests/wpt-smoke/vendor/."""

    def __init__(self, vendor_dir: Path = VENDOR_DIR, cdp_port: int = 0) -> None:
        self.vendor_dir = vendor_dir.resolve()
        self.reports: queue.Queue[dict[str, Any]] = queue.Queue()
        self.cdp = CDPActionBridge(cdp_port) if cdp_port else None

        parent = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, format: str, *args: Any) -> None:
                pass

            def _send_json(self, code: int, obj: Any) -> None:
                body = json.dumps(obj).encode("utf-8")
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_POST(self) -> None:
                length = int(self.headers.get("Content-Length", "0"))
                raw = self.rfile.read(length) if length > 0 else b"{}"
                try:
                    data = json.loads(raw.decode("utf-8"))
                except Exception as exc:
                    self._send_json(400, {"error": f"bad json: {exc}"})
                    return

                if self.path == "/__wpt_report":
                    parent.reports.put(data)
                    self._send_json(200, {"ok": True})
                    return

                if self.path == "/__wpt_action":
                    if not parent.cdp:
                        self._send_json(503, {"error": "CDP bridge not configured"})
                        return
                    try:
                        res = parent.cdp.execute(
                            str(data.get("action", "")),
                            data.get("params") or {},
                            str(data.get("origin", "")),
                        )
                        self._send_json(200, {"result": res})
                    except Exception as exc:
                        self._send_json(500, {"error": str(exc)})
                    return

                self._send_json(404, {"error": "not found"})

            def do_GET(self) -> None:
                parsed = urllib.parse.urlparse(self.path)
                rel = urllib.parse.unquote(parsed.path).lstrip("/")
                if not rel or rel == "__health":
                    self._send_json(200, {"ok": True})
                    return

                target = (parent.vendor_dir / rel).resolve()
                try:
                    target.relative_to(parent.vendor_dir)
                except ValueError:
                    self.send_error(403)
                    return
                if target.is_dir():
                    target = target / "index.html"
                if not target.is_file():
                    self.send_error(404, f"Not found: {rel}")
                    return

                data = target.read_bytes()
                ctype, _ = mimetypes.guess_type(str(target))
                if not ctype:
                    ctype = "application/octet-stream"
                if ctype.startswith("text/") or ctype in ("application/javascript", "application/json"):
                    ctype += "; charset=utf-8"

                self.send_response(200)
                self.send_header("Content-Type", ctype)
                self.send_header("Content-Length", str(len(data)))
                self.send_header("Cache-Control", "no-store")
                # Apply optional WPT .headers sidecar if present.
                sidecar = Path(str(target) + ".headers")
                if sidecar.is_file():
                    for line in sidecar.read_text(errors="replace").splitlines():
                        if ":" in line:
                            k, v = line.split(":", 1)
                            self.send_header(k.strip(), v.strip())
                self.end_headers()
                self.wfile.write(data)

        self._httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self._httpd.server_address[1]
        self._thread = threading.Thread(target=self._httpd.serve_forever, daemon=True)

    @property
    def base_url(self) -> str:
        # Use 'localhost' (not '127.0.0.1') so WebAuthn RP ID validation succeeds
        # while still qualifying as a Chromium Secure Context.
        return f"http://localhost:{self.port}"

    def start(self) -> None:
        self._thread.start()

    def stop(self) -> None:
        self._httpd.shutdown()
        self._httpd.server_close()
        if self.cdp:
            self.cdp.reset()

    def drain_reports(self) -> None:
        while True:
            try:
                self.reports.get_nowait()
            except queue.Empty:
                break

    def wait_report(self, expected_test: str, timeout: float = 15.0) -> dict[str, Any] | None:
        deadline = time.monotonic() + timeout
        while True:
            rem = deadline - time.monotonic()
            if rem <= 0:
                return None
            try:
                rep = self.reports.get(timeout=min(0.25, rem))
            except queue.Empty:
                continue
            if rep.get("test") == expected_test or not expected_test:
                return rep
