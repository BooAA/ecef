#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Private GPU X server for ecef tests/benchmarks: headless gnome-shell + rootful Xwayland.

Self-contained Xorg display helper. Every test display offers
DRI3 + Present on a hardware render node; Xvfb does not (it gets llvmpipe).

  tests/gpu_x.py serve :150 [1280x1024]   # foreground; prints READY, stops on SIGTERM/SIGINT
  tests/gpu_x.py check :150               # exit 0 if :150 has DRI3

From Python: `with GpuX(":150"):` or `g = GpuX(":150"); g.start(); ...; g.stop()`.
"""
import fcntl
import itertools
import os
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import threading
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import test_isolation  # noqa: E402

ALLOWED_DISPLAY_MIN = 190
ALLOWED_DISPLAY_MAX = 199
ALLOWED_DISPLAY_RANGES = ((61, 63), (120, 145), (150, 169), (170, 174), (183, 189), (190, 199))


def validate_display(disp: str) -> str:
    """Validate that DISP is in an allowed range and never :0, :20, or $DISPLAY."""
    if not disp.startswith(":"):
        raise ValueError(f"invalid display {disp!r}: expected :N")
    num_str = disp[1:].split(".", 1)[0]
    try:
        num = int(num_str)
    except ValueError as exc:
        raise ValueError(f"invalid display {disp!r}") from exc
    if num in (0, 20) or disp == os.environ.get("DISPLAY"):
        raise ValueError(f"refusing to use protected display {disp!r}")
    if not any(lo <= num <= hi for lo, hi in ALLOWED_DISPLAY_RANGES):
        ranges = ", ".join(f":{lo}-:{hi}" for lo, hi in ALLOWED_DISPLAY_RANGES)
        raise ValueError(f"display {disp!r} outside allowed ranges ({ranges})")
    return f":{num}"


_serial = itertools.count()

def _bare_bus_xml(bus_type: str, listen: str) -> str:
    """Return a minimal isolated D-Bus config with no service files."""
    return f"""<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <type>{bus_type}</type>
  <listen>{listen}</listen>
  <auth>EXTERNAL</auth>
  <policy context="default">
    <allow send_destination="*" eavesdrop="true"/>
    <allow eavesdrop="true"/>
    <allow own="*"/>
  </policy>
</busconfig>
"""


_BARE_BUS = _bare_bus_xml("session", "unix:tmpdir=/tmp")


def _die_with_parent():
    """preexec_fn: lead a new session/process group (killed as a whole)."""
    os.setsid()


def _guarded(cmd):
    """Run CMD under a shell that leads its process group and kills the whole
    group (CMD and anything it spawned, e.g. dbus-daemon) once we exit, even
    if we are SIGKILLed: no headless gnome-shell ever outlives the harness."""
    watch = (
        'p=$1; shift; "$@" & c=$!; '
        'while kill -0 "$p" 2>/dev/null && kill -0 "$c" 2>/dev/null; do sleep 0.5; done; '
        'kill -TERM 0; sleep 2; kill -KILL 0'
    )
    return ["sh", "-c", watch, "sh", str(os.getpid())] + cmd


def _group_alive(pgid: int) -> bool:
    try:
        os.killpg(pgid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def has_dri3(disp: str) -> bool:
    env = test_isolation.build_clean_env(
        overrides={"DISPLAY": disp},
        inherit_private_audio=False,
    )
    try:
        out = subprocess.run(["xdpyinfo"], env=env, capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.TimeoutExpired):
        return False
    return out.returncode == 0 and "DRI3" in out.stdout


# DRM_IOCTL_VERSION = _IOWR('d', 0x00, struct drm_version).
_DRM_VERSION_SIZE = struct.calcsize("@iiinPnPnP")
DRM_IOCTL_VERSION = (3 << 30) | (_DRM_VERSION_SIZE << 16) | (ord("d") << 8)


class GpuAwake:
    """Keep render GPUs out of runtime suspend while a test display runs."""

    def __init__(self, interval: float = 1.0, dri: str = "/dev/dri"):
        self.interval = interval
        self.dri = dri
        self._stop = threading.Event()
        self._thread = None
        self.fds = []

    def start(self) -> "GpuAwake":
        dri = self.dri
        for n in sorted(os.listdir(dri)) if os.path.isdir(dri) else []:
            if n.startswith("renderD"):
                try:
                    self.fds.append(os.open(os.path.join(dri, n), os.O_RDWR | os.O_CLOEXEC))
                except OSError:
                    pass
        if self.fds:
            self._thread = threading.Thread(target=self._run, name="gpu-awake", daemon=True)
            self._thread.start()
        return self

    def _run(self) -> None:
        buf = bytearray(_DRM_VERSION_SIZE)
        while True:
            for fd in self.fds:
                try:
                    fcntl.ioctl(fd, DRM_IOCTL_VERSION, buf)
                except OSError:
                    pass
            if self._stop.wait(self.interval):
                return

    def stop(self) -> None:
        self._stop.set()
        if self._thread:
            self._thread.join(timeout=5)
            self._thread = None
        for fd in self.fds:
            try:
                os.close(fd)
            except OSError:
                pass
        self.fds = []


X_TMP = "/tmp"


def _pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


class GpuX:
    def __init__(self, disp: str, geometry: str = "1280x1024"):
        self.disp = validate_display(disp)
        self.geometry = geometry
        self.gs = None
        self.xw = None
        self.sysbus = None
        self.dir = None
        self.sock = None
        self.awake = None

    def start(self, timeout: float = 60.0) -> "GpuX":
        missing = [
            c for c in ("gnome-shell", "Xwayland", "dbus-run-session", "xdpyinfo")
            if not shutil.which(c)
        ]
        if missing:
            raise RuntimeError(f"cannot start a GPU test display: missing {', '.join(missing)}")
        nodes = os.listdir("/dev/dri") if os.path.isdir("/dev/dri") else []
        if not any(n.startswith("renderD") for n in nodes):
            raise RuntimeError("cannot start a GPU test display: no /dev/dri/renderD* node")
        self.awake = GpuAwake().start()
        num = self.disp.lstrip(":").split(".", 1)[0]
        lock_deadline = time.monotonic() + 5
        while (
            os.path.exists(f"/tmp/.X{num}-lock") or os.path.exists(f"/tmp/.X11-unix/X{num}")
        ) and time.monotonic() < lock_deadline:
            time.sleep(0.05)
        self.dir = tempfile.mkdtemp(prefix=f"ecef-gpux-{num}-")
        for sub in ("home", "config", "data", "cache", "state", "run"):
            os.makedirs(os.path.join(self.dir, sub), exist_ok=True)
        runtime = os.path.join(self.dir, "run")
        os.chmod(runtime, 0o700)
        wl = f"ecef-gpux-{num}-{os.getpid()}-{next(_serial)}"
        sock = self.sock = os.path.join(runtime, wl)
        w, h = (int(v) for v in self.geometry.split("x"))
        monitor = f"{w + w // 2}x{h + h // 2}"
        bus_conf = os.path.join(self.dir, "session.conf")
        with open(bus_conf, "w") as f:
            f.write(_BARE_BUS)
        env = test_isolation.build_clean_env(
            overrides={
                "HOME": os.path.join(self.dir, "home"),
                "NO_AT_BRIDGE": "1",
                "GTK_A11Y": "none",
                "GNOME_ACCESSIBILITY": "0",
                "GSETTINGS_BACKEND": "memory",
                "XDG_SESSION_TYPE": "wayland",
                "XDG_RUNTIME_DIR": runtime,
                "XDG_CONFIG_HOME": os.path.join(self.dir, "config"),
                "XDG_DATA_HOME": os.path.join(self.dir, "data"),
                "XDG_CACHE_HOME": os.path.join(self.dir, "cache"),
                "XDG_STATE_HOME": os.path.join(self.dir, "state"),
            },
            inherit_private_audio=False,
        )
        deadline = time.monotonic() + timeout
        # Empty private system D-Bus avoids 25s+ host system-bus stalls in
        # headless gnome-shell (login1/MctAppFilter/GDM) under batch load.
        if shutil.which("dbus-daemon"):
            sysbus_sock = os.path.join(self.dir, "sysbus")
            sysbus_conf = os.path.join(self.dir, "sysbus.conf")
            with open(sysbus_conf, "w") as f:
                f.write(_bare_bus_xml("system", f"unix:path={sysbus_sock}"))
            with open(os.path.join(self.dir, "sysbus.log"), "wb") as log:
                self.sysbus = subprocess.Popen(
                    _guarded(["dbus-daemon", f"--config-file={sysbus_conf}", "--nofork", "--nopidfile"]),
                    env=env, stdout=log, stderr=subprocess.STDOUT, preexec_fn=_die_with_parent,
                )
            sys_dl = min(deadline, time.monotonic() + 5.0)
            while not os.path.exists(sysbus_sock):
                if self.sysbus.poll() is not None or time.monotonic() > sys_dl:
                    self._fail("private system dbus-daemon did not start", "sysbus.log")
                time.sleep(0.02)
            env["DBUS_SYSTEM_BUS_ADDRESS"] = f"unix:path={sysbus_sock}"
        with open(os.path.join(self.dir, "gs.log"), "wb") as log:
            self.gs = subprocess.Popen(
                _guarded([
                    "dbus-run-session", f"--config-file={bus_conf}", "--", "gnome-shell",
                    "--headless", "--wayland", "--no-x11",
                    "--virtual-monitor", monitor, "--wayland-display", wl,
                ]),
                env=env, stdout=log, stderr=subprocess.STDOUT, preexec_fn=_die_with_parent,
            )
        while not os.path.exists(sock):
            if self.gs.poll() is not None or time.monotonic() > deadline:
                self._fail("headless gnome-shell did not start", "gs.log")
            time.sleep(0.1)
        xenv = test_isolation.build_clean_env(
            overrides={
                "HOME": os.path.join(self.dir, "home"),
                "XDG_RUNTIME_DIR": runtime,
                "WAYLAND_DISPLAY": wl,
            },
            inherit_private_audio=False,
        )
        with open(os.path.join(self.dir, "xw.log"), "wb") as log:
            self.xw = subprocess.Popen(
                _guarded([
                    "Xwayland", self.disp, "-geometry", self.geometry,
                    "-dpi", "100", "-nolisten", "tcp", "-noreset",
                ]),
                env=xenv, stdout=log, stderr=subprocess.STDOUT, preexec_fn=_die_with_parent,
            )
        while not has_dri3(self.disp):
            if self.xw.poll() is not None or time.monotonic() > deadline:
                self._fail(f"Xwayland on {self.disp} has no DRI3", "xw.log")
            time.sleep(0.1)
        return self

    def _fail(self, what: str, log: str) -> None:
        try:
            with open(os.path.join(self.dir, log), errors="replace") as f:
                tail = f.read()[-600:]
        except OSError:
            tail = ""
        self.stop()
        raise RuntimeError(f"{what}; {log}: {tail.strip()}")

    def stop(self) -> None:
        xpid = self.pid if self.xw else 0
        procs = [p for p in (self.xw, self.gs, self.sysbus) if p]
        groups = [p.pid for p in procs]
        for sig, grace in ((signal.SIGTERM, 5.0), (signal.SIGKILL, 2.0)):
            live = []
            for g in groups:
                try:
                    os.killpg(g, sig)
                    live.append(g)
                except ProcessLookupError:
                    pass
            deadline = time.monotonic() + grace
            for p in procs:
                try:
                    p.wait(timeout=max(0.0, deadline - time.monotonic()))
                except subprocess.TimeoutExpired:
                    pass
            while live and time.monotonic() < deadline:
                live = [g for g in live if _group_alive(g)]
                time.sleep(0.05)
            groups = live
            if not groups:
                break
        self.xw = self.gs = self.sysbus = None
        if self.awake:
            self.awake.stop()
            self.awake = None
        for f in (self.sock, self.sock and self.sock + ".lock"):
            if f:
                try:
                    os.unlink(f)
                except OSError:
                    pass
        self.sock = None
        if xpid:
            self._remove_x_lock(xpid)
        if self.dir:
            for _ in range(20):
                shutil.rmtree(self.dir, ignore_errors=True)
                if not os.path.exists(self.dir):
                    break
                time.sleep(0.1)
            self.dir = None

    def _remove_x_lock(self, xpid: int) -> None:
        num = self.disp.lstrip(":").split(".", 1)[0]
        lock = os.path.join(X_TMP, f".X{num}-lock")
        deadline = time.monotonic() + 2.0
        while _pid_alive(xpid) and time.monotonic() < deadline:
            time.sleep(0.05)
        try:
            with open(lock) as f:
                owner = int(f.read().strip() or 0)
        except (OSError, ValueError):
            return
        if owner != xpid or _pid_alive(xpid):
            return
        for f in (lock, os.path.join(X_TMP, ".X11-unix", f"X{num}")):
            try:
                os.unlink(f)
            except OSError:
                pass

    def __enter__(self):
        return self.start()

    def __exit__(self, *exc):
        self.stop()

    @property
    def pid(self) -> int:
        if not self.xw:
            return 0
        try:
            with open(f"/proc/{self.xw.pid}/task/{self.xw.pid}/children") as f:
                kids = f.read().split()
            return int(kids[0]) if kids else self.xw.pid
        except OSError:
            return self.xw.pid

    def poll(self):
        return None if self.xw and self.xw.poll() is None else 0

    def terminate(self) -> None:
        self.stop()

    kill = terminate

    def wait(self, timeout=None) -> int:
        self.stop()
        return 0


def start_x(disp: str, geom: str = "1280x1024") -> GpuX:
    """Start a GPU test X server on DISP; GEOM like "1280x1024" or "1280x1024x24"."""
    return GpuX(disp, "x".join(geom.split("x")[:2])).start()


def main(argv) -> int:
    if len(argv) >= 3 and argv[1] == "check":
        return 0 if has_dri3(argv[2]) else 1
    if len(argv) < 3 or argv[1] != "serve":
        print(__doc__, file=sys.stderr)
        return 2
    g = GpuX(argv[2], argv[3] if len(argv) > 3 else "1280x1024")
    stop = []
    signal.signal(signal.SIGTERM, lambda *_: stop.append(1))
    signal.signal(signal.SIGINT, lambda *_: stop.append(1))
    signal.signal(signal.SIGHUP, lambda *_: stop.append(1))
    try:
        g.start()
        print("READY", flush=True)
        while not stop and g.xw.poll() is None and g.gs.poll() is None:
            time.sleep(0.2)
    except RuntimeError as e:
        print(f"gpu_x: {e}", file=sys.stderr)
        return 1
    finally:
        g.stop()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
