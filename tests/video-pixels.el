;;; video-pixels.el --- Video pixel-correctness test (canvas + X11 screenshot) -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Verifies decoded video pixels via BOTH:
;;  (a) same-origin canvas.drawImage(video) -> getImageData (quadrant RGB,
;;      interior uniformity stddev, and 8-bit temporal frame barcode), and
;;  (b) an actual X11 screenshot of the embedded ecef view window (catching
;;      dmabuf/EGL/DRI3/compositor import corruption that canvas cannot see).
;;
;; Env knobs:
;;  ECEF_VIDEO_DECODE_MODE    "auto" (default), "vaapi" / "t", or "sw" / "nil"
;;  ECEF_VIDEO_PIXELS_QUICK   non-empty => run only h264-1080p60 (Tier-1 fast)
;;  ECEF_VIDEO_PIXELS_CLIPS   comma-separated clip names (overrides QUICK)
;;  ECEF_VIDEO_PIXELS_CLIP_DIR pre-generated clips dir (optional)

;;; Code:

(require 'ecef-test-lib)
(require 'json)
(declare-function ecef-video-selftest "ecef-selftest" (&optional callback))

(defvar ecef-vp--mode (or (getenv "ECEF_VIDEO_DECODE_MODE") "auto"))

;; Configure decode mode BEFORE ecef-host is spawned.
(cond
 ((member ecef-vp--mode '("sw" "nil" "software"))
  (when (boundp 'ecef-hardware-video-decode)
    (setq ecef-hardware-video-decode nil)))
 ((member ecef-vp--mode '("vaapi" "t" "hw"))
  (when (boundp 'ecef-hardware-video-decode)
    (setq ecef-hardware-video-decode t)))
 (t
  (when (boundp 'ecef-hardware-video-decode)
    (setq ecef-hardware-video-decode 'auto))))

(when (bound-and-true-p ecef-hardware-video-decode)
  (ecef-test-enable-vaapi-logging))

(defvar ecef-vp--script
  (expand-file-name "tests/video_pixels.py"
                    (or (getenv "ECEF_TEST_PROJ")
                        (expand-file-name ".." (file-name-directory (or load-file-name buffer-file-name))))))

(defvar ecef-vp--dir
  (file-name-as-directory (expand-file-name "video-pixels" ecef-test-out-dir)))
(make-directory ecef-vp--dir t)

(defconst ecef-vp--clip-meta
  '(("h264-1080p60" . ("h264-1080p60.mp4" 1920 1080 60 nil "video/mp4; codecs=\"avc1.64002a\""))
    ("vp9-1080p"    . ("vp9-1080p.webm"   1920 1080 30 nil "video/webm; codecs=\"vp09.00.41.08\""))
    ("av1-1080p"    . ("av1-1080p.mp4"    1920 1080 30 t   "video/mp4; codecs=\"av01.0.08M.08\""))
    ("hevc-1080p"   . ("hevc-1080p.mp4"   1920 1080 30 t   "video/mp4; codecs=\"hvc1.1.6.L120.90\""))
    ("h264-4k30"    . ("h264-4k30.mp4"    3840 2160 30 nil "video/mp4; codecs=\"avc1.640033\"")))
  "Alist mapping clip name to (FILENAME WIDTH HEIGHT FPS OPTIONAL-P MIME).")

(defconst ecef-vp--player-html
  "<!doctype html>
<html>
<head><meta charset='utf-8'><title>Video Pixels</title></head>
<body style='margin:0;padding:0;overflow:hidden;background:#000;'>
<video id='v' autoplay muted playsinline loop
       style='position:fixed;left:0;top:0;width:100vw;height:100vh;object-fit:fill;background:#000;'></video>
<canvas id='c' width='320' height='180' style='display:none;'></canvas>
<script>
const v = document.getElementById('v');
const c = document.getElementById('c');
const ctx = c.getContext('2d', { willReadFrequently: true });
window.__vp = { frames: 0, w: 0, h: 0, t: 0, err: null };
v.addEventListener('error', () => {
  window.__vp.err = v.error ? v.error.code : 'unknown';
});
let loadGen = 0;
let loadedGen = 0;
function onFrame() {
  // WHY: ignore frames still firing from a previous clip or seek while
  // __loadClip is reloading v.src, so waiters never resolve on stale frames
  // mid-reload.
  if (loadedGen === loadGen && loadGen > 0) {
    window.__vp.frames++;
    window.__vp.w = v.videoWidth;
    window.__vp.h = v.videoHeight;
    window.__vp.t = v.currentTime;
  }
  v.requestVideoFrameCallback(onFrame);
}
v.requestVideoFrameCallback(onFrame);

window.__loadClip = function(src, mime, w, h, fps) {
  const gen = ++loadGen;
  window.__vp = { frames: 0, w: 0, h: 0, t: 0, err: null, powerEfficient: null };
  v.addEventListener('loadeddata', () => {
    if (loadGen === gen) loadedGen = gen;
  }, { once: true });
  if (mime && navigator.mediaCapabilities) {
    navigator.mediaCapabilities.decodingInfo({
      type: 'file',
      video: {
        contentType: mime,
        width: w || 1920,
        height: h || 1080,
        bitrate: 2000000,
        framerate: fps || 30
      }
    }).then(r => { window.__vp.powerEfficient = !!r.powerEfficient; })
      .catch(() => { window.__vp.powerEfficient = false; });
  }
  v.src = src;
  v.load();
  const p = v.play();
  if (p && p.catch) p.catch(() => {});
  return true;
};

window.__seekRes = null;
window.__seekTo = function(target) {
  window.__seekRes = null;
  const dest = Math.min(target, Math.max(0.2, (isFinite(v.duration) ? v.duration : 5.0) - 0.5));
  let framesAfter = 0;
  function done() {
    window.__seekRes = { ok: true, t: v.currentTime, target: dest, framesAfter: framesAfter };
  }
  function waitFrames() {
    framesAfter++;
    if (framesAfter >= 3) done();
    else v.requestVideoFrameCallback(waitFrames);
  }
  const onSeeked = () => {
    v.removeEventListener('seeked', onSeeked);
    if (v.paused) { const p = v.play(); if (p && p.catch) p.catch(() => {}); }
    v.requestVideoFrameCallback(waitFrames);
  };
  v.addEventListener('seeked', onSeeked);
  v.currentTime = dest;
};

window.__sampleCanvas = function() {
  const W = 320, H = 180;
  ctx.drawImage(v, 0, 0, W, H);
  const data = ctx.getImageData(0, 0, W, H).data;
  function stats(nx0, ny0, nx1, ny1) {
    const x0 = Math.floor(nx0 * W), x1 = Math.floor(nx1 * W);
    const y0 = Math.floor(ny0 * H), y1 = Math.floor(ny1 * H);
    let sr = 0, sg = 0, sb = 0, n = 0;
    for (let y = y0; y < y1; y++) {
      for (let x = x0; x < x1; x++) {
        const i = (y * W + x) * 4;
        sr += data[i]; sg += data[i + 1]; sb += data[i + 2]; n++;
      }
    }
    if (!n) return { mean: [0,0,0], std: [999,999,999] };
    const mr = sr / n, mg = sg / n, mb = sb / n;
    let vr = 0, vg = 0, vb = 0;
    for (let y = y0; y < y1; y++) {
      for (let x = x0; x < x1; x++) {
        const i = (y * W + x) * 4;
        vr += (data[i] - mr) ** 2;
        vg += (data[i + 1] - mg) ** 2;
        vb += (data[i + 2] - mb) ** 2;
      }
    }
    return {
      mean: [Math.round(mr * 10) / 10, Math.round(mg * 10) / 10, Math.round(mb * 10) / 10],
      std: [Math.round(Math.sqrt(vr / n) * 10) / 10,
            Math.round(Math.sqrt(vg / n) * 10) / 10,
            Math.round(Math.sqrt(vb / n) * 10) / 10]
    };
  }
  const exp = { TL: [235, 30, 30], TR: [30, 220, 30], BL: [30, 60, 235], BR: [235, 220, 30] };
  const boxes = {
    TL: [0.10, 0.10, 0.40, 0.35],
    TR: [0.60, 0.10, 0.90, 0.35],
    BL: [0.10, 0.65, 0.40, 0.90],
    BR: [0.60, 0.65, 0.90, 0.90]
  };
  const failures = [];
  const quads = {};
  for (const k of Object.keys(boxes)) {
    const st = stats(...boxes[k]);
    const diff = Math.max(Math.abs(st.mean[0] - exp[k][0]),
                          Math.abs(st.mean[1] - exp[k][1]),
                          Math.abs(st.mean[2] - exp[k][2]));
    const maxStd = Math.max(st.std[0], st.std[1], st.std[2]);
    quads[k] = { mean: st.mean, maxDiff: Math.round(diff * 10) / 10, maxStd: maxStd };
    if (diff > 40) failures.push(k + ' color diff=' + diff.toFixed(1));
    if (maxStd > 22) failures.push(k + ' std=' + maxStd.toFixed(1));
  }
  // 8-bit barcode in center strip x=[0.18..0.82], y=[0.44..0.56]
  const bx0 = 0.18, bx1 = 0.82, by0 = 0.44, by1 = 0.56, bw = (bx1 - bx0) / 8;
  let code = 0;
  const lumas = [];
  for (let b = 0; b < 8; b++) {
    const st = stats(bx0 + (b + 0.25) * bw, by0 + 0.25 * (by1 - by0),
                     bx0 + (b + 0.75) * bw, by0 + 0.75 * (by1 - by0));
    const luma = 0.299 * st.mean[0] + 0.587 * st.mean[1] + 0.114 * st.mean[2];
    lumas.push(Math.round(luma));
    if (luma >= 165) code = (code << 1) | 1;
    else if (luma <= 95) code = (code << 1) | 0;
    else { code = (code << 1) | (luma >= 130 ? 1 : 0); failures.push('bit' + b + ' ambig=' + Math.round(luma)); }
  }
  if (code === 0) failures.push('barcode=0');
  return {
    ok: failures.length === 0,
    barcode: code,
    frames: window.__vp.frames,
    w: window.__vp.w,
    h: window.__vp.h,
    quads: quads,
    lumas: lumas,
    failures: failures
  };
};
</script>
</body>
</html>
")

(defun ecef-vp--parse-json (str)
  "Parse JSON STR into a plist, returning nil on failure."
  (ignore-errors
    (json-parse-string str :object-type 'plist :array-type 'list
                       :null-object nil :false-object nil)))

(defun ecef-vp--capture-x11 (xid shot-path)
  "Capture embedded X11 window XID to SHOT-PATH using ImageMagick `import'."
  (let* ((hex (format "0x%x" xid))
         (rc (call-process "import" nil nil nil "-window" hex (concat "png:" shot-path))))
    (if (and (eql rc 0) (file-exists-p shot-path)
             (> (file-attribute-size (file-attributes shot-path)) 100))
        t
      ;; Fallback: crop root window at XID's absolute coordinates
      (let* ((info (ecef-test-x-info xid))
             (x (plist-get info :abs-x))
             (y (plist-get info :abs-y))
             (w (plist-get info :width))
             (h (plist-get info :height)))
        (when (and x y w h (> w 0) (> h 0))
          (let ((rc2 (call-process
                      "import" nil nil nil "-window" "root" "-crop"
                      (format "%dx%d+%d+%d" w h x y)
                      "+repage" (concat "png:" shot-path))))
            (and (eql rc2 0) (file-exists-p shot-path))))))))

(defun ecef-vp--decode-info (power-efficient)
  "Return plist (:vaapi-req BOOL :mode-ok BOOL :path STR) for POWER-EFFICIENT."
  (let* ((vaapi-req (and (boundp 'ecef--hello-info)
                         (eq (plist-get ecef--hello-info :vaapi_requested) t)))
         (sw-mode (member ecef-vp--mode '("sw" "nil" "software")))
         (vaapi-mode (member ecef-vp--mode '("vaapi" "t" "hw")))
         (mode-ok (cond (vaapi-mode vaapi-req)
                        (sw-mode (not vaapi-req))
                        (t t)))
         (path (if (and vaapi-req power-efficient (not sw-mode))
                   "vaapi"
                 "software")))
    (list :vaapi-req vaapi-req :mode-ok mode-ok :path path)))

(defun ecef-vp--clips-to-run ()
  "Return list of clip names to run from env vars."
  (let ((env-clips (getenv "ECEF_VIDEO_PIXELS_CLIPS"))
        (quick (getenv "ECEF_VIDEO_PIXELS_QUICK")))
    (cond
     ((and env-clips (not (string-empty-p env-clips)))
      (split-string env-clips "," t "[ \t\n]+"))
     ((and quick (not (string-empty-p quick)))
      '("h264-1080p60"))
     (t
      '("h264-1080p60" "vp9-1080p" "av1-1080p" "hevc-1080p" "h264-4k30")))))

(ecef-test-deftest
  (cond
   ((not (executable-find "ffmpeg"))
    (ecef-test-skip "video-pixels" "ffmpeg not installed"))
   ((not (executable-find "import"))
    (ecef-test-skip "video-pixels" "ImageMagick import not installed"))
   (t
    (let* ((clips (ecef-vp--clips-to-run))
           (clip-dir (or (let ((d (getenv "ECEF_VIDEO_PIXELS_CLIP_DIR")))
                           (and d (not (string-empty-p d)) (file-name-as-directory d)))
                         ecef-vp--dir))
           (gen-map (make-hash-table :test 'equal)))
      (make-directory clip-dir t)
      (with-temp-file (expand-file-name "player.html" clip-dir)
        (insert ecef-vp--player-html))

      ;; Generate any missing clips
      (let* ((gen (ecef-test-run-proc
                   "python3" ecef-vp--script "generate"
                   "--out-dir" clip-dir
                   "--clips" (mapconcat #'identity clips ",")))
             (parsed (ecef-vp--parse-json (or (cdr gen) ""))))
        (dolist (entry parsed)
          (puthash (plist-get entry :name) entry gen-map)))

      (let* ((srv-proc (ecef-test-start-proc "python3" "-u" ecef-vp--script "serve" "--dir" clip-dir))
             (srv-port nil))
        (push (lambda () (when (process-live-p srv-proc) (delete-process srv-proc)))
              ecef-test--cleanup-fns)
        (ecef-test-await
         (with-current-buffer (process-buffer srv-proc)
           (goto-char (point-min))
           (when (re-search-forward "^PORT \\([0-9]+\\)$" nil t)
             (setq srv-port (string-to-number (match-string 1)))
             t))
         10)
        (let* ((srv (cons srv-proc srv-port))
               (base-url (format "http://127.0.0.1:%d" (cdr srv)))
               (buf (ecef-test-open (concat base-url "/player.html") 25))
               (vid (buffer-local-value 'ecef--id buf))
               (xid (buffer-local-value 'ecef--xid buf))
               (played-any nil))
        (ecef-test-await-geom xid (get-buffer-window buf) 8)
        (ecef-test-sleep 0.2)

        (dolist (clip clips)
          (let* ((meta (cdr (assoc clip ecef-vp--clip-meta)))
                 (fname (nth 0 meta))
                 (exp-w (nth 1 meta))
                 (exp-h (nth 2 meta))
                 (fps   (nth 3 meta))
                 (opt-p (nth 4 meta))
                 (mime  (nth 5 meta))
                 (gen-info (gethash clip gen-map))
                 (gen-status (plist-get gen-info :status)))
            (cond
             ((not (equal gen-status "ok"))
              (if opt-p
                  (ecef-test-skip (format "video-pixels-%s" clip)
                                 (format "clip skipped: %s" (or (plist-get gen-info :reason) gen-status)))
                (ecef-test-report (format "video-pixels-%s" clip) nil
                                 (format "clip generation failed: %S" gen-info))))
             (t
              (ecef-test-js vid (format "window.__loadClip('/%s', %s, %d, %d, %d)"
                                       fname (json-serialize mime) exp-w exp-h fps)
                           0)
              (let ((ready (ecef-test-await
                            (let ((st (ecef-test-js vid "window.__vp" 0)))
                              (and (listp st)
                                   (or (plist-get st :err)
                                       (>= (or (plist-get st :frames) 0) 6))
                                   st))
                            15)))
                (let* ((st (or ready (ecef-test-js vid "window.__vp" 0)))
                       (err (and (listp st) (plist-get st :err)))
                       (frames (and (listp st) (or (plist-get st :frames) 0))))
                  (cond
                   ((and opt-p (or err (< frames 6)))
                    (ecef-test-skip (format "video-pixels-%s" clip)
                                   (format "optional codec unsupported/undecodable (state=%S)" st)))
                   ((or err (< frames 6))
                    (ecef-test-report (format "video-pixels-%s-canvas" clip) nil
                                     (format "playback failed mode=%s state=%S" ecef-vp--mode st))
                    (ecef-test-report (format "video-pixels-%s-x11" clip) nil
                                     (format "skipped due to playback failure mode=%s" ecef-vp--mode)))
                   (t
                    (setq played-any t)
                    ;; (a) Canvas pixel-correctness check (2 samples to verify temporal progression)
                    (let* ((s1 (ecef-test-js vid "window.__sampleCanvas()" 0))
                           (pe (and (listp st) (eq (plist-get st :powerEfficient) t)))
                           (dinfo (ecef-vp--decode-info pe))
                           (path-str (plist-get dinfo :path))
                           (mode-ok (plist-get dinfo :mode-ok))
                           (vaapi-req (plist-get dinfo :vaapi-req)))
                      (ecef-test-sleep 0.25)
                      (let* ((s2 (ecef-test-js vid "window.__sampleCanvas()" 0))
                             (ok1 (and (listp s1) (eq (plist-get s1 :ok) t)))
                             (ok2 (and (listp s2) (eq (plist-get s2 :ok) t)))
                             (bc1 (and (listp s1) (plist-get s1 :barcode)))
                             (bc2 (and (listp s2) (plist-get s2 :barcode)))
                             (f1  (and (listp s1) (or (plist-get s1 :frames) 0)))
                             (f2  (and (listp s2) (or (plist-get s2 :frames) 0)))
                             (w2  (and (listp s2) (plist-get s2 :w)))
                             (h2  (and (listp s2) (plist-get s2 :h)))
                             (moving (and (not (equal bc1 bc2)) (> f2 f1))))
                        (ecef-test-report
                         (format "video-pixels-%s-canvas" clip)
                         (and ok1 ok2 moving mode-ok (eql w2 exp-w) (eql h2 exp-h))
                         (format "mode=%s path=%s vaapi_req=%s pe=%s %sx%s bc=%S->%S frames=%d->%d fail1=%S fail2=%S"
                                 ecef-vp--mode path-str vaapi-req pe w2 h2 bc1 bc2 f1 f2
                                 (and (listp s1) (plist-get s1 :failures))
                                 (and (listp s2) (plist-get s2 :failures)))))

                      ;; (b) X11 window screenshot pixel-correctness check (catches compositor/import bugs)
                      (let* ((shot (expand-file-name
                                    (format "shot-%s-%s.png" ecef-vp--mode clip)
                                    ecef-test-out-dir))
                             (cap-ok (ecef-vp--capture-x11 xid shot)))
                        (if (not cap-ok)
                            (ecef-test-report (format "video-pixels-%s-x11" clip) nil
                                             (format "X11 capture failed xid=0x%x" xid))
                          (let* ((ver (ecef-test-run-proc
                                       "python3" ecef-vp--script "verify" "--image" shot))
                                 (vres (ecef-vp--parse-json (or (cdr ver) "")))
                                 (st-m (and (listp vres) (plist-get vres :stripes))))
                            (ecef-test-report
                             (format "video-pixels-%s-x11" clip)
                             (and (eql (car ver) 0) (listp vres) (eq (plist-get vres :ok) t) mode-ok)
                             (format "mode=%s path=%s vaapi_req=%s shot=%s bc=%S size=%S stripe_ok=%S corr=%S h_ratio=%S fail=%S"
                                     ecef-vp--mode path-str vaapi-req (file-name-nondirectory shot)
                                     (and (listp vres) (plist-get vres :barcode))
                                     (and (listp vres) (plist-get vres :size))
                                     (and (listp st-m) (plist-get st-m :ok))
                                     (and (listp st-m) (plist-get st-m :adj_row_corr))
                                     (and (listp st-m) (plist-get st-m :horiz_period_ratio))
                                     (and (listp vres) (plist-get vres :failures))))))

                        ;; (c) VA-API H.264 seek pixel-correctness check (t=4.0s -> seeked + X11 pixels)
                        (when (and (equal clip "h264-1080p60")
                                   (member ecef-vp--mode '("auto" "vaapi" "t" "hw")))
                          (ecef-test-js vid "window.__seekTo(4.0); 1" 0)
                          (let* ((sres (ecef-test-await (ecef-test-js vid "window.__seekRes" 0) 10))
                                 (seek-t (and (listp sres) (plist-get sres :t)))
                                 (fa (and (listp sres) (or (plist-get sres :framesAfter) 0)))
                                 (sc (ecef-test-js vid "window.__sampleCanvas()" 0))
                                 (shot-sk (expand-file-name
                                           (format "shot-%s-h264-seek.png" ecef-vp--mode)
                                           ecef-test-out-dir))
                                 (cap-sk (ecef-vp--capture-x11 xid shot-sk))
                                 (ver-sk (and cap-sk
                                              (ecef-test-run-proc
                                               "python3" ecef-vp--script "verify" "--image" shot-sk)))
                                 (vr-sk (and ver-sk (ecef-vp--parse-json (or (cdr ver-sk) "")))))
                            (ecef-test-report
                             "video-pixels-h264-seek"
                             (and (listp sres) (eq (plist-get sres :ok) t)
                                  (numberp seek-t) (>= seek-t 3.5) (>= fa 3)
                                  (listp sc) (eq (plist-get sc :ok) t)
                                  cap-sk (eql (car ver-sk) 0)
                                  (listp vr-sk) (eq (plist-get vr-sk :ok) t) mode-ok)
                             (format "mode=%s path=%s t=%.2f fa=%d bc=%S shot_bc=%S fail=%S"
                                     ecef-vp--mode path-str (or seek-t 0.0) fa
                                     (and (listp sc) (plist-get sc :barcode))
                                     (and (listp vr-sk) (plist-get vr-sk :barcode))
                                     (and (listp vr-sk) (plist-get vr-sk :failures))))))))))))))))

        ;; 2-view concurrent VA-API H.264 playback check (side-by-side splits).
        (when (and (member ecef-vp--mode '("auto" "vaapi" "t" "hw"))
                   (equal (plist-get (gethash "h264-1080p60" gen-map) :status) "ok"))
          (let ((win1 (get-buffer-window buf))
                (buf2 nil))
            (unwind-protect
                (when (window-live-p win1)
                  (select-window win1)
                  (let ((win2 (split-window-right)))
                    (set-window-buffer win2 (get-buffer-create "*scratch*"))
                    (select-window win2)
                    (redisplay t)
                    (setq buf2 (ecef-test-open (concat base-url "/player.html") 25))
                    (when (window-live-p win1)
                      (set-window-buffer win1 buf))
                    (redisplay t)
                    (let ((vid2 (buffer-local-value 'ecef--id buf2))
                          (xid2 (buffer-local-value 'ecef--xid buf2)))
                      (ecef-test-await-geom xid (get-buffer-window buf) 8)
                      (ecef-test-await-geom xid2 (get-buffer-window buf2) 8)
                      (ecef-test-sleep 0.15)
                      (ecef-test-js vid
                                   "window.__loadClip('/h264-1080p60.mp4', \"video/mp4; codecs=\\\"avc1.64002a\\\"\", 1920, 1080, 60)"
                                   0)
                      (ecef-test-js vid2
                                   "window.__loadClip('/h264-1080p60.mp4', \"video/mp4; codecs=\\\"avc1.64002a\\\"\", 1920, 1080, 60)"
                                   0)
                      (let* ((r1 (ecef-test-await
                                  (let ((st (ecef-test-js vid "window.__vp" 0)))
                                    (and (listp st)
                                         (or (plist-get st :err)
                                             (>= (or (plist-get st :frames) 0) 6))
                                         st))
                                  15))
                             (r2 (ecef-test-await
                                  (let ((st (ecef-test-js vid2 "window.__vp" 0)))
                                    (and (listp st)
                                         (or (plist-get st :err)
                                             (>= (or (plist-get st :frames) 0) 6))
                                         st))
                                  15))
                             (c1a (ecef-test-js vid "window.__sampleCanvas()" 0))
                             (c2a (ecef-test-js vid2 "window.__sampleCanvas()" 0))
                             (_ (ecef-test-sleep 0.25))
                             (c1b (ecef-test-js vid "window.__sampleCanvas()" 0))
                             (c2b (ecef-test-js vid2 "window.__sampleCanvas()" 0))
                             (pe1 (and (listp r1) (eq (plist-get r1 :powerEfficient) t)))
                             (pe2 (and (listp r2) (eq (plist-get r2 :powerEfficient) t)))
                             (sh1 (expand-file-name
                                   (format "shot-%s-2view-1.png" ecef-vp--mode)
                                   ecef-test-out-dir))
                             (sh2 (expand-file-name
                                   (format "shot-%s-2view-2.png" ecef-vp--mode)
                                   ecef-test-out-dir))
                             (okx1 (ecef-vp--capture-x11 xid sh1))
                             (okx2 (ecef-vp--capture-x11 xid2 sh2))
                             (v1 (and okx1 (ecef-test-run-proc "python3" ecef-vp--script "verify" "--image" sh1)))
                             (v2 (and okx2 (ecef-test-run-proc "python3" ecef-vp--script "verify" "--image" sh2)))
                             (j1 (and v1 (ecef-vp--parse-json (or (cdr v1) ""))))
                             (j2 (and v2 (ecef-vp--parse-json (or (cdr v2) "")))))
                        (ecef-test-report
                         "video-pixels-h264-2views"
                         (and (listp c1a) (eq (plist-get c1a :ok) t)
                              (listp c1b) (eq (plist-get c1b :ok) t)
                              (listp c2a) (eq (plist-get c2a :ok) t)
                              (listp c2b) (eq (plist-get c2b :ok) t)
                              (not (equal (plist-get c1a :barcode) (plist-get c1b :barcode)))
                              (not (equal (plist-get c2a :barcode) (plist-get c2b :barcode)))
                              okx1 okx2 (eql (car v1) 0) (eql (car v2) 0)
                              (listp j1) (eq (plist-get j1 :ok) t)
                              (listp j2) (eq (plist-get j2 :ok) t)
                              (equal (plist-get (ecef-vp--decode-info pe1) :path)
                                     (plist-get (ecef-vp--decode-info pe2) :path)))
                         (format "mode=%s pe=(%s,%s) bc1=%S->%S bc2=%S->%S x11=(%S,%S) fail=(%S,%S)"
                                 ecef-vp--mode pe1 pe2
                                 (and (listp c1a) (plist-get c1a :barcode))
                                 (and (listp c1b) (plist-get c1b :barcode))
                                 (and (listp c2a) (plist-get c2a :barcode))
                                 (and (listp c2b) (plist-get c2b :barcode))
                                 (and (listp j1) (plist-get j1 :barcode))
                                 (and (listp j2) (plist-get j2 :barcode))
                                 (and (listp j1) (plist-get j1 :failures))
                                 (and (listp j2) (plist-get j2 :failures))))))))
              (when (buffer-live-p buf2)
                (let ((kill-buffer-query-functions nil))
                  (kill-buffer buf2)))
              (when (window-live-p win1)
                (select-window win1)
                (delete-other-windows)))))

        (when played-any
          (iter-yield-from
           (ecef-test-check-hw-decode-path "video-pixels-decode-path" vid)))

        ;; HiDPI 2x (ecef-scale-factor = 2.0) H.264 video region check in full auto mode.
        (when (and (not (getenv "ECEF_VIDEO_PIXELS_QUICK"))
                   (equal ecef-vp--mode "auto")
                   (equal (plist-get (gethash "h264-1080p60" gen-map) :status) "ok"))
          (let ((orig-scale ecef-scale-factor))
            (unwind-protect
                (progn
                  (setq ecef-scale-factor 2.0)
                  (ecef-test-cleanup-views)
                  (let* ((hbuf (ecef-test-open (concat base-url "/player.html") 25))
                         (hvid (buffer-local-value 'ecef--id hbuf))
                         (hxid (buffer-local-value 'ecef--xid hbuf)))
                    (ecef-test-await-geom hxid (get-buffer-window hbuf) 8)
                    (ecef-test-sleep 0.2)
                    (let ((dpr (ecef-test-js hvid "window.devicePixelRatio" 0)))
                      (ecef-test-js hvid
                                   "window.__loadClip('/h264-1080p60.mp4', \"video/mp4; codecs=\\\"avc1.64002a\\\"\", 1920, 1080, 60)"
                                   0)
                      (let ((hready (ecef-test-await
                                     (let ((st (ecef-test-js hvid "window.__vp" 0)))
                                       (and (listp st)
                                            (or (plist-get st :err)
                                                (>= (or (plist-get st :frames) 0) 6))
                                            st))
                                     15)))
                        (let* ((st (or hready (ecef-test-js hvid "window.__vp" 0)))
                               (s1 (ecef-test-js hvid "window.__sampleCanvas()" 0))
                               (_ (ecef-test-sleep 0.25))
                               (s2 (ecef-test-js hvid "window.__sampleCanvas()" 0))
                               (pe (and (listp st) (eq (plist-get st :powerEfficient) t)))
                               (dinfo (ecef-vp--decode-info pe))
                               (path-str (plist-get dinfo :path))
                               (bc1 (and (listp s1) (plist-get s1 :barcode)))
                               (bc2 (and (listp s2) (plist-get s2 :barcode)))
                               (shot2x (expand-file-name "shot-auto-h264-hidpi-2x.png"
                                                         ecef-test-out-dir))
                               (cap-ok (ecef-vp--capture-x11 hxid shot2x))
                               (ver (and cap-ok
                                         (ecef-test-run-proc
                                          "python3" ecef-vp--script "verify" "--image" shot2x)))
                               (vres (and ver (ecef-vp--parse-json (or (cdr ver) "")))))
                          (ecef-test-report
                           "video-pixels-h264-hidpi-2x"
                           (and (numberp dpr) (>= dpr 1.9)
                                (listp s1) (eq (plist-get s1 :ok) t)
                                (listp s2) (eq (plist-get s2 :ok) t)
                                (not (equal bc1 bc2))
                                cap-ok (eql (car ver) 0)
                                (listp vres) (eq (plist-get vres :ok) t))
                           (format "dpr=%S path=%s bc=%S->%S shot_bc=%S size=%S fail=%S"
                                   dpr path-str bc1 bc2
                                   (and (listp vres) (plist-get vres :barcode))
                                   (and (listp vres) (plist-get vres :size))
                                   (and (listp vres) (plist-get vres :failures))))
                          (iter-yield-from
                           (ecef-test-check-hw-decode-path "video-pixels-hidpi-2x-decode-path" hvid)))))))
              (setq ecef-scale-factor orig-scale))))

        (when (process-live-p (car srv))
          (delete-process (car srv)))

        ;; Verify M-x ecef-video-selftest end-to-end in quick, auto, and sw modes.
        (when (or (getenv "ECEF_VIDEO_PIXELS_QUICK")
                  (member ecef-vp--mode '("auto" "sw" "nil" "software")))
          (let ((st-res nil)
                (sw-mode (member ecef-vp--mode '("sw" "nil" "software"))))
            (ecef-video-selftest (lambda (r) (setq st-res r)))
            (ecef-test-await st-res 25)
            (let* ((st-buf (get-buffer "*ecef-video-selftest*"))
                   (st-text (and (buffer-live-p st-buf)
                                 (with-current-buffer st-buf (buffer-string)))))
              (ecef-test-report
               "video-pixels-selftest"
               (and (listp st-res)
                    (eq (plist-get st-res :ok) t)
                    (stringp st-text)
                    (string-match-p "Decode path:" st-text)
                    (or (not sw-mode)
                        (and (equal (plist-get st-res :path) "software")
                             (string-match-p "vaapi_requested=no" st-text)
                             (string-match-p "ecef-hardware-video-decode=nil" st-text))))
               (or (and (listp st-res) (plist-get st-res :summary))
                   "selftest timed out")))))))))))

;;; video-pixels.el ends here
