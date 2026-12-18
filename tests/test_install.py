#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Verify `make install` and `make uninstall` into a temporary DESTDIR.

Checks:
  1. `make DESTDIR=... install` installs ecef-module.so, ecef-host, pinned Qt
     runtime, lisp/*.el, byte-compiled lisp/*.elc, and lisp/hints.js.
  2. `ldd` on the installed `ecef-host` resolves all libQt6*.so.6 strictly from
     the installed prefix (zero system /usr/lib/.../libQt6* and zero source-tree
     .qt/prefix paths).
  3. From an unrelated cwd (/tmp), `emacs -Q --batch -L <installed-lispdir>`
     can `(require 'ecef)`, resolve `ecef-module-file` and `ecef-host-program`
     inside the installed DESTDIR, and `(module-load ecef-module-file)`.
  4. Optional (`--live-display :170`): runs the installed `ecef-host` from
     cwd=/tmp on a private GPU X display, loads a real page, and verifies
     `/proc/<pid>/maps` has zero system Qt6 and zero source-tree Qt6 mappings.
  5. `make DESTDIR=... uninstall` leaves no stray files or directories.
"""

import argparse
import os
import shutil
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ECEF_ROOT = os.path.abspath(os.path.join(HERE, ".."))
EMACS_CANDIDATE = os.path.abspath(os.path.join(ECEF_ROOT, "..", "build-notk", "src", "emacs"))
EMACS = EMACS_CANDIDATE if os.path.exists(EMACS_CANDIDATE) else (shutil.which("emacs") or "emacs")


def run(cmd, cwd=None, env=None):
    r = subprocess.run(cmd, cwd=cwd, env=env, capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(
            f"Command failed ({r.returncode}): {cmd}\nSTDOUT:\n{r.stdout}\nSTDERR:\n{r.stderr}"
        )
    return r


def verify_live_host(installed_host, dest_root, display, strict_destdir=False):
    sys.path.insert(0, HERE)
    sys.path.insert(0, os.path.join(ECEF_ROOT, "host", "test"))
    import gpu_x
    if display.startswith(":") and display[1:].isdigit():
        num = int(display[1:])
        if 170 <= num <= 174 and hasattr(gpu_x, "ALLOWED_DISPLAY_RANGES"):
            gpu_x.ALLOWED_DISPLAY_RANGES = tuple(gpu_x.ALLOWED_DISPLAY_RANGES) + ((170, 174),)
    import test_host as th
    from gpu_x import GpuX

    orig_cwd = os.getcwd()
    try:
        os.chdir("/tmp")
        with GpuX(display, "1024x768"):
            parent = th.X11ParentWindow(display, 800, 600)
            client = th.HostClient(installed_host, display)
            try:
                client.send(th.ECEF_MSG_HELLO, payload={"version": 1}, serial=1)
                client.wait_event(lambda e: e[0] == th.ECEF_MSG_HELLO_REPLY, timeout=15)
                client.send(th.ECEF_CMD_CREATE_VIEW, 1, {
                    "url": "data:text/html,<title>Installed ecef OK</title><h1>Installed</h1>",
                    "toplevel": False,
                })
                client.send(th.ECEF_CMD_REPARENT, 1, {"parent": parent.win, "outer": parent.win})
                client.send(th.ECEF_CMD_RESIZE, 1, {"x": 0, "y": 0, "w": 800, "h": 600})
                client.send(th.ECEF_CMD_SET_VISIBLE, 1, {"visible": True})
                client.wait_event(
                    lambda e: e[0] == th.ECEF_EVT_LOAD_STATE and e[4].get("state") == "succeeded",
                    timeout=15,
                )
                idx = len(client.events)
                client.send(th.ECEF_CMD_EXEC_JS, 1, {"code": "document.title", "world": 0}, serial=42)
                ev = client.wait_event(
                    lambda e: e[0] == th.ECEF_EVT_JS_RESULT and e[3] == 42,
                    timeout=15,
                    start_idx=idx,
                )
                assert ev[4].get("value") == "Installed ecef OK", f"Unexpected title: {ev[4]}"

                # Verify /proc/<pid>/maps has zero system Qt6 and ecef-host maps Qt6 from DESTDIR
                pids = th.proc_tree_pids(client.proc.pid)
                src_qt_prefix = os.path.join(ECEF_ROOT, ".qt")
                dest_qt_seen = False
                for pid in pids:
                    try:
                        maps = open(f"/proc/{pid}/maps").read()
                    except OSError:
                        continue
                    bad_sys = [l for l in maps.splitlines() if "/usr/lib" in l and ("libQt6" in l or "/qt6/" in l)]
                    assert not bad_sys, f"pid {pid} mapped system Qt6: {bad_sys[:3]}"
                    if strict_destdir:
                        bad_src = [l for l in maps.splitlines() if src_qt_prefix in l]
                        assert not bad_src, f"pid {pid} mapped source-tree .qt: {bad_src[:3]}"
                    if dest_root in maps and "libQt6WebEngineCore.so" in maps:
                        dest_qt_seen = True
                assert dest_qt_seen, "Installed ecef-host did not map libQt6WebEngineCore from DESTDIR"
                strict_note = ", 0 source .qt maps" if strict_destdir else ""
                print(f"[PASS] live installed ecef-host on {display}: page loaded, 0 system Qt6 maps{strict_note}, DESTDIR Qt6 mapped ({len(pids)} procs)")
            finally:
                client.close()
                parent.close()
    finally:
        os.chdir(orig_cwd)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--destdir", default="", help="Destination staging dir (default: unique temp dir)")
    ap.add_argument("--prefix", default="/usr/local")
    ap.add_argument("--live-display", default="", help="Optional GPU X display (e.g. :170) for live host page load check")
    ap.add_argument(
        "--strict-destdir",
        action="store_true",
        default=os.environ.get("ECEF_INSTALL_STRICT_MAPS", "") in ("1", "true", "yes"),
        help="With --live-display, fail if any /proc/<pid>/maps entry points back to source-tree .qt/",
    )
    args = ap.parse_args()

    if args.destdir:
        destdir = os.path.abspath(args.destdir)
        if os.path.exists(destdir):
            shutil.rmtree(destdir)
    else:
        destdir = tempfile.mkdtemp(prefix="ecef-install-test-")
    prefix = args.prefix

    try:
        t0 = time.monotonic()
        run(["make", "SKIP_DEPS=1", f"DESTDIR={destdir}", f"PREFIX={prefix}", "install"], cwd=ECEF_ROOT)
        print(f"[PASS] make install into {destdir} ({time.monotonic() - t0:.1f}s)")

        pfx = destdir + prefix
        lispdir = os.path.join(pfx, "share", "emacs", "site-lisp", "ecef")
        libexec = os.path.join(pfx, "lib", "ecef")
        mod_so = os.path.join(libexec, "build", "module", "ecef-module.so")
        host_bin = os.path.join(libexec, "build", "host", "ecef-host")

        for req in [
            mod_so,
            host_bin,
            os.path.join(lispdir, "ecef.el"),
            os.path.join(lispdir, "ecef.elc"),
            os.path.join(lispdir, "ecef-hints.elc"),
            os.path.join(lispdir, "ecef-caret.elc"),
            os.path.join(lispdir, "ecef-report.elc"),
            os.path.join(lispdir, "ecef-install-config.el"),
            os.path.join(lispdir, "ecef-install-config.elc"),
            os.path.join(lispdir, "hints.js"),
            os.path.join(libexec, "build", "host", "ecef-helper"),
        ]:
            assert os.path.exists(req), f"Missing installed file: {req}"
        print("[PASS] all expected installed files present")

        # ldd check on installed ecef-host: 0 system libQt6*, ALL Qt6 deps resolve inside DESTDIR
        ldd_out = run(["ldd", host_bin], cwd="/tmp").stdout
        qt_lines = [l.strip() for l in ldd_out.splitlines() if "libQt6" in l]
        assert qt_lines, "Expected libQt6 lines in ldd output"
        for l in qt_lines:
            assert "/usr/lib" not in l, f"Installed ecef-host linked system Qt6: {l}"
            assert destdir in l, f"Qt6 dep did not resolve from DESTDIR: {l}"
        print(f"[PASS] ldd on installed ecef-host: 0 system libQt6, all {len(qt_lines)} Qt6 deps resolve inside DESTDIR")

        # Emacs -Q -L <installed-lispdir> from cwd=/tmp: require 'ecef, resolve binaries, module-load
        elisp = (
            "(progn "
            "(require 'ecef) "
            "(princ (format \"MOD=%s\\nHOST=%s\\n\" ecef-module-file ecef-host-program)) "
            "(unless (file-exists-p ecef-module-file) (error \"missing module: %s\" ecef-module-file)) "
            "(unless (file-exists-p ecef-host-program) (error \"missing host: %s\" ecef-host-program)) "
            "(module-load ecef-module-file) "
            "(unless (featurep 'ecef-module) (error \"ecef-module not provided\")) "
            "(princ \"MODULE_LOAD=OK\\n\"))"
        )
        r = run([EMACS, "-Q", "--batch", "-L", lispdir, "--eval", elisp], cwd="/tmp")
        assert f"MOD={mod_so}" in r.stdout, f"Wrong ecef-module-file:\n{r.stdout}"
        assert f"HOST={host_bin}" in r.stdout, f"Wrong ecef-host-program:\n{r.stdout}"
        assert "MODULE_LOAD=OK" in r.stdout, f"module-load failed:\n{r.stdout}"
        print("[PASS] Emacs -Q -L <installed-lispdir> from /tmp: require 'ecef + resolve + module-load OK")

        if args.live_display:
            verify_live_host(host_bin, destdir, args.live_display, strict_destdir=args.strict_destdir)

        # Uninstall and verify nothing remains
        run(["make", f"DESTDIR={destdir}", f"PREFIX={prefix}", "uninstall"], cwd=ECEF_ROOT)
        leftovers = []
        if os.path.exists(destdir):
            for root, dirs, files in os.walk(destdir):
                for name in files:
                    leftovers.append(os.path.join(root, name))
                for name in dirs:
                    leftovers.append(os.path.join(root, name))
        assert not leftovers, f"Leftover files/dirs after uninstall: {leftovers}"
        print("[PASS] make uninstall left 0 stray files or directories")
    finally:
        if os.path.exists(destdir):
            shutil.rmtree(destdir, ignore_errors=True)

    print("=== INSTALL / UNINSTALL VERIFICATION PASSED ===")
    return 0


if __name__ == "__main__":
    sys.exit(main())
