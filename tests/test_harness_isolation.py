#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Hermetic + live guard tests for ecef test harness isolation.

Verifies:
  1. Allowlist env builder (`test_isolation.build_clean_env`) scrubs all
     forbidden ambient desktop/session/toolkit/audio variables and never
     leaks host /run/user/<uid> or remote-audio paths.
  2. CLI `clean-exec` and `scrub-shell` scrub poisoned environments.
  3. Static hygiene: no hardcoded /run/user/<uid> audio paths in test scripts.
  4. Live `PrivateAudioRig`: spawns private PipeWire + WirePlumber +
     pipewire-pulse, plays a 440 Hz sine tone into the private null sink,
     verifies audio is captured on its monitor, verifies zero new sink-inputs
     on any ambient desktop audio server, verifies real $HOME hygiene, and
     verifies exact PID + temp-dir teardown.
"""

from __future__ import annotations

import json
import math
import os
import shutil
import struct
import subprocess
import sys
import threading
import time
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import test_isolation  # noqa: E402

POISONED_AMBIENT_ENV = {
    "PATH": os.environ.get("PATH", "/usr/local/bin:/usr/bin:/bin"),
    "USER": "alice",
    "LOGNAME": "alice",
    "LANG": "en_US.UTF-8",
    "LC_ALL": "C.UTF-8",
    "HOME": "/home/alice",
    "ECEF_TEST_FLAG": "keep-me",
    "CEF_ROOT": "/opt/cef",
    "LIBVA_DRIVER_NAME": "radeonsi",
    "ASAN_OPTIONS": "detect_leaks=0",
    # Forbidden desktop/session/toolkit/audio variables (generic synthetic values)
    "GDK_BACKEND": "x11",
    "GDK_SCALE": "2",
    "GDK_DPI_SCALE": "1.5",
    "XDG_SESSION_TYPE": "x11",
    "XDG_CURRENT_DESKTOP": "XFCE",
    "XDG_SESSION_ID": "c99",
    "XDG_SESSION_CLASS": "user",
    "XDG_MENU_PREFIX": "xfce-",
    "XDG_RUNTIME_DIR": "/run/user/99999",
    "XDG_CONFIG_HOME": "/home/alice/.config",
    "XDG_DATA_HOME": "/home/alice/.local/share",
    "XDG_CACHE_HOME": "/home/alice/.cache",
    "XDG_STATE_HOME": "/home/alice/.local/state",
    "SESSION_MANAGER": "local/host:@/tmp/.ICE-unix/9999",
    "DBUS_SESSION_BUS_ADDRESS": "unix:path=/run/user/99999/bus",
    "DBUS_SYSTEM_BUS_ADDRESS": "unix:path=/run/dbus/system_bus_socket",
    "QT_QPA_PLATFORM": "xcb",
    "QT_SCALE_FACTOR": "2",
    "QT_ACCESSIBILITY": "1",
    "QT_IM_MODULE": "ibus",
    "GTK_IM_MODULE": "ibus",
    "GTK_MODULES": "gail:atk-bridge",
    "XMODIFIERS": "@im=ibus",
    "IBUS_ADDRESS": "unix:path=/tmp/host-ibus-sock",
    "PULSE_SERVER": "unix:/run/user/99999/pulse/native",
    "PULSE_RUNTIME_PATH": "/run/user/99999/remote_audio",
    "PULSE_SINK": "remote_desktop_sink",
    "PULSE_SOURCE": "remote_desktop_source",
    "PULSE_COOKIE": "/home/alice/.config/pulse/cookie",
    "PULSE_CLIENTCONFIG": "/home/alice/.config/pulse/client.conf",
    "PIPEWIRE_RUNTIME_DIR": "/run/user/99999",
    "PIPEWIRE_REMOTE": "remote_audio/pipewire",
    "PIPEWIRE_NODE": "42",
    "DISPLAY": ":20.0",
    "WAYLAND_DISPLAY": "wayland-0",
    "XAUTHORITY": "/home/alice/.Xauthority",
    "UNRELATED_RANDOM_VAR": "should-not-pass",
}

HOME_HYGIENE_IGNORE_PREFIXES = (
    ".cache/ecef/release-gate",
    ".config/google-chrome",
    ".cache/google-chrome",
    ".local/share/zoxide",
)


def _snapshot_home(real_home: str) -> dict[str, int]:
    snap: dict[str, int] = {}
    for rel_root in (".config", ".local/share", ".local/state"):
        base = os.path.join(real_home, rel_root)
        if not os.path.isdir(base):
            continue
        try:
            snap[rel_root] = os.lstat(base).st_mtime_ns
            entries = list(os.scandir(base))
        except OSError:
            continue
        for e in entries:
            rel = f"{rel_root}/{e.name}"
            if any(rel.startswith(p) for p in HOME_HYGIENE_IGNORE_PREFIXES):
                continue
            try:
                snap[rel] = e.stat(follow_symlinks=False).st_mtime_ns
            except OSError:
                continue
    return snap


def _ambient_sink_input_ids() -> set[str] | None:
    """Return active sink-input IDs on the ambient audio server, or None if unavailable."""
    if not shutil.which("pactl"):
        return None
    try:
        r = subprocess.run(
            ["pactl", "list", "short", "sink-inputs"],
            env=os.environ.copy(),
            capture_output=True,
            text=True,
            timeout=3,
        )
        if r.returncode != 0:
            return None
        ids = set()
        for line in r.stdout.splitlines():
            parts = line.split()
            if parts:
                ids.add(parts[0])
        return ids
    except (OSError, subprocess.TimeoutExpired):
        return None


def _measure_440_pcm(buf: bytes, rate: int = 16000) -> tuple[float, float]:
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
    return (rms, mag440)


class AllowlistEnvTests(unittest.TestCase):
    def test_build_clean_env_scrubs_all_forbidden_vars(self):
        clean = test_isolation.build_clean_env(
            base_env=POISONED_AMBIENT_ENV,
            inherit_private_audio=False,
        )
        for var in test_isolation.FORBIDDEN_VARS:
            self.assertNotIn(var, clean, f"forbidden var {var} leaked into clean env")
        self.assertNotIn("UNRELATED_RANDOM_VAR", clean)
        self.assertNotIn("HOME", clean)

        # Allowlisted vars survive.
        self.assertEqual(clean["USER"], "alice")
        self.assertEqual(clean["LANG"], "en_US.UTF-8")
        self.assertEqual(clean["LC_ALL"], "C.UTF-8")
        self.assertEqual(clean["ECEF_TEST_FLAG"], "keep-me")
        self.assertEqual(clean["CEF_ROOT"], "/opt/cef")
        self.assertEqual(clean["LIBVA_DRIVER_NAME"], "radeonsi")
        self.assertEqual(clean["ASAN_OPTIONS"], "detect_leaks=0")

        # No host runtime or remote-audio strings anywhere in clean env values.
        for k, v in clean.items():
            self.assertNotIn("/run/user/", v, f"{k}={v} references /run/user/")
            self.assertNotIn("remote_audio", v, f"{k}={v} references remote_audio")
            self.assertNotIn("remote_desktop_sink", v, f"{k}={v} references remote_desktop_sink")

    def test_cli_clean_exec_scrubs_poisoned_env(self):
        r = subprocess.run(
            [
                sys.executable,
                str(HERE / "test_isolation.py"),
                "clean-exec",
                "--no-audio",
                "--set",
                "ECEF_PROBE=ok",
                "--",
                sys.executable,
                "-c",
                "import json, os; print(json.dumps(dict(os.environ)))",
            ],
            env=POISONED_AMBIENT_ENV,
            capture_output=True,
            text=True,
            timeout=10,
            check=True,
        )
        child_env = json.loads(r.stdout)
        for var in test_isolation.FORBIDDEN_VARS:
            self.assertNotIn(var, child_env, f"clean-exec leaked {var}")
        self.assertEqual(child_env.get("ECEF_PROBE"), "ok")
        self.assertEqual(child_env.get("ECEF_TEST_FLAG"), "keep-me")

    def test_extra_allow_and_cli_allow_permit_explicit_forbidden_vars(self):
        clean = test_isolation.build_clean_env(
            base_env=POISONED_AMBIENT_ENV,
            extra_allow=("DBUS_SESSION_BUS_ADDRESS", "XMODIFIERS", "WAYLAND_DISPLAY"),
            inherit_private_audio=False,
        )
        self.assertEqual(clean.get("DBUS_SESSION_BUS_ADDRESS"), POISONED_AMBIENT_ENV["DBUS_SESSION_BUS_ADDRESS"])
        self.assertEqual(clean.get("XMODIFIERS"), POISONED_AMBIENT_ENV["XMODIFIERS"])
        self.assertEqual(clean.get("WAYLAND_DISPLAY"), POISONED_AMBIENT_ENV["WAYLAND_DISPLAY"])
        # Other forbidden vars remain scrubbed.
        self.assertNotIn("GDK_BACKEND", clean)
        self.assertNotIn("PULSE_SINK", clean)

        # CLI clean-exec --allow
        r = subprocess.run(
            [
                sys.executable,
                str(HERE / "test_isolation.py"),
                "clean-exec",
                "--no-audio",
                "--allow", "DBUS_SESSION_BUS_ADDRESS",
                "--allow", "XMODIFIERS",
                "--",
                sys.executable,
                "-c",
                "import json, os; print(json.dumps(dict(os.environ)))",
            ],
            env=POISONED_AMBIENT_ENV,
            capture_output=True,
            text=True,
            timeout=10,
            check=True,
        )
        child_env = json.loads(r.stdout)
        self.assertEqual(child_env.get("DBUS_SESSION_BUS_ADDRESS"), POISONED_AMBIENT_ENV["DBUS_SESSION_BUS_ADDRESS"])
        self.assertEqual(child_env.get("XMODIFIERS"), POISONED_AMBIENT_ENV["XMODIFIERS"])
        self.assertNotIn("GDK_BACKEND", child_env)
        self.assertNotIn("PULSE_SINK", child_env)

    def test_cli_scrub_shell_under_strict_bash_and_allow(self):
        script = (
            "set -euo pipefail\n"
            f'eval "$(python3 {str(HERE / "test_isolation.py")} scrub-shell --no-audio --allow DBUS_SESSION_BUS_ADDRESS)"\n'
            'python3 -c "import json, os; print(json.dumps(dict(os.environ)))"\n'
        )
        r = subprocess.run(
            ["bash", "-c", script],
            env=POISONED_AMBIENT_ENV,
            capture_output=True,
            text=True,
            timeout=10,
            check=True,
        )
        child_env = json.loads(r.stdout)
        self.assertEqual(child_env.get("DBUS_SESSION_BUS_ADDRESS"), POISONED_AMBIENT_ENV["DBUS_SESSION_BUS_ADDRESS"])
        self.assertNotIn("GDK_BACKEND", child_env)
        self.assertNotIn("PULSE_SINK", child_env)
        self.assertNotIn("PIPEWIRE_REMOTE", child_env)
        self.assertEqual(child_env.get("ECEF_TEST_FLAG"), "keep-me")

    def test_no_hardcoded_run_user_audio_in_test_scripts(self):
        for rel in ("tests/ewm-media.sh", "tests/cuj/ewm_cuj.py", "tests/cuj/runner.py", "tests/gpu_x.py"):
            lines = (REPO / rel).read_text(encoding="utf-8").splitlines()
            code_lines = [l for l in lines if not l.lstrip().startswith("#")]
            self.assertNotIn("/run/user/", "\n".join(code_lines), f"{rel} still references /run/user/")


class PrivateAudioRigLiveTests(unittest.TestCase):
    def test_private_audio_rig_playback_isolation_and_hygiene(self):
        missing = [b for b in ("pipewire", "wireplumber", "pipewire-pulse", "dbus-daemon", "pactl", "parec", "ffmpeg")
                   if not shutil.which(b)]
        if missing:
            self.skipTest(f"missing audio binaries: {', '.join(missing)}")

        real_home = os.path.expanduser("~")
        home_before = _snapshot_home(real_home)
        ambient_before = _ambient_sink_input_ids()
        ambient_seen_during: set[str] = set()

        with test_isolation.PrivateAudioRig(reuse_existing=False) as rig:
            ev = rig.env_vars()
            root_str = str(rig.root_dir)
            self.assertTrue(root_str and os.path.isdir(root_str))
            self.assertEqual(ev["PIPEWIRE_REMOTE"], "pipewire-0")
            self.assertEqual(ev["PULSE_SINK"], test_isolation.DEFAULT_NULL_SINK)
            self.assertEqual(ev["PULSE_SOURCE"], test_isolation.DEFAULT_NULL_SOURCE)
            for k in ("ECEF_PRIVATE_AUDIO_DIR", "PIPEWIRE_RUNTIME_DIR", "PULSE_SERVER", "PULSE_RUNTIME_PATH"):
                self.assertIn(root_str, ev[k], f"{k}={ev[k]} must live inside {root_str}")
                self.assertNotIn("/run/user/", ev[k], f"{k}={ev[k]} leaked /run/user/")

            audio_env = test_isolation.build_clean_env(
                base_env=POISONED_AMBIENT_ENV,
                overrides=ev,
                inherit_private_audio=False,
            )

            # Play a 440 Hz sine wave into the private null sink and record from its monitor.
            play = subprocess.Popen(
                [
                    "ffmpeg", "-nostdin", "-loglevel", "error", "-re",
                    "-f", "lavfi", "-i", "sine=f=440:r=48000:d=2.0",
                    "-f", "pulse", test_isolation.DEFAULT_NULL_SINK,
                ],
                env=audio_env,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
            stop_poll = threading.Event()

            def _poll_ambient():
                if ambient_before is None:
                    return
                while not stop_poll.is_set():
                    cur = _ambient_sink_input_ids()
                    if cur is not None:
                        ambient_seen_during.update(cur - ambient_before)
                    time.sleep(0.1)

            poller = threading.Thread(target=_poll_ambient, daemon=True)
            poller.start()
            try:
                time.sleep(0.35)
                rate = 16000
                want_bytes = int(rate * 2 * 0.7)
                rec = subprocess.Popen(
                    [
                        "parec", "-d", f"{test_isolation.DEFAULT_NULL_SINK}.monitor",
                        "--format=s16le", f"--rate={rate}", "--channels=1",
                    ],
                    env=audio_env,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.DEVNULL,
                )
                buf = bytearray()
                deadline = time.monotonic() + 2.5
                try:
                    assert rec.stdout is not None
                    while len(buf) < want_bytes and time.monotonic() < deadline:
                        chunk = rec.stdout.read(min(4096, want_bytes - len(buf)))
                        if not chunk:
                            break
                        buf.extend(chunk)
                finally:
                    rec.terminate()
                    try:
                        rec.wait(timeout=2)
                    except Exception:
                        rec.kill()
                    if rec.stdout is not None:
                        rec.stdout.close()
            finally:
                stop_poll.set()
                poller.join(timeout=2)
                play.terminate()
                try:
                    play.wait(timeout=2)
                except Exception:
                    play.kill()

            rms, mag440 = _measure_440_pcm(bytes(buf), rate=16000)
            self.assertGreater(rms, 0.02, f"private sink monitor did not capture audio (rms={rms:.4f})")
            self.assertGreater(mag440, 0.02, f"private sink monitor missing 440Hz tone (mag440={mag440:.4f})")
            self.assertEqual(
                ambient_seen_during,
                set(),
                f"ambient audio server received leaked sink-inputs: {ambient_seen_during}",
            )

        # Temp dir must be cleaned up after exit.
        self.assertFalse(os.path.exists(root_str), f"temp dir {root_str} left behind")

        home_after = _snapshot_home(real_home)
        diffs = [k for k in set(home_before) | set(home_after) if home_before.get(k) != home_after.get(k)]
        self.assertEqual(diffs, [], f"PrivateAudioRig modified real $HOME entries: {diffs}")

    def test_cli_audio_start_and_stop_lifecycle(self):
        missing = [b for b in ("pipewire", "wireplumber", "pipewire-pulse", "dbus-daemon", "pactl")
                   if not shutil.which(b)]
        if missing:
            self.skipTest(f"missing audio binaries: {', '.join(missing)}")

        r = subprocess.run(
            [sys.executable, str(HERE / "test_isolation.py"), "audio-start"],
            env=POISONED_AMBIENT_ENV,
            capture_output=True,
            text=True,
            timeout=15,
            check=True,
        )
        exports: dict[str, str] = {}
        for line in r.stdout.splitlines():
            if line.startswith("export ") and "=" in line:
                k, v = line[len("export "):].split("=", 1)
                exports[k] = v.strip("'")
        root = exports.get("ECEF_PRIVATE_AUDIO_ROOT", "")
        self.assertTrue(root and os.path.isdir(root), f"missing audio root in {exports}")
        self.assertEqual(exports.get("ECEF_PRIVATE_AUDIO_OWNED"), "1")
        pids_data = json.loads((Path(root) / "pids.json").read_text(encoding="utf-8"))
        pgids = [int(p) for p in pids_data["pgids"]]
        self.assertGreaterEqual(len(pgids), 4)

        try:
            subprocess.run(
                [sys.executable, str(HERE / "test_isolation.py"), "audio-stop", root],
                capture_output=True,
                text=True,
                timeout=10,
                check=True,
            )
        finally:
            if os.path.exists(root):
                test_isolation.stop_audio_root(root)

        self.assertFalse(os.path.exists(root), "audio-stop left root dir behind")
        for pgid in pgids:
            with self.assertRaises(ProcessLookupError):
                os.killpg(pgid, 0)


if __name__ == "__main__":
    sys.exit(unittest.main())
