#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Web-platform feature matrix runner for ecef.

Starts a hermetic local HTTP server serving probe.html, drives ecef-host
on a private GPU X display, collects ~160 web-platform API and CSS checks,
and diffs them against baseline.json and allowlist.json.

Usage:
  tests/web-feature-matrix/run-feature-matrix.py --display :194
  tests/web-feature-matrix/run-feature-matrix.py --display :194 --update-baseline
  tests/web-feature-matrix/run-feature-matrix.py --self-test
"""

from __future__ import annotations

import argparse
import http.server
import json
import os
import queue
import shutil
import sys
import tempfile
import threading
import time
import urllib.request
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent
TESTS_DIR = HERE.parent
REPO_DIR = TESTS_DIR.parent

sys.path.insert(0, str(TESTS_DIR))
from ecef_host_client import EcefHostSession, GpuDisplayGuard  # noqa: E402


class FeatureProbeServer:
    """Local HTTP server on 127.0.0.1:0 serving probe.html and receiving /report."""

    def __init__(self, probe_path: Path) -> None:
        self.probe_bytes = probe_path.read_bytes()
        self.reports: queue.Queue[dict[str, Any]] = queue.Queue()

        parent = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, format: str, *args: Any) -> None:
                pass

            def do_GET(self) -> None:
                path = self.path.split("?", 1)[0]
                if path in ("/", "/probe.html"):
                    self.send_response(200)
                    self.send_header("Content-Type", "text/html; charset=utf-8")
                    self.send_header("Content-Length", str(len(parent.probe_bytes)))
                    self.send_header("Cache-Control", "no-store")
                    # Enable crossOriginIsolated so SharedArrayBuffer/Atomics can be probed.
                    self.send_header("Cross-Origin-Opener-Policy", "same-origin")
                    self.send_header("Cross-Origin-Embedder-Policy", "require-corp")
                    self.end_headers()
                    self.wfile.write(parent.probe_bytes)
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
                try:
                    data = json.loads(raw.decode("utf-8"))
                except Exception as exc:
                    self.send_error(400, f"bad json: {exc}")
                    return
                parent.reports.put(data)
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
        return f"http://127.0.0.1:{self.port}/probe.html"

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


def normalize_allowlist(raw: dict[str, Any]) -> dict[str, dict[str, str]]:
    """Parse allowlist.json mapping feature_name -> {'reason': ..., 'date': ...}."""
    src = raw.get("entries", raw) if isinstance(raw.get("entries"), dict) else raw
    out: dict[str, dict[str, str]] = {}
    for k, v in src.items():
        if str(k).startswith("_"):
            continue
        if isinstance(v, str):
            out[str(k)] = {"reason": v.strip(), "date": ""}
        elif isinstance(v, dict):
            out[str(k)] = {
                "reason": str(v.get("reason", "")).strip(),
                "date": str(v.get("date", "")).strip(),
            }
        else:
            out[str(k)] = {"reason": "", "date": ""}
    return out


def extract_feature_map(doc: dict[str, Any]) -> dict[str, bool]:
    """Extract {feature_name: bool} from baseline.json or report payload."""
    raw = doc.get("features", doc)
    if not isinstance(raw, dict):
        raise ValueError("features must be a JSON object")
    out: dict[str, bool] = {}
    for k, v in raw.items():
        if str(k).startswith("_") or k in ("schema_version", "chromium_version", "total", "supported"):
            continue
        out[str(k)] = bool(v)
    return out


def compare_features(
    observed: dict[str, bool],
    baseline: dict[str, bool],
    allowlist: dict[str, dict[str, str]],
) -> dict[str, Any]:
    """Compare observed feature booleans against baseline and allowlist.

    Any feature True in baseline that is False or missing in observed fails
    unless present in allowlist with a non-empty reason.
    """
    invalid_allowlist = [k for k, v in sorted(allowlist.items()) if not v.get("reason")]
    regressions: list[dict[str, str]] = []
    allowlisted: list[dict[str, str]] = []
    added: list[str] = []

    for feat in sorted(baseline):
        if not baseline[feat]:
            if observed.get(feat) is True:
                added.append(feat)
            continue
        if feat not in observed:
            status = "missing"
        elif not observed[feat]:
            status = "false"
        else:
            continue

        entry = allowlist.get(feat)
        if entry and entry.get("reason"):
            allowlisted.append({"feature": feat, "status": status, "reason": entry["reason"]})
        else:
            regressions.append({"feature": feat, "status": status})

    for feat in sorted(observed):
        if feat not in baseline and observed[feat]:
            added.append(feat)

    return {
        "regressions": regressions,
        "allowlisted": allowlisted,
        "added": added,
        "invalid_allowlist": invalid_allowlist,
        "ok": len(regressions) == 0 and len(invalid_allowlist) == 0,
    }


def write_baseline(
    baseline_path: Path,
    observed: dict[str, bool],
    chromium_version: str = "",
) -> None:
    doc: dict[str, Any] = {
        "schema_version": 1,
        "total": len(observed),
        "supported": sum(1 for v in observed.values() if v),
        "features": {k: bool(observed[k]) for k in sorted(observed)},
    }
    if chromium_version:
        doc["chromium_version"] = chromium_version
    baseline_path.write_text(json.dumps(doc, indent=2) + "\n", encoding="utf-8")


def run_probe(args: argparse.Namespace) -> int:
    disp = args.display or os.environ.get("ECEF_TEST_DISPLAY", ":194")
    build_dir = Path(args.build_dir).resolve()
    baseline_path = Path(args.baseline).resolve()
    allowlist_path = Path(args.allowlist).resolve()

    owns_out = not bool(args.out)
    out_dir = Path(args.out).resolve() if args.out else Path(tempfile.mkdtemp(prefix="ecef-feat-matrix-"))
    out_dir.mkdir(parents=True, exist_ok=True)
    rc = 1
    try:
        rc = _run_probe_impl(args, disp, build_dir, baseline_path, allowlist_path, out_dir)
    finally:
        if owns_out and rc == 0:
            shutil.rmtree(out_dir, ignore_errors=True)
    return rc


def _run_probe_impl(
    args: argparse.Namespace,
    disp: str,
    build_dir: Path,
    baseline_path: Path,
    allowlist_path: Path,
    out_dir: Path,
) -> int:

    srv = FeatureProbeServer(HERE / "probe.html")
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
                vid = sess.create_view(srv.probe_url, console_log=True)
                load_ev = sess.wait_load(vid, timeout=args.timeout)
                if load_ev.get("state") != "succeeded":
                    print(f"FAIL web-feature-matrix: load failed: {load_ev}", file=sys.stderr)
                    return 1

                report = srv.wait_report(timeout=args.timeout)
                if report is None:
                    # Fallback to reading JS variable directly if fetch('/report') raced.
                    try:
                        val = sess.exec_js(vid, "window.__featureMatrixResult || null", timeout=5.0)
                        if isinstance(val, dict) and "features" in val:
                            report = val
                    except Exception:
                        pass

                if report is None:
                    print("FAIL web-feature-matrix: timed out waiting for /report", file=sys.stderr)
                    return 1

                chromium_ver = str(sess.hello_reply.get("chromium", ""))
                (out_dir / "observed.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    finally:
        srv.stop()
    elapsed_ms = int(round((time.monotonic() - t0) * 1000.0))

    observed = extract_feature_map(report)
    supported = sum(1 for v in observed.values() if v)
    ua = str(report.get("userAgent", ""))
    gl_renderer = str(report.get("webglRenderer", ""))
    print(
        f"web-feature-matrix: host_pid={host_pid} elapsed_ms={elapsed_ms} "
        f"chromium={chromium_ver} webgl_renderer={gl_renderer!r} user_agent={ua!r}"
    )
    print(f"web-feature-matrix: probed {len(observed)} features ({supported} supported, {len(observed) - supported} false)")

    if args.update_baseline:
        write_baseline(baseline_path, observed, chromium_version=chromium_ver)
        print(f"web-feature-matrix: updated baseline at {baseline_path}")
        return 0

    if not baseline_path.is_file():
        print(f"FAIL web-feature-matrix: baseline not found: {baseline_path}", file=sys.stderr)
        return 1

    baseline_doc = json.loads(baseline_path.read_text(encoding="utf-8"))
    baseline = extract_feature_map(baseline_doc)
    if not baseline:
        print(
            f"FAIL web-feature-matrix: baseline {baseline_path} is empty (run --update-baseline first)",
            file=sys.stderr,
        )
        return 1

    allow_raw = json.loads(allowlist_path.read_text(encoding="utf-8")) if allowlist_path.is_file() else {}
    allowlist = normalize_allowlist(allow_raw)
    diff = compare_features(observed, baseline, allowlist)

    for item in diff["added"]:
        print(f"INFO web-feature-matrix: newly supported feature: {item}")
    for item in diff["allowlisted"]:
        print(
            f"INFO web-feature-matrix: allowlisted regression {item['feature']} "
            f"({item['status']}): {item['reason']}"
        )
    for bad in diff["invalid_allowlist"]:
        print(f"FAIL web-feature-matrix: allowlist entry {bad!r} missing non-empty reason", file=sys.stderr)
    for reg in diff["regressions"]:
        print(f"FAIL web-feature-matrix: regression {reg['feature']} ({reg['status']})", file=sys.stderr)

    if not diff["ok"]:
        return 1
    print(f"PASS web-feature-matrix: 0 regressions against {len(baseline)} baseline features")
    return 0


def run_self_test() -> int:
    """Offline unit tests for feature-matrix diffing, allowlist, and HTTP server."""
    assert (HERE / "probe.html").is_file(), "missing probe.html"
    assert (HERE / "baseline.json").is_file(), "missing baseline.json"
    assert (HERE / "allowlist.json").is_file(), "missing allowlist.json"

    # 1. Passing diff with newly added feature.
    res = compare_features(
        {"a": True, "b": False, "c": True},
        {"a": True, "b": False},
        {},
    )
    assert res["ok"] is True
    assert res["added"] == ["c"]
    assert res["regressions"] == []

    # 2. Regression (True -> False) and missing feature fail.
    res = compare_features(
        {"a": False},
        {"a": True, "b": True},
        {},
    )
    assert res["ok"] is False
    assert res["regressions"] == [
        {"feature": "a", "status": "false"},
        {"feature": "b", "status": "missing"},
    ]

    # 3. Allowlist with valid reason permits regression.
    allow = normalize_allowlist({"a": {"reason": "removed upstream in M161", "date": "2026-12-24"}})
    res = compare_features({"a": False}, {"a": True}, allow)
    assert res["ok"] is True
    assert len(res["allowlisted"]) == 1

    # 4. Allowlist without reason fails.
    bad_allow = normalize_allowlist({"a": {"reason": "   "}})
    res = compare_features({"a": False}, {"a": True}, bad_allow)
    assert res["ok"] is False
    assert res["invalid_allowlist"] == ["a"]

    # 5. Baseline write + reload round-trip.
    with tempfile.TemporaryDirectory() as td:
        bp = Path(td) / "baseline.json"
        write_baseline(bp, {"z": True, "a": False}, chromium_version="160.0.8195.19")
        loaded = extract_feature_map(json.loads(bp.read_text(encoding="utf-8")))
        assert loaded == {"a": False, "z": True}

    # 6. Local server serves probe.html with COOP/COEP and receives /report.
    srv = FeatureProbeServer(HERE / "probe.html")
    srv.start()
    try:
        with urllib.request.urlopen(srv.probe_url, timeout=5) as r:
            assert r.status == 200
            assert r.headers.get("Cross-Origin-Opener-Policy") == "same-origin"
            assert r.headers.get("Cross-Origin-Embedder-Policy") == "require-corp"
            body = r.read().decode("utf-8")
            assert "Web-Platform Feature Matrix Probe" in body

        req = urllib.request.Request(
            f"http://127.0.0.1:{srv.port}/report",
            data=json.dumps({"features": {"dom.URL": True}}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=5) as r:
            assert r.status == 200
        rep = srv.wait_report(timeout=2.0)
        assert rep is not None and rep["features"]["dom.URL"] is True
    finally:
        srv.stop()

    print("web-feature-matrix self-test: PASS")
    return 0


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Run ecef web-platform feature matrix")
    ap.add_argument("--build-dir", default=str(REPO_DIR / "build"), help="Path to ecef build dir")
    ap.add_argument("--display", default="", help="Allowed GPU X display (default :194)")
    ap.add_argument("--baseline", default=str(HERE / "baseline.json"))
    ap.add_argument("--allowlist", default=str(HERE / "allowlist.json"))
    ap.add_argument("--update-baseline", action="store_true")
    ap.add_argument("--out", default="", help="Output directory for logs/results")
    ap.add_argument("--timeout", type=float, default=30.0)
    ap.add_argument("--self-test", action="store_true")
    args = ap.parse_args(argv)

    if args.self_test:
        return run_self_test()
    return run_probe(args)


if __name__ == "__main__":
    sys.exit(main())
