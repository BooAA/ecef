;;; screen-share-source.el --- Screen-share source selection & pixel verification -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Verifies getDisplayMedia() screen-share source selection and pixel content:
;;  Case A (share-window-red-only):
;;    Display /red ("ECEF_RED_WIN") and /blue ("ECEF_BLUE_WIN") side-by-side
;;    with /share, select "Window: ...ECEF_RED_WIN...", verify live window-sized
;;    frames with redPct >= 75% and bluePct <= 2%.
;;  Case B (share-entire-screen):
;;    Select "Screen: ...", verify live screen-sized frames containing both
;;    red (redPct >= 10%) and blue (bluePct >= 10%).
;;  Case C (share-continues-when-hidden):
;;    With entire-screen share active, switch sharer buffer to /green and wait
;;    past ECEF_FREEZE_DELAY_MS (5s by default, or >300s when
;;    ECEF_SCREENSHARE_FULL_FREEZE=1), verifying frameCount keeps advancing,
;;    readyState === "live", freezeCount == 0, and greenPct rises; then switch
;;    to a plain Emacs buffer and verify frameCount keeps advancing and
;;    greenPct drops.

;;; Code:

(require 'ecef-test-lib)
(require 'cl-lib)
(require 'json)

(defvar exwm--id)
(defvar ecef-permission-memory)
(declare-function exwm-layout-set-fullscreen "exwm-layout" (&optional id))

(defvar ecef-test-sss-dir
  (file-name-as-directory (expand-file-name "screen-share-source" ecef-test-out-dir)))
(make-directory ecef-test-sss-dir t)

(defconst ecef-test-sss--srv-py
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
    def __init__(self, *a, **kw):
        super().__init__(*a, directory=sys.argv[1], **kw)
    def log_message(self, *a):
        pass
    def end_headers(self):
        self.send_header('Cache-Control', 'no-store')
        super().end_headers()
    def do_GET(self):
        if self.path in ('/red', '/blue', '/green', '/share'):
            self.path = self.path + '.html'
        super().do_GET()

s = Srv(('127.0.0.1', 0), H)
print('PORTS', s.server_address[1], stun.getsockname()[1], flush=True)
s.serve_forever()
")

(defun ecef-test-sss--write-pages (stun-port)
  "Write /red, /blue, /green, and /share fixture pages using STUN-PORT."
  (dolist (spec '(("red.html"   "ECEF_RED_WIN"   "#ff0000")
                  ("blue.html"  "ECEF_BLUE_WIN"  "#0000ff")
                  ("green.html" "ECEF_GREEN_WIN" "#00ff00")))
    (with-temp-file (expand-file-name (nth 0 spec) ecef-test-sss-dir)
      (insert (format "<!doctype html><html><head><meta charset='utf-8'><title>%s</title>
<style>html,body{margin:0;padding:0;width:100vw;height:100vh;overflow:hidden;background:%s;}</style>
</head><body></body></html>"
                      (nth 1 spec) (nth 2 spec)))))
  (with-temp-file (expand-file-name "share.html" ecef-test-sss-dir)
    (insert (format "<!doctype html><html><head><meta charset='utf-8'><title>ECEF_SHARE_WIN</title>
<style>
html,body{margin:0;padding:0;width:100vw;height:100vh;overflow:hidden;background:#303030;color:#ddd;font:12px monospace;}
#dst{width:160px;height:120px;display:block;background:#202020;}
</style></head><body>
<video id='dst' autoplay muted playsinline></video>
<canvas id='probe' width='160' height='120' style='display:none;'></canvas>
<script>
window.__freezeCount = 0;
document.addEventListener('freeze', () => { window.__freezeCount++; });

(function() {
  const video = document.getElementById('dst');
  const canvas = document.getElementById('probe');
  const ctx = canvas.getContext('2d', { willReadFrequently: true });
  let pc1 = null, pc2 = null, stream = null, srcTrack = null, rxTrack = null;
  let rvfcCount = 0, decodedCount = 0, running = false;
  let ticker = null, tickUrl = null;

  function onVideoFrame() {
    rvfcCount++;
    if (running && video.requestVideoFrameCallback) {
      video.requestVideoFrameCallback(onVideoFrame);
    }
  }

  window.stopShare = function() {
    running = false;
    if (ticker) { try { ticker.terminate(); } catch (e) {} ticker = null; }
    if (tickUrl) { try { URL.revokeObjectURL(tickUrl); } catch (e) {} tickUrl = null; }
    if (pc1) { try { pc1.close(); } catch (e) {} pc1 = null; }
    if (pc2) { try { pc2.close(); } catch (e) {} pc2 = null; }
    if (stream) {
      try { for (const t of stream.getTracks()) t.stop(); } catch (e) {}
      stream = null;
    }
    if (video) {
      try { video.pause(); } catch (e) {}
      if (video.srcObject && video.srcObject.getTracks) {
        try { for (const t of video.srcObject.getTracks()) t.stop(); } catch (e) {}
      }
      video.srcObject = null;
    }
    srcTrack = null;
    rxTrack = null;
    return true;
  };

  window.startShare = async function() {
    window.stopShare();
    rvfcCount = 0;
    decodedCount = 0;
    const res = { done: false, ok: false, ready: false, err: null };
    window.__share = res;
    try {
      stream = await navigator.mediaDevices.getDisplayMedia({ video: true, audio: false });
      srcTrack = stream.getVideoTracks()[0] || null;
      const cfg = { iceServers: [{ urls: 'stun:127.0.0.1:%d' }] };
      pc1 = new RTCPeerConnection(cfg);
      pc2 = new RTCPeerConnection(cfg);
      pc1.onicecandidate = e => { if (e.candidate && pc2) pc2.addIceCandidate(e.candidate).catch(() => {}); };
      pc2.onicecandidate = e => { if (e.candidate && pc1) pc1.addIceCandidate(e.candidate).catch(() => {}); };
      pc2.ontrack = e => {
        rxTrack = e.track;
        if (!video.srcObject) video.srcObject = new MediaStream();
        video.srcObject.addTrack(e.track);
        video.play().catch(() => {});
      };
      for (const t of stream.getTracks()) pc1.addTrack(t, stream);
      const offer = await pc1.createOffer();
      await pc1.setLocalDescription(offer);
      await pc2.setRemoteDescription(offer);
      const answer = await pc2.createAnswer();
      await pc2.setLocalDescription(answer);
      await pc1.setRemoteDescription(answer);

      running = true;
      if (video.requestVideoFrameCallback) {
        video.requestVideoFrameCallback(onVideoFrame);
      }
      const blob = new Blob(['setInterval(() => postMessage(1), 80);'], { type: 'application/javascript' });
      tickUrl = URL.createObjectURL(blob);
      ticker = new Worker(tickUrl);
      ticker.onmessage = () => {
        if (!running || !pc2) return;
        pc2.getStats().then(st => {
          st.forEach(s => {
            if (s.type === 'inbound-rtp' && s.kind === 'video') {
              decodedCount = Math.max(decodedCount, s.framesDecoded || 0);
            }
          });
        }).catch(() => {});
      };

      const deadline = Date.now() + 15000;
      while (Date.now() < deadline) {
        if (video.videoWidth > 0 && video.videoHeight > 0 && Math.max(rvfcCount, decodedCount) >= 2) {
          break;
        }
        await new Promise(r => setTimeout(r, 50));
      }
      res.ok = true;
      res.ready = true;
    } catch (e) {
      res.err = (e && e.name ? e.name : 'Error') + ': ' + (e && e.message ? e.message : String(e));
    } finally {
      res.done = true;
    }
  };

  window.__shareStats = function() {
    const W = canvas.width, H = canvas.height;
    const vw = video.videoWidth || 0;
    const vh = video.videoHeight || 0;
    const pbq = video.getVideoPlaybackQuality ? video.getVideoPlaybackQuality() : null;
    const pbFrames = pbq ? (pbq.totalVideoFrames || 0) : 0;
    const frameCount = Math.max(rvfcCount, decodedCount, pbFrames);
    const readyState = srcTrack ? srcTrack.readyState : 'none';
    const rxReadyState = rxTrack ? rxTrack.readyState : 'none';
    const iceState = pc2 ? pc2.iceConnectionState : 'none';
    const st = srcTrack && srcTrack.getSettings ? srcTrack.getSettings() : null;
    let red = 0, blue = 0, green = 0, other = 0;
    let sr = 0, sg = 0, sb = 0;
    const total = W * H;
    if (vw > 0 && vh > 0 && video.readyState >= 2) {
      ctx.drawImage(video, 0, 0, W, H);
      const data = ctx.getImageData(0, 0, W, H).data;
      for (let i = 0; i < data.length; i += 4) {
        const r = data[i], g = data[i + 1], b = data[i + 2];
        sr += r; sg += g; sb += b;
        if (r >= 160 && (r - g) >= 90 && (r - b) >= 90) red++;
        else if (b >= 160 && (b - r) >= 90 && (b - g) >= 90) blue++;
        else if (g >= 160 && (g - r) >= 90 && (g - b) >= 90) green++;
        else other++;
      }
    } else {
      other = total;
    }
    const pct = n => Math.round((n * 10000) / total) / 100;
    return {
      readyState: readyState,
      rxReadyState: rxReadyState,
      iceState: iceState,
      videoWidth: vw,
      videoHeight: vh,
      frameCount: frameCount,
      rvfcCount: rvfcCount,
      decodedCount: decodedCount,
      pbFrames: pbFrames,
      redPct: pct(red),
      bluePct: pct(blue),
      greenPct: pct(green),
      otherPct: pct(other),
      meanR: Math.round((sr / total) * 10) / 10,
      meanG: Math.round((sg / total) * 10) / 10,
      meanB: Math.round((sb / total) * 10) / 10,
      freezeCount: window.__freezeCount,
      displaySurface: st && st.displaySurface ? st.displaySurface : '',
      srcWidth: st && st.width ? st.width : 0,
      srcHeight: st && st.height ? st.height : 0
    };
  };
})();
</script></body></html>" stun-port)))
)

(defvar ecef-test-sss--dm-mode nil
  "Picker mode: nil, `window-red', or `screen'.")

(defvar ecef-test-sss--last-data nil
  "Last raw `desktop_media' payload plist passed to `ecef--handle-desktop-media'.")

(defvar ecef-test-sss--last-choices nil
  "Last choices alist passed to `completing-read'.")

(defvar ecef-test-sss--last-selected nil
  "Last label chosen in `completing-read'.")

(defun ecef-test-sss--record-dm-data (_view-id _serial _buf data)
  "Record raw `:screens' and `:windows' DATA from `desktop_media' IPC."
  (setq ecef-test-sss--last-data data)
  (ecef-test-log "desktop_media data: screens=%S windows=%S"
                 (plist-get data :screens)
                 (plist-get data :windows)))

(defun ecef-test-sss--completing-read (orig prompt choices &rest args)
  "Select requested screen or window choice for `desktop_media' prompts."
  (if (and ecef-test-sss--dm-mode
           (stringp prompt)
           (string-match-p "Share screen or window" prompt))
      (progn
        (setq ecef-test-sss--last-choices choices)
        (let* ((wl-portal (plist-get ecef-test-sss--last-data :wayland_portal))
               (match
                (pcase ecef-test-sss--dm-mode
                  ('window-red
                   (or (car (cl-find-if
                             (lambda (c)
                               (and (consp c)
                                    (string-prefix-p "Window: " (car c))
                                    (string-match-p "ECEF_RED_WIN" (car c))))
                             choices))
                       (and wl-portal
                            (car (cl-find-if
                                  (lambda (c)
                                    (and (consp c)
                                         (string-prefix-p "Window (" (car c))))
                                  choices)))))
                  ('screen
                   (or (car (cl-find-if
                             (lambda (c)
                               (and (consp c)
                                    (string-prefix-p "Screen: " (car c))))
                             choices))
                       (and wl-portal
                            (car (cl-find-if
                                  (lambda (c)
                                    (and (consp c)
                                         (string-prefix-p "Screen (" (car c))))
                                  choices)))))
                  (_ nil))))
          (setq ecef-test-sss--last-selected match)
          (ecef-test-log "desktop_media picker (%S): choices=%S selected=%S"
                         ecef-test-sss--dm-mode (mapcar #'car choices) match)
          (if match
              match
            (signal 'quit nil))))
    (apply orig prompt choices args)))

(defun ecef-test-sss--y-or-n-p (orig prompt)
  "Auto-allow screen permission prompts if one ever fires."
  (if (and ecef-test-sss--dm-mode
           (stringp prompt)
           (string-match-p "wants to use your screen" prompt))
      t
    (funcall orig prompt)))

(defun ecef-test-sss--exwm-p ()
  "Return non-nil when running inside EXWM."
  (and (equal (getenv "ECEF_TEST_EXWM") "1")
       (bound-and-true-p exwm--connection)))

(defun ecef-test-sss--view-geom (buf)
  "Return (W . H) of BUF's embedded or EXWM window."
  (let* ((exwm-p (ecef-test-sss--exwm-p))
         (xid (if exwm-p
                  (buffer-local-value 'exwm--id buf)
                (buffer-local-value 'ecef--xid buf)))
         (info (and (integerp xid) (ecef-test-x-info xid))))
    (cons (or (plist-get info :w) 0)
          (or (plist-get info :h) 0))))

(defun ecef-test-sss--make-plain-buffer ()
  "Create a plain Emacs buffer with high-contrast bright background/text."
  (let ((buf (get-buffer-create "*ecef-screen-share-plain*")))
    (with-current-buffer buf
      (erase-buffer)
      (dotimes (i 40)
        (insert (format "PLAIN EMACS BUFFER LINE %02d — WHITE BACKGROUND NO GREEN\n" i)))
      (goto-char (point-min))
      (face-remap-add-relative 'default :background "#ffffff" :foreground "#000000"))
    buf))

(ecef-test-deftest
  (let* ((full-freeze (equal (getenv "ECEF_SCREENSHARE_FULL_FREEZE") "1"))
         (freeze-ms (if full-freeze 300000 5000))
         (freeze-wait (if full-freeze 305.0 8.0))
         (orig-host ecef-host-program)
         (freeze-host (expand-file-name "sss-freeze-host.sh" ecef-test-sss-dir))
         (proc (ecef-test-start-proc "python3" "-u" "-c" ecef-test-sss--srv-py ecef-test-sss-dir))
         (http-port nil)
         (stun-port nil)
         (extra-frames nil))
    (with-temp-file freeze-host
      (insert (format "#!/bin/sh\nexport ECEF_FREEZE_DELAY_MS=%d\nexec %s \"$@\"\n"
                      freeze-ms (shell-quote-argument orig-host))))
    (set-file-modes freeze-host #o755)
    (setq ecef-host-program freeze-host)
    (advice-add 'ecef--handle-desktop-media :before #'ecef-test-sss--record-dm-data)
    (advice-add 'completing-read :around #'ecef-test-sss--completing-read)
    (advice-add 'y-or-n-p :around #'ecef-test-sss--y-or-n-p)
    (push (lambda ()
            (setq ecef-test-sss--dm-mode nil
                  ecef-host-program orig-host)
            (advice-remove 'ecef--handle-desktop-media #'ecef-test-sss--record-dm-data)
            (advice-remove 'completing-read #'ecef-test-sss--completing-read)
            (advice-remove 'y-or-n-p #'ecef-test-sss--y-or-n-p)
            (dolist (f extra-frames)
              (when (frame-live-p f) (ignore-errors (delete-frame f))))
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
    (ecef-test-sss--write-pages stun-port)

    (let* ((base (format "http://127.0.0.1:%d" http-port))
           (sw (display-pixel-width))
           (sh (display-pixel-height))
           (exwm-p (ecef-test-sss--exwm-p))
           (red-buf nil)
           (blue-buf nil)
           (share-buf nil)
           (red-frame nil)
           (blue-frame nil)
           (share-frame (selected-frame)))
      (if exwm-p
          ;; EXWM: 3 side-by-side windows inside the root frame (each ecef buffer is a top-level X11 window).
          (let* ((w1 (selected-window))
                 (w2 (split-window-right))
                 (w3 (progn (select-window w2) (split-window-right))))
            (balance-windows)
            (select-window w1)
            (setq red-buf (ecef-test-open (concat base "/red") 25))
            (select-window w2)
            (setq blue-buf (ecef-test-open (concat base "/blue") 25))
            (select-window w3)
            (setq share-buf (ecef-test-open (concat base "/share") 25))
            (when (window-live-p w1) (set-window-buffer w1 red-buf))
            (when (window-live-p w2) (set-window-buffer w2 blue-buf))
            (when (window-live-p w3) (set-window-buffer w3 share-buf))
            (select-window w3)
            (redisplay t)
            (ecef-test-await-geom (buffer-local-value 'ecef--xid red-buf) w1 8)
            (ecef-test-await-geom (buffer-local-value 'ecef--xid blue-buf) w2 8)
            (ecef-test-await-geom (buffer-local-value 'ecef--xid share-buf) w3 8))
        ;; Reparent X11 (xfwm4 / Xwayland): 3 side-by-side Emacs frames so each top-level
        ;; window in _NET_CLIENT_LIST carries its own title (ECEF_RED_WIN, ECEF_BLUE_WIN, ECEF_SHARE_WIN).
        (let* ((fw (max 260 (/ (- sw 40) 3)))
               (fh (max 300 (- sh 120))))
          (setq red-frame share-frame)
          (set-frame-position red-frame 0 0)
          (set-frame-size red-frame fw fh t)
          (setq blue-frame (make-frame))
          (set-frame-position blue-frame (+ fw 10) 0)
          (set-frame-size blue-frame fw fh t)
          (setq share-frame (make-frame))
          (set-frame-position share-frame (+ (* 2 fw) 20) 0)
          (set-frame-size share-frame fw fh t)
          (setq extra-frames (list red-frame blue-frame))
          (select-frame-set-input-focus red-frame)
          (setq red-buf (ecef-test-open (concat base "/red") 25))
          (select-frame-set-input-focus blue-frame)
          (setq blue-buf (ecef-test-open (concat base "/blue") 25))
          (select-frame-set-input-focus share-frame)
          (setq share-buf (ecef-test-open (concat base "/share") 25))
          (redisplay t)
          (ecef-test-await-geom (buffer-local-value 'ecef--xid red-buf)
                                (frame-selected-window red-frame) 8)
          (ecef-test-await-geom (buffer-local-value 'ecef--xid blue-buf)
                                (frame-selected-window blue-frame) 8)
          (ecef-test-await-geom (buffer-local-value 'ecef--xid share-buf)
                                (frame-selected-window share-frame) 8)))

      ;; Wait for titles to settle so _NET_WM_NAME reflects ECEF_RED_WIN / ECEF_BLUE_WIN.
      (ecef-test-await
       (and (equal (buffer-local-value 'ecef--title red-buf) "ECEF_RED_WIN")
            (equal (buffer-local-value 'ecef--title blue-buf) "ECEF_BLUE_WIN")
            (equal (buffer-local-value 'ecef--title share-buf) "ECEF_SHARE_WIN"))
       10)
      (ecef-test-sleep 0.4)

      (let* ((share-vid (buffer-local-value 'ecef--id share-buf))
             (red-geom (ecef-test-sss--view-geom red-buf))
             (red-w (car red-geom))
             (red-h (cdr red-geom)))
        (ecef-test-log "screen=%dx%d red-geom=%dx%d exwm=%S" sw sh red-w red-h (and exwm-p t))

        ;; Case A: share-window-red-only
        (setq ecef-permission-memory nil
              ecef-test-sss--dm-mode 'window-red
              ecef-test-sss--last-data nil
              ecef-test-sss--last-choices nil
              ecef-test-sss--last-selected nil)
        (ecef-test-js share-vid "window.startShare(); 1" 0)
        (let* ((done (ecef-test-await
                      (eq (ecef-test-js share-vid "window.__share && window.__share.done" 0) t)
                      20))
               (sh-res (ecef-test-js share-vid "window.__share" 0))
               (_ (ecef-test-sleep 0.5))
               (st (ecef-test-js share-vid "window.__shareStats()" 0 10))
               (rs (and (listp st) (plist-get st :readyState)))
               (vw (and (listp st) (or (plist-get st :videoWidth) 0)))
               (vh (and (listp st) (or (plist-get st :videoHeight) 0)))
               (fc (and (listp st) (or (plist-get st :frameCount) 0)))
               (rp (and (listp st) (or (plist-get st :redPct) 0)))
               (bp (and (listp st) (or (plist-get st :bluePct) 0)))
               (gp (and (listp st) (or (plist-get st :greenPct) 0)))
               (op (and (listp st) (or (plist-get st :otherPct) 0)))
               (wl-portal (eq (plist-get ecef-test-sss--last-data :wayland_portal) t))
               (win-sized (and (> vw 0) (> vh 0)
                               (or (< vw (- sw 40)) (< vh (- sh 40)))
                               (<= vw (+ red-w 80))))
               (ok-a (and done
                          (listp sh-res) (eq (plist-get sh-res :ok) t)
                          (stringp ecef-test-sss--last-selected)
                          (equal rs "live")
                          (> fc 0)
                          (if wl-portal
                              (= (length ecef-test-sss--last-choices) 2)
                            (and win-sized (>= rp 75.0) (<= bp 2.0))))))
          (ecef-test-report
           "share-window-red-only"
           ok-a
           (format "selected=%S screens=%S windows=%S res=%S dims=%dx%d screen=%dx%d redWin=%dx%d frames=%d ready=%s red=%.2f%% blue=%.2f%% green=%.2f%% other=%.2f%% mean=(%S,%S,%S)"
                   ecef-test-sss--last-selected
                   (plist-get ecef-test-sss--last-data :screens)
                   (plist-get ecef-test-sss--last-data :windows)
                   sh-res vw vh sw sh red-w red-h fc rs rp bp gp op
                   (and (listp st) (plist-get st :meanR))
                   (and (listp st) (plist-get st :meanG))
                   (and (listp st) (plist-get st :meanB))))
          (ecef-test-js share-vid "window.stopShare()" 0))

        ;; Case B: share-entire-screen
        (setq ecef-permission-memory nil
              ecef-test-sss--dm-mode 'screen
              ecef-test-sss--last-data nil
              ecef-test-sss--last-choices nil
              ecef-test-sss--last-selected nil)
        (ecef-test-js share-vid "window.startShare(); 1" 0)
        (let* ((done (ecef-test-await
                      (eq (ecef-test-js share-vid "window.__share && window.__share.done" 0) t)
                      20))
               (sh-res (ecef-test-js share-vid "window.__share" 0))
               (_ (ecef-test-sleep 0.6))
               (st (ecef-test-js share-vid "window.__shareStats()" 0 10))
               (rs (and (listp st) (plist-get st :readyState)))
               (vw (and (listp st) (or (plist-get st :videoWidth) 0)))
               (vh (and (listp st) (or (plist-get st :videoHeight) 0)))
               (fc (and (listp st) (or (plist-get st :frameCount) 0)))
               (rp (and (listp st) (or (plist-get st :redPct) 0)))
               (bp (and (listp st) (or (plist-get st :bluePct) 0)))
               (gp (and (listp st) (or (plist-get st :greenPct) 0)))
               (op (and (listp st) (or (plist-get st :otherPct) 0)))
               (src-w (and (listp st) (or (plist-get st :srcWidth) 0)))
               (src-h (and (listp st) (or (plist-get st :srcHeight) 0)))
               (wl-portal-b (plist-get ecef-test-sss--last-data :wayland_portal))
               (unscaled-screen (and (>= vw (- sw 4)) (<= vw (+ sw 4))
                                     (>= vh (- sh 4)) (<= vh (+ sh 4))))
               ;; Under Wayland portal capture (e.g. GNOME Shell 1280x1024 monitor with
               ;; 1280x976 Xwayland workarea), WebRTC preserves the monitor aspect ratio
               ;; while fitting the requested height (1220x976, 5:4 = 1280:1024).
               (portal-scaled (and wl-portal-b
                                   (> vw 0) (> vh 0)
                                   (<= (abs (- vh sh)) 2)
                                   (let* ((ref-w (if (and (> src-w 0) (> src-h 0)) src-w sw))
                                          (ref-h (if (and (> src-w 0) (> src-h 0)) src-h sh))
                                          (got-ar (/ (float vw) (float vh)))
                                          (ref-ar (/ (float ref-w) (float ref-h))))
                                     (<= (abs (- got-ar ref-ar)) (* 0.01 ref-ar)))))
               (screen-sized (or unscaled-screen portal-scaled))
               (ok-b (and done
                          (listp sh-res) (eq (plist-get sh-res :ok) t)
                          (stringp ecef-test-sss--last-selected)
                          (equal rs "live")
                          (> fc 0)
                          screen-sized
                          (>= rp 10.0)
                          (>= bp 10.0))))
          (ecef-test-report
           "share-entire-screen"
           ok-b
           (format "selected=%S dims=%dx%d screen=%dx%d frames=%d ready=%s red=%.2f%% blue=%.2f%% green=%.2f%% other=%.2f%% mean=(%S,%S,%S)"
                   ecef-test-sss--last-selected vw vh sw sh fc rs rp bp gp op
                   (and (listp st) (plist-get st :meanR))
                   (and (listp st) (plist-get st :meanG))
                   (and (listp st) (plist-get st :meanB))))

          ;; Case C: share-continues-when-hidden (keep entire-screen share active)
          (let ((plain-buf (ecef-test-sss--make-plain-buffer))
                (green-buf nil))
            ;; Give full screen to the sharer window's frame/pane before hiding it behind /green.
            (unless exwm-p
              (dolist (f extra-frames)
                (when (frame-live-p f) (delete-frame f)))
              (setq extra-frames nil)
              (when (buffer-live-p red-buf) (ignore-errors (kill-buffer red-buf)))
              (when (buffer-live-p blue-buf) (ignore-errors (kill-buffer blue-buf)))
              (select-frame-set-input-focus share-frame)
              (set-frame-position share-frame 0 0)
              (set-frame-size share-frame sw sh t))
            (when exwm-p
              (when-let* ((swin (get-buffer-window share-buf)))
                (select-window swin))
              (delete-other-windows)
              (when (buffer-live-p red-buf) (ignore-errors (kill-buffer red-buf)))
              (when (buffer-live-p blue-buf) (ignore-errors (kill-buffer blue-buf))))
            (switch-to-buffer share-buf)
            (redisplay t)
            (ecef-test-sleep 0.25)
            (let* ((st0 (ecef-test-js share-vid "window.__shareStats()" 0 10))
                   (f0 (and (listp st0) (or (plist-get st0 :frameCount) 0)))
                   (g0 (and (listp st0) (or (plist-get st0 :greenPct) 0))))
              ;; 1) Switch sharer away to /green and wait past freeze delay.
              (setq green-buf (ecef-test-open (concat base "/green") 25))
              (switch-to-buffer green-buf)
              (redisplay t)
              (ecef-test-await-geom (buffer-local-value 'ecef--xid green-buf)
                                    (selected-window) 8)
              (ecef-test-await
               (equal (buffer-local-value 'ecef--title green-buf) "ECEF_GREEN_WIN")
               8)
              (ecef-test-sleep freeze-wait)
              (let* ((stg1 (ecef-test-js share-vid "window.__shareStats()" 0 10))
                     (_ (ecef-test-sleep 0.5))
                     (stg2 (ecef-test-js share-vid "window.__shareStats()" 0 10))
                     (fg1 (and (listp stg1) (or (plist-get stg1 :frameCount) 0)))
                     (fg2 (and (listp stg2) (or (plist-get stg2 :frameCount) 0)))
                     (rsg (and (listp stg2) (plist-get stg2 :readyState)))
                     (gg (and (listp stg2) (or (plist-get stg2 :greenPct) 0)))
                     (fcnt-g (and (listp stg2) (or (plist-get stg2 :freezeCount) 0))))
                ;; 2) Switch from /green to plain Emacs buffer.
                (switch-to-buffer plain-buf)
                (redisplay t)
                (ecef-test-sleep 1.0)
                (let* ((stp1 (ecef-test-js share-vid "window.__shareStats()" 0 10))
                       (_ (ecef-test-sleep 0.5))
                       (stp2 (ecef-test-js share-vid "window.__shareStats()" 0 10))
                       (fp1 (and (listp stp1) (or (plist-get stp1 :frameCount) 0)))
                       (fp2 (and (listp stp2) (or (plist-get stp2 :frameCount) 0)))
                       (rsp (and (listp stp2) (plist-get stp2 :readyState)))
                       (gp-after (and (listp stp2) (or (plist-get stp2 :greenPct) 0)))
                       (fcnt-p (and (listp stp2) (or (plist-get stp2 :freezeCount) 0)))
                       (ok-c (and (equal rsg "live")
                                  (equal rsp "live")
                                  (> fg1 f0)
                                  (> fg2 fg1)
                                  (> fp1 fg2)
                                  (> fp2 fp1)
                                  (= fcnt-g 0)
                                  (= fcnt-p 0)
                                  (>= gg 50.0)
                                  (> gg (+ g0 30.0))
                                  (<= gp-after 10.0)
                                  (< gp-after (- gg 30.0)))))
                  (ecef-test-report
                   "share-continues-when-hidden"
                   ok-c
                   (format "freeze_ms=%d wait=%.1fs frames=%d->%d->%d->%d->%d ready=(%s,%s) green=%.2f%%->%.2f%%->%.2f%% freezeCount=(%d,%d) plain_mean=(%S,%S,%S)"
                           freeze-ms freeze-wait f0 fg1 fg2 fp1 fp2 rsg rsp g0 gg gp-after fcnt-g fcnt-p
                           (and (listp stp2) (plist-get stp2 :meanR))
                           (and (listp stp2) (plist-get stp2 :meanG))
                           (and (listp stp2) (plist-get stp2 :meanB))))))))
          (ecef-test-js share-vid "window.stopShare()" 0))))))

;;; screen-share-source.el ends here
