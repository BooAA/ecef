#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Curated WPT embedder smoke runner for ecef.

Runs ~50 pinned upstream WPT tests (vendored under tests/wpt-smoke/vendor/)
covering focus, keyboard/IME, pointer lock, fullscreen, clipboard, permissions,
autoplay, downloads, popups/window.open, beforeunload, file chooser,
getUserMedia (fake devices), and WebAuthn (CDP virtual authenticator).

Usage:
  tests/wpt-smoke/run-wpt-smoke.py --display :195
  tests/wpt-smoke/run-wpt-smoke.py --engine chrome --display :195
  tests/wpt-smoke/run-wpt-smoke.py --self-test
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request
from pathlib import Path
from typing import Any

WPT_DIR = Path(__file__).resolve().parent
TESTS_DIR = WPT_DIR.parent
PROJ_DIR = TESTS_DIR.parent
ROOT_DIR = PROJ_DIR.parent

sys.path.insert(0, str(WPT_DIR))
sys.path.insert(0, str(TESTS_DIR))
from gpu_x import GpuX, validate_display  # noqa: E402
from server import SimpleCDPClient, WPTServer, find_cdp_page_ws  # noqa: E402


def pick_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def default_emacs() -> str:
    cand = ROOT_DIR / "build-notk" / "src" / "emacs"
    if cand.is_file() and os.access(cand, os.X_OK):
        return str(cand)
    return shutil.which("emacs") or str(cand)


def wait_cdp_ready(cdp_port: int, timeout: float = 25.0) -> str:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        ws = find_cdp_page_ws(cdp_port)
        if ws:
            return ws
        time.sleep(0.15)
    raise RuntimeError(f"timed out waiting for CDP page target on port {cdp_port}")


def wait_proc_exit(proc: subprocess.Popen[Any], timeout: float = 5.0) -> None:
    try:
        proc.terminate()
        proc.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        proc.kill()
        try:
            proc.wait(timeout=3.0)
        except subprocess.TimeoutExpired:
            pass


def evaluate_results(
    results: dict[str, dict[str, Any]],
    expectations: dict[str, Any],
) -> tuple[int, int, list[str]]:
    """Compare observed WPT results against expectations.json.

    Returns (passed_count, failed_count, failure_lines).
    """
    exp_tests = expectations.get("tests", {})
    passed = 0
    failed = 0
    lines: list[str] = []

    for test_path, obs in results.items():
        exp = exp_tests.get(test_path, {"expected": "OK", "subtests": {}})
        exp_status = exp.get("expected", "OK")
        obs_status = obs.get("status", "TIMEOUT")
        exp_subtests = exp.get("subtests", {})

        test_ok = True
        reasons: list[str] = []

        if obs_status != exp_status:
            test_ok = False
            reasons.append(f"harness status={obs_status} (expected {exp_status})")
            if obs.get("message"):
                reasons.append(f"msg={obs['message']}")

        for st in obs.get("subtests", []):
            sname = st.get("name", "")
            sstat = st.get("status", "FAIL")
            sexp = exp_subtests.get(sname, "PASS")
            if isinstance(sexp, dict):
                sexp = sexp.get("expected", "PASS")
            if sstat != sexp:
                test_ok = False
                msg = f" ({st['message']})" if st.get("message") else ""
                reasons.append(f"subtest {sname!r}: {sstat} != {sexp}{msg}")

        if test_ok:
            passed += 1
        else:
            failed += 1
            lines.append(f"FAIL wpt:{test_path} {'; '.join(reasons[:3])}")

    return passed, failed, lines


def run_suite(args: argparse.Namespace) -> int:
    manifest = json.loads((WPT_DIR / "manifest.json").read_text())
    exp_path = WPT_DIR / "expectations.json"
    expectations = json.loads(exp_path.read_text()) if exp_path.is_file() else {"tests": {}}

    all_tests: list[tuple[str, str]] = []
    for cat, paths in manifest["categories"].items():
        if args.category and cat != args.category:
            continue
        for p in paths:
            if args.filter and args.filter not in p:
                continue
            all_tests.append((cat, p))

    if not all_tests:
        print("wpt-smoke: no tests matched filter", file=sys.stderr)
        return 2

    disp = args.display or os.environ.get("ECEF_TEST_DISPLAY", ":195")
    validate_display(disp)

    out_dir = Path(args.out) if args.out else Path(tempfile.mkdtemp(prefix="ecef-wpt-smoke-"))
    out_dir.mkdir(parents=True, exist_ok=True)

    cdp_port = pick_free_port()
    srv = WPTServer(WPT_DIR / "vendor", cdp_port=cdp_port)
    srv.start()

    gpux: GpuX | None = None
    proc: subprocess.Popen[Any] | None = None
    nav_client: SimpleCDPClient | None = None
    t0 = time.monotonic()

    try:
        # Start private GPU X display if not already running.
        xdpy = subprocess.run(
            ["xdpyinfo"],
            env={**os.environ, "DISPLAY": disp},
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        )
        if xdpy.returncode != 0:
            gpux = GpuX(disp)
            gpux.start()

        env = os.environ.copy()
        env["DISPLAY"] = disp
        env.pop("WAYLAND_DISPLAY", None)
        env.pop("SESSION_MANAGER", None)
        env["HOME"] = str(out_dir / "home")
        env["XDG_CACHE_HOME"] = str(out_dir / "xdg" / "cache")
        env["XDG_CONFIG_HOME"] = str(out_dir / "xdg" / "config")
        env["XDG_DATA_HOME"] = str(out_dir / "xdg" / "data")
        env["XDG_STATE_HOME"] = str(out_dir / "xdg" / "state")
        for d in (env["HOME"], env["XDG_CACHE_HOME"], env["XDG_CONFIG_HOME"], env["XDG_DATA_HOME"], env["XDG_STATE_HOME"]):
            Path(d).mkdir(parents=True, exist_ok=True)

        extra_flags = (
            f"--remote-debugging-port={cdp_port} "
            "--remote-allow-origins=* "
            "--use-fake-device-for-media-stream "
            "--use-fake-ui-for-media-stream "
            "--disable-popup-blocking"
        )
        stderr_log = (out_dir / f"wpt-{args.engine}.stderr").open("w", encoding="utf-8")

        if args.engine == "ecef":
            env["ECEF_CHROMIUM_FLAGS"] = (
                (env.get("ECEF_CHROMIUM_FLAGS", "") + " " + extra_flags).strip()
            )
            emacs_bin = args.emacs or os.environ.get("ECEF_TEST_EMACS") or default_emacs()
            init_el = (
                f"(progn "
                f"(add-to-list 'load-path {json.dumps(str(PROJ_DIR / 'lisp'))}) "
                f"(setq user-emacs-directory {json.dumps(str(out_dir / 'emacs.d'))} "
                f"inhibit-startup-screen t confirm-kill-processes nil use-dialog-box nil) "
                f"(require 'ecef) "
                f"(push (cons (cons {json.dumps(srv.base_url)} \"pointer-lock\") 'allow) ecef-permission-memory) "
                f"(ecef-open {json.dumps(srv.base_url + '/__health')}))"
            )
            proc = subprocess.Popen(
                [emacs_bin, "-Q", "--eval", init_el],
                env=env,
                stdout=stderr_log,
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )
        elif args.engine == "chrome":
            chrome_bin = shutil.which("google-chrome") or shutil.which("chromium")
            if not chrome_bin:
                raise RuntimeError("google-chrome / chromium not found")
            proc = subprocess.Popen(
                [
                    chrome_bin,
                    f"--user-data-dir={out_dir / 'chrome-profile'}",
                    f"--remote-debugging-port={cdp_port}",
                    "--remote-allow-origins=*",
                    "--use-fake-device-for-media-stream",
                    "--use-fake-ui-for-media-stream",
                    "--disable-popup-blocking",
                    "--no-first-run",
                    "--no-default-browser-check",
                    f"{srv.base_url}/__health",
                ],
                env=env,
                stdout=stderr_log,
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )
        else:
            raise ValueError(f"unknown engine: {args.engine}")

        ws_url = wait_cdp_ready(cdp_port, timeout=30.0)
        nav_client = SimpleCDPClient(ws_url, timeout=15.0)
        nav_client.send("Page.enable")
        nav_client.send("Runtime.enable")
        nav_client.send("Page.bringToFront")
        nav_client.send("Emulation.setFocusEmulationEnabled", {"enabled": True})
        # Wait briefly for initial window mapping, then click once on /__health
        # so RenderWidgetHost has real browser-side focus on bare Xwayland.
        time.sleep(0.4)
        nav_client.send("Input.dispatchMouseEvent", {"type": "mousePressed", "x": 10, "y": 10, "button": "left", "clickCount": 1})
        nav_client.send("Input.dispatchMouseEvent", {"type": "mouseReleased", "x": 10, "y": 10, "button": "left", "clickCount": 1})

        results: dict[str, dict[str, Any]] = {}
        for idx, (cat, test_path) in enumerate(all_tests, 1):
            srv.drain_reports()
            url = f"{srv.base_url}/{test_path}"
            try:
                nav_client.send("Page.bringToFront")
                nav_client.send("Page.navigate", {"url": url})
            except Exception:
                # Reconnect if target reloaded.
                nav_client.close()
                ws_url = wait_cdp_ready(cdp_port, timeout=10.0)
                nav_client = SimpleCDPClient(ws_url, timeout=15.0)
                nav_client.send("Page.enable")
                nav_client.send("Page.bringToFront")
                nav_client.send("Page.navigate", {"url": url})

            rep = srv.wait_report(test_path, timeout=args.test_timeout)
            if rep is None:
                # Fallback: check window.__ecefWptResult directly.
                try:
                    ev = nav_client.send(
                        "Runtime.evaluate",
                        {"expression": "JSON.stringify(window.__ecefWptResult || null)", "returnByValue": True},
                        timeout=3.0,
                    )
                    val = ev.get("result", {}).get("value")
                    if val and val != "null":
                        rep = json.loads(val)
                except Exception:
                    pass
            if rep is None:
                rep = {"test": test_path, "status": "TIMEOUT", "message": f"no report within {args.test_timeout}s", "subtests": []}

            results[test_path] = rep
            if args.verbose:
                st_pass = sum(1 for s in rep.get("subtests", []) if s.get("status") == "PASS")
                st_tot = len(rep.get("subtests", []))
                print(f"[{idx:02d}/{len(all_tests)}] {cat:13s} {rep['status']:7s} ({st_pass}/{st_tot}) {test_path}", flush=True)

            # Reset pointer lock / fullscreen between tests so state never leaks.
            # Avoid a racy intermediate Page.navigate(__health) that can collide
            # with the next test's Page.navigate.
            try:
                nav_client.send(
                    "Runtime.evaluate",
                    {"expression": "try{if(document.pointerLockElement)document.exitPointerLock();}catch(e){}try{if(document.fullscreenElement)document.exitFullscreen();}catch(e){}"},
                    timeout=2.0,
                )
            except Exception:
                pass

        raw_out = out_dir / f"wpt-results-{args.engine}.json"
        raw_out.write_text(json.dumps(results, indent=2) + "\n")

        if args.dump_raw:
            print(f"raw results written to: {raw_out}")

        passed, failed, fail_lines = evaluate_results(results, expectations)
        dur = time.monotonic() - t0
        print(f"==== wpt-smoke ({args.engine}): {passed}/{len(all_tests)} matched expectations, {failed} unexpected, {dur:.1f}s ====")
        for fl in fail_lines:
            print(fl)

        if args.result_file:
            rf = Path(args.result_file)
            with rf.open("a", encoding="utf-8") as fh:
                if failed == 0:
                    fh.write(f"PASS wpt-smoke {passed}/{len(all_tests)} tests matched expectations ({dur:.1f}s)\n")
                else:
                    for fl in fail_lines:
                        fh.write(fl + "\n")

        return 0 if failed == 0 else 1
    finally:
        if nav_client:
            nav_client.close()
        if proc:
            try:
                os.killpg(os.getpgid(proc.pid), signal.SIGTERM)
            except OSError:
                pass
            wait_proc_exit(proc, timeout=5.0)
            try:
                os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
            except OSError:
                pass
        if gpux:
            gpux.stop()
        srv.stop()


def run_self_test() -> int:
    """Fast hermetic self-test (no GPU required)."""
    manifest = json.loads((WPT_DIR / "manifest.json").read_text())
    assert manifest.get("upstream_commit"), "missing upstream_commit in manifest.json"
    assert (WPT_DIR / "vendor" / "LICENSE.md").is_file(), "missing vendored WPT LICENSE.md"
    assert (WPT_DIR / "vendor" / "resources" / "testharness.js").is_file(), "missing testharness.js"
    assert (WPT_DIR / "vendor" / "resources" / "testharnessreport.js").is_file(), "missing testharnessreport.js"
    assert (WPT_DIR / "vendor" / "resources" / "testdriver.js").is_file(), "missing testdriver.js"
    assert (WPT_DIR / "vendor" / "resources" / "testdriver-vendor.js").is_file(), "missing testdriver-vendor.js"

    cats = manifest.get("categories", {})
    required_cats = {
        "focus", "keyboard-ime", "pointer-lock", "fullscreen", "clipboard",
        "permissions", "autoplay", "downloads", "popups", "beforeunload",
        "file-chooser", "getusermedia", "webauthn",
    }
    missing_cats = required_cats - set(cats.keys())
    assert not missing_cats, f"missing required WPT categories: {missing_cats}"

    all_tests = [p for paths in cats.values() for p in paths]
    assert len(all_tests) >= 45, f"expected ~50 tests, got {len(all_tests)}"
    for t in all_tests:
        assert (WPT_DIR / "vendor" / t).is_file(), f"missing vendored test: {t}"

    exp_path = WPT_DIR / "expectations.json"
    assert exp_path.is_file(), "missing expectations.json"
    exp = json.loads(exp_path.read_text())
    exp_tests = exp.get("tests", {})
    for t in all_tests:
        assert t in exp_tests, f"test missing from expectations.json: {t}"
        entry = exp_tests[t]
        if entry.get("chrome_status") == "FAIL" or entry.get("expected") != "OK":
            assert entry.get("reason"), f"non-OK / Chrome-FAIL test missing reason: {t}"

    # Verify local WPTServer serves files and receives /__wpt_report.
    srv = WPTServer(WPT_DIR / "vendor", cdp_port=0)
    srv.start()
    try:
        with urllib.request.urlopen(f"{srv.base_url}/resources/testharness.js", timeout=5) as r:
            assert r.status == 200
            assert b"testharness" in r.read(2048).lower()

        req = urllib.request.Request(
            f"{srv.base_url}/__wpt_report",
            data=json.dumps({"test": "demo.html", "status": "OK", "subtests": [{"name": "a", "status": "PASS"}]}).encode(),
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=5) as r:
            assert r.status == 200
        rep = srv.wait_report("demo.html", timeout=2.0)
        assert rep is not None and rep["status"] == "OK"
    finally:
        srv.stop()

    # Verify evaluate_results catches unexpected failures.
    p, f, lines = evaluate_results(
        {"a.html": {"status": "OK", "subtests": [{"name": "s1", "status": "FAIL", "message": "boom"}]}},
        {"tests": {"a.html": {"expected": "OK", "subtests": {}}}},
    )
    assert p == 0 and f == 1 and "boom" in lines[0]

    print(f"wpt-smoke self-test: PASS ({len(all_tests)} tests, {len(cats)} categories)")
    return 0


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Run curated WPT embedder smoke suite")
    ap.add_argument("--engine", choices=("ecef", "chrome"), default="ecef")
    ap.add_argument("--display", default="", help="X display in allowed range (default :195)")
    ap.add_argument("--emacs", default="", help="Emacs binary path")
    ap.add_argument("--out", default="", help="Output directory")
    ap.add_argument("--result-file", default="", help="Optional PASS/FAIL result file to append to")
    ap.add_argument("--category", default="", help="Run only one category")
    ap.add_argument("--filter", default="", help="Substring filter on test paths")
    ap.add_argument("--test-timeout", type=float, default=12.0, help="Per-test timeout in seconds")
    ap.add_argument("--verbose", "-v", action="store_true")
    ap.add_argument("--dump-raw", action="store_true")
    ap.add_argument("--self-test", action="store_true")
    args = ap.parse_args(argv)

    if args.self_test:
        return run_self_test()
    return run_suite(args)


if __name__ == "__main__":
    sys.exit(main())
