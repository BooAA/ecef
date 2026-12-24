#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""UA & Client-Hints version-consistency check against the pinned Chromium version.

Verifies only version consistency not covered by tests/js-world.el (which tests
custom per-site UA overrides): HTTP User-Agent and navigator.userAgent major
version, HTTP Sec-CH-UA and navigator.userAgentData.brands Chromium major, and
HTTP Sec-CH-UA-Full-Version-List / getHighEntropyValues.fullVersionList full
Chromium version all match scripts/build-cef.sh with no stale major version.

Usage:
  tests/ua_client_hints_test.py --display :195
  tests/ua_client_hints_test.py --expected-chromium 160.0.8195.19 --display :195
  tests/ua_client_hints_test.py --self-test
"""

from __future__ import annotations

import argparse
import http.server
import json
import os
import queue
import re
import shutil
import sys
import tempfile
import threading
import time
import urllib.request
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent
REPO_DIR = HERE.parent

sys.path.insert(0, str(HERE))
from ecef_host_client import EcefHostSession, GpuDisplayGuard  # noqa: E402

BRAND_ITEM_RE = re.compile(r'"([^"]+)"\s*;\s*v="([^"]+)"')
CHROME_UA_RE = re.compile(r"Chrome/(\d+)\.(\d+)\.(\d+)\.(\d+)")


def read_pinned_chromium_version(build_cef_sh: Path) -> str:
    """Parse pinned Chromium X.Y.Z.W version from scripts/build-cef.sh."""
    text = build_cef_sh.read_text(encoding="utf-8")
    m = re.search(r"\bChromium\s+(\d+\.\d+\.\d+\.\d+)\b", text)
    if not m:
        raise ValueError(f"could not find pinned Chromium version in {build_cef_sh}")
    return m.group(1)


def parse_ch_brand_list(header_val: str) -> list[dict[str, str]]:
    """Parse a structured-header brand list like '"Chromium";v="160", ...'."""
    return [{"brand": m.group(1), "version": m.group(2)} for m in BRAND_ITEM_RE.finditer(header_val or "")]


def _check_ua_string(ua: str, label: str, expected_major: str, errors: list[str]) -> None:
    if not ua:
        errors.append(f"{label}: empty User-Agent")
        return
    matches = CHROME_UA_RE.findall(ua)
    if not matches:
        errors.append(f"{label}: missing Chrome/<major>.<minor>.<build>.<patch> in {ua!r}")
        return
    for parts in matches:
        major = parts[0]
        if major != expected_major:
            errors.append(f"{label}: stale/mismatched Chrome major {major} != {expected_major} in {ua!r}")
    if f"Chrome/{expected_major}." not in ua:
        errors.append(f"{label}: missing Chrome/{expected_major}. in {ua!r}")


def _check_brands(
    brands: list[dict[str, Any]],
    label: str,
    expected_version: str,
    *,
    full_version: bool,
    errors: list[str],
) -> None:
    expected_major = expected_version.split(".", 1)[0]
    if not brands:
        errors.append(f"{label}: empty brand list")
        return
    chromium_entries = [b for b in brands if b.get("brand") == "Chromium"]
    if not chromium_entries:
        errors.append(f"{label}: missing 'Chromium' brand in {brands!r}")
        return
    for entry in chromium_entries:
        ver = str(entry.get("version", ""))
        if full_version:
            if ver != expected_version:
                errors.append(f"{label}: Chromium full version {ver!r} != {expected_version!r}")
        else:
            if ver != expected_major:
                errors.append(f"{label}: Chromium major version {ver!r} != {expected_major!r}")
    for entry in brands:
        bname = str(entry.get("brand", ""))
        ver = str(entry.get("version", ""))
        if "Chrome" in bname or "Chromium" in bname:
            vmaj = ver.split(".", 1)[0]
            if vmaj != expected_major:
                errors.append(f"{label}: stale brand {bname!r} version {ver!r} (expected major {expected_major})")


def validate_ua_and_hints(observed: dict[str, Any], expected_version: str) -> list[str]:
    """Validate captured HTTP headers and JS navigator.userAgentData against expected_version."""
    errors: list[str] = []
    expected_major = expected_version.split(".", 1)[0]

    nav_headers = {k.lower(): v for k, v in (observed.get("nav_headers") or {}).items()}
    hints_headers = {k.lower(): v for k, v in (observed.get("hints_headers") or {}).items()}
    js = observed.get("js") or {}

    _check_ua_string(str(nav_headers.get("user-agent", "")), "HTTP User-Agent (nav)", expected_major, errors)
    _check_ua_string(str(hints_headers.get("user-agent", "")), "HTTP User-Agent (hints)", expected_major, errors)
    _check_ua_string(str(js.get("userAgent", "")), "navigator.userAgent", expected_major, errors)

    _check_brands(
        parse_ch_brand_list(str(nav_headers.get("sec-ch-ua", ""))),
        "HTTP Sec-CH-UA",
        expected_version,
        full_version=False,
        errors=errors,
    )
    _check_brands(
        parse_ch_brand_list(str(hints_headers.get("sec-ch-ua-full-version-list", ""))),
        "HTTP Sec-CH-UA-Full-Version-List",
        expected_version,
        full_version=True,
        errors=errors,
    )

    uad = js.get("userAgentData") or {}
    if not uad:
        errors.append("navigator.userAgentData missing")
        return errors

    _check_brands(
        list(uad.get("brands") or []),
        "navigator.userAgentData.brands",
        expected_version,
        full_version=False,
        errors=errors,
    )
    he = js.get("highEntropy") or {}
    _check_brands(
        list(he.get("fullVersionList") or []),
        "getHighEntropyValues.fullVersionList",
        expected_version,
        full_version=True,
        errors=errors,
    )

    return errors


PROBE_HTML = """<!DOCTYPE html>
<html lang="en">
<head><meta charset="utf-8"><title>UA &amp; Client-Hints Probe</title></head>
<body>
  <pre id="out">Probing...</pre>
  <script>
    (async () => {
      const res = {
        userAgent: navigator.userAgent,
        userAgentData: null,
        highEntropy: null,
        hintsFetchStatus: 0
      };
      if (navigator.userAgentData) {
        res.userAgentData = { brands: navigator.userAgentData.brands };
        res.highEntropy = await navigator.userAgentData.getHighEntropyValues([
          "fullVersionList"
        ]);
      }
      const hr = await fetch("/hints");
      res.hintsFetchStatus = hr.status;
      window.__uaProbeResult = res;
      await fetch("/report", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(res)
      });
      document.getElementById("out").textContent = JSON.stringify(res, null, 2);
      document.title = "UA_PROBE_DONE";
    })();
  </script>
</body>
</html>
"""


class UAClientHintsServer:
    """Local HTTP server capturing navigation and Accept-CH follow-up headers."""

    def __init__(self) -> None:
        self.nav_headers: dict[str, str] = {}
        self.hints_headers: dict[str, str] = {}
        self.reports: queue.Queue[dict[str, Any]] = queue.Queue()

        parent = self
        html_bytes = PROBE_HTML.encode("utf-8")

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, format: str, *args: Any) -> None:
                pass

            def do_GET(self) -> None:
                path = self.path.split("?", 1)[0]
                hdrs = {k: v for k, v in self.headers.items()}
                if path in ("/", "/probe"):
                    parent.nav_headers = hdrs
                    self.send_response(200)
                    self.send_header("Content-Type", "text/html; charset=utf-8")
                    self.send_header("Content-Length", str(len(html_bytes)))
                    self.send_header("Cache-Control", "no-store")
                    self.send_header("Accept-CH", "Sec-CH-UA-Full-Version-List")
                    self.end_headers()
                    self.wfile.write(html_bytes)
                    return
                if path == "/hints":
                    parent.hints_headers = hdrs
                    body = b'{"ok":true}'
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.send_header("Cache-Control", "no-store")
                    self.end_headers()
                    self.wfile.write(body)
                    return
                if path == "/favicon.ico":
                    self.send_response(204)
                    self.end_headers()
                    return
                self.send_error(404)

            def do_POST(self) -> None:
                path = self.path.split("?", 1)[0]
                if path != "/report":
                    self.send_error(404)
                    return
                length = int(self.headers.get("Content-Length", "0"))
                raw = self.rfile.read(length) if length > 0 else b"{}"
                parent.reports.put(json.loads(raw.decode("utf-8")))
                body = b'{"ok":true}'
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        self._httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = int(self._httpd.server_address[1])
        self._thread = threading.Thread(target=self._httpd.serve_forever, daemon=True)

    @property
    def probe_url(self) -> str:
        return f"http://127.0.0.1:{self.port}/probe"

    def start(self) -> None:
        self._thread.start()

    def stop(self) -> None:
        self._httpd.shutdown()
        self._httpd.server_close()

    def wait_report(self, timeout: float = 20.0) -> dict[str, Any] | None:
        try:
            return self.reports.get(timeout=timeout)
        except queue.Empty:
            return None


def run_live(args: argparse.Namespace) -> int:
    expected_ver = args.expected_chromium or read_pinned_chromium_version(
        REPO_DIR / "scripts" / "build-cef.sh"
    )
    disp = args.display or os.environ.get("ECEF_TEST_DISPLAY", ":195")
    build_dir = Path(args.build_dir).resolve()
    owns_out = not bool(args.out)
    out_dir = Path(args.out).resolve() if args.out else Path(tempfile.mkdtemp(prefix="ecef-ua-ch-"))
    out_dir.mkdir(parents=True, exist_ok=True)
    rc = 1
    try:
        rc = _run_live_impl(args, expected_ver, disp, build_dir, out_dir)
    finally:
        if owns_out and rc == 0:
            shutil.rmtree(out_dir, ignore_errors=True)
    return rc


def _run_live_impl(
    args: argparse.Namespace,
    expected_ver: str,
    disp: str,
    build_dir: Path,
    out_dir: Path,
) -> int:

    srv = UAClientHintsServer()
    srv.start()
    t0 = time.monotonic()
    host_pid = 0
    try:
        with GpuDisplayGuard(disp):
            with EcefHostSession(
                build_dir,
                disp,
                work_dir=out_dir / "host",
                log_path=out_dir / "ecef-host.log",
            ) as sess:
                host_pid = sess.host_pid
                hello_chromium = str(sess.hello_reply.get("chromium", ""))
                vid = sess.create_view(srv.probe_url, console_log=True)
                load_ev = sess.wait_load(vid, timeout=args.timeout)
                if load_ev.get("state") != "succeeded":
                    print(f"FAIL ua_client_hints: load failed: {load_ev}", file=sys.stderr)
                    return 1
                js_report = srv.wait_report(timeout=args.timeout)
                if js_report is None:
                    print("FAIL ua_client_hints: timed out waiting for /report", file=sys.stderr)
                    return 1
    finally:
        srv.stop()
    elapsed_ms = int(round((time.monotonic() - t0) * 1000.0))

    observed = {
        "expected_chromium": expected_ver,
        "hello_chromium": hello_chromium,
        "host_pid": host_pid,
        "elapsed_ms": elapsed_ms,
        "nav_headers": srv.nav_headers,
        "hints_headers": srv.hints_headers,
        "js": js_report,
    }
    (out_dir / "ua-report.json").write_text(json.dumps(observed, indent=2) + "\n", encoding="utf-8")

    nav_lower = {k.lower(): v for k, v in srv.nav_headers.items()}
    print(
        f"ua_client_hints: host_pid={host_pid} elapsed_ms={elapsed_ms} "
        f"User-Agent={nav_lower.get('user-agent', '')!r} "
        f"Sec-CH-UA={nav_lower.get('sec-ch-ua', '')!r}"
    )

    errors = validate_ua_and_hints(observed, expected_ver)
    if hello_chromium and hello_chromium != expected_ver:
        errors.append(f"HELLO_REPLY chromium {hello_chromium!r} != {expected_ver!r}")

    if errors:
        for err in errors:
            print(f"FAIL ua_client_hints: {err}", file=sys.stderr)
        return 1

    print(
        f"PASS ua_client_hints: UA + Sec-CH-UA + high-entropy Client Hints match pinned Chromium {expected_ver}"
    )
    return 0


def run_self_test() -> int:
    """Offline unit tests for version parsing, UA/CH validation, and HTTP server."""
    pinned = read_pinned_chromium_version(REPO_DIR / "scripts" / "build-cef.sh")
    assert re.fullmatch(r"\d+\.\d+\.\d+\.\d+", pinned), f"unexpected pinned version: {pinned}"

    good_obs = {
        "nav_headers": {
            "User-Agent": "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/160.0.0.0 Safari/537.36",
            "Sec-CH-UA": '"Not(A:Brand";v="99", "Chromium";v="160"',
            "Sec-CH-UA-Mobile": "?0",
            "Sec-CH-UA-Platform": '"Linux"',
        },
        "hints_headers": {
            "User-Agent": "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/160.0.0.0 Safari/537.36",
            "Sec-CH-UA-Full-Version-List": '"Not(A:Brand";v="99.0.0.0", "Chromium";v="160.0.8195.19"',
            "Sec-CH-UA-Arch": '"x86"',
            "Sec-CH-UA-Platform-Version": '"6.8.0"',
        },
        "js": {
            "userAgent": "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/160.0.0.0 Safari/537.36",
            "userAgentData": {
                "brands": [{"brand": "Not(A:Brand", "version": "99"}, {"brand": "Chromium", "version": "160"}],
                "mobile": False,
                "platform": "Linux",
            },
            "highEntropy": {
                "fullVersionList": [
                    {"brand": "Not(A:Brand", "version": "99.0.0.0"},
                    {"brand": "Chromium", "version": "160.0.8195.19"},
                ],
                "platform": "Linux",
                "platformVersion": "6.8.0",
                "architecture": "x86",
            },
        },
    }
    assert validate_ua_and_hints(good_obs, "160.0.8195.19") == []

    # Stale major version in UA must fail.
    stale_obs = json.loads(json.dumps(good_obs))
    stale_obs["js"]["userAgent"] = stale_obs["js"]["userAgent"].replace("160.0.0.0", "158.0.0.0")
    errs = validate_ua_and_hints(stale_obs, "160.0.8195.19")
    assert any("158" in e for e in errs), errs

    # Wrong fullVersionList must fail.
    bad_fv = json.loads(json.dumps(good_obs))
    bad_fv["hints_headers"]["Sec-CH-UA-Full-Version-List"] = '"Chromium";v="160.0.8000.1"'
    errs = validate_ua_and_hints(bad_fv, "160.0.8195.19")
    assert any("160.0.8000.1" in e for e in errs), errs

    # Local server captures Accept-CH headers and /report.
    srv = UAClientHintsServer()
    srv.start()
    try:
        req = urllib.request.Request(
            srv.probe_url,
            headers={"User-Agent": "TestUA Chrome/160.0.0.0", "Sec-CH-UA": '"Chromium";v="160"'},
        )
        with urllib.request.urlopen(req, timeout=5) as r:
            assert r.status == 200
            assert "Sec-CH-UA-Full-Version-List" in (r.headers.get("Accept-CH") or "")
        assert "Chrome/160" in srv.nav_headers["User-Agent"]
    finally:
        srv.stop()

    print(f"ua_client_hints_test self-test: PASS (pinned={pinned})")
    return 0


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Verify ecef UA and Client-Hints against pinned Chromium")
    ap.add_argument("--build-dir", default=str(REPO_DIR / "build"), help="Path to ecef build dir")
    ap.add_argument("--display", default="", help="Allowed GPU X display (default :195)")
    ap.add_argument("--expected-chromium", default="", help="Expected Chromium version X.Y.Z.W")
    ap.add_argument("--out", default="", help="Optional output directory")
    ap.add_argument("--timeout", type=float, default=20.0)
    ap.add_argument("--self-test", action="store_true")
    args = ap.parse_args(argv)

    if args.self_test:
        return run_self_test()
    return run_live(args)


if __name__ == "__main__":
    sys.exit(main())
