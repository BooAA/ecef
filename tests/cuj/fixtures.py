#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Hermetic local HTTP fixtures & test video generator for shared CUJ suite."""

import http.server
import socketserver
import subprocess
import threading
from pathlib import Path


def generate_pattern_video(out_path: Path) -> bool:
    """Generate a 640x360 30fps VP8 WebM with 4 unmistakable solid color quadrants:
    TL=Red(230,20,20), TR=Green(20,220,20), BL=Blue(20,40,230), BR=Yellow(235,230,20).
    """
    filt = (
        "color=c=0xe61414:s=320x180:r=30:d=5[tl];"
        "color=c=0x14dc14:s=320x180:r=30:d=5[tr];"
        "color=c=0x1428e6:s=320x180:r=30:d=5[bl];"
        "color=c=0xebe614:s=320x180:r=30:d=5[br];"
        "[tl][tr]hstack[top];[bl][br]hstack[bot];[top][bot]vstack[v]"
    )
    r = subprocess.run(
        [
            "ffmpeg", "-nostdin", "-y", "-loglevel", "error",
            "-filter_complex", filt, "-map", "[v]",
            "-c:v", "libvpx", "-b:v", "600k", str(out_path),
        ],
        capture_output=True,
    )
    return r.returncode == 0 and out_path.exists()


def write_fixtures(page_dir: Path) -> None:
    page_dir.mkdir(parents=True, exist_ok=True)

    (page_dir / "page1.html").write_text(
        """<!doctype html><html><head><meta charset="utf-8"><title>CUJ Page One</title></head>
<body style="margin:0;padding:24px;font:18px sans-serif;background:#f7f9fc">
  <h1 id="h1">CUJ Page One</h1>
  <p><a id="link2" href="/page2.html" style="display:inline-block;padding:12px 20px;background:#246;color:#fff;text-decoration:none">Go To Page Two</a></p>
  <p>Unique searchable phrase: <b>needle-alpha-42</b> and another <b>needle-alpha-42</b>.</p>
  <p id="drag-src" style="font:24px monospace;user-select:text;padding:8px;background:#fff">DRAGSELECT_TOKEN_99</p>
  <p><input id="txt-in" type="text" style="width:320px;height:40px;font-size:20px" placeholder="type here"></p>
  <p><input id="txt-in2" type="text" style="width:320px;height:40px;font-size:20px" placeholder="paste here"></p>
  <p id="nonce" style="font:12px monospace;color:#666"></p>
  <script>
    window.__nonce = String(Math.random());
    document.getElementById('nonce').textContent = window.__nonce;
    window.__imeEvents = [];
    for (const ev of ['compositionstart', 'compositionupdate', 'compositionend']) {
      document.getElementById('txt-in').addEventListener(ev, e => {
        window.__imeEvents.push(ev + ':' + (e.data || ''));
      });
    }
  </script>
</body></html>"""
    )

    (page_dir / "search.html").write_text(
        """<!doctype html><html><head><meta charset="utf-8"><title>CUJ Search</title></head>
<body style="margin:0;padding:24px;font:18px sans-serif;background:#fff8e1">
  <h1>CUJ Search Results</h1>
  <p id="q-out">none</p>
  <script>
    const p = new URLSearchParams(location.search);
    const q = p.get('q') || '';
    document.getElementById('q-out').textContent = q;
    window.__searchQuery = q;
  </script>
</body></html>"""
    )

    (page_dir / "page2.html").write_text(
        """<!doctype html><html><head><meta charset="utf-8"><title>CUJ Page Two</title></head>
<body style="margin:0;padding:24px;font:18px sans-serif;background:#e8f5e9">
  <h1 id="h2">CUJ Page Two</h1>
  <a id="back1" href="/page1.html">Back Home</a>
</body></html>"""
    )

    # Material / Primer style dropdown menu with window.blur & focusout close semantics
    (page_dir / "menus.html").write_text(
        """<!doctype html><html><head><meta charset="utf-8"><title>CUJ Menus</title></head>
<body style="margin:0;padding:20px;font:16px sans-serif;background:#fff">
  <button id="menu-btn" style="width:240px;height:56px;font-size:18px">New meeting</button>
  <div id="menu-dd" style="display:none;margin-top:8px;border:2px solid #333;padding:8px;width:240px;background:#fafafa">
    <button id="menu-item" style="width:220px;height:52px;font-size:16px">Start an instant meeting</button>
  </div>
  <div style="margin-top:20px">
    <button id="hover-btn" style="width:200px;height:48px">Hover Target</button>
    <span id="hover-out">not-hovered</span>
  </div>
  <script>
    window.__blurs = 0; window.__menuOpen = false; window.__itemClicked = 0; window.__hovered = false;
    const dd = document.getElementById('menu-dd');
    document.getElementById('menu-btn').addEventListener('click', () => {
      dd.style.display = 'block'; window.__menuOpen = true;
    });
    document.getElementById('menu-item').addEventListener('click', () => {
      window.__itemClicked++; dd.style.display = 'none'; window.__menuOpen = false;
    });
    window.addEventListener('blur', () => {
      window.__blurs++; dd.style.display = 'none'; window.__menuOpen = false;
    });
    document.getElementById('hover-btn').addEventListener('mouseover', () => {
      window.__hovered = true; document.getElementById('hover-out').textContent = 'hovered';
    });
  </script>
</body></html>"""
    )

    # Inner scroller + horizontal scroller
    (page_dir / "scroll.html").write_text(
        """<!doctype html><html><head><meta charset="utf-8"><title>CUJ Scroll</title>
<style>
  html,body{margin:0;padding:0;height:100%;overflow:hidden;font:16px sans-serif}
  #wrap{display:flex;height:100vh;width:100vw}
  #left{width:200px;height:100%;overflow-y:auto;background:#eef}
  #main{flex:1;height:100%;overflow:auto;background:#efe}
  .tall{height:4000px;width:3000px;padding:12px}
</style></head><body>
  <div id="wrap">
    <div id="left"><div class="tall">Left Pane</div></div>
    <div id="main"><div class="tall">Main Pane</div></div>
  </div>
</body></html>"""
    )

    # Pickers (<select>, <input type=date>) & File upload / download
    (page_dir / "forms.html").write_text(
        """<!doctype html><html><head><meta charset="utf-8"><title>CUJ Forms</title></head>
<body style="margin:0;padding:20px;font:18px sans-serif">
  <div style="margin-bottom:16px">
    <select id="sel" style="width:200px;height:44px;font-size:18px">
      <option value="alpha">Alpha</option>
      <option value="beta">Beta</option>
      <option value="gamma">Gamma</option>
    </select>
  </div>
  <div style="margin-bottom:16px">
    <input id="dt" type="date" value="2026-01-01" style="width:220px;height:44px;font-size:18px">
  </div>
  <div style="margin-bottom:16px">
    <input id="up" type="file" style="width:260px;height:44px;font-size:16px">
  </div>
  <div>
    <a id="dl" href="/sample.txt" download="cuj-download.txt"
       style="display:inline-block;padding:12px 20px;background:#264;color:#fff">Download File</a>
  </div>
</body></html>"""
    )
    (page_dir / "sample.txt").write_text("ecef-cuj-download-payload-ok\n")

    # Video pattern page (fills viewport for direct X11 pixel sampling)
    (page_dir / "video.html").write_text(
        """<!doctype html><html><head><meta charset="utf-8"><title>CUJ Video</title></head>
<body style="margin:0;background:#000;overflow:hidden">
  <video id="v" src="/pattern.webm" autoplay muted playsinline loop
         style="width:100vw;height:100vh;object-fit:fill;display:block"></video>
  <script>
    window.__vf = 0;
    const v = document.getElementById('v');
    function onF() { window.__vf++; if (v.requestVideoFrameCallback) v.requestVideoFrameCallback(onF); }
    if (v.requestVideoFrameCallback) v.requestVideoFrameCallback(onF);
  </script>
</body></html>"""
    )

    # Audio 440Hz tone page (activated on click for autoplay policy)
    (page_dir / "audio.html").write_text(
        """<!doctype html><html><head><meta charset="utf-8"><title>CUJ Audio</title></head>
<body style="margin:0;background:#112;color:#fff;font:20px sans-serif">
  <button id="play-tone" style="width:100vw;height:100vh;font-size:28px;background:#124;color:#fff;border:0">Start 440Hz Tone</button>
  <script>
    window.__audioRunning = false;
    document.getElementById('play-tone').addEventListener('click', () => {
      if (window.__audioRunning) return;
      const ctx = new AudioContext();
      const osc = ctx.createOscillator();
      const g = ctx.createGain();
      osc.type = 'sine'; osc.frequency.value = 440; g.gain.value = 0.4;
      osc.connect(g); g.connect(ctx.destination);
      osc.start();
      if (ctx.state === 'suspended') ctx.resume();
      window.__audioRunning = true;
    });
  </script>
</body></html>"""
    )

    # Camera + Mic + Screen Share + Notifications + Permissions page
    (page_dir / "media.html").write_text(
        """<!doctype html><html><head><meta charset="utf-8"><title>CUJ Media</title></head>
<body style="margin:0;background:#000">
  <video id="cam" autoplay muted playsinline style="position:fixed;inset:0;width:100vw;height:100vh;object-fit:fill;z-index:1"></video>
  <video id="scr" autoplay muted playsinline style="position:fixed;inset:0;width:100vw;height:100vh;object-fit:fill;z-index:2;display:none"></video>
  <div style="position:fixed;top:0;left:0;z-index:10;display:flex;gap:4px">
    <button id="btn-cam" style="width:110px;height:44px">Cam</button>
    <button id="btn-mic" style="width:110px;height:44px">Mic</button>
    <button id="btn-scr" style="width:110px;height:44px">Screen</button>
    <button id="btn-ntf" style="width:110px;height:44px">Notif</button>
  </div>
  <script>
    window.__cam = 'idle'; window.__camFrames = 0;
    window.__mic = 'idle'; window.__micPeak = 0; window.__mic440 = 0;
    window.__scr = 'idle'; window.__scrW = 0; window.__ntf = 'idle';
    document.getElementById('btn-cam').addEventListener('click', async () => {
      window.__cam = 'pending';
      try {
        const s = await navigator.mediaDevices.getUserMedia({video: true});
        const v = document.getElementById('cam');
        v.srcObject = s; await v.play();
        const cb = () => { window.__camFrames++; if (v.requestVideoFrameCallback) v.requestVideoFrameCallback(cb); };
        if (v.requestVideoFrameCallback) v.requestVideoFrameCallback(cb);
        window.__cam = 'ok';
      } catch (e) { window.__cam = 'err:' + e.name; }
    });
    document.getElementById('btn-mic').addEventListener('click', async () => {
      window.__mic = 'pending';
      try {
        const s = await navigator.mediaDevices.getUserMedia({audio: true});
        const ctx = new AudioContext();
        const src = ctx.createMediaStreamSource(s);
        const an = ctx.createAnalyser(); an.fftSize = 2048;
        src.connect(an);
        const tbuf = new Uint8Array(an.fftSize);
        const fbuf = new Uint8Array(an.frequencyBinCount);
        const bin440 = Math.round(440 * an.fftSize / ctx.sampleRate);
        setTimeout(() => {
          an.getByteTimeDomainData(tbuf);
          an.getByteFrequencyData(fbuf);
          let peak = 0;
          for (let i = 0; i < tbuf.length; i++) peak = Math.max(peak, Math.abs(tbuf[i] - 128));
          let m440 = 0;
          for (let b = Math.max(0, bin440 - 2); b <= Math.min(fbuf.length - 1, bin440 + 2); b++) {
            m440 = Math.max(m440, fbuf[b]);
          }
          window.__micPeak = peak;
          window.__mic440 = m440;
          window.__mic = 'ok';
          s.getTracks().forEach(t => t.stop());
          ctx.close().catch(() => {});
        }, 500);
      } catch (e) { window.__mic = 'err:' + e.name; }
    });
    document.getElementById('btn-scr').addEventListener('click', async () => {
      window.__scr = 'pending';
      try {
        const s = await navigator.mediaDevices.getDisplayMedia({video: true});
        const v = document.getElementById('scr');
        v.style.display = 'block';
        v.srcObject = s;
        await v.play().catch(() => {});
        await new Promise(r => setTimeout(r, 250));
        window.__scrW = v.videoWidth || 0;
        window.__scr = 'ok:' + s.getVideoTracks().length;
        setTimeout(() => { s.getTracks().forEach(t => t.stop()); v.style.display = 'none'; }, 300);
      } catch (e) { window.__scr = 'err:' + e.name; }
    });
    document.getElementById('btn-ntf').addEventListener('click', async () => {
      window.__ntf = 'pending';
      try {
        const p = await Notification.requestPermission();
        if (p === 'granted') {
          new Notification('CUJ Alert', {body: 'Hello from CUJ'});
          window.__ntf = 'granted';
        } else { window.__ntf = 'perm:' + p; }
      } catch (e) { window.__ntf = 'err:' + e.name; }
    });
  </script>
</body></html>"""
    )

    # Fullscreen page
    (page_dir / "fullscreen.html").write_text(
        """<!doctype html><html><head><meta charset="utf-8"><title>CUJ Fullscreen</title>
<style>html,body{margin:0;width:100%;height:100%;background:#102030;overflow:hidden}</style></head>
<body>
  <button id="fs" style="width:100vw;height:100vh;background:#102030;color:#fff;border:0;font-size:28px"
          onclick="document.documentElement.requestFullscreen()">Enter Fullscreen</button>
</body></html>"""
    )

    # OAuth popup + window.close()
    (page_dir / "oauth.html").write_text(
        """<!doctype html><html><head><meta charset="utf-8"><title>CUJ OAuth</title></head>
<body style="margin:0;padding:24px;font:18px sans-serif">
  <button id="oauth-btn" style="width:260px;height:60px;font-size:18px">Sign in with OAuth</button>
  <div id="token">none</div>
  <script>
    window.__oauthToken = null;
    window.addEventListener('message', e => {
      if (e.data && e.data.token) {
        window.__oauthToken = e.data.token;
        document.getElementById('token').textContent = e.data.token;
      }
    });
    document.getElementById('oauth-btn').addEventListener('click', () => {
      window.open('/oauth-popup.html', '_blank', 'width=500,height=400');
    });
  </script>
</body></html>"""
    )

    (page_dir / "oauth-popup.html").write_text(
        """<!doctype html><html><head><meta charset="utf-8"><title>CUJ OAuth Popup</title></head>
<body style="margin:0;background:#eef">
  <button id="auth-ok" style="width:100vw;height:100vh;font-size:24px">Authorize</button>
  <script>
    document.getElementById('auth-ok').addEventListener('click', () => {
      if (window.opener) window.opener.postMessage({token: 'oauth-ok-777'}, '*');
      window.close();
    });
  </script>
</body></html>"""
    )

    # Colored tab pages for tab/buffer switch pixel check
    (page_dir / "tab-red.html").write_text(
        "<!doctype html><html><head><title>Tab Red</title></head>"
        "<body style='margin:0;width:100vw;height:100vh;background:#e02020'></body></html>"
    )
    (page_dir / "tab-blue.html").write_text(
        "<!doctype html><html><head><title>Tab Blue</title></head>"
        "<body style='margin:0;width:100vw;height:100vh;background:#2040e0'></body></html>"
    )

    generate_pattern_video(page_dir / "pattern.webm")


class FixtureServer:
    def __init__(self, page_dir: Path):
        self.page_dir = page_dir

        class H(http.server.SimpleHTTPRequestHandler):
            def __init__(self, *a, **kw):
                super().__init__(*a, directory=str(page_dir), **kw)

            def log_message(self, *a):
                pass

            def end_headers(self):
                self.send_header("Cache-Control", "no-store")
                super().end_headers()

        class S(socketserver.ThreadingMixIn, http.server.HTTPServer):
            allow_reuse_address = True
            daemon_threads = True

            def handle_error(self, request, client_address):
                pass

        self.httpd = S(("127.0.0.1", 0), H)
        self.port = self.httpd.server_address[1]
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self.thread.start()

    @property
    def base_url(self) -> str:
        return f"http://127.0.0.1:{self.port}"

    def stop(self) -> None:
        self.httpd.shutdown()
        self.httpd.server_close()
