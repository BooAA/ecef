#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Hermetic unit tests for scripts/remote-shard.py (no SSH, no network)."""

from __future__ import annotations

import importlib.util
import json
import os
import subprocess
import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent

# WHY: under `LD_PRELOAD=libtsan.so ctest` (the release gate's TSan pass),
# the real bash, setsid and rsync processes these tests start inherit the
# sanitizer runtime and crash or report TSan warnings.  The tests exercise
# those tools, not instrumented ecef code, so run them without it.
if any(s in os.environ.get("LD_PRELOAD", "") for s in ("libtsan", "libasan")):
    os.environ.pop("LD_PRELOAD", None)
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
        self.assertIn("--filter=dir-merge,s- .gitignore", rsync)
        self.assertEqual(rsync[-1], "h1:.cache/ecef/remote-work/src/")

    def test_sync_deletes_stale_ignored_files_but_keeps_build_dirs(self):
        """Run the real rsync command against local directories."""
        import shutil
        import tempfile
        from unittest import mock
        if not shutil.which("rsync"):
            self.skipTest("rsync not installed")
        tmp = Path(tempfile.mkdtemp(prefix="ecef-shard-rsync-"))
        self.addCleanup(shutil.rmtree, tmp, True)
        src, dst = tmp / "src", tmp / "dst"
        (src / "doc").mkdir(parents=True)
        (src / ".gitignore").write_text("/build/\ndoc/generated.texi\n")
        (src / "doc" / "manual.texi").write_text("tracked\n")
        (src / "doc" / "generated.texi").write_text("local only\n")
        (dst / "doc").mkdir(parents=True)
        (dst / "doc" / "generated.texi").write_text("stale\n")
        (dst / "build").mkdir()
        (dst / "build" / "cache.o").write_text("cached\n")
        calls = []
        real_run = subprocess.run

        def fake_run(cmd, **kw):
            calls.append(cmd)
            if cmd[0] != "rsync":
                return subprocess.CompletedProcess(cmd, 0, "", "")
            i = cmd.index("-e")
            local = cmd[:i] + cmd[i + 2:-1] + [str(dst) + "/"]
            return real_run(local, capture_output=True, text=True)

        with mock.patch.object(rs.subprocess, "run", side_effect=fake_run):
            rc, _, err = rs.sync_source_to_host("h1", src, "~/w")
        self.assertEqual(rc, 0, err)
        self.assertEqual((dst / "doc" / "manual.texi").read_text(), "tracked\n")
        self.assertFalse((dst / "doc" / "generated.texi").exists())
        self.assertTrue((dst / "build" / "cache.o").exists())

    def test_rsync_preserves_incremental_build_dirs(self):
        self.assertIn("build/", rs.RSYNC_EXCLUDES)
        self.assertIn("build-*/", rs.RSYNC_EXCLUDES)

    def test_launch_prefers_tmux_and_falls_back_to_setsid(self):
        cmd = rs.remote_launch_command("~/w/jobs/j1", "j1")
        self.assertIn("tmux new-session -d -s j1", cmd)
        self.assertIn("setsid -f", cmd)
        self.assertIn('"$HOME"/w/jobs/j1/run.sh', cmd)
        self.assertNotIn("setsid", rs.remote_launch_command("~/w/jobs/j1", "j1", "tmux"))
        self.assertNotIn("tmux", rs.remote_launch_command("~/w/jobs/j1", "j1", "setsid"))


class RemoteDetachedJobTests(unittest.TestCase):
    """Run detached jobs against a fake `ssh' that executes commands locally."""

    FAKE_SSH = r"""#!/bin/bash
while [ $# -gt 0 ]; do case "$1" in -o) shift 2 ;; -*) shift ;; *) break ;; esac; done
shift  # host
# Simulate a dropped connection for the next N polls.
if [[ "$*" == *"tail -c"* ]] && [ -s "$FAKE_FAIL" ]; then
  n=$(cat "$FAKE_FAIL")
  if [ "$n" = inf ] || [ "$n" -gt 0 ]; then
    [ "$n" = inf ] || echo $((n - 1)) > "$FAKE_FAIL"
    exit 255
  fi
fi
HOME="$FAKE_HOME" exec bash -c "$*"
"""

    def setUp(self):
        import os
        import tempfile
        from unittest import mock
        self.tmp = Path(tempfile.mkdtemp(prefix="ecef-shard-test-"))
        self.home = self.tmp / "home"
        (self.home / "work" / "src").mkdir(parents=True)
        (self.home / "work" / "src" / "marker").write_text("in-src\n")
        bindir = self.tmp / "bin"
        bindir.mkdir()
        ssh = bindir / "ssh"
        ssh.write_text(self.FAKE_SSH)
        ssh.chmod(0o755)
        self.fail_file = self.tmp / "fail"
        env = {"PATH": f"{bindir}:{os.environ['PATH']}", "FAKE_HOME": str(self.home),
               "FAKE_FAIL": str(self.fail_file)}
        patcher = mock.patch.dict(os.environ, env)
        patcher.start()
        self.addCleanup(patcher.stop)

    def tearDown(self):
        import shutil
        shutil.rmtree(self.tmp, ignore_errors=True)

    def run_job(self, cmd, **kw):
        import io
        buf = io.BytesIO()
        kw.setdefault("poll_max_s", 0.2)
        rc = rs.run_remote_detached("h1", cmd, "~/work", "job1", buf, detach="setsid", **kw)
        return rc, buf.getvalue().decode()

    def test_collects_exit_status_and_log_then_removes_job_dir(self):
        rc, log = self.run_job("cat marker; echo out; echo err >&2; exit 3")
        self.assertEqual(rc, 3)
        for text in ("in-src", "out", "err"):
            self.assertIn(text, log)
        self.assertFalse((self.home / "work" / "jobs" / "job1").exists())

    def test_job_survives_dropped_polls(self):
        self.fail_file.write_text("3")
        rc, log = self.run_job("echo first; sleep 1; echo second")
        self.assertEqual(rc, 0)
        self.assertEqual(log.split(), ["first", "second"])

    def test_failed_cleanup_keeps_collected_result(self):
        real_run = subprocess.run

        def flaky_cleanup(cmd, **kw):
            if cmd[0] == "ssh" and cmd[-1].startswith("rm -rf"):
                raise subprocess.TimeoutExpired(cmd, 60)
            return real_run(cmd, **kw)

        from unittest import mock
        with mock.patch.object(rs.subprocess, "run", side_effect=flaky_cleanup):
            rc, log = self.run_job("echo done; exit 4")
        self.assertEqual(rc, 4)
        self.assertIn("done", log)
        self.assertIn("could not remove", log)

    def test_unreachable_host_is_reported_as_lost(self):
        self.fail_file.write_text("inf")
        rc, log = self.run_job("sleep 2", lost_after_s=0.5)
        self.assertEqual(rc, rs.RC_HOST_LOST)
        self.assertIn("lost h1", log)
        # The job itself was left alone and still finishes on the host.
        rc_file = self.home / "work" / "jobs" / "job1" / "rc"
        for _ in range(50):
            if rc_file.exists():
                break
            import time
            time.sleep(0.1)
        self.assertEqual(rc_file.read_text().strip(), "0")


class RemoteShardCliTests(unittest.TestCase):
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
