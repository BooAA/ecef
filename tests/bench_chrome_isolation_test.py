#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Hermetic unit tests for reference Chrome env isolation in bench harnesses."""

from __future__ import annotations

import importlib.util
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
REPO = HERE.parent


def _load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, str(path))
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


bench_chrome = _load_module("bench_chrome", REPO / "bench" / "bench-chrome.py")
bench_main = _load_module("bench_main", REPO / "bench" / "bench.py")


POISONED_ENV = {
    "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
    "HOME": "/host/real-home",
    "XDG_CONFIG_HOME": "/host/real-home/.config",
    "XDG_DATA_HOME": "/host/real-home/.local/share",
    "XDG_CACHE_HOME": "/host/real-home/.cache",
    "XDG_STATE_HOME": "/host/real-home/.local/state",
    "GTK_IM_MODULE": "ibus",
    "QT_IM_MODULE": "ibus",
    "XMODIFIERS": "@im=ibus",
    "IBUS_ADDRESS": "unix:path=/tmp/host-ibus-sock",
    "WAYLAND_DISPLAY": "wayland-0",
    "SESSION_MANAGER": "local/host:@/tmp/.ICE-unix/1",
}


class ChromeIsolationTests(unittest.TestCase):
    def _assert_isolated(self, env: dict, run_root: Path, display: str):
        self.assertEqual(env["DISPLAY"], display)
        self.assertEqual(env["GTK_IM_MODULE"], "gtk-im-context-simple")
        for forbidden in (
            "IBUS_ADDRESS",
            "XMODIFIERS",
            "QT_IM_MODULE",
            "WAYLAND_DISPLAY",
            "SESSION_MANAGER",
        ):
            self.assertNotIn(forbidden, env, f"{forbidden} must be stripped")

        seen_dirs = set()
        for var in (
            "HOME",
            "XDG_CONFIG_HOME",
            "XDG_DATA_HOME",
            "XDG_CACHE_HOME",
            "XDG_STATE_HOME",
        ):
            val = Path(env[var]).resolve()
            self.assertNotEqual(str(val), POISONED_ENV[var], f"{var} leaked host path")
            self.assertTrue(val.is_dir(), f"{var}={val} must be created")
            self.assertTrue(
                val.is_relative_to(run_root.resolve()),
                f"{var}={val} must live under {run_root}",
            )
            seen_dirs.add(val)
        self.assertEqual(len(seen_dirs), 5, "HOME and XDG_*_HOME must be distinct dirs")

    def test_bench_chrome_driver_isolates_env_and_cleans_up(self):
        with tempfile.TemporaryDirectory(prefix="ecef-bench-iso-") as td:
            root = Path(td)
            drv = bench_chrome.ChromeDriver("/usr/bin/google-chrome", ":198", str(root), 0)
            env = drv._build_env(POISONED_ENV)
            self._assert_isolated(env, root, ":198")
            self.assertEqual(env["ECEF_BENCH_TAG"], drv.tag)
            env_dir = Path(drv.env_dir)
            self.assertTrue(env_dir.is_dir())
            drv.stop()
            self.assertFalse(env_dir.exists())

    def test_bench_py_chrome_driver_isolates_env_and_cleans_up(self):
        with tempfile.TemporaryDirectory(prefix="ecef-bench-iso-") as td:
            root = Path(td)
            drv = bench_main.ChromeDriver(":198", root, "tag-test", None)
            env = drv._build_env(POISONED_ENV)
            self._assert_isolated(env, root, ":198")
            self.assertEqual(env["ECEF_BENCH_TAG"], "tag-test")
            self.assertTrue(drv.env_dir.is_dir())
            with mock.patch.object(bench_main, "tagged_pids", return_value=[]):
                drv.stop()
            self.assertFalse(drv.env_dir.exists())


if __name__ == "__main__":
    sys.exit(unittest.main())
