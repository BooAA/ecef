#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Hermetic self-test for scripts/run-ceftests.sh (no GPU, no X, no build).

  python3 tests/ceftests-test.py
"""
import os
import subprocess
import tempfile
import unittest

TESTS_DIR = os.path.dirname(os.path.abspath(__file__))
PROJ_DIR = os.path.dirname(TESTS_DIR)
SCRIPT = os.path.join(PROJ_DIR, "scripts", "run-ceftests.sh")


def _make_fake_cef_root(base_dir: str) -> str:
    cef_root = os.path.join(base_dir, "cef_binary_fake_linux64")
    os.makedirs(os.path.join(cef_root, "tests", "ceftests"), exist_ok=True)
    with open(os.path.join(cef_root, "tests", "ceftests", "CMakeLists.txt"), "w") as f:
        f.write("# fake ceftests CMakeLists\n")
    return cef_root


def _parse_kv(output: str) -> dict:
    kv = {}
    for line in output.splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            kv[k.strip()] = v.strip()
    return kv


class RunCeftestsSelfTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.fake_cef = _make_fake_cef_root(self._tmp.name)

    def tearDown(self):
        self._tmp.cleanup()

    def _run(self, *args, env_overrides=None):
        env = os.environ.copy()
        # WHY: Under `LD_PRELOAD=libtsan.so ctest`, Debian's /bin/bash & /bin/dash
        # crash on startup; this self-test exercises only the shell wrapper (--dry-run).
        if any(s in env.get("LD_PRELOAD", "") for s in ("libtsan", "libasan")):
            env.pop("LD_PRELOAD", None)
        env["CEF_ROOT"] = self.fake_cef
        env.pop("ECEF_TEST_DISPLAY", None)
        # Ensure ambient DISPLAY does not collide with :196-:199 in default tests.
        env["DISPLAY"] = ":20"
        if env_overrides:
            for k, v in env_overrides.items():
                if v is None:
                    env.pop(k, None)
                else:
                    env[k] = v
        return subprocess.run(
            [SCRIPT, *args],
            env=env,
            capture_output=True,
            text=True,
            timeout=15,
        )

    def test_script_is_executable(self):
        self.assertTrue(os.path.isfile(SCRIPT), f"missing {SCRIPT}")
        self.assertTrue(os.access(SCRIPT, os.X_OK), f"{SCRIPT} must be executable")

    def test_dry_run_basic(self):
        res = self._run("--dry-run", "--display", ":197")
        self.assertEqual(res.returncode, 0, res.stderr)
        kv = _parse_kv(res.stdout)
        self.assertEqual(kv.get("CEF_ROOT"), os.path.realpath(self.fake_cef))
        self.assertEqual(kv.get("DISPLAY"), ":197")
        self.assertIn("--use-alloy-style", kv.get("CMD", ""))
        self.assertIn("--password-store=basic", kv.get("CMD", ""))
        self.assertIn("--gtest_filter=", kv.get("CMD", ""))
        self.assertIn("--gtest_output=", kv.get("CMD", ""))

    def test_filter_sanity_and_patch_coverage(self):
        res = self._run("--dry-run", "--display", ":197")
        self.assertEqual(res.returncode, 0, res.stderr)
        kv = _parse_kv(res.stdout)
        flt = kv.get("FILTER", "")
        self.assertTrue(flt, "FILTER must be non-empty")
        self.assertIn("-", flt, "FILTER must contain an exclusion section after '-'")
        inc_str, exc_str = flt.split("-", 1)
        includes = set(inc_str.split(":"))
        excludes = set(exc_str.split(":"))

        # Must exclude OSR, ChromeRuntime, and PrintPreview.
        for required_exc in ("*OSR*", "*Osr*", "*ChromeRuntime*", "*PrintPreview*"):
            self.assertIn(required_exc, excludes, f"missing required exclusion {required_exc}")

        # Must cover all 6 patch categories and core Alloy handlers.
        patch_categories = {
            "cef-audible-state": ("AudioOutputTest.*", "DisplayTest.*"),
            "cef-autoplay-policy": ("BrowserSettingsTest.*", "PreferenceTest.*"),
            "cef-native-browser-apis": (
                "PermissionPromptTest.*",
                "MediaAccessTest.*",
                "LifeSpanTest.*",
            ),
            "x11-destroy-and-angle-glx": (
                "OwnedWidgetShutdownTest.*",
                "BrowserReuseTest.*",
            ),
            "x11-window-click-isolation": (
                "MouseGestureInputTest.*",
                "KeyboardInputTest.*",
                "ImeInputTest.*",
                "WheelInputTest.*",
            ),
            "core-alloy-handlers": (
                "DialogTest.*",
                "JSDialogTest.*",
                "DownloadTest.*",
                "FindHandlerTest.*",
                "DevToolsMessageTest.*",
            ),
        }
        for category, patterns in patch_categories.items():
            for pat in patterns:
                self.assertIn(
                    pat,
                    includes,
                    f"missing pattern {pat} for category {category}",
                )

    def test_custom_filter_and_out_dir(self):
        out_dir = os.path.join(self._tmp.name, "custom-out")
        res = self._run(
            "--dry-run",
            "--display", ":198",
            "--filter", "DisplayTest.*",
            "--out", out_dir,
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        kv = _parse_kv(res.stdout)
        self.assertEqual(kv.get("FILTER"), "DisplayTest.*")
        self.assertEqual(kv.get("OUT_DIR"), out_dir)
        self.assertIn(f"xml:{out_dir}/ceftests.xml", kv.get("CMD", ""))

    def test_rejects_protected_displays(self):
        for bad in (":0", ":20", ":0.0", ":20.0"):
            res = self._run("--dry-run", "--display", bad)
            self.assertNotEqual(res.returncode, 0, f"should reject {bad}")
            self.assertIn("protected display", res.stderr)

    def test_rejects_ambient_display(self):
        res = self._run("--dry-run", "--display", ":197", env_overrides={"DISPLAY": ":197"})
        self.assertNotEqual(res.returncode, 0, "should reject ambient $DISPLAY")
        self.assertIn("protected display", res.stderr)

    def test_rejects_env_protected_displays(self):
        for bad in (":0", ":20"):
            res = self._run("--dry-run", env_overrides={"ECEF_TEST_DISPLAY": bad})
            self.assertNotEqual(res.returncode, 0, f"should reject ECEF_TEST_DISPLAY={bad}")

    def test_rejects_invalid_and_out_of_range_displays(self):
        for bad in (":1", ":99", ":250", "197", "bad"):
            res = self._run("--dry-run", "--display", bad)
            self.assertNotEqual(res.returncode, 0, f"should reject {bad}")

    def test_accepts_env_allowed_display(self):
        res = self._run("--dry-run", env_overrides={"ECEF_TEST_DISPLAY": ":198"})
        self.assertEqual(res.returncode, 0, res.stderr)
        kv = _parse_kv(res.stdout)
        self.assertEqual(kv.get("DISPLAY"), ":198")


if __name__ == "__main__":
    unittest.main()
