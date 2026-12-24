#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Lightweight direct IPC client for driving ecef-host in Python tests.

Speaks the 16-byte LE wire protocol from protocol/ecef_proto.h over an
AF_UNIX socketpair passed via `--fd`, manages an isolated HOME/XDG
environment and private GPU X display (via tests/gpu_x.py), and tears down
only the exact spawned process group.
"""

from __future__ import annotations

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
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

TESTS_DIR = Path(__file__).resolve().parent
if str(TESTS_DIR) not in sys.path:
    sys.path.insert(0, str(TESTS_DIR))

from gpu_x import GpuX, validate_display  # noqa: E402

HEADER_FMT = "<IHHII"
HEADER_SIZE = struct.calcsize(HEADER_FMT)
MAX_PAYLOAD = 16 << 20

ECEF_PROTO_VERSION = 1

# Flags
ECEF_FLAG_NONE = 0x0000
ECEF_FLAG_HIGH_PRIORITY = 0x0001
ECEF_FLAG_ESSENTIAL = 0x0002

# Control
ECEF_MSG_HELLO = 1
ECEF_MSG_HELLO_REPLY = 2
ECEF_MSG_PING = 3
ECEF_MSG_PONG = 4
ECEF_MSG_SHUTDOWN = 5

# Commands
ECEF_CMD_CREATE_VIEW = 100
ECEF_CMD_DESTROY_VIEW = 101
ECEF_CMD_RESIZE = 103
ECEF_CMD_SET_VISIBLE = 104
ECEF_CMD_LOAD_URL = 110
ECEF_CMD_EXEC_JS = 120
ECEF_CMD_CLICK = 136
ECEF_CMD_DIAG = 140
ECEF_CMD_WHEEL = 141

# Events
ECEF_EVT_TITLE = 500
ECEF_EVT_URL = 501
ECEF_EVT_LOAD_PROGRESS = 502
ECEF_EVT_LOAD_STATE = 503
ECEF_EVT_XWINDOW = 506
ECEF_EVT_JS_RESULT = 509
ECEF_EVT_RENDER_CRASH = 515
ECEF_EVT_GPU_FAILED = 516
ECEF_EVT_DIAG = 520
ECEF_EVT_CONSOLE = 522


@dataclass
class IpcFrame:
    msg_type: int
    flags: int
    view_id: int
    serial: int
    payload: dict[str, Any] = field(default_factory=dict)


class GpuDisplayGuard:
    """Ensure a private GPU X display is available and stop it only if we started it."""

    def __init__(self, display: str, geometry: str = "1280x1024") -> None:
        self.display = validate_display(display)
        self.geometry = geometry
        self._gpux: GpuX | None = None

    def __enter__(self) -> "GpuDisplayGuard":
        env = os.environ.copy()
        env["DISPLAY"] = self.display
        env.pop("WAYLAND_DISPLAY", None)
        res = subprocess.run(
            ["xdpyinfo"],
            env=env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
            timeout=10,
        )
        if res.returncode != 0:
            self._gpux = GpuX(self.display, self.geometry)
            self._gpux.start()
        return self

    def __exit__(self, *exc: Any) -> None:
        if self._gpux is not None:
            self._gpux.stop()
            self._gpux = None


class EcefHostSession:
    """Manage a single isolated ecef-host instance over IPC socketpair."""

    def __init__(
        self,
        build_dir: Path | str,
        display: str,
        *,
        work_dir: Path | str | None = None,
        extra_chromium_flags: str = "",
        extra_args: list[str] | None = None,
        log_path: Path | str | None = None,
    ) -> None:
        self.build_dir = Path(build_dir).resolve()
        self.host_bin = self.build_dir / "host" / "ecef-host"
        if not self.host_bin.is_file() or not os.access(self.host_bin, os.X_OK):
            raise FileNotFoundError(f"ecef-host binary not found or not executable: {self.host_bin}")

        self.display = validate_display(display)
        self._owns_workdir = work_dir is None
        self.work_dir = (
            Path(work_dir).resolve()
            if work_dir is not None
            else Path(tempfile.mkdtemp(prefix="ecef-host-sess-"))
        )
        self.work_dir.mkdir(parents=True, exist_ok=True)
        self.log_path = Path(log_path) if log_path is not None else (self.work_dir / "ecef-host.log")
        self.extra_chromium_flags = extra_chromium_flags
        self.extra_args = list(extra_args or [])

        self._sock: socket.socket | None = None
        self._proc: subprocess.Popen[bytes] | None = None
        self._log_fh: Any = None
        self._rx_buf = bytearray()
        self._next_serial = 1
        self._pending_frames: list[IpcFrame] = []

        self.hello_reply: dict[str, Any] = {}
        self.console_messages: list[dict[str, Any]] = []
        self.crashes: list[dict[str, Any]] = []
        self.gpu_failures: list[dict[str, Any]] = []
        self.titles: dict[int, str] = {}
        self.urls: dict[int, str] = {}

    @property
    def host_pid(self) -> int:
        return self._proc.pid if self._proc is not None else 0

    def __enter__(self) -> "EcefHostSession":
        self.start()
        return self

    def __exit__(self, *exc: Any) -> None:
        self.close()

    def start(self, timeout: float = 15.0) -> dict[str, Any]:
        env = os.environ.copy()
        env["DISPLAY"] = self.display
        env.pop("WAYLAND_DISPLAY", None)
        env.pop("SESSION_MANAGER", None)
        env["GSETTINGS_BACKEND"] = "memory"
        env["NO_AT_BRIDGE"] = "1"
        env["HOME"] = str(self.work_dir / "home")
        env["XDG_CACHE_HOME"] = str(self.work_dir / "xdg" / "cache")
        env["XDG_CONFIG_HOME"] = str(self.work_dir / "xdg" / "config")
        env["XDG_DATA_HOME"] = str(self.work_dir / "xdg" / "data")
        env["XDG_STATE_HOME"] = str(self.work_dir / "xdg" / "state")
        for key in ("HOME", "XDG_CACHE_HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME"):
            Path(env[key]).mkdir(parents=True, exist_ok=True)

        if self.extra_chromium_flags:
            prev = env.get("ECEF_CHROMIUM_FLAGS", "").strip()
            env["ECEF_CHROMIUM_FLAGS"] = f"{prev} {self.extra_chromium_flags}".strip()

        profile_dir = self.work_dir / "profile"
        profile_dir.mkdir(parents=True, exist_ok=True)

        parent_sock, child_sock = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM | socket.SOCK_CLOEXEC)
        for s in (parent_sock, child_sock):
            try:
                s.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4 << 20)
                s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4 << 20)
            except OSError:
                pass

        self._log_fh = self.log_path.open("w", encoding="utf-8")
        cmd = [
            str(self.host_bin),
            "--fd",
            str(child_sock.fileno()),
            "--ppid",
            str(os.getpid()),
            "--profile-dir",
            str(profile_dir),
            *self.extra_args,
        ]
        try:
            self._proc = subprocess.Popen(
                cmd,
                env=env,
                pass_fds=(child_sock.fileno(),),
                stdout=self._log_fh,
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )
        finally:
            child_sock.close()

        self._sock = parent_sock
        self._sock.setblocking(False)

        ser = self.send(ECEF_MSG_HELLO, 0, {"version": ECEF_PROTO_VERSION}, flags=ECEF_FLAG_ESSENTIAL)
        frame = self.wait_for(
            lambda f: f.msg_type == ECEF_MSG_HELLO_REPLY and f.serial == ser,
            timeout=timeout,
        )
        if frame is None:
            raise RuntimeError(f"timed out waiting for ECEF_MSG_HELLO_REPLY (see {self.log_path})")
        self.hello_reply = frame.payload
        if not self.hello_reply.get("ok"):
            raise RuntimeError(f"ecef-host HELLO failed: {self.hello_reply}")
        return self.hello_reply

    def _alloc_serial(self) -> int:
        ser = self._next_serial
        self._next_serial += 1
        return ser

    def send(
        self,
        msg_type: int,
        view_id: int = 0,
        payload: dict[str, Any] | None = None,
        *,
        flags: int = ECEF_FLAG_NONE,
        serial: int | None = None,
    ) -> int:
        if self._sock is None:
            raise RuntimeError("IPC socket not connected")
        ser = self._alloc_serial() if serial is None else serial
        raw = json.dumps(payload, separators=(",", ":")).encode("utf-8") if payload is not None else b""
        hdr = struct.pack(HEADER_FMT, len(raw), msg_type, flags, view_id, ser)
        data = hdr + raw
        view = memoryview(data)
        sent = 0
        while sent < len(data):
            _, writable, _ = select.select([], [self._sock], [], 5.0)
            if not writable:
                raise RuntimeError("timed out writing to ecef-host IPC socket")
            n = self._sock.send(view[sent:])
            if n <= 0:
                raise RuntimeError("short write on ecef-host IPC socket")
            sent += n
        return ser

    def _try_parse_frames(self) -> list[IpcFrame]:
        out: list[IpcFrame] = []
        while len(self._rx_buf) >= HEADER_SIZE:
            plen, mtype, flags, vid, ser = struct.unpack_from(HEADER_FMT, self._rx_buf, 0)
            if plen > MAX_PAYLOAD:
                raise RuntimeError(f"oversized IPC payload: {plen}")
            total = HEADER_SIZE + plen
            if len(self._rx_buf) < total:
                break
            raw = bytes(self._rx_buf[HEADER_SIZE:total])
            del self._rx_buf[:total]
            payload: dict[str, Any] = {}
            if raw:
                payload = json.loads(raw.decode("utf-8"))
            frame = IpcFrame(msg_type=mtype, flags=flags, view_id=vid, serial=ser, payload=payload)
            self._record_event(frame)
            out.append(frame)
        return out

    def _record_event(self, frame: IpcFrame) -> None:
        if frame.msg_type == ECEF_EVT_CONSOLE:
            entry = dict(frame.payload)
            entry["view_id"] = frame.view_id
            self.console_messages.append(entry)
        elif frame.msg_type == ECEF_EVT_TITLE:
            self.titles[frame.view_id] = str(frame.payload.get("title", ""))
        elif frame.msg_type == ECEF_EVT_URL:
            self.urls[frame.view_id] = str(frame.payload.get("url", ""))
        elif frame.msg_type == ECEF_EVT_RENDER_CRASH:
            self.crashes.append({"view_id": frame.view_id, **frame.payload})
        elif frame.msg_type == ECEF_EVT_GPU_FAILED:
            self.gpu_failures.append(dict(frame.payload))

    def poll_frames(self, timeout: float = 0.05) -> list[IpcFrame]:
        if self._sock is None:
            return []
        readable, _, _ = select.select([self._sock], [], [], max(0.0, timeout))
        if readable:
            while True:
                try:
                    chunk = self._sock.recv(65536)
                except BlockingIOError:
                    break
                if not chunk:
                    raise EOFError("ecef-host closed IPC socket")
                self._rx_buf.extend(chunk)
        return self._try_parse_frames()

    def wait_for(self, predicate: Any, timeout: float = 15.0) -> IpcFrame | None:
        for i, f in enumerate(self._pending_frames):
            if predicate(f):
                return self._pending_frames.pop(i)

        deadline = time.monotonic() + timeout
        while True:
            rem = deadline - time.monotonic()
            if rem <= 0:
                return None
            try:
                frames = self.poll_frames(timeout=min(0.1, rem))
            except EOFError:
                return None
            for i, f in enumerate(frames):
                if predicate(f):
                    self._pending_frames.extend(frames[i + 1 :])
                    return f
                self._pending_frames.append(f)

    def pump(self, duration: float) -> None:
        deadline = time.monotonic() + max(0.0, duration)
        while time.monotonic() < deadline:
            rem = deadline - time.monotonic()
            try:
                frames = self.poll_frames(timeout=min(0.05, rem))
                self._pending_frames.extend(frames)
            except EOFError:
                break

    def create_view(
        self,
        url: str,
        *,
        view_id: int = 1,
        width: int = 1280,
        height: int = 800,
        console_log: bool = True,
        playback_requires_gesture: bool | None = None,
    ) -> int:
        payload: dict[str, Any] = {
            "url": url,
            "toplevel": True,
            "visible": True,
            "w": width,
            "h": height,
            "console_log": console_log,
        }
        if playback_requires_gesture is not None:
            payload["playback_requires_gesture"] = playback_requires_gesture
        self.send(ECEF_CMD_CREATE_VIEW, view_id, payload, flags=ECEF_FLAG_ESSENTIAL)
        self.send(ECEF_CMD_RESIZE, view_id, {"x": 0, "y": 0, "w": width, "h": height})
        return view_id

    def load_url(self, view_id: int, url: str) -> None:
        self.send(ECEF_CMD_LOAD_URL, view_id, {"url": url})

    def wait_load(self, view_id: int, timeout: float = 20.0) -> dict[str, Any]:
        frame = self.wait_for(
            lambda f: (
                f.view_id == view_id
                and f.msg_type == ECEF_EVT_LOAD_STATE
                and f.payload.get("state") in ("succeeded", "failed", "stopped")
            ),
            timeout=timeout,
        )
        if frame is None:
            return {"state": "timeout", "error": f"load timeout after {timeout}s"}
        return frame.payload

    def exec_js(self, view_id: int, code: str, *, world: int = 0, timeout: float = 10.0) -> Any:
        ser = self.send(ECEF_CMD_EXEC_JS, view_id, {"code": code, "world": world})
        frame = self.wait_for(
            lambda f: f.msg_type == ECEF_EVT_JS_RESULT and f.serial == ser,
            timeout=timeout,
        )
        if frame is None:
            raise TimeoutError(f"exec_js timed out after {timeout}s")
        if frame.payload.get("error"):
            raise RuntimeError(f"exec_js error: {frame.payload['error']}")
        return frame.payload.get("value")

    def wheel(self, view_id: int, x: float, y: float, dx: float = 0.0, dy: float = -600.0) -> None:
        self.send(ECEF_CMD_WHEEL, view_id, {"x": x, "y": y, "dx": dx, "dy": dy})

    def click(self, view_id: int, x: float, y: float, button: int = 1) -> None:
        self.send(ECEF_CMD_CLICK, view_id, {"x": x, "y": y, "button": button})

    def screenshot(self, view_id: int, out_png: Path | str, timeout: float = 6.0) -> bool:
        out_path = Path(out_png)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        ser = self.send(
            ECEF_CMD_DIAG,
            view_id,
            {"request": True, "screenshot_path": str(out_path)},
        )
        frame = self.wait_for(
            lambda f: f.msg_type == ECEF_EVT_DIAG and f.serial == ser,
            timeout=timeout,
        )
        if frame is None:
            return False
        return bool(frame.payload.get("screenshot_ok")) and out_path.is_file() and out_path.stat().st_size > 0

    def close(self) -> None:
        if self._sock is not None:
            try:
                self.send(ECEF_MSG_SHUTDOWN, 0, None, flags=ECEF_FLAG_ESSENTIAL)
            except Exception:
                pass
        if self._proc is not None:
            try:
                self._proc.wait(timeout=4.0)
            except subprocess.TimeoutExpired:
                try:
                    os.killpg(os.getpgid(self._proc.pid), signal.SIGTERM)
                except OSError:
                    pass
                try:
                    self._proc.wait(timeout=3.0)
                except subprocess.TimeoutExpired:
                    try:
                        os.killpg(os.getpgid(self._proc.pid), signal.SIGKILL)
                    except OSError:
                        pass
                    try:
                        self._proc.wait(timeout=2.0)
                    except subprocess.TimeoutExpired:
                        pass
            self._proc = None
        if self._sock is not None:
            try:
                self._sock.close()
            except OSError:
                pass
            self._sock = None
        if self._log_fh is not None:
            try:
                self._log_fh.close()
            except OSError:
                pass
            self._log_fh = None
        if self._owns_workdir and self.work_dir.exists():
            shutil.rmtree(self.work_dir, ignore_errors=True)
