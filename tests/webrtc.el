;;; webrtc.el --- Hermetic WebRTC loopback (RTCPeerConnection + DataChannel + media) -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ecef-test-lib)
(declare-function ecef-module-stats "ecef-module" ())

(defvar ecef-test-rtc-dir
  (file-name-as-directory (expand-file-name "webrtc" ecef-test-out-dir)))
(make-directory ecef-test-rtc-dir t)

(defconst ecef-test-rtc-srv-py
  "import http.server, socket, socketserver, struct, sys, threading

def stun_loop(sock):
    while True:
        try:
            data, addr = sock.recvfrom(2048)
        except OSError:
            break
        if len(data) >= 20 and data[0:2] == b'\\x00\\x01' and data[4:8] == b'\\x21\\x12\\xa4\\x42':
            txid = data[8:20]
            ip_int = int.from_bytes(socket.inet_aton(addr[0]), 'big')
            hdr = struct.pack('!HHI12s', 0x0101, 12, 0x2112A442, txid)
            attr = struct.pack('!HHBBHI', 0x0020, 8, 0, 1,
                               addr[1] ^ 0x2112, ip_int ^ 0x2112A442)
            sock.sendto(hdr + attr, addr)

stun = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
stun.bind(('127.0.0.1', 0))
threading.Thread(target=stun_loop, args=(stun,), daemon=True).start()

class Srv(socketserver.ThreadingMixIn, http.server.HTTPServer):
    allow_reuse_address = True
    daemon_threads = True

class H(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *a, **kw): super().__init__(*a, directory=sys.argv[1], **kw)
    def log_message(self, *a): pass
    def end_headers(self):
        self.send_header('Cache-Control', 'no-store')
        super().end_headers()

s = Srv(('127.0.0.1', 0), H)
print('PORTS', s.server_address[1], stun.getsockname()[1], flush=True)
s.serve_forever()
")

(defun ecef-test-rtc-write-pages (stun-port)
  (with-temp-file (expand-file-name "webrtc.html" ecef-test-rtc-dir)
    (insert (format "<!doctype html><html><head><meta charset='utf-8'><title>WebRTC Test</title></head>
<body style='margin:0'>
<canvas id='src' width='160' height='120'></canvas>
<video id='dst' width='160' height='120' autoplay muted playsinline></video>
<script>
window.__freezeCount = 0;
document.addEventListener('freeze', () => { window.__freezeCount++; });

window.startLoopback = async function() {
  const res = {
    pc1: null, pc2: null, dcMsg: null, framesDecoded: 0, rvfc: 0,
    videoWidth: 0, err: null, ready: false,
    bgHideAt: 0, bgEchoTimes: [], bgFrameSamples: []
  };
  window.__rtc = res;
  const canvas = document.getElementById('src');
  const ctx = canvas.getContext('2d');
  const video = document.getElementById('dst');
  let frameN = 0, running = true;
  function draw() {
    if (!running) return;
    frameN++;
    ctx.fillStyle = '#182438';
    ctx.fillRect(0, 0, 160, 120);
    ctx.fillStyle = '#ff6b35';
    ctx.fillRect((frameN * 5) %% 120, 30, 40, 40);
  }
  draw();
  const tickBlob = new Blob(['setInterval(() => postMessage(1), 40);'], {type: 'application/javascript'});
  const tickUrl = URL.createObjectURL(tickBlob);
  const ticker = new Worker(tickUrl);
  let tickN = 0;
  if (video.requestVideoFrameCallback) {
    const onVf = () => { res.rvfc++; if (running) video.requestVideoFrameCallback(onVf); };
    video.requestVideoFrameCallback(onVf);
  }
  let pc1, pc2, dc, stream, bgSeq = 0;
  window.markHide = function() {
    res.bgHideAt = Date.now();
    res.bgEchoTimes = [];
    res.bgFrameSamples = [];
    return res.bgHideAt;
  };
  window.getBgReport = function() {
    const tShow = Date.now();
    const afterFreeze = res.bgEchoTimes.filter(t => t >= res.bgHideAt + 250 && t <= tShow);
    const frameSamples = res.bgFrameSamples.filter(s => s.t >= res.bgHideAt + 200 && s.t <= tShow);
    const minF = frameSamples.length ? frameSamples[0].f : 0;
    const maxF = frameSamples.length ? frameSamples[frameSamples.length - 1].f : 0;
    return {
      hiddenMs: tShow - res.bgHideAt,
      echoCountAfterFreeze: afterFreeze.length,
      frameDeltaWhileHidden: maxF - minF,
      frameSamplesCount: frameSamples.length,
      freezeCount: window.__freezeCount
    };
  };
  window.stopLoopback = function() {
    running = false;
    ticker.terminate();
    URL.revokeObjectURL(tickUrl);
    if (pc1) pc1.close();
    if (pc2) pc2.close();
    if (stream) {
      for (const t of stream.getTracks()) t.stop();
      stream = null;
    }
    if (video) {
      video.pause();
      if (video.srcObject && video.srcObject.getTracks) {
        for (const t of video.srcObject.getTracks()) t.stop();
      }
      video.srcObject = null;
    }
    return true;
  };
  try {
    ticker.onmessage = () => { if (running) draw(); };
    stream = canvas.captureStream(30);
    const cfg = {iceServers: [{urls: 'stun:127.0.0.1:%d'}]};
    pc1 = new RTCPeerConnection(cfg);
    pc2 = new RTCPeerConnection(cfg);
    pc1.onicecandidate = e => { if (e.candidate) pc2.addIceCandidate(e.candidate).catch(() => {}); };
    pc2.onicecandidate = e => { if (e.candidate) pc1.addIceCandidate(e.candidate).catch(() => {}); };
    pc2.ontrack = e => {
      if (!video.srcObject) video.srcObject = new MediaStream();
      video.srcObject.addTrack(e.track);
      video.play().catch(() => {});
    };
    const dcDone = new Promise(resolve => {
      pc2.ondatachannel = ev => {
        ev.channel.onmessage = m => ev.channel.send('echo:' + m.data);
      };
      dc = pc1.createDataChannel('test');
      dc.onopen = () => dc.send('hello-ecef');
      dc.onmessage = m => {
        if (!res.dcMsg) {
          res.dcMsg = m.data;
          resolve();
        } else if (res.bgHideAt > 0) {
          res.bgEchoTimes.push(Date.now());
        }
      };
    });
    for (const t of stream.getTracks()) pc1.addTrack(t, stream);
    const offer = await pc1.createOffer();
    await pc1.setLocalDescription(offer);
    await pc2.setRemoteDescription(offer);
    const answer = await pc2.createAnswer();
    await pc2.setLocalDescription(answer);
    await pc1.setRemoteDescription(answer);

    await Promise.race([dcDone, new Promise((_, rej) => setTimeout(() => rej(new Error('dc timeout')), 10000))]);
    await new Promise(r => setTimeout(r, 1000));

    res.pc1 = pc1.iceConnectionState;
    res.pc2 = pc2.iceConnectionState;
    res.videoWidth = video.videoWidth;
    const stats = await pc2.getStats();
    stats.forEach(s => {
      if (s.type === 'inbound-rtp' && s.kind === 'video') {
        res.framesDecoded = Math.max(res.framesDecoded, s.framesDecoded || 0);
      }
    });
    ticker.onmessage = () => {
      if (!running) return;
      tickN++;
      draw();
      if (res.bgHideAt > 0) {
        if (tickN %% 2 === 0 && dc && dc.readyState === 'open') {
          dc.send('bg-' + (++bgSeq));
        }
        if (tickN %% 3 === 0 && pc2) {
          pc2.getStats().then(st => {
            let fd = 0;
            st.forEach(s => {
              if (s.type === 'inbound-rtp' && s.kind === 'video') {
                fd = Math.max(fd, s.framesDecoded || 0);
              }
            });
            res.bgFrameSamples.push({t: Date.now(), f: fd});
          }).catch(() => {});
        }
      }
    };
    res.ready = true;
  } catch (e) {
    res.err = e.name + ': ' + e.message;
    res.ready = true;
  }
};
</script></body></html>" stun-port)))
  (with-temp-file (expand-file-name "idle.html" ecef-test-rtc-dir)
    (insert "<!doctype html><html><head><meta charset='utf-8'><title>Idle Page</title></head>
<body><h1>Idle</h1>
<script>
window.__freezeCount = 0;
window.__resumeCount = 0;
document.addEventListener('freeze', () => { window.__freezeCount++; });
document.addEventListener('resume', () => { window.__resumeCount++; });
</script></body></html>"))
  (with-temp-file (expand-file-name "display.html" ecef-test-rtc-dir)
    (insert "<!doctype html><html><head><meta charset='utf-8'><title>DisplayMedia Test</title></head>
<body style='margin:0'>
<video id='screen' width='320' height='240' autoplay muted playsinline></video>
<script>
window.__dmStream = null;
window.startDisplayMedia = async function() {
  const res = { done: false, ok: false, errName: null, errMsg: null, frames: 0, width: 0, height: 0 };
  window.__dm = res;
  const video = document.getElementById('screen');
  try {
    const stream = await navigator.mediaDevices.getDisplayMedia({ video: true, audio: false });
    window.__dmStream = stream;
    video.srcObject = stream;
    await video.play().catch(() => {});
    await new Promise((resolve) => {
      let settled = false;
      const finish = () => {
        if (settled) return;
        settled = true;
        res.width = video.videoWidth || 0;
        res.height = video.videoHeight || 0;
        resolve();
      };
      const timer = setTimeout(finish, 5000);
      if (video.requestVideoFrameCallback) {
        const onFrame = () => {
          res.frames++;
          if (res.frames >= 2 && video.videoWidth > 0 && video.videoHeight > 0) {
            clearTimeout(timer);
            finish();
          } else if (!settled) {
            video.requestVideoFrameCallback(onFrame);
          }
        };
        video.requestVideoFrameCallback(onFrame);
      } else {
        const iv = setInterval(() => {
          if (video.readyState >= 2 && video.videoWidth > 0 && video.videoHeight > 0) {
            res.frames++;
            clearInterval(iv);
            clearTimeout(timer);
            finish();
          }
        }, 50);
      }
    });
    res.ok = true;
  } catch (e) {
    res.errName = e && e.name ? e.name : 'Error';
    res.errMsg = e && e.message ? e.message : String(e);
  } finally {
    res.done = true;
  }
};
window.stopDisplayMedia = function() {
  if (window.__dmStream) {
    for (const t of window.__dmStream.getTracks()) t.stop();
    window.__dmStream = null;
  }
  const video = document.getElementById('screen');
  if (video) video.srcObject = null;
  return true;
};
</script></body></html>")))

(defvar ecef-test-rtc--dm-action nil
  "Automated action for `completing-read' during desktop_media tests.")

(defvar ecef-test-rtc--dm-last-choices nil
  "Choices passed to `completing-read' during the last desktop_media prompt.")

(defun ecef-test-rtc--dm-completing-read (orig prompt choices &rest args)
  "Intercept desktop_media picker prompts when `ecef-test-rtc--dm-action' is set."
  (if (and ecef-test-rtc--dm-action
           (stringp prompt)
           (string-match-p "Share screen or window" prompt))
      (progn
        (setq ecef-test-rtc--dm-last-choices choices)
        (pcase ecef-test-rtc--dm-action
          ('cancel (signal 'quit nil))
          ('select-screen
           (or (car (cl-find-if (lambda (c)
                                  (and (consp c)
                                       (string-prefix-p "Screen: " (car c))))
                                choices))
               (caar choices)
               (signal 'quit nil)))
          (_ (apply orig prompt choices args))))
    (apply orig prompt choices args)))

(defvar ecef-test-rtc--dm-perm-prompts 0
  "Count of screen-share `y-or-n-p' permission prompts during desktop_media tests.")

(defun ecef-test-rtc--dm-y-or-n-p (orig prompt)
  "Count and auto-allow screen-share permission prompts during desktop_media tests."
  (if (and ecef-test-rtc--dm-action
           (stringp prompt)
           (string-match-p "wants to use your screen" prompt))
      (progn
        (cl-incf ecef-test-rtc--dm-perm-prompts)
        t)
    (funcall orig prompt)))

(defun ecef-test-rtc-make-host-wrapper (mode real-host flags)
  "Write an executable wrapper script for MODE launching REAL-HOST with FLAGS."
  (let ((path (expand-file-name (format "ecef-host-%s.sh" mode) ecef-test-rtc-dir)))
    (with-temp-file path
      (insert "#!/bin/sh\n")
      (insert (format "export ECEF_CHROMIUM_FLAGS=%s\n"
                      (shell-quote-argument flags)))
      (insert (format "exec %s \"$@\"\n" (shell-quote-argument real-host))))
    (set-file-modes path #o755)
    path))

(defun ecef-test-rtc-proc-env (pid var)
  "Read VAR from /proc/PID/environ, or return nil if unavailable."
  (let ((file (format "/proc/%d/environ" pid))
        (prefix (concat var "=")))
    (when (file-readable-p file)
      (with-temp-buffer
        (set-buffer-multibyte nil)
        (insert-file-contents-literally file)
        (let ((entry (cl-find-if (lambda (s) (string-prefix-p prefix s))
                                 (split-string (buffer-string) "\0" t))))
          (when entry
            (substring entry (length prefix))))))))

(ecef-test-deftest
  (let* ((orig-host ecef-host-program)
         (fast-freeze-host (expand-file-name "fast-freeze-host.sh" ecef-test-rtc-dir))
         (proc (ecef-test-start-proc "python3" "-u" "-c" ecef-test-rtc-srv-py ecef-test-rtc-dir))
         (http-port nil)
         (stun-port nil))
    (with-temp-file fast-freeze-host
      (insert (format "#!/bin/sh\nexport ECEF_FREEZE_DELAY_MS=100\nexec %s \"$@\"\n"
                      (shell-quote-argument orig-host))))
    (set-file-modes fast-freeze-host #o755)
    (setq ecef-host-program fast-freeze-host)
    (push (lambda ()
            (setq ecef-host-program orig-host)
            (when (process-live-p proc) (delete-process proc)))
          ecef-test--cleanup-fns)
    (ecef-test-await
     (with-current-buffer (process-buffer proc)
       (goto-char (point-min))
       (when (re-search-forward "^PORTS \\([0-9]+\\) \\([0-9]+\\)$" nil t)
         (setq http-port (string-to-number (match-string 1))
               stun-port (string-to-number (match-string 2)))
         t))
     10)
    (ecef-test-rtc-write-pages stun-port)
    (let* ((url (format "http://127.0.0.1:%d/webrtc.html" http-port))
           (buf (ecef-test-open url 25))
           (vid (buffer-local-value 'ecef--id buf)))
      (ecef-test-js vid "window.startLoopback(); 1" 0)
      (let ((ready (ecef-test-await (eq (ecef-test-js vid "window.__rtc && window.__rtc.ready" 0) t) 25)))
        (let ((r (ecef-test-js vid "window.__rtc" 0)))
          (ecef-test-report "webrtc-ice-connected"
                           (and ready (listp r) (null (plist-get r :err))
                                (member (plist-get r :pc1) '("connected" "completed"))
                                (member (plist-get r :pc2) '("connected" "completed")))
                           (format "res=%S" r))
          (ecef-test-report "webrtc-datachannel-echo"
                           (and (listp r) (equal (plist-get r :dcMsg) "echo:hello-ecef"))
                           (format "dcMsg=%S" (and (listp r) (plist-get r :dcMsg))))
          (ecef-test-report "webrtc-video-frames"
                           (and (listp r)
                                (> (or (plist-get r :framesDecoded) 0) 5)
                                (> (or (plist-get r :rvfc) 0) 5)
                                (eql (plist-get r :videoWidth) 160))
                           (format "decoded=%S rvfc=%S width=%S"
                                   (and (listp r) (plist-get r :framesDecoded))
                                   (and (listp r) (plist-get r :rvfc))
                                   (and (listp r) (plist-get r :videoWidth)))))
        ;; Hide the active WebRTC buffer for > 600 ms (past the 100 ms freeze timer)
        (ecef-test-js vid "window.markHide()" 0)
        (switch-to-buffer "*scratch*")
        (redisplay t)
        (ecef-test-sleep 0.9)
        (switch-to-buffer buf)
        (redisplay t)
        (ecef-test-sleep 0.1)
        (let ((bg (ecef-test-js vid "window.getBgReport()" 0)))
          (ecef-test-report "webrtc-hidden-no-freeze"
                           (and (listp bg)
                                (>= (or (plist-get bg :echoCountAfterFreeze) 0) 3)
                                (> (or (plist-get bg :frameDeltaWhileHidden) 0) 3)
                                (eql (or (plist-get bg :freezeCount) 0) 0))
                           (format "bg=%S" bg)))
        (ecef-test-js vid "window.stopLoopback()" 0)
        ;; After the call ends, hiding the tab should freeze cleanly
        (switch-to-buffer "*scratch*")
        (redisplay t)
        (ecef-test-sleep 0.5)
        (switch-to-buffer buf)
        (redisplay t)
        (ecef-test-sleep 0.15)
        (let ((fc-after (ecef-test-js vid "window.__freezeCount" 0)))
          (ecef-test-report "webrtc-freezes-after-call-ends"
                           (and (integerp fc-after) (>= fc-after 1))
                           (format "freezeCount=%S" fc-after)))))

    ;; Idle hidden tab still freezes cleanly
    (let* ((idle-url (format "http://127.0.0.1:%d/idle.html" http-port))
           (idle-buf (ecef-test-open idle-url 20))
           (idle-vid (buffer-local-value 'ecef--id idle-buf)))
      (switch-to-buffer "*scratch*")
      (redisplay t)
      (ecef-test-sleep 0.5)
      (switch-to-buffer idle-buf)
      (redisplay t)
      (ecef-test-sleep 0.15)
      (let ((fc (ecef-test-js idle-vid "window.__freezeCount" 0)))
        (ecef-test-report "idle-hidden-tab-freezes"
                         (and (integerp fc) (>= fc 1))
                         (format "freezeCount=%S" fc))))

    ;; Hermetic getDisplayMedia() E2E tests under both PipeWire and X11 flags
    (let ((real-host orig-host)
          (dm-url (format "http://127.0.0.1:%d/display.html" http-port)))
      (advice-add 'completing-read :around #'ecef-test-rtc--dm-completing-read)
      (advice-add 'y-or-n-p :around #'ecef-test-rtc--dm-y-or-n-p)
      (push (lambda ()
              (setq ecef-test-rtc--dm-action nil
                    ecef-host-program real-host)
              (advice-remove 'completing-read #'ecef-test-rtc--dm-completing-read)
              (advice-remove 'y-or-n-p #'ecef-test-rtc--dm-y-or-n-p))
            ecef-test--cleanup-fns)
      (dolist (spec '(("pipewire" . "--disable-software-rasterizer --enable-features=AcceleratedVideoDecodeLinuxGL")
                      ("x11" . "--disable-software-rasterizer --disable-features=WebRTCPipeWireCapturer")))
        (let* ((mode (car spec))
               (flags (cdr spec))
               (wrapper (ecef-test-rtc-make-host-wrapper mode real-host flags)))
          (ecef-test-cleanup-views)
          (setq ecef-host-program wrapper)
          (let* ((dm-buf (ecef-test-open dm-url 25))
                 (dm-vid (buffer-local-value 'ecef--id dm-buf))
                 (host-pid (plist-get (ecef-module-stats) :host-pid))
                 (actual-flags (and (integerp host-pid)
                                    (ecef-test-rtc-proc-env host-pid "ECEF_CHROMIUM_FLAGS")))
                 (env-ok (equal actual-flags flags)))
            (ecef-test-report (format "display-media-%s-env" mode)
                             env-ok
                             (format "pid=%S actual=%S expected=%S" host-pid actual-flags flags))
            ;; 1. Cancel path: picker quit rejects getDisplayMedia() cleanly without y/n prompt
            (setq ecef-permission-memory nil
                  ecef-test-rtc--dm-action 'cancel
                  ecef-test-rtc--dm-last-choices nil
                  ecef-test-rtc--dm-perm-prompts 0)
            (ecef-test-js dm-vid "window.startDisplayMedia(); 1" 0)
            (let* ((done (ecef-test-await (eq (ecef-test-js dm-vid "window.__dm && window.__dm.done" 0) t) 15))
                   (res (ecef-test-js dm-vid "window.__dm" 0)))
              (ecef-test-report (format "display-media-%s-cancel" mode)
                               (and env-ok done (listp res)
                                    (not (plist-get res :ok))
                                    (stringp (plist-get res :errName))
                                    (> (length ecef-test-rtc--dm-last-choices) 0)
                                    (= ecef-test-rtc--dm-perm-prompts 0))
                               (format "res=%S choices=%d perm-prompts=%d"
                                       res (length ecef-test-rtc--dm-last-choices)
                                       ecef-test-rtc--dm-perm-prompts)))
            ;; 2. Select-screen path: live video frames > 0 with NO redundant screen y/n prompt
            (setq ecef-permission-memory nil
                  ecef-test-rtc--dm-action 'select-screen
                  ecef-test-rtc--dm-last-choices nil
                  ecef-test-rtc--dm-perm-prompts 0)
            (ecef-test-js dm-vid "window.startDisplayMedia(); 1" 0)
            (let* ((done (ecef-test-await (eq (ecef-test-js dm-vid "window.__dm && window.__dm.done" 0) t) 20))
                   (res (ecef-test-js dm-vid "window.__dm" 0)))
              (ecef-test-report (format "display-media-%s-select" mode)
                               (and env-ok done (listp res)
                                    (eq (plist-get res :ok) t)
                                    (> (or (plist-get res :frames) 0) 0)
                                    (> (or (plist-get res :width) 0) 0)
                                    (> (or (plist-get res :height) 0) 0)
                                    (= ecef-test-rtc--dm-perm-prompts 0))
                               (format "res=%S choices=%d perm-prompts=%d"
                                       res (length ecef-test-rtc--dm-last-choices)
                                       ecef-test-rtc--dm-perm-prompts)))
            (ecef-test-js dm-vid "window.stopDisplayMedia()" 0))))
      (setq ecef-test-rtc--dm-action nil
            ecef-host-program real-host)
      (advice-remove 'completing-read #'ecef-test-rtc--dm-completing-read)
      (advice-remove 'y-or-n-p #'ecef-test-rtc--dm-y-or-n-p))))
