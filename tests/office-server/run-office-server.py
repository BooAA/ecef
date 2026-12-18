#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Rootless Podman harness for real office-server E2E tests.

Starts pinned rootless Podman containers (Etherpad, Collabora Online CODE,
OnlyOffice DocumentServer) bound strictly to 127.0.0.1, waits for HTTP health
checks, runs `tests/office-server.el' via `tests/ime-run.sh' (or `run-test.sh'),
and guarantees clean teardown with zero leftover containers.

Usage:
  python3 tests/office-server/run-office-server.py
  python3 tests/office-server/run-office-server.py --apps etherpad --display :191
  python3 tests/office-server/run-office-server.py --self-test
"""

from __future__ import annotations

import argparse
import atexit
import http.server
import io
import json
import os
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
import zipfile
from pathlib import Path
from typing import Any

SCRIPT_DIR = Path(__file__).resolve().parent
TESTS_DIR = SCRIPT_DIR.parent
PROJ_DIR = TESTS_DIR.parent
VERSIONS_MK = TESTS_DIR / "env" / "versions.mk"

SUPPORTED_APPS = ("etherpad", "collabora", "onlyoffice", "cryptpad")
DEFAULT_APPS = ("etherpad", "collabora", "onlyoffice", "cryptpad")

# CryptPad's container runs `npm run build` (~30s) and rejects HTTP on :3000
# unless external config.js/infra.js (CPAD_MAIN_DOMAIN, CPAD_SANDBOX_DOMAIN,
# httpAddress) are supplied; skip cleanly without extra configuration.
CRYPTPAD_SKIP_REASON = (
    "CryptPad image requires custom config.js/infra.js "
    "(CPAD_MAIN_DOMAIN, CPAD_SANDBOX_DOMAIN, httpAddress) and ~30s npm build"
)

_ACTIVE_CONTAINERS: list[str] = []
_CLEANUP_LOCK = threading.Lock()


def parse_versions_mk(path: Path = VERSIONS_MK) -> dict[str, str]:
    """Parse plain `NAME := value` assignments from `tests/env/versions.mk`."""
    pins: dict[str, str] = {}
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or ":=" not in line:
            continue
        name, val = line.split(":=", 1)
        pins[name.strip()] = val.strip()
    return pins


def pick_free_port() -> int:
    """Allocate an ephemeral TCP port bound strictly to 127.0.0.1."""
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def make_blank_docx(initial_text: str = "Initial OnlyOffice Text") -> bytes:
    """Return minimal valid DOCX ZIP bytes for OnlyOffice editing."""
    buf = io.BytesIO()
    content_types = (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
        '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
        '<Default Extension="xml" ContentType="application/xml"/>'
        '<Override PartName="/word/document.xml" '
        'ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>'
        "</Types>"
    )
    rels = (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        '<Relationship Id="rId1" '
        'Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" '
        'Target="word/document.xml"/>'
        "</Relationships>"
    )
    doc_rels = (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"/>'
    )
    doc_xml = (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">'
        f"<w:body><w:p><w:r><w:t>{initial_text}</w:t></w:r></w:p></w:body>"
        "</w:document>"
    )
    with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        zf.writestr("[Content_Types].xml", content_types)
        zf.writestr("_rels/.rels", rels)
        zf.writestr("word/_rels/document.xml.rels", doc_rels)
        zf.writestr("word/document.xml", doc_xml)
    return buf.getvalue()


def inspect_docx(docx_bytes: bytes) -> dict[str, Any]:
    """Extract plain text and bold flag from a DOCX archive."""
    with zipfile.ZipFile(io.BytesIO(docx_bytes), "r") as zf:
        raw_xml = zf.read("word/document.xml")
    root = ET.fromstring(raw_xml)
    text_parts = [el.text for el in root.iter() if el.tag.endswith("}t") and el.text]
    has_bold = any(
        el.tag.endswith("}b") and el.attrib.get("{http://schemas.openxmlformats.org/wordprocessingml/2006/main}val", "1") != "0"
        for el in root.iter()
    )
    return {
        "text": "".join(text_parts),
        "has_bold": has_bold,
    }


def make_blank_odt(initial_text: str = "Initial Collabora Text") -> bytes:
    """Return minimal valid ODT ZIP bytes for Collabora WOPI editing."""
    buf = io.BytesIO()
    manifest = (
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<manifest:manifest xmlns:manifest="urn:oasis:names:tc:opendocument:xmlns:manifest:1.0">'
        '<manifest:file-entry manifest:full-path="/" manifest:media-type="application/vnd.oasis.opendocument.text"/>'
        '<manifest:file-entry manifest:full-path="content.xml" manifest:media-type="text/xml"/>'
        "</manifest:manifest>"
    )
    content = (
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<office:document-content '
        'xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" '
        'xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0" '
        'office:version="1.2">'
        f"<office:body><office:text><text:p>{initial_text}</text:p></office:text></office:body>"
        "</office:document-content>"
    )
    with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        zf.writestr("mimetype", "application/vnd.oasis.opendocument.text", compress_type=zipfile.ZIP_STORED)
        zf.writestr("META-INF/manifest.xml", manifest)
        zf.writestr("content.xml", content)
    return buf.getvalue()


def inspect_odt(odt_bytes: bytes) -> dict[str, Any]:
    """Extract plain text and bold style flag from an ODT archive."""
    with zipfile.ZipFile(io.BytesIO(odt_bytes), "r") as zf:
        raw_xml = zf.read("content.xml")
    root = ET.fromstring(raw_xml)
    text_parts = [el.text for el in root.iter() if el.text]
    has_bold = False
    for el in root.iter():
        for k, v in el.attrib.items():
            if k.endswith("font-weight") and v == "bold":
                has_bold = True
                break
    return {
        "text": "".join(text_parts),
        "has_bold": has_bold,
        "xml": raw_xml.decode("utf-8", "replace"),
    }


class WopiHost:
    """Minimal 127.0.0.1 host serving Collabora WOPI and OnlyOffice DocEditor callbacks."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._files: dict[str, bytes] = {"1": make_blank_odt()}
        self._saves: dict[str, int] = {"1": 0}
        self._versions: dict[str, int] = {"1": 1}
        self._requests: list[str] = []
        self._oo_docx: bytes = make_blank_docx()
        self._oo_saves: int = 0
        self._oo_statuses: list[int] = []
        self.oo_port: int = 0
        self._httpd: http.server.ThreadingHTTPServer | None = None
        self._thread: threading.Thread | None = None
        self.port: int = 0

    def start(self) -> int:
        """Start the local host HTTP server on 127.0.0.1 and return its port."""
        if self._httpd is not None:
            return self.port
        host = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, fmt: str, *args: Any) -> None:
                pass

            def _send_json(self, code: int, obj: Any) -> None:
                body = json.dumps(obj).encode("utf-8")
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def _send_bytes(self, code: int, ctype: str, data: bytes, disp: str | None = None) -> None:
                self.send_response(code)
                self.send_header("Content-Type", ctype)
                self.send_header("Content-Length", str(len(data)))
                if disp:
                    self.send_header("Content-Disposition", disp)
                self.end_headers()
                self.wfile.write(data)

            def do_GET(self) -> None:  # noqa: N802
                parsed = urllib.parse.urlparse(self.path)
                parts = [p for p in parsed.path.split("/") if p]
                qs = urllib.parse.parse_qs(parsed.query)
                if not self.path.startswith(("/test/", "/onlyoffice/status")):
                    with host._lock:
                        host._requests.append(f"GET {parsed.path}")
                if len(parts) == 3 and parts[:2] == ["test", "status"]:
                    fid = parts[2]
                    with host._lock:
                        data = host._files.get(fid)
                        saves = host._saves.get(fid, 0)
                        ver = host._versions.get(fid, 0)
                        reqs = list(host._requests[-12:])
                    if data is None:
                        self.send_error(404)
                        return
                    info = inspect_odt(data)
                    self._send_json(200, {
                        "saves": saves,
                        "version": ver,
                        "size": len(data),
                        "text": info["text"],
                        "has_bold": info["has_bold"],
                        "requests": reqs,
                    })
                    return

                if len(parts) == 3 and parts[:2] == ["test", "download"]:
                    fid = parts[2]
                    with host._lock:
                        data = host._files.get(fid)
                    if data is None:
                        self.send_error(404)
                        return
                    self._send_bytes(
                        200,
                        "application/vnd.oasis.opendocument.text",
                        data,
                        'attachment; filename="ecef-doc.odt"',
                    )
                    return

                if parts == ["onlyoffice", "editor"]:
                    oo_port = host.oo_port
                    h_port = host.port
                    cfg = {
                        "document": {
                            "fileType": "docx",
                            "key": "ecef-oo-1",
                            "title": "ecef-oo.docx",
                            "url": f"http://127.0.0.1:{h_port}/onlyoffice/doc.docx",
                        },
                        "documentType": "word",
                        "editorConfig": {
                            "callbackUrl": f"http://127.0.0.1:{h_port}/onlyoffice/callback",
                            "mode": "edit",
                            "user": {"id": "u1", "name": "ECEF User"},
                            "customization": {"forcesave": True, "autosave": True},
                        },
                    }
                    html = (
                        "<!doctype html><html><head><meta charset='utf-8'>"
                        "<style>html,body,#placeholder{margin:0;width:100%;height:100vh;overflow:hidden;}</style>"
                        f"<script src='http://127.0.0.1:{oo_port}/web-apps/apps/api/documents/api.js'></script>"
                        "</head><body><div id='placeholder'></div><script>"
                        f"window.__ooReady=false;var cfg={json.dumps(cfg)};"
                        "cfg.events={onDocumentReady:function(){window.__ooReady=true;}};"
                        "window.__ooEditor=new DocsAPI.DocEditor('placeholder',cfg);"
                        "</script></body></html>"
                    ).encode("utf-8")
                    self._send_bytes(200, "text/html; charset=utf-8", html)
                    return

                if parts == ["onlyoffice", "doc.docx"]:
                    with host._lock:
                        data = host._oo_docx
                    self._send_bytes(
                        200,
                        "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
                        data,
                    )
                    return

                if parts == ["onlyoffice", "download"]:
                    with host._lock:
                        data = host._oo_docx
                    self._send_bytes(
                        200,
                        "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
                        data,
                        'attachment; filename="ecef-oo.docx"',
                    )
                    return

                if parts == ["onlyoffice", "status"]:
                    with host._lock:
                        data = host._oo_docx
                        saves = host._oo_saves
                        statuses = list(host._oo_statuses[-12:])
                        reqs = list(host._requests[-12:])
                    info = inspect_docx(data)
                    self._send_json(200, {
                        "saves": saves,
                        "size": len(data),
                        "text": info["text"],
                        "has_bold": info["has_bold"],
                        "statuses": statuses,
                        "requests": reqs,
                    })
                    return

                if len(parts) == 3 and parts[:2] == ["wopi", "files"]:
                    fid = parts[2]
                    with host._lock:
                        data = host._files.get(fid)
                        ver = host._versions.get(fid, 1)
                    if data is None:
                        self.send_error(404)
                        return
                    tok = qs.get("access_token", ["u1"])[0]
                    self._send_json(200, {
                        "BaseFileName": f"ecef-{fid}.odt",
                        "Size": len(data),
                        "UserId": f"user-{tok}",
                        "UserFriendlyName": f"User {tok}",
                        "UserCanWrite": True,
                        "UserCanNotWriteRelative": True,
                        "SupportsUpdate": True,
                        "SupportsLocks": True,
                        "Version": str(ver),
                    })
                    return

                if len(parts) == 4 and parts[:2] == ["wopi", "files"] and parts[3] == "contents":
                    fid = parts[2]
                    with host._lock:
                        data = host._files.get(fid)
                    if data is None:
                        self.send_error(404)
                        return
                    self._send_bytes(200, "application/octet-stream", data)
                    return

                self.send_error(404)

            def do_POST(self) -> None:  # noqa: N802
                parsed = urllib.parse.urlparse(self.path)
                parts = [p for p in parsed.path.split("/") if p]
                ovr = self.headers.get("X-WOPI-Override", "")
                with host._lock:
                    host._requests.append(f"POST {parsed.path} {ovr}".strip())
                length = int(self.headers.get("Content-Length", "0") or "0")
                body = self.rfile.read(length) if length > 0 else b""
                if parts == ["onlyoffice", "callback"]:
                    try:
                        payload = json.loads(body.decode("utf-8"))
                    except Exception:
                        payload = {}
                    status = int(payload.get("status", 0) or 0)
                    dl_url = payload.get("url")
                    with host._lock:
                        host._oo_statuses.append(status)
                    if status in (2, 6) and isinstance(dl_url, str) and dl_url:
                        u = urllib.parse.urlparse(dl_url)
                        local_url = urllib.parse.urlunparse(
                            ("http", f"127.0.0.1:{host.oo_port}", u.path, u.params, u.query, u.fragment)
                        )
                        try:
                            with urllib.request.urlopen(local_url, timeout=5.0) as r:
                                saved_bytes = r.read()
                            if saved_bytes[:4] == b"PK\x03\x04":
                                with host._lock:
                                    host._oo_docx = saved_bytes
                                    host._oo_saves += 1
                        except Exception as exc:
                            with host._lock:
                                host._requests.append(f"OO_DL_ERR {exc}")
                    self._send_json(200, {"error": 0})
                    return
                if len(parts) == 4 and parts[:2] == ["wopi", "files"] and parts[3] == "contents":
                    fid = parts[2]
                    with host._lock:
                        if fid not in host._files:
                            self.send_error(404)
                            return
                        host._files[fid] = body
                        host._saves[fid] = host._saves.get(fid, 0) + 1
                        host._versions[fid] = host._versions.get(fid, 1) + 1
                        ver = host._versions[fid]
                    self._send_json(200, {"LastModifiedTime": f"v{ver}"})
                    return
                if len(parts) == 3 and parts[:2] == ["wopi", "files"]:
                    self.send_response(200)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                self.send_error(404)

        self._httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = int(self._httpd.server_address[1])
        self._thread = threading.Thread(target=self._httpd.serve_forever, daemon=True)
        self._thread.start()
        return self.port

    def stop(self) -> None:
        """Shut down the WOPI HTTP server."""
        if self._httpd is not None:
            self._httpd.shutdown()
            self._httpd.server_close()
            self._httpd = None


def wait_http_ok(
    url: str,
    timeout: float,
    container_name: str,
    expect_substr: str | None = None,
) -> None:
    """Poll URL until HTTP 200 (and optional substring) or raise RuntimeError."""
    deadline = time.monotonic() + timeout
    last_err = ""
    while time.monotonic() < deadline:
        exists = subprocess.run(
            ["podman", "container", "exists", container_name],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        )
        if exists.returncode != 0:
            raise RuntimeError(f"container {container_name} exited before becoming ready")
        try:
            with urllib.request.urlopen(url, timeout=2.0) as resp:
                body = resp.read().decode("utf-8", "replace")
                if resp.status == 200 and (expect_substr is None or expect_substr in body):
                    return
                last_err = f"status={resp.status}"
        except Exception as exc:
            last_err = str(exc)
        time.sleep(0.5)
    raise RuntimeError(f"timed out waiting for {url} ({last_err})")


def cleanup_containers(names: list[str] | None = None) -> None:
    """Stop and remove started Podman containers cleanly."""
    with _CLEANUP_LOCK:
        targets = list(names if names is not None else _ACTIVE_CONTAINERS)
        for name in targets:
            subprocess.run(
                ["podman", "rm", "-f", "--time", "2", name],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=False,
            )
            if name in _ACTIVE_CONTAINERS:
                _ACTIVE_CONTAINERS.remove(name)


def list_owned_containers(pid: int) -> list[str]:
    """Return any containers matching `ecef-office-*-<pid>`."""
    res = subprocess.run(
        ["podman", "ps", "-a", "--format", "{{.Names}}"],
        capture_output=True,
        text=True,
        check=False,
    )
    if res.returncode != 0:
        return []
    suffix = f"-{pid}"
    return [
        line.strip()
        for line in res.stdout.splitlines()
        if line.strip().startswith("ecef-office-") and line.strip().endswith(suffix)
    ]


def start_container(name: str, args: list[str]) -> None:
    """Launch a rootless Podman container (`--rm`) and register it for cleanup."""
    if "--privileged" in args or any("0.0.0.0" in a for a in args) or any("host" == a for a in args):
        raise ValueError(f"unsafe container flags rejected: {args}")
    cmd = ["podman", "run", "--rm", "-d", "--name", name, *args]
    with _CLEANUP_LOCK:
        _ACTIVE_CONTAINERS.append(name)
    res = subprocess.run(cmd, capture_output=True, text=True, check=False)
    if res.returncode != 0:
        cleanup_containers([name])
        raise RuntimeError(f"podman run {name} failed: {res.stderr.strip()}")


def start_etherpad(image: str, pid: int) -> dict[str, str]:
    """Start Etherpad container bound to 127.0.0.1 and wait until ready."""
    port = pick_free_port()
    name = f"ecef-office-etherpad-{pid}"
    start_container(name, ["-p", f"127.0.0.1:{port}:9001", image])
    wait_http_ok(f"http://127.0.0.1:{port}/", timeout=45.0, container_name=name)
    return {"ECEF_OFFICE_ETHERPAD_URL": f"http://127.0.0.1:{port}"}


def start_collabora(image: str, pid: int, wopi: WopiHost) -> dict[str, str]:
    """Start Collabora CODE container with local 127.0.0.1 WOPI host."""
    wopi_port = wopi.start()
    port = pick_free_port()
    name = f"ecef-office-collabora-{pid}"
    # WHY: `--network=pasta:-T,<wopi_port>` exposes the host's 127.0.0.1 WOPI port
    # inside the container's loopback without binding 0.0.0.0 or using --net=host.
    start_container(
        name,
        [
            f"--network=pasta:-T,{wopi_port}",
            "-p",
            f"127.0.0.1:{port}:9980",
            "-e",
            "extra_params=--o:ssl.enable=false --o:ssl.termination=false --o:welcome.enable=false --o:storage.wopi.host[0]=127.0.0.1",
            "-e",
            "DONT_GEN_SSL_CERT=1",
            image,
        ],
    )
    disc_url = f"http://127.0.0.1:{port}/hosting/discovery"
    wait_http_ok(disc_url, timeout=45.0, container_name=name, expect_substr="cool.html")
    with urllib.request.urlopen(disc_url, timeout=5.0) as resp:
        disc_xml = resp.read().decode("utf-8", "replace")
    m = re.search(r'urlsrc="https?://[^/]+(/browser/[^"]+/cool\.html\?)', disc_xml)
    if not m:
        raise RuntimeError("could not find cool.html urlsrc in Collabora discovery XML")
    cool_path = m.group(1)
    wopi_src = urllib.parse.quote(f"http://127.0.0.1:{wopi_port}/wopi/files/1", safe="")
    return {
        "ECEF_OFFICE_COLLABORA_URL": f"http://127.0.0.1:{port}{cool_path}WOPISrc={wopi_src}&welcome=0",
        "ECEF_OFFICE_COLLABORA_WOPI_URL": f"http://127.0.0.1:{wopi_port}",
    }


def start_onlyoffice(image: str, pid: int, wopi: WopiHost) -> dict[str, str]:
    """Start OnlyOffice DocumentServer container bound strictly to 127.0.0.1."""
    host_port = wopi.start()
    port = pick_free_port()
    wopi.oo_port = port
    name = f"ecef-office-onlyoffice-{pid}"
    start_container(
        name,
        [
            f"--network=pasta:-T,{host_port}",
            "-p",
            f"127.0.0.1:{port}:80",
            "-e",
            "JWT_ENABLED=false",
            "-e",
            "ALLOW_PRIVATE_IP_ADDRESS=true",
            image,
        ],
    )
    wait_http_ok(
        f"http://127.0.0.1:{port}/healthcheck",
        timeout=60.0,
        container_name=name,
        expect_substr="true",
    )
    wait_http_ok(
        f"http://127.0.0.1:{port}/web-apps/apps/api/documents/api.js",
        timeout=20.0,
        container_name=name,
        expect_substr="DocsAPI",
    )
    return {
        "ECEF_OFFICE_ONLYOFFICE_URL": f"http://127.0.0.1:{host_port}/onlyoffice/editor",
        "ECEF_OFFICE_ONLYOFFICE_API_URL": f"http://127.0.0.1:{host_port}",
    }


def has_fcitx_chewing() -> bool:
    """Return True if fcitx5, fcitx5-chewing, and dbus-run-session are installed."""
    return bool(
        shutil.which("fcitx5")
        and shutil.which("fcitx5-remote")
        and shutil.which("dbus-run-session")
        and Path("/usr/share/fcitx5/inputmethod/chewing.conf").is_file()
    )


def parse_apps(raw_apps: list[str]) -> list[str]:
    """Normalize `--apps` list and validate app names."""
    if not raw_apps:
        return list(DEFAULT_APPS)
    out: list[str] = []
    for item in raw_apps:
        for tok in item.split(","):
            app = tok.strip().lower()
            if not app:
                continue
            if app == "all":
                for d in DEFAULT_APPS:
                    if d not in out:
                        out.append(d)
                continue
            if app not in SUPPORTED_APPS:
                raise ValueError(f"unknown app {app!r}; choose from {', '.join(SUPPORTED_APPS)}")
            if app not in out:
                out.append(app)
    return out or list(DEFAULT_APPS)


def run_self_test() -> int:
    """Fast hermetic self-test of pins, ODT helpers, and WOPI host."""
    pins = parse_versions_mk()
    for key in ("OFFICE_ETHERPAD_IMAGE", "OFFICE_COLLABORA_IMAGE", "OFFICE_ONLYOFFICE_IMAGE"):
        val = pins.get(key, "")
        assert "@sha256:" in val, f"missing @sha256 digest pin for {key}: {val!r}"
    odt = make_blank_odt("SelfTestText")
    info = inspect_odt(odt)
    assert "SelfTestText" in info["text"], info
    assert info["has_bold"] is False
    wopi = WopiHost()
    wport = wopi.start()
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{wport}/test/status/1", timeout=3.0) as r:
            st = json.loads(r.read().decode("utf-8"))
            assert st["saves"] == 0 and "SelfTestText" not in st["text"]
    finally:
        wopi.stop()
    print("office-server self-test: OK")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Run containerized office-server E2E tests via rootless Podman.")
    parser.add_argument(
        "--apps",
        action="append",
        default=[],
        help=f"Comma-separated apps to run (default: all -> {','.join(DEFAULT_APPS)})",
    )
    parser.add_argument("--display", default=None, help="Private GPU X display (e.g. :191)")
    parser.add_argument("--out", default=None, help="Output directory for test logs/results")
    parser.add_argument("--timeout", type=int, default=240, help="Hard test timeout in seconds (default: 240)")
    parser.add_argument("--self-test", action="store_true", help="Run hermetic self-tests without Podman or GPU")
    args = parser.parse_args(argv)

    if args.self_test:
        return run_self_test()

    if not shutil.which("podman"):
        print("SKIP: podman not found; skipping containerized office-server suite")
        return 0

    rootless = subprocess.run(
        ["podman", "info", "--format", "{{.Host.Security.Rootless}}"],
        capture_output=True,
        text=True,
        check=False,
    )
    if rootless.returncode != 0 or rootless.stdout.strip() != "true":
        print(f"SKIP: rootless podman unavailable ({rootless.stderr.strip() or rootless.stdout.strip()})")
        return 0

    apps = parse_apps(args.apps)
    pins = parse_versions_mk()
    pid = os.getpid()
    atexit.register(cleanup_containers)

    def _on_signal(signum: int, _frame: Any) -> None:
        cleanup_containers()
        raise SystemExit(128 + signum)

    signal.signal(signal.SIGTERM, _on_signal)
    signal.signal(signal.SIGINT, _on_signal)

    wopi = WopiHost()
    extra_env: dict[str, str] = {}
    active_apps: list[str] = []
    skipped_notes: list[str] = []

    try:
        for app in apps:
            if app == "etherpad":
                extra_env.update(start_etherpad(pins["OFFICE_ETHERPAD_IMAGE"], pid))
                active_apps.append("etherpad")
            elif app == "collabora":
                try:
                    extra_env.update(start_collabora(pins["OFFICE_COLLABORA_IMAGE"], pid, wopi))
                    active_apps.append("collabora")
                except Exception as exc:
                    msg = f"collabora skipped cleanly: {exc}"
                    print(f"[office-server] {msg}", file=sys.stderr)
                    skipped_notes.append(msg)
                    extra_env["ECEF_OFFICE_COLLABORA_SKIP_REASON"] = str(exc)
            elif app == "onlyoffice":
                try:
                    extra_env.update(start_onlyoffice(pins["OFFICE_ONLYOFFICE_IMAGE"], pid, wopi))
                    active_apps.append("onlyoffice")
                except Exception as exc:
                    msg = f"onlyoffice skipped cleanly: {exc}"
                    print(f"[office-server] {msg}", file=sys.stderr)
                    skipped_notes.append(msg)
                    extra_env["ECEF_OFFICE_ONLYOFFICE_SKIP_REASON"] = str(exc)
            elif app == "cryptpad":
                print(f"[office-server] SKIP cryptpad: {CRYPTPAD_SKIP_REASON}", file=sys.stderr)
                extra_env["ECEF_OFFICE_CRYPTPAD_SKIP_REASON"] = CRYPTPAD_SKIP_REASON
                active_apps.append("cryptpad")

        extra_env["ECEF_OFFICE_APPS"] = ",".join(active_apps)
        extra_env["ECEF_TEST_TIMEOUT"] = str(args.timeout)
        if args.display:
            extra_env["ECEF_TEST_DISPLAY"] = args.display

        out_dir = Path(args.out) if args.out else Path(tempfile.mkdtemp(prefix=f"ecef-office-server-{pid}-"))
        out_dir.mkdir(parents=True, exist_ok=True)
        extra_env["ECEF_TEST_OUT_DIR"] = str(out_dir)

        env = os.environ.copy()
        env.update(extra_env)

        use_ime = has_fcitx_chewing()
        runner = TESTS_DIR / ("ime-run.sh" if use_ime else "run-test.sh")
        print(
            f"[office-server] running {runner.name} office-server "
            f"(apps={','.join(active_apps)}, ime={'chewing' if use_ime else 'absent'})",
            file=sys.stderr,
        )
        proc = subprocess.run(["bash", str(runner), "office-server"], env=env, check=False)
        rc = proc.returncode
    finally:
        cleanup_containers()
        wopi.stop()

    leftover = list_owned_containers(pid)
    if leftover:
        print(f"ERROR: leftover Podman containers after cleanup: {leftover}", file=sys.stderr)
        return 1
    return rc


if __name__ == "__main__":
    raise SystemExit(main())
