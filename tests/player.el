;;; player.el --- Hermetic GPU E2E suite for ecef-player -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ecef contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Hermetic GPU E2E test suite for `ecef-player.el' + `ecef-player.html'.
;; Runs on EWM (pwayl & PGTK) via `tests/ewm-player.sh', and on X11 reparent
;; and EXWM via `tests/run-test.sh player'.
;;
;; Verifies:
;;  (a) MP4/H.264 and WebM/VP9 playback: readyState >= 2, currentTime advances,
;;      videoWidth/Height match, requestVideoFrameCallback frames advance, and
;;      decoded pixel verification (X11 screenshot on X11, compositor PPM on EWM).
;;  (b) Path edge cases: directory and filename with spaces, Unicode, and `#'.
;;  (c) Real keyboard events in insert mode (xdotool on X11/EXWM,
;;      ewm-headless-key on EWM): SPC, Right, Left, Down, Up, m, ], [, f
;;      (fullscreen enter + exit), plus Lisp `ecef-player-command'.
;;  (d) Subtitles: sibling .srt and .vtt -> textTracks[0].mode === 'showing'
;;      and expected cues.length + cue text.
;;  (e) Unsupported file: title starts with "Cannot play ..." and message emitted.
;;  (f) No permission widening: HTTP page fetch('file://...') fails, and
;;      file:// page fetch/XHR of another file:// URL fails.
;;  (g) Dired: `ecef-dired-play-video' in a Dired buffer plays .mp4 clip and
;;      rejects .txt with `user-error'.

;;; Code:

(require 'cl-lib)
(require 'dired)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'ecef)
(require 'ecef-player)

(declare-function ewm-headless-key "ext:ewm-core" (keycode pressed))
(declare-function ewm-headless-screenshot "ext:ewm-core" (path))

(defvar ecef-pl--results nil)
(defvar ecef-pl--result-file nil)
(defvar ecef-pl--out-dir nil)

;;;; Helpers

(defun ecef-pl--report (name ok &optional detail)
  "Record PASS or FAIL for check NAME with OK status and optional DETAIL."
  (let ((line (format "%s %s%s\n"
                      (if ok "PASS" "FAIL")
                      name
                      (if (and detail (not (string-empty-p detail)))
                          (concat " " (replace-regexp-in-string "\n" " " detail))
                        ""))))
    (push (string-trim-right line) ecef-pl--results)
    (when ecef-pl--result-file
      (write-region line nil ecef-pl--result-file t 'silent))
    (princ (format "[player-test] %s" line) #'external-debugging-output)
    ok))

(defun ecef-pl--skip (name reason)
  "Record SKIP for check NAME with REASON."
  (let ((line (format "SKIP %s %s\n" name reason)))
    (push (string-trim-right line) ecef-pl--results)
    (when ecef-pl--result-file
      (write-region line nil ecef-pl--result-file t 'silent))
    (princ (format "[player-test] %s" line) #'external-debugging-output)
    t))

(defun ecef-pl--wait (pred &optional timeout)
  "Pump Emacs events until PRED returns non-nil or TIMEOUT seconds elapse."
  (let ((deadline (+ (float-time) (or timeout 15.0)))
        (val nil))
    (while (and (not (setq val (funcall pred)))
                (< (float-time) deadline))
      (accept-process-output nil 0.04)
      (redisplay)
      (sleep-for 0.02))
    val))

(defun ecef-pl--pump (secs)
  "Pump Emacs events and redisplay for SECS seconds."
  (let ((deadline (+ (float-time) secs)))
    (while (< (float-time) deadline)
      (accept-process-output nil 0.03)
      (redisplay)
      (sleep-for 0.015))))

(defun ecef-pl--eval-js (vid code &optional world timeout)
  "Synchronously evaluate JS CODE in view VID (WORLD default 0)."
  (let ((done nil) (val nil) (err nil))
    (when (and (integerp vid) (> vid 0))
      (ecef--eval-js vid code
                     (lambda (v e) (setq val v err e done t))
                     (or world 0)))
    (if (ecef-pl--wait (lambda () done) (or timeout 10.0))
        (if err (cons :js-error err) val)
      '(:js-timeout))))

(defun ecef-pl--ewm-p ()
  "Return non-nil when running inside headless EWM."
  (and (bound-and-true-p ewm-mode) (ecef--ewm-p)))

(defun ecef-pl--exwm-p ()
  "Return non-nil when running inside EXWM."
  (and (bound-and-true-p exwm--connection) t))

(defun ecef-pl--wait-view-ready (vid &optional timeout)
  "Wait until view VID has its live paired/mapped buffer and return it."
  (ecef-pl--wait
   (lambda ()
     (let ((b (gethash vid ecef--views)))
       (when (buffer-live-p b)
         (cond
          ((ecef-pl--ewm-p)
           (when (with-current-buffer b
                   (and (derived-mode-p 'ewm-surface-mode)
                        (bound-and-true-p ecef-page-mode)))
             b))
          ((ecef-pl--exwm-p)
           (when (with-current-buffer b
                   (and (derived-mode-p 'exwm-mode)
                        (integerp (bound-and-true-p exwm--id))))
             b))
          (t
           (when (buffer-local-value 'ecef--xid b)
             b))))))
   (or timeout 25.0)))

(defun ecef-pl--close-view (buf)
  "Close player/browser buffer BUF cleanly."
  (when (buffer-live-p buf)
    (ignore-errors (with-current-buffer buf (ecef-close)))
    (ecef-pl--pump 0.1)))

(defun ecef-pl--play (file)
  "Open FILE with `ecef-play-video' and return (BUF . VID) once ready."
  (let* ((st (ecef-play-video file))
         (vid (and (buffer-live-p st) (buffer-local-value 'ecef--id st)))
         (buf (and vid (ecef-pl--wait-view-ready vid 25.0))))
    (when (buffer-live-p buf)
      (switch-to-buffer buf)
      (ecef-pl--pump 0.15))
    (cons (or buf st) vid)))

(defun ecef-pl--open-url (url)
  "Open URL with `ecef-new' and return (BUF . VID) once ready."
  (let* ((st (ecef-new url))
         (vid (and (buffer-live-p st) (buffer-local-value 'ecef--id st)))
         (buf (and vid (ecef-pl--wait-view-ready vid 25.0))))
    (when (buffer-live-p buf)
      (switch-to-buffer buf)
      (ecef-pl--pump 0.15))
    (cons (or buf st) vid)))

;;;; Clip generation & pixel verification

(defconst ecef-pl--quad-lavfi
  (concat "color=s=160x120:c=#eb1e1e:r=30:d=%d[tl];"
          "color=s=160x120:c=#1edc1e:r=30:d=%d[tr];"
          "color=s=160x120:c=#1e3ceb:r=30:d=%d[bl];"
          "color=s=160x120:c=#ebdc1e:r=30:d=%d[br];"
          "[tl][tr]hstack[top];[bl][br]hstack[bot];[top][bot]vstack")
  "FFmpeg lavfi filtergraph producing 320x240 4-quadrant RGB test video.")

(defun ecef-pl--generate-clips (dir)
  "Generate 320x240 MP4/H.264 and WebM/VP9 test clips in DIR.
Returns plist (:mp4 PATH :webm PATH :mp4-rc RC :webm-rc RC)."
  (let* ((mp4 (expand-file-name "clip-h264.mp4" dir))
         (webm (expand-file-name "clip-vp9.webm" dir))
         (g12 (format ecef-pl--quad-lavfi 12 12 12 12))
         (g8 (format ecef-pl--quad-lavfi 8 8 8 8))
         (rc-mp4 (call-process
                  "ffmpeg" nil nil nil "-nostdin" "-y" "-loglevel" "error"
                  "-f" "lavfi" "-i" g12
                  "-f" "lavfi" "-i" "sine=frequency=440:duration=12"
                  "-c:v" "libx264" "-pix_fmt" "yuv420p" "-preset" "ultrafast"
                  "-g" "30" "-c:a" "aac" "-b:a" "64k" "-movflags" "+faststart"
                  "-shortest" mp4))
         (rc-webm (call-process
                   "ffmpeg" nil nil nil "-nostdin" "-y" "-loglevel" "error"
                   "-f" "lavfi" "-i" g8
                   "-c:v" "libvpx-vp9" "-pix_fmt" "yuv420p"
                   "-b:v" "300k" "-deadline" "realtime" "-cpu-used" "8"
                   webm)))
    (list :mp4 mp4 :webm webm :mp4-rc rc-mp4 :webm-rc rc-webm)))

(defconst ecef-pl--verify-quads-py
  "import json, sys
from PIL import Image
path = sys.argv[1]
rect_s = sys.argv[2] if len(sys.argv) > 2 else ''
im = Image.open(path).convert('RGB')
if rect_s:
    rx, ry, rw, rh = [int(v) for v in rect_s.split(',')]
    w, h = im.size
    im = im.crop((max(0, rx), max(0, ry), min(w, rx + rw), min(h, ry + rh)))
w, h = im.size
# Video is 320x240 (4:3) with object-fit: contain inside (w, h).
scale = min(w / 320.0, h / 240.0)
vw, vh = 320.0 * scale, 240.0 * scale
vx, vy = (w - vw) / 2.0, (h - vh) / 2.0
px = im.load()
exp = {'TL': (235, 30, 30), 'TR': (30, 220, 30),
       'BL': (30, 60, 235), 'BR': (235, 220, 30)}
# Avoid bottom native controls strip and top-right OSD.
boxes = {
    'TL': (0.12, 0.14, 0.38, 0.38),
    'TR': (0.62, 0.14, 0.86, 0.38),
    'BL': (0.12, 0.56, 0.38, 0.72),
    'BR': (0.62, 0.56, 0.86, 0.72),
}
fails = []
means = {}
for k, (nx0, ny0, nx1, ny1) in boxes.items():
    x0, x1 = int(vx + nx0 * vw), int(vx + nx1 * vw)
    y0, y1 = int(vy + ny0 * vh), int(vy + ny1 * vh)
    sr = sg = sb = n = 0
    for y in range(max(0, y0), min(h, y1), 2):
        for x in range(max(0, x0), min(w, x1), 2):
            r, g, b = px[x, y]
            sr += r; sg += g; sb += b; n += 1
    if n == 0:
        fails.append(f'{k}:empty')
        continue
    mr, mg, mb = sr / n, sg / n, sb / n
    means[k] = [round(mr, 1), round(mg, 1), round(mb, 1)]
    er, eg, eb = exp[k]
    diff = max(abs(mr - er), abs(mg - eg), abs(mb - eb))
    if diff > 55:
        fails.append(f'{k}:diff={diff:.1f}')
print(json.dumps({'ok': not fails, 'size': [w, h], 'means': means, 'failures': fails}))
"
  "Python helper verifying 4-quadrant video colors inside an image.")

(defun ecef-pl--verify-image-quads (img-path &optional rect)
  "Verify 4-quadrant RGB colors in IMG-PATH (optionally cropped to RECT)."
  (with-temp-buffer
    (let* ((args (append (list "-c" ecef-pl--verify-quads-py img-path)
                         (when rect
                           (list (format "%d,%d,%d,%d"
                                         (nth 0 rect) (nth 1 rect)
                                         (nth 2 rect) (nth 3 rect))))))
           (rc (apply #'call-process "python3" nil t nil args))
           (out (buffer-string))
           (parsed (ignore-errors
                     (json-parse-string out :object-type 'plist :array-type 'list
                                        :null-object nil :false-object nil))))
      (list :rc rc :json parsed :raw out))))

(defun ecef-pl--capture-and-verify-pixels (buf tag)
  "Capture screenshot of BUF and verify 4-quadrant decoded video pixels.
Return plist (:ok BOOL :detail STR), or nil if capture is unavailable."
  (cond
   ((and (ecef-pl--ewm-p) (fboundp 'ewm-headless-screenshot))
    (let* ((win (get-buffer-window buf 'visible))
           (f (and win (window-frame win)))
           (fe (and f (frame-edges f 'native-edges)))
           (we (and win (window-inside-pixel-edges win)))
           (rect (and fe we
                      (list (+ (nth 0 fe) (nth 0 we))
                            (+ (nth 1 fe) (nth 1 we))
                            (max 1 (- (nth 2 we) (nth 0 we)))
                            (max 1 (- (nth 3 we) (nth 1 we))))))
           (ppm (expand-file-name (format "shot-%s.ppm" tag) ecef-pl--out-dir)))
      (when rect
        (ewm-headless-screenshot ppm)
        (let* ((ver (ecef-pl--verify-image-quads ppm rect))
               (j (plist-get ver :json)))
          (list :ok (and (eql (plist-get ver :rc) 0) (eq (plist-get j :ok) t))
                :detail (format "ewm rect=%S size=%S means=%S fail=%S"
                                rect (plist-get j :size) (plist-get j :means)
                                (plist-get j :failures)))))))
   ((and (not (ecef-pl--ewm-p)) (executable-find "import"))
    (let* ((xid (buffer-local-value 'ecef--xid buf))
           (png (expand-file-name (format "shot-%s.png" tag) ecef-pl--out-dir))
           (cap-ok (and (integerp xid)
                        (eql (call-process "import" nil nil nil
                                           "-window" (format "0x%x" xid)
                                           (concat "png:" png))
                             0)
                        (file-exists-p png)
                        (> (file-attribute-size (file-attributes png)) 100))))
      (if (not cap-ok)
          (list :ok nil :detail (format "x11 capture failed xid=%S" xid))
        (let* ((ver (ecef-pl--verify-image-quads png))
               (j (plist-get ver :json)))
          (list :ok (and (eql (plist-get ver :rc) 0) (eq (plist-get j :ok) t))
                :detail (format "x11 size=%S means=%S fail=%S"
                                (plist-get j :size) (plist-get j :means)
                                (plist-get j :failures)))))))
   (t nil)))

;;;; Playback state & real key injection

(defun ecef-pl--install-rvfc (vid)
  "Install requestVideoFrameCallback frame counter on `#v' in VID."
  (ecef-pl--eval-js
   vid
   "(function(){
      var v = document.getElementById('v');
      if (!v) return false;
      window.__plFrames = 0;
      function onF() { window.__plFrames++; v.requestVideoFrameCallback(onF); }
      if (v.requestVideoFrameCallback) v.requestVideoFrameCallback(onF);
      return true;
    })()"))

(defun ecef-pl--video-state (vid)
  "Return plist of `<video id=\"v\">' playback state in VID."
  (ecef-pl--eval-js
   vid
   "(function(){
      var v = document.getElementById('v');
      if (!v) return null;
      return {
        readyState: v.readyState,
        currentTime: v.currentTime,
        duration: isFinite(v.duration) ? v.duration : -1,
        videoWidth: v.videoWidth,
        videoHeight: v.videoHeight,
        paused: v.paused,
        muted: v.muted,
        volume: v.volume,
        playbackRate: v.playbackRate,
        fullscreen: !!document.fullscreenElement,
        title: document.title,
        frames: window.__plFrames || 0,
        err: v.error ? v.error.code : null
      };
    })()"))

(defun ecef-pl--await-playing (vid &optional timeout)
  "Wait for video in VID to reach readyState >= 2 and advance frames."
  (ecef-pl--wait
   (lambda ()
     (let ((st (ecef-pl--video-state vid)))
       (and (listp st) (plist-get st :readyState)
            (or (plist-get st :err)
                (>= (plist-get st :readyState) 2)))))
   (or timeout 15.0))
  (ecef-pl--install-rvfc vid)
  (let* ((st1 (ecef-pl--video-state vid))
         (t1 (and (listp st1) (or (plist-get st1 :currentTime) 0.0))))
    (ecef-pl--wait
     (lambda ()
       (let ((st (ecef-pl--video-state vid)))
         (and (listp st)
              (or (plist-get st :err)
                  (and (>= (or (plist-get st :readyState) 0) 2)
                       (>= (or (plist-get st :frames) 0) 5)
                       (> (or (plist-get st :currentTime) 0.0) (+ t1 0.15))))
              st)))
     (or timeout 15.0))
    (let ((st2 (ecef-pl--video-state vid)))
      (list :t1 t1 :st st2))))

(defconst ecef-pl--key-map
  '((space . ("space" . 57))
    (right . ("Right" . 106))
    (left  . ("Left"  . 105))
    (up    . ("Up"    . 103))
    (down  . ("Down"  . 108))
    (m     . ("m"     . 50))
    (f     . ("f"     . 33))
    (rbr   . ("bracketright" . 27))
    (lbr   . ("bracketleft"  . 26)))
  "Map logical key symbol to (XDOTOOL-KEYSYM . EVDEV-KEYCODE).")

(defun ecef-pl--send-real-key (key-sym)
  "Send a real key press for KEY-SYM via EWM headless input or xdotool."
  (let ((entry (cdr (assq key-sym ecef-pl--key-map))))
    (unless entry (error "Unknown key-sym: %S" key-sym))
    (if (ecef-pl--ewm-p)
        (let ((code (cdr entry)))
          (ewm-headless-key code t)
          (ecef-pl--pump 0.03)
          (ewm-headless-key code nil)
          (ecef-pl--pump 0.12))
      (call-process "xdotool" nil nil nil "key" "--delay" "30" (car entry))
      (ecef-pl--pump 0.12))))

;;;; HTTP server for permission-widening check

(defun ecef-pl--start-http (dir)
  "Start a local HTTP server serving DIR on 127.0.0.1:0.  Return (PROC . PORT)."
  (let* ((code (concat
                "import http.server, socketserver, sys\n"
                "class S(socketserver.ThreadingMixIn, http.server.HTTPServer):\n"
                "    allow_reuse_address = True\n"
                "    daemon_threads = True\n"
                "class H(http.server.SimpleHTTPRequestHandler):\n"
                "    def __init__(self, *a, **kw): super().__init__(*a, directory=sys.argv[1], **kw)\n"
                "    def log_message(self, *a): pass\n"
                "s = S(('127.0.0.1', 0), H)\n"
                "print('PORT', s.server_address[1], flush=True)\n"
                "s.serve_forever()\n"))
         (buf (generate-new-buffer " *ecef-pl-http*"))
         (proc (make-process :name "ecef-pl-http"
                             :buffer buf
                             :command (list "python3" "-u" "-c" code dir)
                             :connection-type 'pipe
                             :noquery t))
         (port nil))
    (ecef-pl--wait
     (lambda ()
       (with-current-buffer buf
         (goto-char (point-min))
         (when (re-search-forward "^PORT \\([0-9]+\\)$" nil t)
           (setq port (string-to-number (match-string 1)))
           t)))
     10.0)
    (if port
        (cons proc port)
      (when (process-live-p proc) (delete-process proc))
      nil)))

;;;; Main E2E suite

(defun ecef-player-e2e-run (out-dir result-file)
  "Run the full `ecef-player' GPU E2E suite, writing results to RESULT-FILE."
  (setq ecef-pl--results nil
        ecef-pl--out-dir (file-name-as-directory out-dir)
        ecef-pl--result-file result-file)
  (make-directory ecef-pl--out-dir t)
  (when (and (ecef-pl--ewm-p)
             (seq-find (lambda (f) (memq (frame-live-p f) '(pgtk pwayl))) (frame-list)))
    (select-frame (seq-find (lambda (f) (memq (frame-live-p f) '(pgtk pwayl))) (frame-list))))
  (delete-other-windows)

  (if (not (executable-find "ffmpeg"))
      (ecef-pl--skip "player-e2e" "ffmpeg not installed")
    (let* ((media-dir (expand-file-name "media" ecef-pl--out-dir))
           (_ (make-directory media-dir t))
           (clips (ecef-pl--generate-clips media-dir))
           (mp4 (plist-get clips :mp4))
           (webm (plist-get clips :webm)))
      (ecef-pl--report
       "player-generate-clips"
       (and (eql (plist-get clips :mp4-rc) 0) (file-exists-p mp4)
            (eql (plist-get clips :webm-rc) 0) (file-exists-p webm))
       (format "mp4_rc=%S webm_rc=%S"
               (plist-get clips :mp4-rc) (plist-get clips :webm-rc)))

      (when (and (file-exists-p mp4) (file-exists-p webm))
        ;; (a1) MP4/H.264 playback + pixel verification + (c) keyboard controls
        (let* ((pv (ecef-pl--play mp4))
               (buf (car pv))
               (vid (cdr pv)))
          (unwind-protect
              (let* ((res (ecef-pl--await-playing vid 20.0))
                     (t1 (plist-get res :t1))
                     (st (plist-get res :st))
                     (px (ecef-pl--capture-and-verify-pixels buf "mp4")))
                (ecef-pl--report
                 "player-mp4-h264-plays"
                 (and (listp st)
                      (null (plist-get st :err))
                      (>= (or (plist-get st :readyState) 0) 2)
                      (> (or (plist-get st :currentTime) 0.0) (+ t1 0.15))
                      (eql (plist-get st :videoWidth) 320)
                      (eql (plist-get st :videoHeight) 240)
                      (>= (or (plist-get st :frames) 0) 5))
                 (format "t=%.2f->%.2f rs=%S %Sx%S frames=%S err=%S"
                         t1 (or (plist-get st :currentTime) 0.0)
                         (plist-get st :readyState)
                         (plist-get st :videoWidth) (plist-get st :videoHeight)
                         (plist-get st :frames) (plist-get st :err)))
                (ecef-pl--report "player-mp4-h264-pixels"
                                 (and px (plist-get px :ok))
                                 (if px (plist-get px :detail)
                                   "no pixel capture (screenshot tool unavailable)"))

                ;; (c) Real keyboard events in insert mode
                (let ((in-insert
                       (ecef-pl--wait
                        (lambda ()
                          (and (buffer-live-p buf)
                               (with-current-buffer buf
                                 (or ecef--insert
                                     (bound-and-true-p ecef--ewm-insert)))))
                        10.0)))
                  (ecef-pl--report "player-auto-insert-mode"
                                   (and in-insert t)
                                   (format "insert=%S ewm-insert=%S"
                                           (buffer-local-value 'ecef--insert buf)
                                           (buffer-local-value 'ecef--ewm-insert buf)))

                  ;; Ensure video is playing before key tests
                  (when (eq (plist-get (ecef-pl--video-state vid) :paused) t)
                    (ecef-pl--eval-js vid "document.getElementById('v').play(); 1")
                    (ecef-pl--pump 0.2))

                  ;; SPC: pause then resume
                  (ecef-pl--send-real-key 'space)
                  (let ((paused1 (ecef-pl--wait
                                  (lambda ()
                                    (eq (plist-get (ecef-pl--video-state vid) :paused) t))
                                  5.0)))
                    (ecef-pl--send-real-key 'space)
                    (let ((resumed (ecef-pl--wait
                                    (lambda ()
                                      (let ((st-now (ecef-pl--video-state vid)))
                                        (and (listp st-now)
                                             (null (plist-get st-now :paused)))))
                                    5.0)))
                      (ecef-pl--report "player-key-space-toggle"
                                       (and paused1 resumed t)
                                       (format "paused=%S resumed=%S" paused1 resumed))))

                  ;; Right (+5s) then Left (-5s)
                  (let ((t-before (or (plist-get (ecef-pl--video-state vid) :currentTime) 0.0)))
                    (ecef-pl--send-real-key 'right)
                    (let ((t-after-r
                           (ecef-pl--wait
                            (lambda ()
                              (let ((ct (plist-get (ecef-pl--video-state vid) :currentTime)))
                                (and (numberp ct) (>= ct (+ t-before 3.5)) ct)))
                            5.0)))
                      (ecef-pl--report "player-key-right-seek"
                                       (and (numberp t-after-r) t)
                                       (format "before=%.2f after=%.2f"
                                               t-before (or t-after-r -1.0)))
                      (when (numberp t-after-r)
                        (ecef-pl--send-real-key 'left)
                        (let ((t-after-l
                               (ecef-pl--wait
                                (lambda ()
                                  (let ((ct (plist-get (ecef-pl--video-state vid) :currentTime)))
                                    (and (numberp ct) (<= ct (- t-after-r 3.0)) ct)))
                                5.0)))
                          (ecef-pl--report "player-key-left-seek"
                                           (and (numberp t-after-l) t)
                                           (format "before=%.2f after=%.2f"
                                                   t-after-r (or t-after-l -1.0)))))))

                  ;; Down (volume -0.1) then Up (volume +0.1)
                  (let ((v0 (or (plist-get (ecef-pl--video-state vid) :volume) 1.0)))
                    (ecef-pl--send-real-key 'down)
                    (let ((v-down
                           (ecef-pl--wait
                            (lambda ()
                              (let ((vol (plist-get (ecef-pl--video-state vid) :volume)))
                                (and (numberp vol) (< vol (- v0 0.05)) vol)))
                            5.0)))
                      (ecef-pl--send-real-key 'up)
                      (let ((v-up
                             (ecef-pl--wait
                              (lambda ()
                                (let ((vol (plist-get (ecef-pl--video-state vid) :volume)))
                                  (and (numberp vol) (numberp v-down) (> vol (+ v-down 0.05)) vol)))
                              5.0)))
                        (ecef-pl--report "player-key-volume-down-up"
                                         (and (numberp v-down) (numberp v-up))
                                         (format "v0=%.2f down=%S up=%S" v0 v-down v-up)))))

                  ;; m: mute toggle
                  (let ((m0 (and (plist-get (ecef-pl--video-state vid) :muted) t)))
                    (ecef-pl--send-real-key 'm)
                    (let ((m1 (ecef-pl--wait
                               (lambda ()
                                 (let* ((st-now (ecef-pl--video-state vid))
                                        (m (and (listp st-now)
                                                (plist-get st-now :muted) t)))
                                   (and (listp st-now) (not (eq m m0)))))
                               5.0)))
                      (ecef-pl--send-real-key 'm)
                      (let ((m2 (ecef-pl--wait
                                 (lambda ()
                                   (let* ((st-now (ecef-pl--video-state vid))
                                          (m (and (listp st-now)
                                                  (plist-get st-now :muted) t)))
                                     (and (listp st-now) (eq m m0))))
                                 5.0)))
                        (ecef-pl--report "player-key-mute"
                                         (and m1 m2 t)
                                         (format "m0=%S toggled=%S restored=%S" m0 m1 m2)))))

                  ;; ] (faster +0.25) and [ (slower -0.25)
                  (let ((r0 (or (plist-get (ecef-pl--video-state vid) :playbackRate) 1.0)))
                    (ecef-pl--send-real-key 'rbr)
                    (let ((r1 (ecef-pl--wait
                               (lambda ()
                                 (let ((r (plist-get (ecef-pl--video-state vid) :playbackRate)))
                                   (and (numberp r) (>= r (+ r0 0.2)) r)))
                               5.0)))
                      (ecef-pl--send-real-key 'lbr)
                      (let ((r2 (ecef-pl--wait
                                 (lambda ()
                                   (let ((r (plist-get (ecef-pl--video-state vid) :playbackRate)))
                                     (and (numberp r) (<= (abs (- r r0)) 0.05) r)))
                                 5.0)))
                        (ecef-pl--report "player-key-speed-brackets"
                                         (and (numberp r1) (numberp r2))
                                         (format "r0=%.2f r1=%S r2=%S" r0 r1 r2)))))

                  ;; f: fullscreen enter & exit (both DOM fullscreenElement and ecef--fullscreen-state)
                  (ecef-pl--send-real-key 'f)
                  (let ((fs-in
                         (ecef-pl--wait
                          (lambda ()
                            (and (eq (plist-get (ecef-pl--video-state vid) :fullscreen) t)
                                 (buffer-local-value 'ecef--fullscreen-state buf)))
                          6.0)))
                    (ecef-pl--send-real-key 'f)
                    (let ((fs-out
                           (ecef-pl--wait
                            (lambda ()
                              (let ((st-now (ecef-pl--video-state vid)))
                                (and (listp st-now)
                                     (null (plist-get st-now :fullscreen))
                                     (null (buffer-local-value 'ecef--fullscreen-state buf)))))
                            6.0)))
                      (ecef-pl--report "player-key-fullscreen"
                                       (and fs-in fs-out t)
                                       (format "enter=%S exit=%S dom_fs=%S emacs_fs=%S"
                                               (and fs-in t) (and fs-out t)
                                               (plist-get (ecef-pl--video-state vid) :fullscreen)
                                               (buffer-local-value 'ecef--fullscreen-state buf)))))

                  ;; Lisp `ecef-player-command'
                  (let ((m-before (plist-get (ecef-pl--video-state vid) :muted)))
                    (with-current-buffer buf
                      (ecef-player-command "mute"))
                    (let ((m-after
                           (ecef-pl--wait
                            (lambda ()
                              (let ((m (plist-get (ecef-pl--video-state vid) :muted)))
                                (and (not (equal m m-before)) m)))
                            5.0)))
                      (ecef-pl--report "player-lisp-command"
                                       (and m-after t)
                                       (format "before=%S after=%S" m-before m-after))))))
            (ecef-pl--close-view buf)))

        ;; (a2) WebM/VP9 playback + pixel verification
        (let* ((pv (ecef-pl--play webm))
               (buf (car pv))
               (vid (cdr pv)))
          (unwind-protect
              (let* ((res (ecef-pl--await-playing vid 20.0))
                     (t1 (plist-get res :t1))
                     (st (plist-get res :st))
                     (px (ecef-pl--capture-and-verify-pixels buf "webm")))
                (ecef-pl--report
                 "player-webm-vp9-plays"
                 (and (listp st)
                      (null (plist-get st :err))
                      (>= (or (plist-get st :readyState) 0) 2)
                      (> (or (plist-get st :currentTime) 0.0) (+ t1 0.15))
                      (eql (plist-get st :videoWidth) 320)
                      (eql (plist-get st :videoHeight) 240)
                      (>= (or (plist-get st :frames) 0) 5))
                 (format "t=%.2f->%.2f rs=%S %Sx%S frames=%S err=%S"
                         t1 (or (plist-get st :currentTime) 0.0)
                         (plist-get st :readyState)
                         (plist-get st :videoWidth) (plist-get st :videoHeight)
                         (plist-get st :frames) (plist-get st :err)))
                (ecef-pl--report "player-webm-vp9-pixels"
                                 (and px (plist-get px :ok))
                                 (if px (plist-get px :detail)
                                   "no pixel capture (screenshot tool unavailable)")))
            (ecef-pl--close-view buf)))

        ;; (b) Path edge cases: spaces, Unicode, and '#'
        (let* ((special-dir (expand-file-name "dir with spaces/ümlaut" media-dir))
               (special-file (expand-file-name "café #1.mp4" special-dir)))
          (make-directory special-dir t)
          (copy-file mp4 special-file t)
          (let* ((pv (ecef-pl--play special-file))
                 (buf (car pv))
                 (vid (cdr pv)))
            (unwind-protect
                (let* ((res (ecef-pl--await-playing vid 20.0))
                       (t1 (plist-get res :t1))
                       (st (plist-get res :st)))
                  (ecef-pl--report
                   "player-path-spaces-unicode-hash"
                   (and (listp st)
                        (null (plist-get st :err))
                        (>= (or (plist-get st :readyState) 0) 2)
                        (> (or (plist-get st :currentTime) 0.0) (+ t1 0.15))
                        (eql (plist-get st :videoWidth) 320)
                        (eql (plist-get st :videoHeight) 240)
                        (equal (plist-get st :title) "café #1.mp4"))
                   (format "title=%S t=%.2f->%.2f %Sx%S err=%S"
                           (plist-get st :title) t1
                           (or (plist-get st :currentTime) 0.0)
                           (plist-get st :videoWidth) (plist-get st :videoHeight)
                           (plist-get st :err))))
              (ecef-pl--close-view buf))))

        ;; (d) Subtitles: sibling .srt and sibling .vtt
        (dolist (spec '(("srt" "sub-srt.mp4" "sub-srt.srt"
                         "1\r\n00:00:00,100 --> 00:00:04,000\r\nFirst SRT cue\r\n\r\n2\r\n00:00:04,500 --> 00:00:09,000\r\nSecond SRT cue\r\n"
                         "First SRT cue")
                        ("vtt" "sub-vtt.mp4" "sub-vtt.vtt"
                         "WEBVTT\n\n00:00:00.100 --> 00:00:04.000\nFirst VTT cue\n\n00:00:04.500 --> 00:00:09.000\nSecond VTT cue\n"
                         "First VTT cue")))
          (let* ((kind (nth 0 spec))
                 (vid-file (expand-file-name (nth 1 spec) media-dir))
                 (sub-file (expand-file-name (nth 2 spec) media-dir))
                 (sub-body (nth 3 spec))
                 (want-txt (nth 4 spec)))
            (copy-file mp4 vid-file t)
            (with-temp-file sub-file (insert sub-body))
            (let* ((pv (ecef-pl--play vid-file))
                   (buf (car pv))
                   (vid (cdr pv)))
              (unwind-protect
                  (let ((trk
                         (ecef-pl--wait
                          (lambda ()
                            (let ((r (ecef-pl--eval-js
                                      vid
                                      "(function(){
                                         var v = document.getElementById('v');
                                         if (!v || !v.textTracks || v.textTracks.length === 0) return null;
                                         var t = v.textTracks[0];
                                         if (!t.cues || t.cues.length === 0) return null;
                                         return {
                                           count: v.textTracks.length,
                                           mode: t.mode,
                                           cues: t.cues.length,
                                           first: t.cues[0] ? t.cues[0].text : null
                                         };
                                       })()")))
                              (and (listp r) (plist-get r :mode) r)))
                          15.0)))
                    (ecef-pl--report
                     (format "player-subtitles-%s" kind)
                     (and (listp trk)
                          (equal (plist-get trk :mode) "showing")
                          (eql (plist-get trk :cues) 2)
                          (equal (plist-get trk :first) want-txt))
                     (format "track=%S" trk)))
                (ecef-pl--close-view buf)))))

        ;; (e) Unsupported file: title starts with "Cannot play ..." and message emitted
        (let* ((bad-file (expand-file-name "corrupt.mkv" media-dir))
               (captured-msgs nil)
               (msg-spy (lambda (fmt &rest args)
                          (when (stringp fmt)
                            (push (ignore-errors (apply #'format fmt args))
                                  captured-msgs)))))
          (with-temp-file bad-file
            (insert "definitely not a valid matroska media stream 1234567890"))
          (advice-add 'message :before msg-spy)
          (let* ((pv (ecef-pl--play bad-file))
                 (buf (car pv))
                 (vid (cdr pv)))
            (unwind-protect
                (let* ((err-state
                        (ecef-pl--wait
                         (lambda ()
                           (let ((dom-t (ecef-pl--eval-js vid "document.title"))
                                 (buf-t (and (buffer-live-p buf)
                                             (buffer-local-value 'ecef--title buf)))
                                 (m (seq-find (lambda (s)
                                                (and (stringp s)
                                                     (string-match-p "Cannot play corrupt\\.mkv" s)))
                                              captured-msgs)))
                             (when (and (stringp dom-t)
                                        (string-prefix-p "Cannot play corrupt.mkv:" dom-t)
                                        (stringp buf-t)
                                        (string-prefix-p "Cannot play corrupt.mkv:" buf-t)
                                        m)
                               (list :dom dom-t :buf buf-t :msg m))))
                         15.0)))
                  (ecef-pl--report
                   "player-unsupported-file-error"
                   (and err-state t)
                   (format "res=%S dom=%S buf_title=%S msgs=%S"
                           err-state
                           (ecef-pl--eval-js vid "document.title")
                           (and (buffer-live-p buf)
                                (buffer-local-value 'ecef--title buf))
                           (seq-take captured-msgs 5))))
              (advice-remove 'message msg-spy)
              (ecef-pl--close-view buf))))

        ;; (f) No permission widening: HTTP -> file:// and file:// -> file:// must fail
        (let* ((sec-dir (expand-file-name "sec" ecef-pl--out-dir))
               (_ (make-directory sec-dir t))
               (secret-file (expand-file-name "secret.txt" sec-dir))
               (http-probe (expand-file-name "probe.html" sec-dir))
               (file-probe (expand-file-name "file-probe.html" sec-dir)))
          (with-temp-file secret-file (insert "TOP_SECRET_ECEF_TOKEN"))
          (with-temp-file http-probe
            (insert "<!doctype html><html><head><meta charset='utf-8'><title>HTTP Probe</title></head><body>ok</body></html>"))
          (with-temp-file file-probe
            (insert "<!doctype html><html><head><meta charset='utf-8'><title>File Probe</title></head><body>ok</body></html>"))
          (let* ((srv (ecef-pl--start-http sec-dir))
                 (secret-url (ecef-player--file-url secret-file)))
            (unwind-protect
                (progn
                  ;; (f1) HTTP page fetch('file://...') must fail
                  (unless srv
                    (ecef-pl--report "player-no-perm-widening-http-to-file" nil
                                     "local HTTP server did not start"))
                  (when srv
                    (let* ((ov (ecef-pl--open-url
                                (format "http://127.0.0.1:%d/probe.html" (cdr srv))))
                           (obuf (car ov))
                           (ovid (cdr ov)))
                      (unwind-protect
                          (progn
                            (ecef-pl--wait
                             (lambda ()
                               (equal (ecef-pl--eval-js ovid "document.readyState") "complete"))
                             10.0)
                            (ecef-pl--eval-js
                             ovid
                             (format "(function(){
                                window.__httpFetch = null;
                                fetch(%s).then(
                                  function(r){ return r.text().then(function(t){ window.__httpFetch = {status: 'ok', len: t.length}; }); },
                                  function(e){ window.__httpFetch = {status: 'fail', err: String(e)}; }
                                );
                                return true;
                              })()" (json-encode secret-url)))
                            (let ((fres (ecef-pl--wait
                                         (lambda ()
                                           (let ((r (ecef-pl--eval-js ovid "window.__httpFetch")))
                                             (and (listp r) (plist-get r :status) r)))
                                         10.0)))
                              (ecef-pl--report
                               "player-no-perm-widening-http-to-file"
                               (and (listp fres) (equal (plist-get fres :status) "fail"))
                               (format "res=%S" fres))))
                        (ecef-pl--close-view obuf))))

                  ;; (f2) file:// page fetch + XHR of another file:// URL must fail
                  (let* ((fv (ecef-pl--open-url (ecef-player--file-url file-probe)))
                         (fbuf (car fv))
                         (fvid (cdr fv)))
                    (unwind-protect
                        (progn
                          (ecef-pl--wait
                           (lambda ()
                             (equal (ecef-pl--eval-js fvid "document.readyState") "complete"))
                           10.0)
                          (ecef-pl--eval-js
                           fvid
                           (format "(function(){
                              window.__fileSec = {fetchStatus: null, xhrStatus: null};
                              fetch(%s).then(
                                function(r){ return r.text().then(function(t){ window.__fileSec.fetchStatus = 'ok'; window.__fileSec.fetchLen = t.length; }); },
                                function(e){ window.__fileSec.fetchStatus = 'fail'; window.__fileSec.fetchErr = String(e); }
                              );
                              try {
                                var x = new XMLHttpRequest();
                                x.open('GET', %s, true);
                                x.onload = function(){ window.__fileSec.xhrStatus = (x.responseText && x.responseText.length > 0) ? 'ok' : 'fail'; };
                                x.onerror = function(){ window.__fileSec.xhrStatus = 'fail'; window.__fileSec.xhrErr = 'onerror'; };
                                x.send();
                              } catch (e) {
                                window.__fileSec.xhrStatus = 'fail';
                                window.__fileSec.xhrErr = String(e);
                              }
                              return true;
                            })()" (json-encode secret-url) (json-encode secret-url)))
                          (let ((sres (ecef-pl--wait
                                       (lambda ()
                                         (let ((r (ecef-pl--eval-js fvid "window.__fileSec")))
                                           (and (listp r)
                                                (stringp (plist-get r :fetchStatus))
                                                (stringp (plist-get r :xhrStatus))
                                                r)))
                                       10.0)))
                            (ecef-pl--report
                             "player-no-perm-widening-file-to-file"
                             (and (listp sres)
                                  (equal (plist-get sres :fetchStatus) "fail")
                                  (equal (plist-get sres :xhrStatus) "fail"))
                             (format "res=%S" sres))))
                      (ecef-pl--close-view fbuf))))
              (when (and srv (process-live-p (car srv)))
                (delete-process (car srv))))))

        ;; (g) Dired integration: `ecef-dired-play-video' plays .mp4 and rejects .txt
        (let* ((dired-dir (expand-file-name "dired-test" ecef-pl--out-dir))
               (_ (make-directory dired-dir t))
               (d-mp4 (expand-file-name "sample.mp4" dired-dir))
               (d-txt (expand-file-name "notes.txt" dired-dir))
               (dbuf nil)
               (played-buf nil))
          (copy-file mp4 d-mp4 t)
          (with-temp-file d-txt (insert "plain text note\n"))
          (unwind-protect
              (progn
                (setq dbuf (dired dired-dir))
                ;; Non-video .txt -> user-error
                (let ((txt-rejected
                       (with-current-buffer dbuf
                         (dired-goto-file d-txt)
                         (condition-case nil
                             (progn (ecef-dired-play-video) nil)
                           (user-error t)))))
                  (ecef-pl--report
                   "player-dired-rejects-non-video"
                   txt-rejected
                   (format "rejected=%S" txt-rejected)))

                ;; Video .mp4 -> opens player buffer that actually plays
                (switch-to-buffer dbuf)
                (let ((before-ids (hash-table-keys ecef--views)))
                  (dired-goto-file d-mp4)
                  (ecef-dired-play-video)
                  (let* ((new-vid
                          (ecef-pl--wait
                           (lambda ()
                             (seq-find (lambda (id) (not (memq id before-ids)))
                                       (hash-table-keys ecef--views)))
                           10.0))
                         (pbuf (and new-vid (ecef-pl--wait-view-ready new-vid 25.0))))
                    (setq played-buf pbuf)
                    (when (buffer-live-p pbuf)
                      (switch-to-buffer pbuf)
                      (ecef-pl--pump 0.15))
                    (let* ((res (and new-vid (ecef-pl--await-playing new-vid 20.0)))
                           (t1 (and res (plist-get res :t1)))
                           (st (and res (plist-get res :st))))
                      (ecef-pl--report
                       "player-dired-play-video"
                       (and new-vid (buffer-live-p pbuf)
                            (listp st)
                            (null (plist-get st :err))
                            (>= (or (plist-get st :readyState) 0) 2)
                            (> (or (plist-get st :currentTime) 0.0) (+ t1 0.15))
                            (eql (plist-get st :videoWidth) 320)
                            (eql (plist-get st :videoHeight) 240))
                       (format "vid=%S t=%S->%S rs=%S %Sx%S err=%S"
                               new-vid t1 (and st (plist-get st :currentTime))
                               (and st (plist-get st :readyState))
                               (and st (plist-get st :videoWidth))
                               (and st (plist-get st :videoHeight))
                               (and st (plist-get st :err))))))))
            (ecef-pl--close-view played-buf)
            (when (buffer-live-p dbuf) (kill-buffer dbuf))))))))

;; Entry point when launched via tests/run-test.sh (X11 reparent / EXWM),
;; which sets ECEF_TEST_RESULT.  Under tests/ewm-player.sh,
;; `ecef-player-e2e-run' is invoked explicitly via emacsclient.
(when (getenv "ECEF_TEST_RESULT")
  (run-at-time
   0.5 nil
   (lambda ()
     (unwind-protect
         (condition-case err
             (progn
               (when (equal (getenv "ECEF_TEST_EXWM") "1")
                 (when (fboundp 'ecef-test-load-exwm)
                   (if (ecef-test-load-exwm)
                       (when (fboundp 'exwm-wm-mode) (exwm-wm-mode 1))
                     (ecef-pl--skip "player-exwm" "EXWM/XELB not installed")
                     (kill-emacs 0))))
               (unless (equal (getenv "ECEF_TEST_EXWM") "1")
                 (set-frame-size (selected-frame) 100 35)
                 (sit-for 0.1))
               (ecef-player-e2e-run
                (or (getenv "ECEF_TEST_OUT")
                    (getenv "ECEF_TEST_OUT_DIR")
                    "/tmp/ecef-player-test")
                (getenv "ECEF_TEST_RESULT")))
           (error
            (let ((msg (format "FAIL player-harness-error %S\n" err)))
              (write-region msg nil (getenv "ECEF_TEST_RESULT") t 'silent))))
       (ignore-errors (ecef-stop t))
       (kill-emacs 0)))))

(provide 'player)
;;; player.el ends here
