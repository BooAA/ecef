#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Hermetic test of tests/gpu_x.py's GPU keep-awake and failed-start cleanup (no GPU, no X).

  python3 tests/gpu-x-test.py
"""
import os
import subprocess
import sys
import tempfile
import time
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import gpu_x  # noqa: E402


class GpuAwakeTest(unittest.TestCase):
    def test_pings_render_nodes_until_stopped(self):
        calls = []

        class FakeFcntl:
            @staticmethod
            def ioctl(fd, req, buf):
                calls.append((os.readlink(f"/proc/self/fd/{fd}"), req, len(buf)))

        saved = gpu_x.fcntl
        gpu_x.fcntl = FakeFcntl
        try:
            with tempfile.TemporaryDirectory() as d:
                for n in ("renderD128", "card0"):
                    open(os.path.join(d, n), "w").close()
                a = gpu_x.GpuAwake(interval=0.01, dri=d).start()
                time.sleep(0.2)
                a.stop()
                n = len(calls)
                time.sleep(0.05)
                self.assertEqual(len(calls), n, "still pinging after stop()")
                self.assertGreaterEqual(n, 5)
                self.assertEqual({c[0] for c in calls}, {os.path.join(d, "renderD128")})
                self.assertEqual({(c[1], c[2]) for c in calls}, {(gpu_x.DRM_IOCTL_VERSION, gpu_x._DRM_VERSION_SIZE)})
                self.assertEqual(a.fds, [])
        finally:
            gpu_x.fcntl = saved

    def test_no_render_node_no_thread(self):
        with tempfile.TemporaryDirectory() as d:
            a = gpu_x.GpuAwake(dri=d).start()
            self.assertIsNone(a._thread)
            a.stop()


class FailedStartCleanupTest(unittest.TestCase):
    """A failed start (e.g. DRI3 readiness timeout) tears down like stop():
    our X server is killed and its stale lock/socket and temp dir removed."""

    def _fake_server(self, g, root, lock_pid=None):
        g.dir = tempfile.mkdtemp(prefix="ecef-gpux-test-", dir=root)
        open(os.path.join(g.dir, "xw.log"), "w").close()
        # Stands in for Xwayland: ignores SIGTERM like a wedged server, so
        # stop() must escalate to SIGKILL, which leaves its lock behind.
        g.xw = subprocess.Popen(
            gpu_x._guarded(["sh", "-c", "trap '' TERM; while :; do sleep 0.1; done"]),
            preexec_fn=gpu_x._die_with_parent,
        )
        deadline = time.monotonic() + 5
        while g.pid == g.xw.pid and time.monotonic() < deadline:
            time.sleep(0.02)
        xpid = g.pid
        os.makedirs(os.path.join(root, ".X11-unix"), exist_ok=True)
        with open(os.path.join(root, ".X189-lock"), "w") as f:
            f.write(f"{lock_pid or xpid:10d}\n")
        open(os.path.join(root, ".X11-unix", "X189"), "w").close()
        return xpid

    def _run_fail(self, lock_foreign):
        with tempfile.TemporaryDirectory() as root:
            saved = gpu_x.X_TMP
            gpu_x.X_TMP = root
            try:
                g = gpu_x.GpuX(":189")
                xpid = self._fake_server(g, root, lock_pid=1 if lock_foreign else None)
                tmpdir = g.dir
                with self.assertRaises(RuntimeError):
                    g._fail("Xwayland on :189 has no DRI3", "xw.log")
                self.assertFalse(gpu_x._pid_alive(xpid), "X server still running")
                self.assertFalse(os.path.exists(tmpdir), "temp dir left behind")
                left = os.path.exists(os.path.join(root, ".X189-lock"))
                sock = os.path.exists(os.path.join(root, ".X11-unix", "X189"))
                return left, sock
            finally:
                gpu_x.X_TMP = saved

    def test_failed_start_removes_own_lock(self):
        self.assertEqual(self._run_fail(lock_foreign=False), (False, False))

    def test_never_removes_another_servers_lock(self):
        self.assertEqual(self._run_fail(lock_foreign=True), (True, True))


if __name__ == "__main__":
    sys.exit(unittest.main())
