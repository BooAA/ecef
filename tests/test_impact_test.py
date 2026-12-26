#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Unit tests for tests/test_impact.py and scripts/rc.sh (--dry-run)."""

from __future__ import annotations

import importlib.util
import json
import os
import subprocess
import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
PROJ = HERE.parent

_SPEC = importlib.util.spec_from_file_location("test_impact", str(HERE / "test_impact.py"))
assert _SPEC and _SPEC.loader
ti = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(ti)


class TestImpactSelection(unittest.TestCase):
    def test_docs_only_runs_lint_only(self):
        plan = ti.compute_impact_plan(["docs/agents/maintenance.md", "CHANGELOG.md", "README.md"])
        self.assertTrue(plan["docs_only"])
        self.assertEqual(plan["hermetic_suites"], [])
        self.assertEqual(plan["san_suites"], [])
        self.assertTrue(plan["steps"]["lint"])
        self.assertFalse(plan["steps"]["ctest"])
        self.assertFalse(plan["steps"]["ceftests"])

    def test_x11_host_change_selects_san_wm_matrix_and_ceftests(self):
        plan = ti.compute_impact_plan(["host/x11_embed.cpp"])
        self.assertFalse(plan["docs_only"])
        self.assertTrue(plan["steps"]["wm_matrix"])
        self.assertTrue(plan["steps"]["ceftests"])
        self.assertTrue(len(plan["san_suites"]) >= 15)
        self.assertIn("exwm-crash", plan["extended_suites"])

    def test_vaapi_change_selects_ihd_and_vaapi_modifier(self):
        plan = ti.compute_impact_plan(["host/vaapi_runtime_state.cpp"])
        self.assertTrue(plan["steps"]["ihd_contract"])
        self.assertTrue(plan["steps"]["vaapi_modifier"])
        self.assertTrue(plan["steps"]["wayland_session"])
        self.assertIn("video-pixels-matrix", plan["extended_suites"])

    def test_lisp_only_skips_heavy_san_and_ceftests(self):
        plan = ti.compute_impact_plan(["lisp/ecef-caret.el"])
        self.assertEqual(plan["san_suites"], [])
        self.assertFalse(plan["steps"]["ceftests"])
        self.assertIn("caret", plan["hermetic_suites"])
        self.assertIn("ewm-features", plan["extended_suites"])
        self.assertLess(
            plan["extended_suites"].index("ewm-features-pwayl"),
            plan["extended_suites"].index("ewm-features"),
        )

    def test_packaging_change_selects_dist_smoke(self):
        plan = ti.compute_impact_plan(["scripts/pack-upload.sh"])
        self.assertTrue(plan["steps"]["dist_smoke"])

    def test_cli_json_output(self):
        r = subprocess.run(
            [sys.executable, str(HERE / "test_impact.py"), "--files", "module/ecef-module.c", "--json"],
            capture_output=True, text=True, timeout=10,
        )
        self.assertEqual(r.returncode, 0, r.stderr)
        doc = json.loads(r.stdout)
        self.assertTrue(doc["steps"]["fuzz"])
        self.assertIn("nonblocking", doc["hermetic_suites"])

    def test_suite_schedule_order(self):
        plan = ti.compute_impact_plan(["host/x11_embed.cpp", "host/wayland_clipboard.cpp"])
        ext = plan["extended_suites"]
        self.assertTrue(ext, "expected extended suites")
        self.assertEqual(ext[0], "ewm-real-pwayl")
        groups = [ti.suite_schedule_group(s) for s in ext]
        self.assertEqual(groups, sorted(groups), f"extended_suites not in scheduling order: {ext}")
        self.assertIn(1, groups)
        self.assertIn(2, groups)
        self.assertIn(3, groups)

    def test_media_downloader_change_selects_media_download_suites(self):
        for changed in (
            "lisp/ecef-media.el",
            "host/hls_parser.cpp",
            "host/media_sniffer.cpp",
            "host/media_downloader.cpp",
        ):
            with self.subTest(changed=changed):
                plan = ti.compute_impact_plan([changed])
                self.assertIn("media-download", plan["hermetic_suites"])
                ext = plan["extended_suites"]
                self.assertIn("ewm-media-download-pwayl", ext)
                self.assertIn("ewm-media-download", ext)
                self.assertLess(
                    ext.index("ewm-media-download-pwayl"),
                    ext.index("ewm-media-download"),
                )
                if changed.startswith("host/"):
                    self.assertTrue(plan["steps"]["fuzz"])

    def test_player_change_selects_player_suites(self):
        for changed in ("lisp/ecef-player.el", "lisp/ecef-player.html"):
            with self.subTest(changed=changed):
                plan = ti.compute_impact_plan([changed])
                self.assertIn("player", plan["hermetic_suites"])
                ext = plan["extended_suites"]
                self.assertIn("ewm-player-pwayl", ext)
                self.assertIn("ewm-player", ext)
                self.assertLess(
                    ext.index("ewm-player-pwayl"),
                    ext.index("ewm-player"),
                )

    def test_rc_script_dry_run(self):
        rc_sh = PROJ / "scripts" / "rc.sh"
        self.assertTrue(rc_sh.is_file())
        env = os.environ.copy()
        if any(s in env.get("LD_PRELOAD", "") for s in ("libtsan", "libasan")):
            env.pop("LD_PRELOAD", None)
        r = subprocess.run(
            ["bash", str(rc_sh), "--dry-run", "--allow-dirty"],
            capture_output=True, text=True, timeout=10, env=env,
        )
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("FREEZE", r.stdout)
        self.assertIn("make dist", r.stdout)
        self.assertNotIn("v0.0.0", r.stdout)
        self.assertIn("release-gate.py", r.stdout)
        self.assertIn("RC-EVIDENCE.md", r.stdout)


if __name__ == "__main__":
    sys.exit(unittest.main())
