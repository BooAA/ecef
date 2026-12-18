;;; ecef-selftest.el --- Video pixel-correctness self-test for ecef -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ecef contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Author: ecef contributors
;; Version: 0.2.0
;; Package-Requires: ((emacs "32.0.50") (ecef "1.0.0"))
;; Keywords: hypermedia, web

;; This file is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published
;; by the Free Software Foundation; either version 3, or (at your
;; option) any later version.
;;
;; This file is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.
;;
;; For a full copy of the GNU General Public License
;; see <https://www.gnu.org/licenses/>.

;;; Commentary:
;; `M-x ecef-video-selftest' generates a known 4-quadrant + 8-bit temporal
;; barcode H.264 clip with `ffmpeg', plays it in a temporary `ecef' view,
;; verifies decoded pixels via canvas `getImageData', and reports
;; PASS/FAIL along with which decode path (VA-API hardware or software)
;; was used.

;;; Code:

(require 'ecef)
(require 'cl-lib)
(require 'json)

(defconst ecef-selftest--gen-py
  "import sys, subprocess
out = sys.argv[1]
W, H, FPS, N = 320, 180, 30, 45
cmd = [
    'ffmpeg', '-nostdin', '-y', '-loglevel', 'error',
    '-f', 'rawvideo', '-pix_fmt', 'rgb24', '-s', f'{W}x{H}', '-r', str(FPS), '-i', 'pipe:0',
    '-vf', 'scale=1280:720:flags=neighbor',
    '-c:v', 'libx264', '-preset', 'ultrafast', '-crf', '18',
    '-pix_fmt', 'yuv420p', '-profile:v', 'high', '-movflags', '+faststart', out
]
p = subprocess.Popen(cmd, stdin=subprocess.PIPE)
hw, hh = W // 2, H // 2
bx0, bx1, by0, by1 = int(0.18 * W), int(0.82 * W), int(0.44 * H), int(0.56 * H)
bw = (bx1 - bx0) / 8.0
def row_fill(buf, y, x0, x1, rgb):
    r, g, b = rgb
    off = (y * W + x0) * 3
    buf[off : off + (x1 - x0) * 3] = bytes((r, g, b)) * (x1 - x0)
base = bytearray(W * H * 3)
for y in range(hh):
    row_fill(base, y, 0, hw, (235, 30, 30))
    row_fill(base, y, hw, W, (30, 220, 30))
for y in range(hh, H):
    row_fill(base, y, 0, hw, (30, 60, 235))
    row_fill(base, y, hw, W, (235, 220, 30))
for y in range(max(0, by0 - 3), min(H, by1 + 3)):
    row_fill(base, y, bx0 - 3, bx1 + 3, (16, 16, 16))
for f in range(N):
    buf = bytearray(base)
    code = ((f + 1) & 0xff) or 1
    for b in range(8):
        col = (240, 240, 240) if ((code >> (7 - b)) & 1) else (20, 20, 20)
        x0 = int(round(bx0 + b * bw))
        x1 = int(round(bx0 + (b + 1) * bw))
        for y in range(by0, by1):
            row_fill(buf, y, x0, x1, col)
    p.stdin.write(buf)
p.stdin.close()
sys.exit(p.wait())
"
  "Python helper piping RGB24 test frames into `ffmpeg' to build clip.mp4.")

(defconst ecef-selftest--html
  "<!doctype html>
<html><head><meta charset='utf-8'><title>ecef video selftest</title></head>
<body style='margin:0;background:#000;'>
<video id='v' src='/clip.mp4' autoplay muted playsinline loop
       style='width:100vw;height:100vh;object-fit:fill;'></video>
<canvas id='c' width='320' height='180' style='display:none;'></canvas>
<script>
const v = document.getElementById('v');
const c = document.getElementById('c');
const ctx = c.getContext('2d', { willReadFrequently: true });
window.__st = { frames: 0, w: 0, h: 0, t: 0, err: null, powerEfficient: null };
v.addEventListener('error', () => { window.__st.err = v.error ? v.error.code : 'err'; });
if (navigator.mediaCapabilities) {
  navigator.mediaCapabilities.decodingInfo({
    type: 'file',
    video: { contentType: 'video/mp4; codecs=\"avc1.64001f\"',
             width: 1280, height: 720, bitrate: 2000000, framerate: 30 }
  }).then(r => { window.__st.powerEfficient = !!r.powerEfficient; })
    .catch(() => { window.__st.powerEfficient = false; });
}
function onFrame() {
  window.__st.frames++;
  window.__st.w = v.videoWidth;
  window.__st.h = v.videoHeight;
  window.__st.t = v.currentTime;
  v.requestVideoFrameCallback(onFrame);
}
v.requestVideoFrameCallback(onFrame);
window.__sample = function() {
  const W = 320, H = 180;
  ctx.drawImage(v, 0, 0, W, H);
  const d = ctx.getImageData(0, 0, W, H).data;
  function meanBox(nx0, ny0, nx1, ny1) {
    const x0 = Math.floor(nx0 * W), x1 = Math.floor(nx1 * W);
    const y0 = Math.floor(ny0 * H), y1 = Math.floor(ny1 * H);
    let sr = 0, sg = 0, sb = 0, n = 0;
    for (let y = y0; y < y1; y++)
      for (let x = x0; x < x1; x++) {
        const i = (y * W + x) * 4;
        sr += d[i]; sg += d[i + 1]; sb += d[i + 2]; n++;
      }
    return n ? [sr / n, sg / n, sb / n] : [0, 0, 0];
  }
  const exp = { TL: [235, 30, 30], TR: [30, 220, 30], BL: [30, 60, 235], BR: [235, 220, 30] };
  const boxes = {
    TL: [0.10, 0.10, 0.40, 0.35], TR: [0.60, 0.10, 0.90, 0.35],
    BL: [0.10, 0.65, 0.40, 0.90], BR: [0.60, 0.65, 0.90, 0.90]
  };
  const fails = [];
  for (const k of Object.keys(boxes)) {
    const m = meanBox(...boxes[k]);
    const diff = Math.max(Math.abs(m[0] - exp[k][0]),
                          Math.abs(m[1] - exp[k][1]),
                          Math.abs(m[2] - exp[k][2]));
    if (diff > 40) fails.push(k + ':diff=' + diff.toFixed(1));
  }
  const bx0 = 0.18, bx1 = 0.82, by0 = 0.44, by1 = 0.56, bw = (bx1 - bx0) / 8;
  let code = 0;
  for (let b = 0; b < 8; b++) {
    const m = meanBox(bx0 + (b + 0.25) * bw, by0 + 0.25 * (by1 - by0),
                      bx0 + (b + 0.75) * bw, by0 + 0.75 * (by1 - by0));
    const luma = 0.299 * m[0] + 0.587 * m[1] + 0.114 * m[2];
    if (luma >= 165) code = (code << 1) | 1;
    else if (luma <= 95) code = (code << 1) | 0;
    else { code = (code << 1) | (luma >= 130 ? 1 : 0); fails.push('bit' + b + '=' + Math.round(luma)); }
  }
  if (code === 0) fails.push('barcode=0');
  return { ok: fails.length === 0, barcode: code, frames: window.__st.frames,
           w: window.__st.w, h: window.__st.h, fails: fails };
};
</script></body></html>"
  "HTML player fixture for `ecef-video-selftest'.")

(defun ecef-selftest--http-start (dir)
  "Start a loopback HTTP server serving DIR; return (PROC . PORT)."
  (let ((srv nil))
    (setq srv
          (make-network-process
           :name "ecef-selftest-http"
           :server t
           :host "127.0.0.1"
           :service 0
           :family 'ipv4
           :coding 'binary
           :noquery t
           :filter
           (lambda (cli chunk)
             (set-process-coding-system cli 'binary 'binary)
             (let ((buf (concat (or (process-get cli :req) "") chunk)))
               (process-put cli :req buf)
               (when (string-match "\r\n\r\n" buf)
                 (let* ((req-path (if (string-match "^\\(?:GET\\|HEAD\\) \\([^ ?\r\n]+\\)" buf)
                                      (match-string 1 buf)
                                    "/"))
                        (head-p (string-prefix-p "HEAD " buf))
                        (rel (string-remove-prefix "/" req-path))
                        (full (expand-file-name
                               (if (string-empty-p rel) "selftest.html" rel) dir))
                        (mime (if (string-suffix-p ".mp4" full) "video/mp4" "text/html")))
                   (if (not (and (string-prefix-p (file-name-as-directory dir) full)
                                 (file-regular-p full)))
                       (progn
                         (process-send-string cli "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                         (delete-process cli))
                     (let* ((coding-system-for-read 'binary)
                            (coding-system-for-write 'binary)
                            (data (with-temp-buffer
                                    (set-buffer-multibyte nil)
                                    (insert-file-contents-literally full)
                                    (buffer-string)))
                            (total (string-bytes data))
                            (start 0)
                            (end (1- total))
                            (partial nil))
                       (when (string-match "^Range:[ \t]*bytes=\\([0-9]+\\)-\\([0-9]*\\)" buf)
                         (setq start (string-to-number (match-string 1 buf))
                               end (if (string-empty-p (match-string 2 buf))
                                       (1- total)
                                     (min (1- total) (string-to-number (match-string 2 buf))))
                               partial t))
                       (let* ((slice (if (<= start end)
                                         (substring data start (1+ end))
                                       ""))
                              (slen (string-bytes slice))
                              (hdr (if partial
                                       (format "HTTP/1.1 206 Partial Content\r\nContent-Type: %s\r\nAccept-Ranges: bytes\r\nContent-Range: bytes %d-%d/%d\r\nContent-Length: %d\r\nConnection: close\r\n\r\n"
                                               mime start end total slen)
                                     (format "HTTP/1.1 200 OK\r\nContent-Type: %s\r\nAccept-Ranges: bytes\r\nContent-Length: %d\r\nConnection: close\r\n\r\n"
                                             mime total)))
                              (hdr-bytes (string-to-unibyte hdr)))
                         (process-send-string cli (if head-p hdr-bytes (concat hdr-bytes slice)))
                         (process-send-eof cli)
                         (run-with-timer 0.2 nil (lambda ()
                                                   (when (process-live-p cli)
                                                     (delete-process cli)))))))))))))
    (cons srv (process-contact srv :service))))

(defun ecef-selftest--view-buffer (state)
  "Return the live view buffer for STATE, tracking EWM surface re-pairing."
  (let* ((vid (plist-get state :id))
         (vbuf (and vid (boundp 'ecef--views) (gethash vid ecef--views)))
         (buf (or vbuf (plist-get state :buf))))
    (and (buffer-live-p buf) buf)))

(defun ecef-selftest--cleanup (state)
  "Tear down temporary view, HTTP server, and scratch dir in STATE."
  (let ((srv (plist-get state :srv))
        (buf (ecef-selftest--view-buffer state))
        (prev-buf (plist-get state :prev-buf))
        (dir (plist-get state :dir)))
    (when (and buf (buffer-live-p prev-buf)
               (eq (window-buffer (selected-window)) buf))
      (switch-to-buffer prev-buf))
    (when buf
      (let ((kill-buffer-query-functions nil))
        (if (and (fboundp 'ecef-close)
                 (buffer-local-value 'ecef--toplevel buf))
            (with-current-buffer buf (ecef-close))
          (kill-buffer buf))))
    (when (process-live-p srv)
      (delete-process srv))
    (when (and dir (file-directory-p dir))
      (ignore-errors (delete-directory dir t)))))

(defun ecef-selftest--finish (state ok detail)
  "Finalize selftest STATE with OK and DETAIL, clean up, and report."
  (unless (plist-get state :done)
    (plist-put state :done t)
    (when (timerp (plist-get state :timer))
      (cancel-timer (plist-get state :timer)))
    (ecef-selftest--cleanup state)
    (let* ((path (or (plist-get state :path) "unknown"))
           (hi ecef--hello-info)
           (diag (plist-get state :diag))
           (gl (plist-get diag :gl))
           (va (plist-get diag :vaapi))
           (status (if ok "PASS" "FAIL"))
           (summary (format "ecef-video-selftest: %s (decode=%s, option=%S, vaapi_requested=%s, %s)"
                            status path ecef-hardware-video-decode
                            (if (plist-get hi :vaapi_requested) "yes" "no")
                            detail))
           (out-buf (get-buffer-create "*ecef-video-selftest*"))
           (cb (plist-get state :callback)))
      (with-current-buffer out-buf
        (let ((inhibit-read-only t))
          (erase-buffer)
          (insert (format "ecef video self-test: %s\n" status))
          (insert (format "Decode path:         %s\n" path))
          (insert (format "Option:              ecef-hardware-video-decode=%S\n"
                          ecef-hardware-video-decode))
          (insert (format "Host flags:          hw_accel=%s vaapi_requested=%s\n"
                          (if (plist-get hi :hw_accel) "yes" "no")
                          (if (plist-get hi :vaapi_requested) "yes" "no")))
          (when gl
            (insert (format "GL renderer:         %s (%s)\n"
                            (or (plist-get gl :renderer) "unknown")
                            (or (plist-get gl :version) ""))))
          (when va
            (insert (format "VA-API driver:       %s | %s\n"
                            (or (plist-get va :status) "unknown")
                            (or (plist-get va :vendor) ""))))
          (insert (format "Verification:        %s\n" detail))))
      (unless cb
        (display-buffer out-buf))
      (message "%s" summary)
      (when cb
        (funcall cb (list :ok ok :path path :detail detail :summary summary))))))

(defun ecef-selftest--sample-frames (state)
  "Capture two canvas samples 0.25s apart for STATE and finish the selftest."
  (let ((vid (plist-get state :id))
        (pe (plist-get state :pe)))
    (ecef--eval-js
     vid "window.__sample()"
     (lambda (s1 _e1)
       (unless (plist-get state :done)
         (run-with-timer
          0.25 nil
          (lambda ()
            (when (and (not (plist-get state :done))
                       (ecef-selftest--view-buffer state))
              (ecef--eval-js
               vid "window.__sample()"
               (lambda (s2 _e2)
                 (let* ((ok1 (and (listp s1) (eq (plist-get s1 :ok) t)))
                        (ok2 (and (listp s2) (eq (plist-get s2 :ok) t)))
                        (bc1 (and (listp s1) (plist-get s1 :barcode)))
                        (bc2 (and (listp s2) (plist-get s2 :barcode)))
                        (w (and (listp s2) (plist-get s2 :w)))
                        (h (and (listp s2) (plist-get s2 :h)))
                        (ok (and ok1 ok2 (not (equal bc1 bc2))
                                 (eql w 1280) (eql h 720)))
                        (detail (format "%sx%s bc=%S->%S powerEfficient=%s fail1=%S fail2=%S"
                                        w h bc1 bc2 pe
                                        (and (listp s1) (plist-get s1 :fails))
                                        (and (listp s2) (plist-get s2 :fails)))))
                   (ecef-selftest--finish state ok detail)))
               0))))))
     0)))

(defun ecef-selftest--poll (state)
  "Poll playback in STATE until sample frames pass or fail."
  (unless (plist-get state :done)
    (let ((buf (ecef-selftest--view-buffer state))
          (vid (plist-get state :id)))
      (cond
       ((or (null buf) (null vid))
        (ecef-selftest--finish state nil "selftest buffer closed"))
       ((> (- (float-time) (plist-get state :t0)) 15.0)
        (ecef-selftest--finish state nil "timeout waiting for video frames"))
       (t
        (ecef--eval-js
         vid "window.__st"
         (lambda (st _err)
           (unless (plist-get state :done)
             (cond
              ((and (listp st) (plist-get st :err))
               (ecef-selftest--finish state nil (format "video error=%S" (plist-get st :err))))
              ((and (listp st) (>= (or (plist-get st :frames) 0) 6))
               (let* ((hi ecef--hello-info)
                      (vaapi-req (eq (plist-get hi :vaapi_requested) t))
                      (pe (eq (plist-get st :powerEfficient) t))
                      (path (if (and vaapi-req pe) "VA-API hardware" "software")))
                 (plist-put state :path path)
                 (plist-put state :pe pe)
                 (ecef-selftest--sample-frames state)))
              (t
               (plist-put state :timer
                          (run-with-timer 0.1 nil #'ecef-selftest--poll state))))))
         0))))))

;;;###autoload
(defun ecef-video-selftest (&optional callback)
  "Run an interactive video pixel-correctness self-test in `ecef'.
Generates a short H.264 4-quadrant test clip with `ffmpeg', plays it
in a temporary view, checks decoded frame colors and temporal barcode
progression, and reports PASS/FAIL along with the decode path used.
When CALLBACK is non-nil, call it with a result plist on completion."
  (interactive)
  (let ((state (list :done nil :callback callback :prev-buf (current-buffer))))
    (cond
     ((not (executable-find "ffmpeg"))
      (ecef-selftest--finish state nil "ffmpeg not found in PATH"))
     ((not (executable-find "python3"))
      (ecef-selftest--finish state nil "python3 not found in PATH"))
     (t
      (let* ((dir (file-name-as-directory (make-temp-file "ecef-selftest-" t)))
             (clip (expand-file-name "clip.mp4" dir))
             (html (expand-file-name "selftest.html" dir)))
        (plist-put state :dir dir)
        (with-temp-file html (insert ecef-selftest--html))
        (message "ecef-video-selftest: generating test clip...")
        (make-process
         :name "ecef-selftest-gen"
         :buffer nil
         :noquery t
         :command (list "python3" "-c" ecef-selftest--gen-py clip)
         :sentinel
         (lambda (proc _ev)
           (when (memq (process-status proc) '(exit signal))
             (if (or (/= (process-exit-status proc) 0)
                     (not (file-exists-p clip)))
                 (ecef-selftest--finish state nil "failed to encode H.264 test clip with ffmpeg")
               (let* ((srv (ecef-selftest--http-start dir))
                      (url (format "http://127.0.0.1:%d/selftest.html" (cdr srv)))
                      (buf (ecef-new url)))
                 (plist-put state :srv (car srv))
                 (plist-put state :buf buf)
                 (plist-put state :id (buffer-local-value 'ecef--id buf))
                 (plist-put state :t0 (float-time))
                 (when ecef--host-ready
                   (ignore-errors
                     (ecef--request-diag (lambda (d) (plist-put state :diag d)))))
                 (plist-put state :timer
                            (run-with-timer 0.2 nil #'ecef-selftest--poll state))))))))))))

(provide 'ecef-selftest)
;;; ecef-selftest.el ends here
