#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Self-tests for tests/crash_hang.py (crash & hang detection)."""

from __future__ import annotations

import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

TESTS_DIR = Path(__file__).resolve().parent
CRASH_HANG = TESTS_DIR / "crash_hang.py"


class CrashHangTest(unittest.TestCase):
    def _run(self, *args: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(CRASH_HANG), *args],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=30,
            check=False,
        )

    def test_clean_run_passes(self) -> None:
        with tempfile.TemporaryDirectory(prefix="ecef-ch-test-") as td:
            out = Path(td)
            res = out / "demo.result"
            err = out / "demo.stderr"
            hlog = out / "host.log"
            res.write_text("PASS demo-ok\n")
            err.write_text("ecef-test: all good\n")
            hlog.write_text("[INFO] ecef-host: started\n")

            cp = self._run(
                "scan-crashes",
                "--out", str(out),
                "--name", "demo",
                "--result", str(res),
                "--stderr", str(err),
                "--host-log", str(hlog),
            )
            self.assertEqual(cp.returncode, 0, cp.stderr)
            self.assertNotIn("FAIL", res.read_text())

    def test_minidump_triggers_fail(self) -> None:
        with tempfile.TemporaryDirectory(prefix="ecef-ch-test-") as td:
            out = Path(td)
            res = out / "demo.result"
            res.write_text("PASS demo-ok\n")
            dmp_dir = out / "xdg" / "cache" / "ecef" / "cef-profile" / "Crash Reports"
            dmp_dir.mkdir(parents=True)
            dmp = dmp_dir / "deadbeef-1234.dmp"
            dmp.write_bytes(b"MDMP\x93\xa7\x00\x00")

            cp = self._run(
                "scan-crashes",
                "--out", str(out),
                "--name", "demo",
                "--result", str(res),
            )
            self.assertEqual(cp.returncode, 1)
            txt = res.read_text()
            self.assertIn("FAIL harness-minidump", txt)
            self.assertIn("deadbeef-1234.dmp", txt)

    def test_log_gpu_crash_and_fatal_signal_trigger_fail(self) -> None:
        with tempfile.TemporaryDirectory(prefix="ecef-ch-test-") as td:
            out = Path(td)
            res = out / "demo.result"
            err = out / "demo.stderr"
            hlog = out / "host.log"
            res.write_text("PASS demo-ok\n")
            err.write_text("Received signal 11 SEGV_MAPERR 000000000000\n")
            hlog.write_text("[ERROR] GPU process exited unexpectedly: exit_code=139\n")

            cp = self._run(
                "scan-crashes",
                "--out", str(out),
                "--name", "demo",
                "--result", str(res),
                "--stderr", str(err),
                "--host-log", str(hlog),
            )
            self.assertEqual(cp.returncode, 1)
            txt = res.read_text()
            self.assertIn("FAIL harness-subprocess-crash fatal-signal:", txt)
            self.assertIn("FAIL harness-subprocess-crash gpu-process-crash:", txt)

    def test_renderer_termination_and_allow_opt_out(self) -> None:
        with tempfile.TemporaryDirectory(prefix="ecef-ch-test-") as td:
            out = Path(td)
            res = out / "demo.result"
            hlog = out / "host.log"
            res.write_text("PASS demo-ok\n")
            hlog.write_text("[WARN] OnRenderProcessTerminated status=TS_PROCESS_CRASHED\n")

            cp = self._run(
                "scan-crashes",
                "--out", str(out),
                "--name", "demo",
                "--result", str(res),
                "--host-log", str(hlog),
            )
            self.assertEqual(cp.returncode, 1)
            self.assertIn("FAIL harness-subprocess-crash renderer-terminated:", res.read_text())

            # With --allow-renderer-kill, renderer termination is tolerated,
            # but SIGSEGV / minidumps still fail.
            res.write_text("PASS demo-ok\n")
            cp_allow = self._run(
                "scan-crashes",
                "--out", str(out),
                "--name", "demo",
                "--result", str(res),
                "--host-log", str(hlog),
                "--allow-renderer-kill",
            )
            self.assertEqual(cp_allow.returncode, 0, cp_allow.stderr)
            self.assertNotIn("FAIL", res.read_text())

            # Adding a fatal signal MUST still fail even with --allow-renderer-kill.
            hlog.write_text(
                "[WARN] OnRenderProcessTerminated status=TS_PROCESS_CRASHED\n"
                "Received signal 11 SEGV_MAPERR\n"
            )
            cp_still_fail = self._run(
                "scan-crashes",
                "--out", str(out),
                "--name", "demo",
                "--result", str(res),
                "--host-log", str(hlog),
                "--allow-renderer-kill",
            )
            self.assertEqual(cp_still_fail.returncode, 1)
            self.assertIn("fatal-signal", res.read_text())

    def test_dump_stacks_captures_live_process_backtrace(self) -> None:
        if not (shutil.which("gdb") or shutil.which("eu-stack")):
            self.skipTest("neither gdb nor eu-stack installed")
        with tempfile.TemporaryDirectory(prefix="ecef-ch-test-") as td:
            out = Path(td)
            # Spawn a harmless sleeping child via exec-ptraceable (sets PR_SET_PTRACER_ANY).
            sleeper = subprocess.Popen(
                [sys.executable, str(CRASH_HANG), "exec-ptraceable", "--", "sleep", "30"],
            )
            try:
                cp = self._run(
                    "dump-stacks",
                    "--out", str(out),
                    "--name", "hangdemo",
                    "--pids", str(sleeper.pid),
                    "--all-pids",
                    "--timeout", "8",
                )
                self.assertEqual(cp.returncode, 0, cp.stderr)
                dumps = list(out.glob(f"hangdemo-hang-*-{sleeper.pid}.txt"))
                self.assertEqual(len(dumps), 1, f"expected 1 stack dump, got {dumps}")
                body = dumps[0].read_text()
                self.assertIn(f"pid={sleeper.pid}", body)
                # Verify real stack frames were captured (gdb '#0 ' or eu-stack 'TID ').
                self.assertTrue(
                    "#0 " in body or "TID " in body,
                    f"expected stack frames in {dumps[0]}:\n{body[:500]}",
                )
            finally:
                sleeper.terminate()
                try:
                    sleeper.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    sleeper.kill()
                    sleeper.wait(timeout=3)


if __name__ == "__main__":
    unittest.main(verbosity=2)
