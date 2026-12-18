#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Hermetic local HTTP fixture server for ecef community/news/dev site tests.

Serves 5 compact GPL-3.0 look-alike fixtures from tests/community/ plus
lightweight JSON/HTML endpoints on 127.0.0.1:0 (zero external network):
  GET /shadow-feed.html    New Reddit pattern (open Shadow DOM, IntersectionObserver)
  GET /dense-tree.html     HN / Old Reddit / LWN pattern (250 links, 150-comment tree)
  GET /qa-code.html        Stack Overflow / GitHub pattern (code blocks, details, AJAX)
  GET /wiki-dense.html     Wikipedia pattern (500+ inline links, lightbox modal)
  GET /virtual-forum.html  Discourse / Mastodon / YT comments (virtualized list, CW)
  GET /story?id=N          Target article page for multi-buffer fan-out checks
  GET /login?next=...      Logged-out vote redirect target
  GET /api/feed?page=N     Infinite-scroll JSON feed batch
  GET /api/comments?...    AJAX comment expansion JSON batch
  GET /api/replies?post=N  Lazy-loaded forum replies JSON batch
  GET /api/search?q=...    Search / autocomplete JSON results
  GET /media/thumb.png     Non-blank PNG embed
  GET /media/clip.webm     Valid VP8 WebM video embed (with Range support)
  GET /health              Health probe returning 'ok'

Prints on stdout (flush=True):
  PORT <port>
  READY
"""

from __future__ import annotations

import argparse
import base64
import html
import http.server
import json
import mimetypes
import posixpath
import socketserver
import struct
import sys
import urllib.parse
import zlib
from pathlib import Path

COMMUNITY_DIR = Path(__file__).resolve().parent

SAMPLE_WEBM = base64.b64decode(
    "GkXfo59ChoEBQveBAULygQRC84EIQoKEd2VibUKHgQJChYECGFOAZwEAAAAAAAJAEU2bdLpN"
    "u4tTq4QVSalmU6yBoU27i1OrhBZUrmtTrIHYTbuMU6uEElTDZ1OsggE0TbuMU6uEHFO7a1Os"
    "ggIq7AEAAAAAAABZAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAVSalmsirX"
    "sYMPQkBNgI1MYXZmNjMuMTYuMTAwV0GNTGF2ZjYzLjE2LjEwMESJiEBywAAAAAAAFlSua9eu"
    "AQAAAAAAAE7XgQFzxYjHPflu2GIgopyBACK1nIN1bmSIgQCGhVZfVlA4g4EBI+ODhAX14QDg"
    "kLCBILqBGJqBAlWwhFW5gQFV7oEA7AEAAAAAAAACAAASVMNn/HNzoGPAgGfImkWjh0VOQ09E"
    "RVJEh41MYXZmNjMuMTYuMTAwc3PWY8CLY8WIxz35bthiIKJnyKFFo4dFTkNPREVSRIeUTGF2"
    "YzYzLjI0LjEwMCBsaWJ2cHhnyKFFo4hEVVJBVElPTkSHkzAwOjAwOjAwLjMwMDAwMDAwMAAf"
    "Q7Z18OeBAKO9gQAAgNACAJ0BKiAAGAAARwiFhYiFhIgCAgJ1qgP4AgghCD0A/v9NEv/8WFfx"
    "YV/FhX/xYV/8/M7txfzmAKOVgQBkALEBAAEQEAAYABhYL/QACHAAo5WBAMgAsQEAARAQABgA"
    "GFgv9AAIcAAcU7trkbuPs4EAt4r3gQHxggG18IED"
)


def _png_chunk(tag: bytes, data: bytes) -> bytes:
    return (
        struct.pack(">I", len(data))
        + tag
        + data
        + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)
    )


def build_sample_png(w: int = 64, h: int = 48) -> bytes:
    """Build a compact non-blank RGB gradient PNG without external dependencies."""
    rows = bytearray()
    for y in range(h):
        rows.append(0)
        for x in range(w):
            rows.extend(((x * 4) & 0xFF, (y * 5) & 0xFF, 160))
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
    idat = zlib.compress(bytes(rows))
    return (
        b"\x89PNG\r\n\x1a\n"
        + _png_chunk(b"IHDR", ihdr)
        + _png_chunk(b"IDAT", idat)
        + _png_chunk(b"IEND", b"")
    )


SAMPLE_PNG = build_sample_png()


class ThreadingHTTP(socketserver.ThreadingMixIn, http.server.HTTPServer):
    allow_reuse_address = True
    daemon_threads = True


class CommunityHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, format: str, *args: object) -> None:
        return

    def _send_bytes(
        self,
        code: int,
        ctype: str,
        body: bytes,
        extra_headers: dict[str, str] | None = None,
    ) -> None:
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        if extra_headers:
            for k, v in extra_headers.items():
                self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def _send_json(self, obj: object) -> None:
        self._send_bytes(
            200,
            "application/json; charset=utf-8",
            json.dumps(obj).encode("utf-8"),
        )

    def _send_video(self) -> None:
        data = SAMPLE_WEBM
        total = len(data)
        rng = self.headers.get("Range")
        if rng and rng.startswith("bytes="):
            spec = rng[6:].split(",", 1)[0].strip()
            parts = spec.split("-", 1)
            start = int(parts[0]) if parts[0] else 0
            end = int(parts[1]) if len(parts) > 1 and parts[1] else total - 1
            start = max(0, min(start, total - 1))
            end = max(start, min(end, total - 1))
            chunk = data[start : end + 1]
            self._send_bytes(
                206,
                "video/webm",
                chunk,
                {
                    "Accept-Ranges": "bytes",
                    "Content-Range": f"bytes {start}-{end}/{total}",
                },
            )
            return
        self._send_bytes(200, "video/webm", data, {"Accept-Ranges": "bytes"})

    def do_HEAD(self) -> None:
        self.do_GET()

    def do_GET(self) -> None:
        parsed = urllib.parse.urlparse(self.path)
        path = posixpath.normpath(urllib.parse.unquote(parsed.path))
        qs = urllib.parse.parse_qs(parsed.query)

        if path == "/health":
            self._send_bytes(200, "text/plain; charset=utf-8", b"ok")
            return

        if path == "/media/thumb.png":
            self._send_bytes(200, "image/png", SAMPLE_PNG)
            return

        if path == "/media/clip.webm":
            self._send_video()
            return

        if path == "/story" or path.startswith("/story/"):
            raw_id = qs.get("id", [path.rsplit("/", 1)[-1] or "1"])[0]
            sid = html.escape(raw_id)
            doc = (
                "<!doctype html>\n"
                "<!-- SPDX-License-Identifier: GPL-3.0-or-later -->\n"
                f"<html lang='en'><head><meta charset='utf-8'>"
                f"<title>Story {sid}: Community Item {sid}</title></head>"
                "<body style='font-family:sans-serif;margin:20px'>"
                f"<h1 id='story-heading'>Story {sid}: Community Item {sid}</h1>"
                f"<p id='story-body'>Hermetic article content for story {sid}. "
                "Verified end-to-end target buffer load.</p>"
                "<p><a id='back-link' href='/dense-tree.html'>Back to front page</a></p>"
                "</body></html>"
            )
            self._send_bytes(200, "text/html; charset=utf-8", doc.encode("utf-8"))
            return

        if path == "/login":
            nxt = html.escape(qs.get("next", ["/"])[0])
            doc = (
                "<!doctype html>\n"
                "<!-- SPDX-License-Identifier: GPL-3.0-or-later -->\n"
                "<html lang='en'><head><meta charset='utf-8'>"
                "<title>Login Required</title></head>"
                "<body style='font-family:sans-serif;margin:20px'>"
                "<h1 id='login-heading'>Sign in to vote or comment</h1>"
                f"<p id='login-next'>Return target: {nxt}</p>"
                "<form id='login-form'>"
                "<input id='login-user' name='user' placeholder='Username'>"
                "<button id='login-submit' type='submit'>Sign in</button>"
                "</form>"
                "<p><a id='login-back' href='/dense-tree.html'>Cancel</a></p>"
                "</body></html>"
            )
            self._send_bytes(200, "text/html; charset=utf-8", doc.encode("utf-8"))
            return

        if path == "/api/feed":
            page = int(qs.get("page", ["2"])[0])
            base = (page - 1) * 5
            items = [
                {
                    "id": base + i,
                    "title": f"Infinite Scroll Post {base + i}: Shadow DOM Feed Item",
                    "sub": "r/emacs",
                    "author": f"user_{base + i}",
                    "score": 100 + base + i,
                    "comments": 12 + i,
                }
                for i in range(1, 6)
            ]
            self._send_json({"page": page, "items": items})
            return

        if path == "/api/comments":
            offset = int(qs.get("offset", ["3"])[0])
            items = [
                {
                    "id": offset + i + 1,
                    "author": f"dev_{offset + i + 1}",
                    "text": f"AJAX-loaded comment #{offset + i + 1} clarifying edge cases.",
                }
                for i in range(4)
            ]
            self._send_json({"items": items})
            return

        if path == "/api/replies":
            post_id = int(qs.get("post", ["0"])[0])
            items = [
                {
                    "id": i + 1,
                    "author": f"replier_{post_id}_{i + 1}",
                    "text": f"Lazy-loaded reply {i + 1} on post #{post_id}.",
                }
                for i in range(3)
            ]
            self._send_json({"post": post_id, "items": items})
            return

        if path == "/api/search":
            q = qs.get("q", [""])[0].strip().lower()
            matches = [
                {"id": i, "title": f"Story {i}: Community Item {i}", "url": f"/story?id={i}"}
                for i in range(1, 251)
                if not q or q in f"story {i} community item {i}"
            ][:10]
            self._send_json({"query": q, "results": matches})
            return

        rel = path.lstrip("/") or "shadow-feed.html"
        target = (COMMUNITY_DIR / rel).resolve()
        if target.parent == COMMUNITY_DIR and target.is_file() and target.suffix in (".html", ".js", ".css"):
            ctype, _ = mimetypes.guess_type(str(target))
            self._send_bytes(200, f"{ctype or 'text/html'}; charset=utf-8", target.read_bytes())
            return

        self._send_bytes(404, "text/plain; charset=utf-8", b"Not Found")


def main() -> int:
    ap = argparse.ArgumentParser(description="Start ecef community HTTP fixture server.")
    ap.add_argument("--port", type=int, default=0)
    args = ap.parse_args()

    srv = ThreadingHTTP(("127.0.0.1", args.port), CommunityHandler)
    port = srv.server_address[1]
    print(f"PORT {port}", flush=True)
    print("READY", flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        srv.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
