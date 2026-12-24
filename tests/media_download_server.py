#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Hermetic fixture generator, HTTP server, and /proc cookie-leak auditor
for ecef's media sniffer + HLS/direct downloader E2E tests.

Generates all video/audio/HLS/AES-128 fixtures at runtime with ffmpeg -nostdin
(no binary fixtures in the repository).
"""

import argparse
import http.server
import json
import os
import socketserver
import subprocess
import sys
import threading
import time

COOKIE_NAME = "ecef_media_tok"
COOKIE_VALUE = "ECEF_SECRET_MEDIA_COOKIE_73915"


def run_ffmpeg(args):
    cmd = ["ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-y"] + args
    subprocess.run(cmd, check=True, stdin=subprocess.DEVNULL)


def generate_fixtures(www_dir):
    os.makedirs(www_dir, exist_ok=True)
    gated_dir = os.path.join(www_dir, "gated")
    os.makedirs(gated_dir, exist_ok=True)

    # 1. Master playlist: 720p video-only + 360p video-only + separate audio
    run_ffmpeg([
        "-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30:duration=3",
        "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
        "-g", "30", "-keyint_min", "30", "-sc_threshold", "0",
        "-f", "hls", "-hls_time", "1", "-hls_playlist_type", "vod",
        "-hls_segment_filename", os.path.join(www_dir, "v720_%03d.ts"),
        os.path.join(www_dir, "v720.m3u8"),
    ])
    run_ffmpeg([
        "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30:duration=3",
        "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
        "-g", "30", "-keyint_min", "30", "-sc_threshold", "0",
        "-f", "hls", "-hls_time", "1", "-hls_playlist_type", "vod",
        "-hls_segment_filename", os.path.join(www_dir, "v360_%03d.ts"),
        os.path.join(www_dir, "v360.m3u8"),
    ])
    run_ffmpeg([
        "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=44100:duration=3",
        "-c:a", "aac", "-b:a", "96k",
        "-f", "hls", "-hls_time", "1", "-hls_playlist_type", "vod",
        "-hls_segment_filename", os.path.join(www_dir, "aud_%03d.ts"),
        os.path.join(www_dir, "audio.m3u8"),
    ])
    with open(os.path.join(www_dir, "master.m3u8"), "w", encoding="utf-8") as f:
        f.write(
            "#EXTM3U\n"
            "#EXT-X-VERSION:3\n"
            '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English",LANGUAGE="en",DEFAULT=YES,AUTOSELECT=YES,URI="audio.m3u8"\n'
            '#EXT-X-STREAM-INF:BANDWIDTH=2400000,RESOLUTION=1280x720,CODECS="avc1.64001f",AUDIO="aud"\n'
            "v720.m3u8\n"
            '#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360,CODECS="avc1.4d401e",AUDIO="aud"\n'
            "v360.m3u8\n"
        )

    # 2. AES-128 encrypted VOD stream (video + audio)
    key_path = os.path.join(www_dir, "aes.key")
    key_info = os.path.join(www_dir, "aes.keyinfo")
    with open(key_path, "wb") as f:
        f.write(b"\x10\x21\x32\x43\x54\x65\x76\x87\x98\xa9\xba\xcb\xdc\xed\xfe\x0f")
    with open(key_info, "w", encoding="utf-8") as f:
        f.write(f"aes.key\n{key_path}\n00000000000000000000000000000001\n")
    run_ffmpeg([
        "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30:duration=3",
        "-f", "lavfi", "-i", "sine=frequency=660:sample_rate=44100:duration=3",
        "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
        "-g", "30", "-keyint_min", "30", "-sc_threshold", "0",
        "-c:a", "aac", "-b:a", "96k",
        "-f", "hls", "-hls_time", "1", "-hls_playlist_type", "vod",
        "-hls_key_info_file", key_info,
        "-hls_segment_filename", os.path.join(www_dir, "aes_%03d.ts"),
        os.path.join(www_dir, "aes.m3u8"),
    ])

    # 3. Cookie + Referer gated VOD stream (video + audio)
    run_ffmpeg([
        "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30:duration=3",
        "-f", "lavfi", "-i", "sine=frequency=523:sample_rate=44100:duration=3",
        "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
        "-g", "30", "-keyint_min", "30", "-sc_threshold", "0",
        "-c:a", "aac", "-b:a", "96k",
        "-f", "hls", "-hls_time", "1", "-hls_playlist_type", "vod",
        "-hls_segment_filename", os.path.join(gated_dir, "g_%03d.ts"),
        os.path.join(gated_dir, "gated.m3u8"),
    ])

    # 4. Direct MP4 (2s video + audio)
    run_ffmpeg([
        "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30:duration=2",
        "-f", "lavfi", "-i", "sine=frequency=330:sample_rate=44100:duration=2",
        "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
        "-c:a", "aac", "-b:a", "96k",
        "-movflags", "+faststart",
        os.path.join(www_dir, "direct.mp4"),
    ])

    # 5. Refusal fixtures: live (no #EXT-X-ENDLIST) and SAMPLE-AES DRM
    with open(os.path.join(www_dir, "live.m3u8"), "w", encoding="utf-8") as f:
        f.write(
            "#EXTM3U\n"
            "#EXT-X-VERSION:3\n"
            "#EXT-X-TARGETDURATION:2\n"
            "#EXT-X-MEDIA-SEQUENCE:1\n"
            "#EXTINF:1.0,\n"
            "v360_000.ts\n"
            "#EXTINF:1.0,\n"
            "v360_001.ts\n"
        )
    with open(os.path.join(www_dir, "drm.m3u8"), "w", encoding="utf-8") as f:
        f.write(
            "#EXTM3U\n"
            "#EXT-X-VERSION:5\n"
            "#EXT-X-TARGETDURATION:2\n"
            '#EXT-X-KEY:METHOD=SAMPLE-AES,URI="skd://test-fairplay-asset",KEYFORMAT="com.apple.streamingkeydelivery"\n'
            "#EXTINF:1.0,\n"
            "v360_000.ts\n"
            "#EXT-X-ENDLIST\n"
        )

    # 6. Slow VOD stream (12 segments) for deterministic cancel + cleanup test
    with open(os.path.join(www_dir, "slow.m3u8"), "w", encoding="utf-8") as f:
        f.write("#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:2\n")
        for i in range(12):
            f.write(f"#EXTINF:1.0,\n/slow/seg_{i:03d}.ts\n")
        f.write("#EXT-X-ENDLIST\n")

    # 7. View-close mid-download VOD stream (3 segments with small delay)
    with open(os.path.join(www_dir, "close.m3u8"), "w", encoding="utf-8") as f:
        f.write("#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:2\n")
        for i in range(3):
            f.write(f"#EXTINF:1.0,\n/close/seg_{i:03d}.ts\n")
        f.write("#EXT-X-ENDLIST\n")

    # 8. Server-500 mid-download VOD stream (seg 1 always returns 500)
    with open(os.path.join(www_dir, "err500.m3u8"), "w", encoding="utf-8") as f:
        f.write(
            "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:2\n"
            "#EXTINF:1.0,\n/err500/seg_000.ts\n"
            "#EXTINF:1.0,\n/err500/seg_001.ts\n"
            "#EXTINF:1.0,\n/err500/seg_002.ts\n"
            "#EXT-X-ENDLIST\n"
        )

    # 9. Malicious directive-injection playlist (embedded CR in IV trying to read /etc/passwd)
    with open(os.path.join(www_dir, "inject.m3u8"), "wb") as f:
        f.write(
            b"#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:2\n"
            b'#EXT-X-KEY:METHOD=AES-128,URI="aes.key",IV="0x01\r#EXTINF:1,\r/etc/passwd"\n'
            b"#EXTINF:1.0,\nv360_000.ts\n#EXT-X-ENDLIST\n"
        )

    # 10. Transient retry + concurrency-cap + byte-accounting VOD stream (6 segments)
    with open(os.path.join(www_dir, "retry-ok.m3u8"), "w", encoding="utf-8") as f:
        f.write("#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:2\n")
        for i in range(6):
            f.write(f"#EXTINF:1.0,\n/retry-ok/seg_{i:03d}.ts\n")
        f.write("#EXT-X-ENDLIST\n")


class CookieAuditor(threading.Thread):
    """Continuously scans /proc/*/cmdline and /proc/*/environ for COOKIE_VALUE."""

    def __init__(self):
        super().__init__(daemon=True)
        self.stop_event = threading.Event()
        self.lock = threading.Lock()
        self.leaks = []
        self.scans = 0
        self.my_pid = str(os.getpid())
        self.needle = COOKIE_VALUE.encode("ascii")

    def run(self):
        while not self.stop_event.is_set():
            try:
                for name in os.listdir("/proc"):
                    if not name.isdigit() or name == self.my_pid:
                        continue
                    for fname in ("cmdline", "environ"):
                        path = f"/proc/{name}/{fname}"
                        try:
                            with open(path, "rb") as fp:
                                raw = fp.read()
                        except OSError:
                            continue
                        if self.needle in raw:
                            cmd = ""
                            try:
                                with open(f"/proc/{name}/cmdline", "rb") as cp:
                                    cmd = cp.read().replace(b"\x00", b" ").decode("utf-8", "replace")
                            except OSError:
                                pass
                            with self.lock:
                                if len(self.leaks) < 20:
                                    self.leaks.append({"pid": name, "where": fname, "cmd": cmd[:200]})
                with self.lock:
                    self.scans += 1
            except OSError:
                pass
            time.sleep(0.02)

    def report(self):
        with self.lock:
            return {"scans": self.scans, "leaks": list(self.leaks)}


def make_handler(www_dir, auditor):
    err500_hits = {"count": 0}
    err500_lock = threading.Lock()
    retry_state = {"seg0_hits": 0, "in_flight": 0, "max_concurrent": 0, "expected_bytes": 0}
    retry_lock = threading.Lock()

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def _send_bytes(self, code, ctype, data, extra_headers=None):
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Cache-Control", "no-store")
            if extra_headers:
                for k, v in extra_headers:
                    self.send_header(k, v)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def _send_file(self, path, ctype, extra_headers=None):
            if not os.path.isfile(path):
                self._send_bytes(404, "text/plain", b"not found")
                return
            with open(path, "rb") as f:
                data = f.read()
            self._send_bytes(200, ctype, data, extra_headers)

        def _has_cookie(self):
            raw = self.headers.get("Cookie", "")
            for part in raw.split(";"):
                kv = part.strip().split("=", 1)
                if len(kv) == 2 and kv[0].strip() == COOKIE_NAME and kv[1].strip() == COOKIE_VALUE:
                    return True
            return False

        def do_GET(self):
            path = self.path.split("?", 1)[0]

            if path == "/cookie-audit":
                body = json.dumps(auditor.report()).encode("utf-8")
                self._send_bytes(200, "application/json", body)
                return

            if path == "/err500-stats":
                with err500_lock:
                    body = json.dumps({"hits": err500_hits["count"]}).encode("utf-8")
                self._send_bytes(200, "application/json", body)
                return

            if path == "/retry-ok-stats":
                with retry_lock:
                    body = json.dumps({
                        "seg0_hits": retry_state["seg0_hits"],
                        "max_concurrent": retry_state["max_concurrent"],
                        "expected_bytes": retry_state["expected_bytes"],
                    }).encode("utf-8")
                self._send_bytes(200, "application/json", body)
                return

            if path == "/page-master.html":
                html = (
                    "<!doctype html><html><head><meta charset='utf-8'>"
                    "<title>Master Stream</title></head><body>"
                    "<video id='v' src='/direct.mp4' muted playsinline></video>"
                    "<script>"
                    "window.__loaded = false;"
                    "const b = URL.createObjectURL(new Blob(['x'], {type:'video/mp4'}));"
                    "Promise.all(["
                    "  fetch('/master.m3u8').then(r => r.text()),"
                    "  fetch('/v720_000.ts').then(r => r.arrayBuffer()),"
                    "  fetch('/direct.mp4').then(r => r.arrayBuffer()),"
                    "  fetch(b).then(r => r.arrayBuffer())"
                    "]).then(() => { window.__loaded = true; });"
                    "</script></body></html>"
                ).encode("utf-8")
                self._send_bytes(200, "text/html; charset=utf-8", html)
                return

            if path == "/page-aes.html":
                html = (
                    "<!doctype html><html><head><meta charset='utf-8'>"
                    "<title>AES Encrypted</title></head><body>"
                    "<script>"
                    "window.__loaded = false;"
                    "fetch('/aes.m3u8').then(r => r.text()).then(() => { window.__loaded = true; });"
                    "</script></body></html>"
                ).encode("utf-8")
                self._send_bytes(200, "text/html; charset=utf-8", html)
                return

            if path == "/gated.html":
                html = (
                    "<!doctype html><html><head><meta charset='utf-8'>"
                    "<title>Gated Stream</title></head><body>"
                    "<script>"
                    "window.__loaded = false;"
                    "fetch('/gated/gated.m3u8').then(r => r.text()).then(() => { window.__loaded = true; });"
                    "</script></body></html>"
                ).encode("utf-8")
                self._send_bytes(
                    200,
                    "text/html; charset=utf-8",
                    html,
                    [("Set-Cookie", f"{COOKIE_NAME}={COOKIE_VALUE}; Path=/")],
                )
                return

            if path == "/page-refusals.html":
                html = (
                    "<!doctype html><html><head><meta charset='utf-8'>"
                    "<title>Refusal Cases</title></head><body>"
                    "<script>"
                    "window.__loaded = false;"
                    "Promise.all(["
                    "  fetch('/live.m3u8').then(r => r.text()),"
                    "  fetch('/drm.m3u8').then(r => r.text()),"
                    "  fetch('/inject.m3u8').then(r => r.text())"
                    "]).then(() => { window.__loaded = true; });"
                    "</script></body></html>"
                ).encode("utf-8")
                self._send_bytes(200, "text/html; charset=utf-8", html)
                return

            if path == "/page-slow.html":
                html = (
                    "<!doctype html><html><head><meta charset='utf-8'>"
                    "<title>Slow Stream</title></head><body>"
                    "<script>"
                    "window.__loaded = false;"
                    "fetch('/slow.m3u8').then(r => r.text()).then(() => { window.__loaded = true; });"
                    "</script></body></html>"
                ).encode("utf-8")
                self._send_bytes(200, "text/html; charset=utf-8", html)
                return

            if path == "/page-close.html":
                html = (
                    "<!doctype html><html><head><meta charset='utf-8'>"
                    "<title>Close Mid Stream</title></head><body>"
                    "<script>"
                    "window.__loaded = false;"
                    "fetch('/close.m3u8').then(r => r.text()).then(() => { window.__loaded = true; });"
                    "</script></body></html>"
                ).encode("utf-8")
                self._send_bytes(200, "text/html; charset=utf-8", html)
                return

            if path == "/page-err500.html":
                html = (
                    "<!doctype html><html><head><meta charset='utf-8'>"
                    "<title>Server Error Stream</title></head><body>"
                    "<script>"
                    "window.__loaded = false;"
                    "fetch('/err500.m3u8').then(r => r.text()).then(() => { window.__loaded = true; });"
                    "</script></body></html>"
                ).encode("utf-8")
                self._send_bytes(200, "text/html; charset=utf-8", html)
                return

            if path == "/page-retry-ok.html":
                html = (
                    "<!doctype html><html><head><meta charset='utf-8'>"
                    "<title>Transient Retry Stream</title></head><body>"
                    "<script>"
                    "window.__loaded = false;"
                    "fetch('/retry-ok.m3u8').then(r => r.text()).then(() => { window.__loaded = true; });"
                    "</script></body></html>"
                ).encode("utf-8")
                self._send_bytes(200, "text/html; charset=utf-8", html)
                return

            # Cookie + Referer gated endpoints
            if path.startswith("/gated/"):
                ref = self.headers.get("Referer", "")
                if not self._has_cookie() or "/gated.html" not in ref:
                    self._send_bytes(403, "text/plain", b"forbidden: missing cookie or referer")
                    return
                rel = os.path.basename(path)
                ctype = "application/vnd.apple.mpegurl" if rel.endswith(".m3u8") else "video/mp2t"
                self._send_file(os.path.join(www_dir, "gated", rel), ctype)
                return

            # Slow segments for cancel test
            if path.startswith("/slow/seg_") and path.endswith(".ts"):
                time.sleep(0.35)
                self._send_file(os.path.join(www_dir, "v360_000.ts"), "video/mp2t")
                return

            # View-close mid-download segments (small delay so kill-buffer lands mid-flight)
            if path.startswith("/close/seg_") and path.endswith(".ts"):
                idx = int(path.rsplit("_", 1)[1].split(".")[0]) % 3
                time.sleep(0.25)
                self._send_file(os.path.join(www_dir, f"v360_{idx:03d}.ts"), "video/mp2t")
                return

            # Server 500 mid-download test (seg_001 always returns HTTP 500)
            if path.startswith("/err500/seg_") and path.endswith(".ts"):
                if path.endswith("seg_001.ts"):
                    with err500_lock:
                        err500_hits["count"] += 1
                    self._send_bytes(500, "text/plain", b"simulated segment 500")
                    return
                self._send_file(os.path.join(www_dir, "v360_000.ts"), "video/mp2t")
                return

            # Transient 503 retry + concurrency cap + partial-byte subtraction test
            if path.startswith("/retry-ok/seg_") and path.endswith(".ts"):
                idx = int(path.rsplit("_", 1)[1].split(".")[0]) % 3
                with retry_lock:
                    retry_state["in_flight"] += 1
                    if retry_state["in_flight"] > retry_state["max_concurrent"]:
                        retry_state["max_concurrent"] = retry_state["in_flight"]
                try:
                    time.sleep(0.12)
                    if path.endswith("seg_000.ts"):
                        with retry_lock:
                            retry_state["seg0_hits"] += 1
                            hit_n = retry_state["seg0_hits"]
                        if hit_n == 1:
                            # Send a 4 KiB error body so partial-byte subtraction is exercised.
                            self._send_bytes(503, "text/plain", b"X" * 4096)
                            return
                    seg_file = os.path.join(www_dir, f"v360_{idx:03d}.ts")
                    with open(seg_file, "rb") as sf:
                        data = sf.read()
                    with retry_lock:
                        retry_state["expected_bytes"] += len(data)
                    self._send_bytes(200, "video/mp2t", data)
                finally:
                    with retry_lock:
                        retry_state["in_flight"] -= 1
                return

            # Static files in www_dir
            rel = os.path.basename(path)
            if rel.endswith(".m3u8"):
                self._send_file(os.path.join(www_dir, rel), "application/vnd.apple.mpegurl")
                return
            if rel.endswith(".ts"):
                self._send_file(os.path.join(www_dir, rel), "video/mp2t")
                return
            if rel.endswith(".key"):
                self._send_file(os.path.join(www_dir, rel), "application/octet-stream")
                return
            if rel.endswith(".mp4"):
                self._send_file(os.path.join(www_dir, rel), "video/mp4")
                return

            self._send_bytes(404, "text/plain", b"not found")

    return Handler


class ThreadedServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--www-dir", required=True)
    ap.add_argument("--port-file", required=True)
    args = ap.parse_args()

    generate_fixtures(args.www_dir)
    auditor = CookieAuditor()
    auditor.start()

    srv = ThreadedServer(("127.0.0.1", 0), make_handler(args.www_dir, auditor))
    port = srv.server_address[1]
    with open(args.port_file, "w", encoding="utf-8") as f:
        f.write(f"{port}\n")
    try:
        srv.serve_forever()
    finally:
        auditor.stop_event.set()


if __name__ == "__main__":
    main()
