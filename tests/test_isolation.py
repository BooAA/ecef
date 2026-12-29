#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Hermetic environment and private PipeWire/PulseAudio isolation for ecef tests.

Provides:
  1. Allowlist-based environment construction (`build_clean_env`) so ambient
     desktop, display, toolkit, input-method, D-Bus, and audio variables
     (GDK_BACKEND, XDG_SESSION_TYPE, PULSE_SINK, PIPEWIRE_REMOTE, etc.) are
     never inherited by test processes.
  2. Per-run private PipeWire + WirePlumber + pipewire-pulse rig
     (`PrivateAudioRig`, `private_audio_context`) with isolated HOME/XDG dirs
     and private D-Bus daemons, plus default null sink/source so playback and
     capture work silently without touching the user's real audio stack.
  3. CLI subcommands for Bash test harnesses:
       test_isolation.py clean-exec [--keep-home] [--preserve-xauth] [--set K=V]... -- CMD...
       test_isolation.py scrub-shell [--keep-home] [--preserve-xauth] [--allow K]...
       test_isolation.py audio-start [--dir DIR] [--reuse]
       test_isolation.py audio-stop <root_dir>
"""

from __future__ import annotations

import argparse
import json
import os
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from contextlib import contextmanager
from pathlib import Path
from typing import Iterable, Mapping

# Explicit allowlist of safe baseline environment variables.
ALLOWED_EXACT_VARS: frozenset[str] = frozenset({
    "PATH",
    "USER",
    "LOGNAME",
    "LANG",
    "TZ",
    "TERM",
    "SHELL",
    "TMPDIR",
    "EMACS",
    "BUILD_DIR",
    "DRI_PRIME",
    "NO_AT_BRIDGE",
    "GTK_A11Y",
    "GNOME_ACCESSIBILITY",
    "GSETTINGS_BACKEND",
    "LD_LIBRARY_PATH",
    "LD_PRELOAD",
    "QSG_RENDER_LOOP",
    "RUST_LOG",
    "JOBS",
    "TEST_EMACS_FORCE",
    "QA_RESULTS",
    "WIDEVINE",
    "WIDEVINE_ARGS",
    "MESA_SHADER_CACHE_DIR",
    "LIBGL_ALWAYS_SOFTWARE",
    "GALLIUM_DRIVER",
    "GBM_BACKEND",
    "MESA_LOADER_DRIVER_OVERRIDE",
    "VAAPI_DRIVER",
    "EGL_PLATFORM",
    "PYTHONPATH",
    "PYTHONUNBUFFERED",
})

ALLOWED_PREFIXES: tuple[str, ...] = (
    "LC_",
    "ECEF_",
    "CEF_",
    "LIBVA_",
    "VK_",
    "VDPAU_",
    "ASAN_",
    "UBSAN_",
    "TSAN_",
    "LSAN_",
    "MSAN_",
    "EWM_",
    "CUJ_",
)

# Ambient desktop/session/toolkit/audio variables that MUST NEVER be inherited
# from the host session (also verified by tests/test_harness_isolation.py).
FORBIDDEN_VARS: frozenset[str] = frozenset({
    "GDK_BACKEND",
    "GDK_SCALE",
    "GDK_DPI_SCALE",
    "XDG_SESSION_TYPE",
    "XDG_CURRENT_DESKTOP",
    "XDG_SESSION_ID",
    "XDG_SESSION_CLASS",
    "XDG_MENU_PREFIX",
    "XDG_RUNTIME_DIR",
    "XDG_CONFIG_HOME",
    "XDG_DATA_HOME",
    "XDG_CACHE_HOME",
    "XDG_STATE_HOME",
    "XDG_CONFIG_DIRS",
    "XDG_DATA_DIRS",
    "XDG_SEAT",
    "XDG_VTNR",
    "SESSION_MANAGER",
    "DBUS_SESSION_BUS_ADDRESS",
    "DBUS_SYSTEM_BUS_ADDRESS",
    "QT_QPA_PLATFORM",
    "QT_SCALE_FACTOR",
    "QT_ACCESSIBILITY",
    "QT_IM_MODULE",
    "GTK_IM_MODULE",
    "GTK_MODULES",
    "XMODIFIERS",
    "IBUS_ADDRESS",
    "IM_CONFIG_PHASE",
    "PULSE_SERVER",
    "PULSE_RUNTIME_PATH",
    "PULSE_SINK",
    "PULSE_SOURCE",
    "PULSE_COOKIE",
    "PULSE_CLIENTCONFIG",
    "PULSE_PROP",
    "PIPEWIRE_RUNTIME_DIR",
    "PIPEWIRE_REMOTE",
    "PIPEWIRE_NODE",
    "DISPLAY",
    "WAYLAND_DISPLAY",
    "XAUTHORITY",
})

DEFAULT_NULL_SINK = "ecef_null_sink"
DEFAULT_MIC_SINK = "ecef_null_mic_sink"
DEFAULT_NULL_SOURCE = "ecef_null_source"


def _is_allowed_key(key: str, extra_allow: Iterable[str] = ()) -> bool:
    if key in extra_allow:
        return True
    if key in FORBIDDEN_VARS:
        return False
    if key in ALLOWED_EXACT_VARS:
        return True
    return any(key.startswith(pref) for pref in ALLOWED_PREFIXES)


def _private_audio_env_from_dir(audio_dir: str, base_env: Mapping[str, str]) -> dict[str, str]:
    """Return private audio env vars if AUDIO_DIR points to a live private rig."""
    if not audio_dir:
        return {}
    rt = Path(audio_dir)
    pulse_sock = rt / "pulse" / "native"
    if not pulse_sock.exists():
        return {}
    expected_server = f"unix:{pulse_sock}"
    expected_pulse_rt = str(rt / "pulse")
    out = {
        "ECEF_PRIVATE_AUDIO_DIR": str(rt),
        "PIPEWIRE_RUNTIME_DIR": str(rt),
        "PIPEWIRE_REMOTE": "pipewire-0",
        "PULSE_SERVER": expected_server,
        "PULSE_RUNTIME_PATH": expected_pulse_rt,
    }
    # Only propagate PULSE_SINK / PULSE_SOURCE when the base env is already
    # bound to this exact private rig (prevents ambient desktop sink leakage).
    if base_env.get("PULSE_SERVER") == expected_server:
        if base_env.get("PULSE_SINK"):
            out["PULSE_SINK"] = base_env["PULSE_SINK"]
        if base_env.get("PULSE_SOURCE"):
            out["PULSE_SOURCE"] = base_env["PULSE_SOURCE"]
    else:
        out["PULSE_SINK"] = DEFAULT_NULL_SINK
        out["PULSE_SOURCE"] = DEFAULT_NULL_SOURCE
    return out


def build_clean_env(
    base_env: Mapping[str, str] | None = None,
    overrides: Mapping[str, str | None] | None = None,
    extra_allow: Iterable[str] = (),
    keep_home: bool = False,
    preserve_xauth: bool = False,
    inherit_private_audio: bool = True,
) -> dict[str, str]:
    """Build a clean environment from an explicit allowlist.

    Ambient desktop/session/audio/toolkit variables in FORBIDDEN_VARS (or not
    in ALLOWED_EXACT_VARS / ALLOWED_PREFIXES) are never inherited.
    """
    src = os.environ if base_env is None else base_env
    extra_set = frozenset(extra_allow)
    env: dict[str, str] = {}
    for k, v in src.items():
        if _is_allowed_key(k, extra_set):
            env[k] = v

    if "PATH" not in env or not env["PATH"]:
        env["PATH"] = "/usr/local/bin:/usr/bin:/bin"

    if keep_home and "HOME" in src:
        env["HOME"] = src["HOME"]

    if preserve_xauth:
        xauth = src.get("XAUTHORITY", "")
        if not xauth and src.get("HOME"):
            cand = os.path.join(src["HOME"], ".Xauthority")
            if os.path.isfile(cand):
                xauth = cand
        if xauth:
            env["XAUTHORITY"] = xauth

    if inherit_private_audio:
        audio_dir = src.get("ECEF_PRIVATE_AUDIO_DIR", "")
        if audio_dir:
            env.update(_private_audio_env_from_dir(audio_dir, src))

    if overrides:
        for k, v in overrides.items():
            if v is None:
                env.pop(k, None)
            else:
                env[k] = v

    return env


def _bare_bus_xml(bus_type: str, listen: str) -> str:
    return (
        '<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"\n'
        ' "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">\n'
        "<busconfig>\n"
        f"  <type>{bus_type}</type>\n"
        f"  <listen>{listen}</listen>\n"
        "  <auth>EXTERNAL</auth>\n"
        '  <policy context="default">\n'
        '    <allow send_destination="*" eavesdrop="true"/>\n'
        '    <allow eavesdrop="true"/>\n'
        '    <allow own="*"/>\n'
        "  </policy>\n"
        "</busconfig>\n"
    )


def _kill_pgids(pgids: list[int]) -> None:
    """Terminate exact spawned process groups cleanly (never pkill/killall)."""
    live: list[int] = []
    for pgid in reversed(pgids):
        if pgid <= 0:
            continue
        try:
            os.killpg(pgid, signal.SIGTERM)
            live.append(pgid)
        except ProcessLookupError:
            pass
        except OSError:
            pass
    deadline = time.monotonic() + 2.0
    while live and time.monotonic() < deadline:
        still = []
        for pgid in live:
            try:
                os.killpg(pgid, 0)
                still.append(pgid)
            except ProcessLookupError:
                pass
            except OSError:
                pass
        live = still
        if live:
            time.sleep(0.05)
    for pgid in live:
        try:
            os.killpg(pgid, signal.SIGKILL)
        except OSError:
            pass


def _probe_pulse_ready(pulse_env: Mapping[str, str]) -> bool:
    if not shutil.which("pactl"):
        return False
    try:
        r = subprocess.run(
            ["pactl", "info"],
            env=dict(pulse_env),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=3,
        )
        return r.returncode == 0
    except (OSError, subprocess.TimeoutExpired):
        return False


class PrivateAudioRig:
    """Self-contained private PipeWire + WirePlumber + pipewire-pulse rig.

    Runs inside a private temp dir with isolated HOME/XDG dirs and private
    D-Bus daemons so it never touches the user's real audio stack or $HOME.
    """

    def __init__(
        self,
        root_dir: str | Path | None = None,
        null_sink: str = DEFAULT_NULL_SINK,
        mic_sink: str = DEFAULT_MIC_SINK,
        null_source: str = DEFAULT_NULL_SOURCE,
        reuse_existing: bool = True,
    ):
        self._explicit_root = Path(root_dir) if root_dir is not None else None
        self._default_reuse_existing = reuse_existing
        self.root_dir: Path | None = None
        self.run_dir: Path | None = None
        self.null_sink = null_sink
        self.mic_sink = mic_sink
        self.null_source = null_source
        self._procs: list[tuple[str, subprocess.Popen]] = []
        self._fhs: list = []
        self._reused = False
        self._started = False
        self._env_vars: dict[str, str] = {}

    @property
    def is_reused(self) -> bool:
        return self._reused

    @property
    def is_available(self) -> bool:
        return bool(self._env_vars)

    def env_vars(self) -> dict[str, str]:
        return dict(self._env_vars)

    def start(self, reuse_existing: bool = True, timeout: float = 12.0) -> dict[str, str]:
        if self._started:
            return self.env_vars()

        if reuse_existing and self._explicit_root is None:
            existing_dir = os.environ.get("ECEF_PRIVATE_AUDIO_DIR", "")
            if existing_dir:
                cand = _private_audio_env_from_dir(existing_dir, os.environ)
                if cand and _probe_pulse_ready(build_clean_env(overrides=cand, inherit_private_audio=False)):
                    self._reused = True
                    self._started = True
                    self.run_dir = Path(existing_dir)
                    self._env_vars = cand
                    return self.env_vars()

        required = ("pipewire", "wireplumber", "pipewire-pulse", "dbus-daemon")
        missing = [b for b in required if not shutil.which(b)]
        if missing:
            raise RuntimeError(f"private audio rig missing binaries: {', '.join(missing)}")

        if self._explicit_root is not None:
            self.root_dir = self._explicit_root
            self.root_dir.mkdir(parents=True, exist_ok=True)
        else:
            self.root_dir = Path(tempfile.mkdtemp(prefix="ecef-audio-"))

        self.run_dir = self.root_dir / "run"
        self.run_dir.mkdir(mode=0o700, exist_ok=True)
        os.chmod(self.run_dir, 0o700)
        for sub in ("home", "config", "data", "cache", "state", "logs"):
            (self.root_dir / sub).mkdir(parents=True, exist_ok=True)

        sysbus_sock = self.run_dir / "sysbus"
        bus_sock = self.run_dir / "bus"
        sysbus_conf = self.root_dir / "sysbus.conf"
        bus_conf = self.root_dir / "bus.conf"
        sysbus_conf.write_text(_bare_bus_xml("system", f"unix:path={sysbus_sock}"), encoding="utf-8")
        bus_conf.write_text(_bare_bus_xml("session", f"unix:path={bus_sock}"), encoding="utf-8")

        # WHY: Isolate daemon HOME/XDG/D-Bus completely so WirePlumber never
        # reads/writes real ~/.local/state or connects to the user's real bus.
        # Also strip LD_PRELOAD and sanitizer runtime vars so system audio
        # daemons (dbus-daemon, pipewire, wireplumber, pipewire-pulse) are never
        # injected with libtsan/libasan during sanitizer runs.
        daemon_env = build_clean_env(
            overrides={
                "HOME": str(self.root_dir / "home"),
                "XDG_RUNTIME_DIR": str(self.run_dir),
                "XDG_CONFIG_HOME": str(self.root_dir / "config"),
                "XDG_DATA_HOME": str(self.root_dir / "data"),
                "XDG_CACHE_HOME": str(self.root_dir / "cache"),
                "XDG_STATE_HOME": str(self.root_dir / "state"),
                "GSETTINGS_BACKEND": "memory",
                "DBUS_SYSTEM_BUS_ADDRESS": f"unix:path={sysbus_sock}",
                "DBUS_SESSION_BUS_ADDRESS": f"unix:path={bus_sock}",
                "NO_AT_BRIDGE": "1",
                "GTK_A11Y": "none",
                "GNOME_ACCESSIBILITY": "0",
                "PIPEWIRE_RUNTIME_DIR": str(self.run_dir),
                "PIPEWIRE_REMOTE": "pipewire-0",
                "LD_PRELOAD": None,
                "ASAN_OPTIONS": None,
                "UBSAN_OPTIONS": None,
                "TSAN_OPTIONS": None,
                "LSAN_OPTIONS": None,
                "MSAN_OPTIONS": None,
            },
            inherit_private_audio=False,
        )

        deadline = time.monotonic() + timeout
        try:
            self._spawn("sysbus", ["dbus-daemon", f"--config-file={sysbus_conf}", "--nofork", "--nopidfile"], daemon_env)
            self._wait_path(sysbus_sock, deadline, "private system dbus-daemon")

            self._spawn("bus", ["dbus-daemon", f"--config-file={bus_conf}", "--nofork", "--nopidfile"], daemon_env)
            self._wait_path(bus_sock, deadline, "private session dbus-daemon")

            self._spawn("pipewire", ["pipewire"], daemon_env)
            self._wait_path(self.run_dir / "pipewire-0", deadline, "pipewire-0 socket")

            self._spawn("wireplumber", ["wireplumber"], daemon_env)
            self._spawn("pipewire-pulse", ["pipewire-pulse"], daemon_env)
            pulse_sock = self.run_dir / "pulse" / "native"
            self._wait_path(pulse_sock, deadline, "pipewire-pulse socket")

            client_env = build_clean_env(
                overrides={
                    "HOME": str(self.root_dir / "home"),
                    "XDG_RUNTIME_DIR": str(self.run_dir),
                    "ECEF_PRIVATE_AUDIO_DIR": str(self.run_dir),
                    "PIPEWIRE_RUNTIME_DIR": str(self.run_dir),
                    "PIPEWIRE_REMOTE": "pipewire-0",
                    "PULSE_SERVER": f"unix:{pulse_sock}",
                    "PULSE_RUNTIME_PATH": str(self.run_dir / "pulse"),
                    "LD_PRELOAD": None,
                    "ASAN_OPTIONS": None,
                    "UBSAN_OPTIONS": None,
                    "TSAN_OPTIONS": None,
                    "LSAN_OPTIONS": None,
                    "MSAN_OPTIONS": None,
                },
                inherit_private_audio=False,
            )

            while time.monotonic() < deadline:
                if _probe_pulse_ready(client_env):
                    break
                time.sleep(0.05)
            else:
                raise RuntimeError("private pipewire-pulse did not answer pactl info")

            if shutil.which("pactl"):
                # WHY: pipewire-pulse can answer `pactl info` before wireplumber
                # finishes publishing PipeWire's `default` metadata object; until
                # that metadata exists, `pactl set-default-sink` fails with
                # `Failure: Not supported`. Wait explicitly for `default` metadata
                # readiness instead of racing wireplumber startup.
                if shutil.which("pw-metadata"):
                    while time.monotonic() < deadline:
                        r = subprocess.run(
                            ["pw-metadata", "-n", "default"],
                            env=client_env,
                            stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE,
                            text=True,
                            timeout=5,
                            check=False,
                        )
                        if r.returncode == 0 and 'Found "default" metadata' in r.stdout:
                            break
                        time.sleep(0.05)
                    else:
                        raise RuntimeError(
                            "private wireplumber did not publish PipeWire 'default' metadata within timeout"
                        )
                self._pactl(
                    client_env,
                    ["load-module", "module-null-sink", f"sink_name={self.null_sink}",
                     f"sink_properties=device.description={self.null_sink}"],
                )
                self._pactl(
                    client_env,
                    ["load-module", "module-null-sink", f"sink_name={self.mic_sink}",
                     f"sink_properties=device.description={self.mic_sink}"],
                )
                self._pactl(
                    client_env,
                    ["load-module", "module-remap-source",
                     f"master={self.mic_sink}.monitor", f"source_name={self.null_source}",
                     f"source_properties=device.description={self.null_source}"],
                )
                self._pactl(client_env, ["set-default-sink", self.null_sink])
                self._pactl(client_env, ["set-default-source", self.null_source])

            self._env_vars = {
                "ECEF_PRIVATE_AUDIO_DIR": str(self.run_dir),
                "PIPEWIRE_RUNTIME_DIR": str(self.run_dir),
                "PIPEWIRE_REMOTE": "pipewire-0",
                "PULSE_SERVER": f"unix:{pulse_sock}",
                "PULSE_RUNTIME_PATH": str(self.run_dir / "pulse"),
                "PULSE_SINK": self.null_sink,
                "PULSE_SOURCE": self.null_source,
            }
            self._write_pids()
            self._started = True
            return self.env_vars()
        except BaseException:
            self.stop()
            raise

    def _spawn(self, name: str, cmd: list[str], env: Mapping[str, str]) -> subprocess.Popen:
        assert self.root_dir is not None
        fh = open(self.root_dir / "logs" / f"{name}.log", "wb")
        self._fhs.append(fh)
        proc = subprocess.Popen(
            cmd,
            env=dict(env),
            stdin=subprocess.DEVNULL,
            stdout=fh,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )
        self._procs.append((name, proc))
        return proc

    def _wait_path(self, path: Path, deadline: float, label: str) -> None:
        while not path.exists():
            if time.monotonic() > deadline:
                raise RuntimeError(f"timed out waiting for {label} ({path})")
            time.sleep(0.03)

    def _pactl(self, env: Mapping[str, str], args: list[str]) -> str:
        r = subprocess.run(
            ["pactl", *args],
            env=dict(env),
            capture_output=True,
            text=True,
            timeout=5,
        )
        if r.returncode != 0:
            raise RuntimeError(f"pactl {' '.join(args)} failed: {r.stderr.strip()}")
        return r.stdout.strip()

    def _write_pids(self) -> None:
        assert self.root_dir is not None
        data = {
            "root": str(self.root_dir),
            "run_dir": str(self.run_dir),
            "pgids": [p.pid for _, p in self._procs],
            "names": {name: p.pid for name, p in self._procs},
        }
        (self.root_dir / "pids.json").write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")

    def detach(self) -> None:
        """Close log file handles without stopping daemons (for CLI audio-start)."""
        for fh in self._fhs:
            try:
                fh.close()
            except OSError:
                pass
        self._fhs.clear()

    def stop(self) -> None:
        if self._reused:
            self._started = False
            self._env_vars = {}
            return
        pgids = [p.pid for _, p in self._procs]
        _kill_pgids(pgids)
        for _, p in self._procs:
            try:
                p.wait(timeout=1.0)
            except Exception:
                pass
        self._procs.clear()
        for fh in self._fhs:
            try:
                fh.close()
            except OSError:
                pass
        self._fhs.clear()
        if self.root_dir is not None and self._explicit_root is None:
            shutil.rmtree(self.root_dir, ignore_errors=True)
        self.root_dir = None
        self.run_dir = None
        self._started = False
        self._env_vars = {}

    def __enter__(self) -> "PrivateAudioRig":
        self.start(reuse_existing=self._default_reuse_existing)
        return self

    def __exit__(self, *_args) -> bool:
        self.stop()
        return False


def stop_audio_root(root_dir: str | Path) -> None:
    """Stop a CLI-started PrivateAudioRig from its pids.json and remove root_dir."""
    root = Path(root_dir)
    pids_file = root / "pids.json"
    if pids_file.is_file():
        try:
            data = json.loads(pids_file.read_text(encoding="utf-8"))
            pgids = [int(x) for x in data.get("pgids", [])]
            _kill_pgids(pgids)
        except Exception:
            pass
    shutil.rmtree(root, ignore_errors=True)


@contextmanager
def private_audio_context(reuse_existing: bool = True):
    """Context manager yielding private audio env vars (reusing active rig if any)."""
    rig = PrivateAudioRig()
    rig.start(reuse_existing=reuse_existing)
    try:
        yield rig
    finally:
        rig.stop()


def _parse_set_pairs(pairs: list[str]) -> dict[str, str | None]:
    out: dict[str, str | None] = {}
    for item in pairs:
        if "=" in item:
            k, v = item.split("=", 1)
            out[k] = v
        else:
            out[item] = None
    return out


def _cmd_clean_exec(args: argparse.Namespace) -> int:
    cmd = list(args.cmd)
    if cmd and cmd[0] == "--":
        cmd = cmd[1:]
    if not cmd:
        sys.stderr.write("clean-exec: missing command\n")
        return 2
    overrides = _parse_set_pairs(args.set)
    env = build_clean_env(
        overrides=overrides,
        extra_allow=args.allow,
        keep_home=args.keep_home,
        preserve_xauth=args.preserve_xauth,
        inherit_private_audio=not args.no_audio,
    )
    os.execvpe(cmd[0], cmd, env)
    return 127


_BASH_KEEP_VARS: frozenset[str] = frozenset({
    "BASHOPTS",
    "BASHPID",
    "EUID",
    "OLDPWD",
    "PPID",
    "PWD",
    "SHELLOPTS",
    "SHLVL",
    "UID",
})


def _cmd_scrub_shell(args: argparse.Namespace) -> int:
    clean = build_clean_env(
        extra_allow=args.allow,
        keep_home=args.keep_home,
        preserve_xauth=args.preserve_xauth,
        inherit_private_audio=not args.no_audio,
    )
    for k in sorted(os.environ):
        if k not in clean and k.isidentifier() and k not in _BASH_KEEP_VARS:
            print(f"unset {k} 2>/dev/null || true")
    for k in sorted(clean):
        if os.environ.get(k) != clean[k] and k.isidentifier():
            print(f"export {k}={shlex.quote(clean[k])}")
    return 0


def _cmd_audio_start(args: argparse.Namespace) -> int:
    rig = PrivateAudioRig(root_dir=args.dir or None)
    env_vars = rig.start(reuse_existing=args.reuse)
    root_str = str(rig.root_dir) if rig.root_dir else ""
    rig.detach()
    for k, v in sorted(env_vars.items()):
        print(f"export {k}={shlex.quote(v)}")
    print(f"export ECEF_PRIVATE_AUDIO_ROOT={shlex.quote(root_str)}")
    print(f"export ECEF_PRIVATE_AUDIO_OWNED={'0' if rig.is_reused else '1'}")
    return 0


def _cmd_audio_stop(args: argparse.Namespace) -> int:
    if args.root:
        stop_audio_root(args.root)
    return 0


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="ecef test environment and audio isolation helper")
    sub = ap.add_subparsers(dest="subcmd", required=True)

    p_exec = sub.add_parser("clean-exec", help="Exec a command under an allowlisted clean env")
    p_exec.add_argument("--keep-home", action="store_true")
    p_exec.add_argument("--preserve-xauth", action="store_true")
    p_exec.add_argument("--no-audio", action="store_true")
    p_exec.add_argument("--allow", action="append", default=[])
    p_exec.add_argument("--set", action="append", default=[], help="KEY=VALUE override (or KEY to unset)")
    p_exec.add_argument("cmd", nargs=argparse.REMAINDER)

    p_scrub = sub.add_parser("scrub-shell", help="Print shell unset/export lines to scrub current shell")
    p_scrub.add_argument("--keep-home", action="store_true")
    p_scrub.add_argument("--preserve-xauth", action="store_true")
    p_scrub.add_argument("--no-audio", action="store_true")
    p_scrub.add_argument("--allow", action="append", default=[])

    p_astart = sub.add_parser("audio-start", help="Start (or reuse) a private PipeWire+Pulse rig")
    p_astart.add_argument("--dir", default="", help="Optional root directory for audio rig")
    p_astart.add_argument("--reuse", action="store_true", help="Reuse active ECEF_PRIVATE_AUDIO_DIR if live")

    p_astop = sub.add_parser("audio-stop", help="Stop a private PipeWire+Pulse rig started by audio-start")
    p_astop.add_argument("root", help="ECEF_PRIVATE_AUDIO_ROOT directory")

    args = ap.parse_args(argv)
    if args.subcmd == "clean-exec":
        return _cmd_clean_exec(args)
    if args.subcmd == "scrub-shell":
        return _cmd_scrub_shell(args)
    if args.subcmd == "audio-start":
        return _cmd_audio_start(args)
    if args.subcmd == "audio-stop":
        return _cmd_audio_stop(args)
    return 2


if __name__ == "__main__":
    sys.exit(main())
