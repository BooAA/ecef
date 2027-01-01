#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Hermetic unit tests for scripts/remote-shard.py (no SSH, no network)."""

from __future__ import annotations

import importlib.util
import json
import subprocess
import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
SCRIPT = HERE.parent / "scripts" / "remote-shard.py"

_SPEC = importlib.util.spec_from_file_location("remote_shard", str(SCRIPT))
assert _SPEC and _SPEC.loader
rs = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(rs)


class RemoteShardTests(unittest.TestCase):
    def test_parse_hosts_dedupes_and_preserves_order(self):
        self.assertEqual(rs.parse_hosts("b1, b2  b1\tb3"), ["b1", "b2", "b3"])
        self.assertEqual(rs.parse_hosts("  "), [])

    def test_parse_tasks_validates(self):
        self.assertEqual(rs.parse_tasks("lint,ctest,lint"), ["lint", "ctest"])
        with self.assertRaises(ValueError):
            rs.parse_tasks("lint,not-a-task")

    def test_assign_tasks_balances_across_four_hosts(self):
        tasks = ["lint", "ctest", "asan-build", "tsan-build", "fuzz-proto", "fuzz-wayland", "fuzz-ipc", "ihd-contract"]
        plan = rs.assign_tasks(tasks, ["h1", "h2", "h3", "h4"])
        # The 3 heavy fuzz targets must land on 3 distinct hosts.
        fuzz_hosts = {h for h, ts in plan.items() if any(t.startswith("fuzz-") for t in ts)}
        self.assertEqual(len(fuzz_hosts), 3, plan)
        # All 4 hosts receive work and every task is assigned exactly once.
        self.assertTrue(all(plan[h] for h in ("h1", "h2", "h3", "h4")), plan)
        flat = [t for ts in plan.values() for t in ts]
        self.assertEqual(sorted(flat), sorted(tasks))

    def test_assign_tasks_falls_back_to_local(self):
        plan = rs.assign_tasks(["lint", "ctest"], [])
        self.assertEqual(plan, {"local": ["lint", "ctest"]})

    def test_remote_shell_path_expands_tilde(self):
        self.assertEqual(rs._remote_shell_path("~/.cache/ecef/remote-work/src"),
                         '"$HOME"/.cache/ecef/remote-work/src')
        self.assertEqual(rs._remote_shell_path("/tmp/work"), "/tmp/work")

    def test_rsync_remote_path_never_creates_literal_tilde(self):
        self.assertEqual(rs._rsync_remote_path("~/.cache/ecef/remote-work/src"),
                         ".cache/ecef/remote-work/src")
        self.assertEqual(rs._rsync_remote_path("~"), ".")
        self.assertEqual(rs._rsync_remote_path("/tmp/work/src"), "/tmp/work/src")

    def test_cef_tasks_require_cef_root_on_remote_hosts(self):
        from unittest import mock
        argv = ["remote-shard.py", "--hosts", "h1", "--tasks", "ctest"]
        with mock.patch.object(sys, "argv", argv), \
             mock.patch.dict(rs.os.environ, {"ECEF_REMOTE_CEF_ROOT": ""}), \
             mock.patch.object(rs.subprocess, "run") as run:
            self.assertEqual(rs.main(), 2)
        run.assert_not_called()

    def test_sync_skips_gitignored_files_and_uses_home_relative_dest(self):
        from unittest import mock
        calls = []

        def fake_run(cmd, **_kw):
            calls.append(cmd)
            return subprocess.CompletedProcess(cmd, 0, "", "")

        with mock.patch.object(rs.subprocess, "run", side_effect=fake_run):
            rc, _, _ = rs.sync_source_to_host("h1", Path("/src"), "~/.cache/ecef/remote-work")
        self.assertEqual(rc, 0)
        rsync = calls[-1]
        self.assertEqual(rsync[0], "rsync")
        self.assertIn("--filter=:- .gitignore", rsync)
        self.assertEqual(rsync[-1], "h1:.cache/ecef/remote-work/src/")

    def test_rsync_preserves_incremental_build_dirs(self):
        self.assertIn("build/", rs.RSYNC_EXCLUDES)
        self.assertIn("build-*/", rs.RSYNC_EXCLUDES)

    def test_dry_run_cli_emits_valid_json(self):
        r = subprocess.run(
            [sys.executable, str(SCRIPT), "--dry-run", "--hosts", "h1 h2 h3 h4",
             "--tasks", "lint,ctest,fuzz-proto,fuzz-wayland,fuzz-ipc"],
            capture_output=True, text=True, timeout=10,
        )
        self.assertEqual(r.returncode, 0, r.stderr)
        doc = json.loads(r.stdout)
        self.assertTrue(doc["dry_run"])
        self.assertEqual(doc["hosts"], ["h1", "h2", "h3", "h4"])
        self.assertEqual(sum(len(v) for v in doc["plan"].values()), 5)


if __name__ == "__main__":
    sys.exit(unittest.main())
