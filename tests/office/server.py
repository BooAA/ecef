#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Dual-origin local HTTP + HTTPS fixture server for ecef office/productivity tests.

Starts three servers on 127.0.0.1:0 (all loopback, zero external network):
  1. HTTP server  (http://127.0.0.1:<http_port>)
  2. HTTPS server 1 (https://127.0.0.1:<https_p1>)
  3. HTTPS server 2 (https://localhost:<https_p2>, cross-origin vs 127.0.0.1)

Prints on stdout (flush=True):
  PORTS <http_port> <https_p1> <https_p2>
  SPKI <base64-sha256-spki>
  READY

Endpoints:
  GET  /<static>                  Serve files from tests/office/ (incl. vendor/)
  POST /upload                    Verify multipart or raw upload; return {ok,name,size,sha256}
  GET  /upload/last               Return JSON list of received uploads
  GET  /download/{pdf,xlsx,docx,png} (and /download/sample.{pdf,xlsx,docx,png})
  GET  /fixtures/meta.json        Return expected sizes & SHA-256 of download fixtures
  GET  /oauth-popup               OAuth popup page posting token to window.opener & closing
  GET  /thirdparty-iframe         Partitioned SameSite=None; Secure cookie iframe endpoint
  GET  /health                    Health probe returning 'ok'
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import http.server
import io
import json
import mimetypes
import os
import posixpath
import shutil
import socketserver
import ssl
import struct
import subprocess
import sys
import tempfile
import threading
import urllib.parse
import zipfile
import zlib
from email.parser import BytesParser
from email.policy import default as email_policy
from pathlib import Path

OFFICE_DIR = Path(__file__).resolve().parent


def build_sample_pdf() -> bytes:
    """Build a valid 1-page PDF containing extractable Helvetica text."""
    stream = (
        b"BT\n"
        b"/F1 18 Tf\n"
        b"72 720 Td\n"
        b"(ECEF Drive Sample PDF 2026) Tj\n"
        b"0 -28 Td\n"
        b"(Hermetic Office Fixture Document) Tj\n"
        b"ET\n"
    )
    objs = [
        b"1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n",
        b"2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n",
        (
            b"3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] "
            b"/Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>\nendobj\n"
        ),
        (
            f"4 0 obj\n<< /Length {len(stream)} >>\nstream\n".encode("ascii")
            + stream
            + b"endstream\nendobj\n"
        ),
        b"5 0 obj\n<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>\nendobj\n",
    ]
    out = bytearray(b"%PDF-1.4\n")
    offsets: list[int] = []
    for obj in objs:
        offsets.append(len(out))
        out.extend(obj)
    xref_pos = len(out)
    out.extend(f"xref\n0 {len(objs) + 1}\n0000000000 65535 f \n".encode("ascii"))
    for off in offsets:
        out.extend(f"{off:010d} 00000 n \n".encode("ascii"))
    out.extend(
        (
            f"trailer\n<< /Size {len(objs) + 1} /Root 1 0 R >>\n"
            f"startxref\n{xref_pos}\n%%EOF\n"
        ).encode("ascii")
    )
    return bytes(out)


def build_sample_xlsx() -> bytes:
    """Build a valid minimal OOXML .xlsx archive with values and a SUM formula."""
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        zf.writestr(
            "[Content_Types].xml",
            '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
            '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
            '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
            '<Default Extension="xml" ContentType="application/xml"/>'
            '<Override PartName="/xl/workbook.xml" '
            'ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>'
            '<Override PartName="/xl/worksheets/sheet1.xml" '
            'ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>'
            "</Types>",
        )
        zf.writestr(
            "_rels/.rels",
            '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
            '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
            '<Relationship Id="rId1" '
            'Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" '
            'Target="xl/workbook.xml"/>'
            "</Relationships>",
        )
        zf.writestr(
            "xl/workbook.xml",
            '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
            '<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
            'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">'
            '<sheets><sheet name="Sheet1" sheetId="1" r:id="rId1"/></sheets>'
            "</workbook>",
        )
        zf.writestr(
            "xl/_rels/workbook.xml.rels",
            '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
            '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
            '<Relationship Id="rId1" '
            'Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" '
            'Target="worksheets/sheet1.xml"/>'
            "</Relationships>",
        )
        zf.writestr(
            "xl/worksheets/sheet1.xml",
            '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
            '<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
            "<sheetData>"
            '<row r="1">'
            '<c r="A1"><v>10</v></c>'
            '<c r="B1"><v>20</v></c>'
            '<c r="C1"><f>SUM(A1:B1)</f><v>30</v></c>'
            '<c r="D1" t="inlineStr"><is><t>ECEF Sheet Fixture</t></is></c>'
            "</row>"
            "</sheetData>"
            "</worksheet>",
        )
    return buf.getvalue()


def build_sample_docx() -> bytes:
    """Build a valid minimal OOXML .docx archive containing extractable text."""
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        zf.writestr(
            "[Content_Types].xml",
            '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
            '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
            '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
            '<Default Extension="xml" ContentType="application/xml"/>'
            '<Override PartName="/word/document.xml" '
            'ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>'
            "</Types>",
        )
        zf.writestr(
            "_rels/.rels",
            '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
            '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
            '<Relationship Id="rId1" '
            'Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" '
            'Target="word/document.xml"/>'
            "</Relationships>",
        )
        zf.writestr(
            "word/document.xml",
            '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
            '<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">'
            "<w:body><w:p><w:r><w:t>ECEF Drive Sample DOCX Document</w:t></w:r></w:p></w:body>"
            "</w:document>",
        )
    return buf.getvalue()


def build_sample_png(width: int = 32, height: int = 32) -> bytes:
    """Build a deterministic 32x32 RGBA PNG (left half red, right half blue)."""
    def chunk(tag: bytes, payload: bytes) -> bytes:
        crc = zlib.crc32(tag + payload) & 0xFFFFFFFF
        return struct.pack("!I", len(payload)) + tag + payload + struct.pack("!I", crc)

    raw_rows = bytearray()
    half = width // 2
    for _y in range(height):
        raw_rows.append(0)  # filter type 0
        for x in range(width):
            if x < half:
                raw_rows.extend((255, 0, 0, 255))
            else:
                raw_rows.extend((0, 0, 255, 255))
    ihdr = struct.pack("!IIBBBBB", width, height, 8, 6, 0, 0, 0)
    idat = zlib.compress(bytes(raw_rows), level=6)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", idat) + chunk(b"IEND", b"")


DOWNLOAD_FIXTURES: dict[str, tuple[str, str, bytes]] = {
    "pdf": ("sample.pdf", "application/pdf", build_sample_pdf()),
    "xlsx": (
        "sample.xlsx",
        "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        build_sample_xlsx(),
    ),
    "docx": (
        "sample.docx",
        "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        build_sample_docx(),
    ),
    "png": ("sample.png", "image/png", build_sample_png()),
}

FIXTURE_META = {
    fmt: {
        "filename": fname,
        "size": len(data),
        "sha256": hashlib.sha256(data).hexdigest(),
    }
    for fmt, (fname, _ctype, data) in DOWNLOAD_FIXTURES.items()
}

UPLOAD_LOCK = threading.Lock()
UPLOADS: list[dict[str, object]] = []


def parse_upload(content_type: str, body: bytes, fallback_name: str) -> tuple[str, bytes]:
    """Extract (filename, bytes) from multipart/form-data or raw request body."""
    if "multipart/form-data" in content_type.lower():
        raw_msg = f"Content-Type: {content_type}\r\nMIME-Version: 1.0\r\n\r\n".encode("utf-8") + body
        msg = BytesParser(policy=email_policy).parsebytes(raw_msg)
        if msg.is_multipart():
            for part in msg.iter_parts():
                payload = part.get_payload(decode=True)
                if payload is None:
                    continue
                fname = part.get_filename() or fallback_name
                return fname, payload
    return fallback_name, body


def parse_cookies(raw: str) -> dict[str, str]:
    """Parse HTTP Cookie header into a dict."""
    cookies: dict[str, str] = {}
    for item in raw.split(";"):
        if "=" in item:
            k, v = item.split("=", 1)
            cookies[k.strip()] = v.strip()
    return cookies


class ThreadingHTTP(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


class ThreadingHTTPS(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, server_address: tuple[str, int], handler_cls, ssl_ctx: ssl.SSLContext):
        self.ssl_ctx = ssl_ctx
        super().__init__(server_address, handler_cls)

    def finish_request(self, request, client_address):
        try:
            tls_sock = self.ssl_ctx.wrap_socket(request, server_side=True)
        except OSError:
            return
        super().finish_request(tls_sock, client_address)


class OfficeHandler(http.server.BaseHTTPRequestHandler):
    """HTTP/HTTPS handler serving static office fixtures and verification APIs."""

    protocol_version = "HTTP/1.1"

    def log_message(self, fmt: str, *args) -> None:
        return

    def send_bytes(
        self,
        code: int,
        ctype: str,
        data: bytes,
        extra_headers: list[tuple[str, str]] | None = None,
    ) -> None:
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Cache-Control", "no-store")
        if extra_headers:
            for k, v in extra_headers:
                self.send_header(k, v)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_OPTIONS(self) -> None:
        self.send_bytes(
            204,
            "text/plain",
            b"",
            [
                ("Access-Control-Allow-Origin", "*"),
                ("Access-Control-Allow-Methods", "GET, POST, OPTIONS"),
                ("Access-Control-Allow-Headers", "Content-Type, X-Filename"),
            ],
        )

    def do_GET(self) -> None:
        parsed = urllib.parse.urlparse(self.path)
        path = posixpath.normpath(urllib.parse.unquote(parsed.path))
        qs = urllib.parse.parse_qs(parsed.query)

        if path == "/health":
            self.send_bytes(200, "text/plain; charset=utf-8", b"ok\n")
            return

        if path == "/fixtures/meta.json":
            self.send_bytes(
                200,
                "application/json",
                json.dumps(FIXTURE_META).encode("utf-8"),
            )
            return

        if path == "/upload/last":
            with UPLOAD_LOCK:
                snap = list(UPLOADS)
            self.send_bytes(200, "application/json", json.dumps(snap).encode("utf-8"))
            return

        if path.startswith("/download/"):
            key = path[len("/download/"):]
            if key.startswith("sample."):
                key = key[len("sample."):]
            entry = DOWNLOAD_FIXTURES.get(key)
            if entry is None:
                self.send_bytes(404, "text/plain", b"unknown download format\n")
                return
            fname, ctype, data = entry
            self.send_bytes(
                200,
                ctype,
                data,
                [("Content-Disposition", f'attachment; filename="{fname}"')],
            )
            return

        if path == "/oauth-popup":
            token = (qs.get("token") or ["tok-123"])[0]
            target_origin = (qs.get("origin") or ["*"])[0]
            html = f"""<!doctype html>
<html><head><meta charset="utf-8"><title>OAuth Approve</title>
<style>body{{font-family:sans-serif;margin:20px}}button{{font-size:16px;padding:10px 18px}}</style>
</head><body>
<h1>Authorize App</h1>
<p id="oauth-info">Grant access token <code>{token}</code> to opener.</p>
<button id="approve-btn" type="button">Approve</button>
<script>
document.getElementById('approve-btn').addEventListener('click', function () {{
  if (window.opener) {{
    window.opener.postMessage({{type: 'oauth-token', token: {json.dumps(token)}}}, {json.dumps(target_origin)});
  }}
  window.close();
}});
</script></body></html>""".encode("utf-8")
            self.send_bytes(200, "text/html; charset=utf-8", html)
            return

        if path == "/thirdparty-iframe":
            set_val = (qs.get("set") or [None])[0]
            extra_headers: list[tuple[str, str]] = []
            if set_val is not None:
                extra_headers.append(
                    (
                        "Set-Cookie",
                        f"ecef_tp_cookie={set_val}; Path=/; SameSite=None; Secure; Partitioned",
                    )
                )
            cookies = parse_cookies(self.headers.get("Cookie", ""))
            seen_val = cookies.get("ecef_tp_cookie", "")
            html = f"""<!doctype html>
<html><head><meta charset="utf-8"><title>Third-Party Partitioned Iframe</title></head>
<body>
<div id="tp-status">{seen_val}</div>
<script>
(function () {{
  var serverCookie = {json.dumps(seen_val)};
  var docCookie = document.cookie || '';
  document.getElementById('tp-status').textContent = 'server=' + serverCookie + ';doc=' + docCookie;
  if (window.parent && window.parent !== window) {{
    window.parent.postMessage({{
      type: 'tp-cookie',
      origin: window.location.origin,
      serverCookie: serverCookie,
      documentCookie: docCookie
    }}, '*');
  }}
}})();
</script></body></html>""".encode("utf-8")
            self.send_bytes(200, "text/html; charset=utf-8", html, extra_headers)
            return

        rel = path.lstrip("/") or "drive-app.html"
        target = (OFFICE_DIR / rel).resolve()
        try:
            target.relative_to(OFFICE_DIR.resolve())
        except ValueError:
            self.send_bytes(403, "text/plain", b"forbidden\n")
            return
        if not target.is_file() or target.name == "server.py":
            self.send_bytes(404, "text/plain", b"not found\n")
            return
        ctype, _ = mimetypes.guess_type(str(target))
        if target.suffix == ".js":
            ctype = "application/javascript; charset=utf-8"
        elif target.suffix == ".css":
            ctype = "text/css; charset=utf-8"
        elif target.suffix == ".html":
            ctype = "text/html; charset=utf-8"
        elif not ctype:
            ctype = "application/octet-stream"
        self.send_bytes(200, ctype, target.read_bytes())

    def do_POST(self) -> None:
        parsed = urllib.parse.urlparse(self.path)
        path = posixpath.normpath(urllib.parse.unquote(parsed.path))
        if path != "/upload":
            self.send_bytes(404, "text/plain", b"not found\n")
            return
        length = int(self.headers.get("Content-Length", "0") or "0")
        body = self.rfile.read(length)
        ctype = self.headers.get("Content-Type", "application/octet-stream")
        fallback_name = self.headers.get("X-Filename", "upload.bin")
        fname, data = parse_upload(ctype, body, fallback_name)
        digest = hashlib.sha256(data).hexdigest()
        rec: dict[str, object] = {
            "ok": True,
            "name": fname,
            "size": len(data),
            "sha256": digest,
        }
        with UPLOAD_LOCK:
            UPLOADS.append(rec)
        self.send_bytes(
            200,
            "application/json",
            json.dumps(rec).encode("utf-8"),
            [("Access-Control-Allow-Origin", "*")],
        )


def generate_ephemeral_cert(cert_dir: Path) -> tuple[Path, Path, str]:
    """Create ephemeral self-signed TLS cert with SANs for 127.0.0.1 & localhost."""
    cert_path = cert_dir / "cert.pem"
    key_path = cert_dir / "key.pem"
    ext_path = cert_dir / "ext.cnf"
    ext_path.write_text(
        "[req]\n"
        "distinguished_name=dn\n"
        "x509_extensions=v3_req\n"
        "prompt=no\n"
        "[dn]\n"
        "CN=127.0.0.1\n"
        "[v3_req]\n"
        "subjectAltName=IP:127.0.0.1,DNS:localhost\n",
        encoding="utf-8",
    )
    subprocess.run(
        [
            "openssl",
            "req",
            "-x509",
            "-newkey",
            "rsa:2048",
            "-keyout",
            str(key_path),
            "-out",
            str(cert_path),
            "-days",
            "1",
            "-nodes",
            "-config",
            str(ext_path),
        ],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        check=True,
    )
    pub_der = subprocess.check_output(
        ["openssl", "x509", "-in", str(cert_path), "-pubkey", "-noout"],
        stderr=subprocess.DEVNULL,
    )
    der = subprocess.check_output(
        ["openssl", "pkey", "-pubin", "-outform", "der"],
        input=pub_der,
        stderr=subprocess.DEVNULL,
    )
    spki_b64 = base64.b64encode(hashlib.sha256(der).digest()).decode("ascii")
    return cert_path, key_path, spki_b64


def main() -> int:
    ap = argparse.ArgumentParser(description="Start ecef office HTTP/HTTPS fixture servers.")
    ap.add_argument("--http-port", type=int, default=0)
    ap.add_argument("--https-port1", type=int, default=0)
    ap.add_argument("--https-port2", type=int, default=0)
    args = ap.parse_args()

    cert_tmp = Path(tempfile.mkdtemp(prefix="ecef-office-cert-"))
    try:
        cert_path, key_path, spki_b64 = generate_ephemeral_cert(cert_tmp)
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(certfile=str(cert_path), keyfile=str(key_path))

        http_srv = ThreadingHTTP(("127.0.0.1", args.http_port), OfficeHandler)
        https_srv1 = ThreadingHTTPS(("127.0.0.1", args.https_port1), OfficeHandler, ctx)
        https_srv2 = ThreadingHTTPS(("127.0.0.1", args.https_port2), OfficeHandler, ctx)

        for srv in (http_srv, https_srv1, https_srv2):
            threading.Thread(target=srv.serve_forever, daemon=True).start()

        p_http = http_srv.server_address[1]
        p_s1 = https_srv1.server_address[1]
        p_s2 = https_srv2.server_address[1]
        print(f"PORTS {p_http} {p_s1} {p_s2}", flush=True)
        print(f"SPKI {spki_b64}", flush=True)
        print("READY", flush=True)

        while True:
            threading.Event().wait(3600)
    except KeyboardInterrupt:
        return 0
    finally:
        shutil.rmtree(cert_tmp, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
