;;; ewm-media.el --- EWM Wayland VA-API video pixels & flicker tests -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ecef contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Executed inside a live PGTK or pwayl (native Wayland) Emacs session
;; running real headless EWM via `tests/ewm-media.sh'.
;; Verifies:
;;  1. VA-API H.264 1080p60 hardware decode (`vaapi_requested=t',
;;     `powerEfficient=t') and pixel correctness via both same-origin
;;     canvas and EWM compositor PPM screenshot (`ewm-headless-screenshot').
;;  2. `M-x ecef-video-selftest' under EWM Wayland (`VA-API hardware').
;;  3. Flicker-free tab switch and resize/split via rapid EWM compositor
;;     PPM frame capture analyzed with `tests/flicker-capture.py'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'json)
(require 'ecef)
(require 'ecef-selftest)

(declare-function ewm-headless-screenshot "ext:ewm-core" (path))

(defvar ecef-ewm-media--result nil)
(defvar ecef-ewm-media--fails 0)

(defun ecef-ewm-media--report (name ok &optional detail)
  "Record PASS/FAIL line for check NAME with OK status and optional DETAIL."
  (let ((line (concat (if ok "PASS " "FAIL ") name
                      (if (and detail (not (string-empty-p detail)))
                          (concat " " detail)
                        "")
                      "\n")))
    (unless ok (cl-incf ecef-ewm-media--fails))
    (when ecef-ewm-media--result
      (write-region line nil ecef-ewm-media--result t 'silent))))

(defun ecef-ewm-media--skip (name reason)
  "Record SKIP line for check NAME with REASON."
  (when ecef-ewm-media--result
    (write-region (format "SKIP %s %s\n" name reason)
                  nil ecef-ewm-media--result t 'silent)))

(defconst ecef-ewm-media--cam-lavfi
  (concat "color=s=640x360:c=#eb1e1e:r=30[tl];"
          "color=s=640x360:c=#1edc1e:r=30[tr];"
          "color=s=640x360:c=#1e3ceb:r=30[bl];"
          "color=s=640x360:c=#ebdc1e:r=30[br];"
          "color=s=1040x120:c=#101010:r=30[strip];"
          "color=s=160x88:c=white:r=30[bar];"
          "[tl][tr]hstack[top];[bl][br]hstack[bot];[top][bot]vstack[bg];"
          "[bg][strip]overlay=120:300[bg2];"
          "[bg2][bar]overlay=x='mod(n*28,880)+120':y=316")
  "FFmpeg lavfi graph matching QUAD_COLORS + moving center bar.")

(defconst ecef-ewm-media--cam-ppm-py
  "import importlib.util, json, os, sys
from PIL import Image
vp_path, ppm_path, rect_s = sys.argv[1:4]
sys.path.insert(0, os.path.dirname(vp_path))
spec = importlib.util.spec_from_file_location('vp', vp_path)
vp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(vp)
rx, ry, rw, rh = [int(v) for v in rect_s.split(',')]
im = Image.open(ppm_path).convert('RGB')
w, h = im.size
crop = im.crop((max(0, rx), max(0, ry), min(w, rx + rw), min(h, ry + rh)))
cw, ch = crop.size
px = crop.load()
boxes = {'TL': (0.08, 0.08, 0.38, 0.35), 'TR': (0.62, 0.08, 0.92, 0.35),
         'BL': (0.08, 0.65, 0.38, 0.92), 'BR': (0.62, 0.65, 0.92, 0.92)}
fails = []
for k, (nx0, ny0, nx1, ny1) in boxes.items():
    x0, x1 = int(nx0 * cw), int(nx1 * cw)
    y0, y1 = int(ny0 * ch), int(ny1 * ch)
    sr = sg = sb = n = 0
    for y in range(y0, y1, 2):
        for x in range(x0, x1, 2):
            r, g, b = px[x, y]
            sr += r; sg += g; sb += b; n += 1
    mr, mg, mb = sr / max(1, n), sg / max(1, n), sb / max(1, n)
    er, eg, eb = vp.QUAD_COLORS[k]
    diff = max(abs(mr - er), abs(mg - eg), abs(mb - eb))
    if diff > 55:
        fails.append(f'{k}:diff={diff:.1f}')
wx = wsum = 0.0
for y in range(int(0.45 * ch), int(0.55 * ch), 2):
    for x in range(int(0.10 * cw), int(0.90 * cw), 2):
        r, g, b = px[x, y]
        l = 0.299 * r + 0.587 * g + 0.114 * b
        if l > 160:
            wx += x * l; wsum += l
if wsum <= 0:
    fails.append('nobar')
print(json.dumps({'ok': not fails, 'barX': int(round(wx / wsum)) if wsum > 0 else -1, 'failures': fails}))
"
  "Python helper verifying camera quadrant RGB + moving center bar in PPM.")

(defun ecef-ewm-media--verify-cam-ppm (proj-dir ppm-path rect)
  "Verify V4L2 camera PPM-PATH cropped to RECT (X Y W H)."
  (let ((vp-path (expand-file-name "tests/video_pixels.py" proj-dir))
        (rect-str (format "%d,%d,%d,%d"
                          (nth 0 rect) (nth 1 rect) (nth 2 rect) (nth 3 rect))))
    (with-temp-buffer
      (let* ((rc (call-process "python3" nil t nil "-c" ecef-ewm-media--cam-ppm-py
                               vp-path ppm-path rect-str))
             (out (buffer-string))
             (parsed (ignore-errors
                       (json-parse-string out :object-type 'plist :array-type 'list
                                          :null-object nil :false-object nil))))
        (list :rc rc :json parsed :raw out)))))

(defun ecef-ewm-media--video10-busy-p ()
  "Return non-nil if `/dev/video10' is held by another process (via `fuser')."
  (when (executable-find "fuser")
    (eql (call-process "fuser" nil nil nil "/dev/video10") 0)))

(defun ecef-ewm-media--video10-holders ()
  "Return diagnostic string of PIDs and cmdlines holding `/dev/video10'."
  (if (not (executable-find "fuser"))
      "fuser unavailable"
    (let* ((raw (with-temp-buffer
                  (call-process "fuser" nil t nil "/dev/video10")
                  (string-trim (buffer-string))))
           (pids (seq-filter (lambda (s) (string-match-p "\\`[0-9]+\\'" s))
                             (split-string raw nil t)))
           (desc (mapcar (lambda (pid)
                           (let ((cmd (ignore-errors
                                        (with-temp-buffer
                                          (insert-file-contents (format "/proc/%s/cmdline" pid))
                                          (replace-regexp-in-string "\0" " " (string-trim (buffer-string))))))
                                 (ppid (ignore-errors
                                         (with-temp-buffer
                                           (insert-file-contents (format "/proc/%s/status" pid))
                                           (when (re-search-forward "^PPid:[ \t]+\\([0-9]+\\)" nil t)
                                             (match-string 1))))))
                             (format "pid=%s(ppid=%s):%s" pid (or ppid "?") (or cmd "?"))))
                         pids)))
      (if desc (string-join desc "; ") (format "raw=%S" raw)))))

(defun ecef-ewm-media--stop-proc (proc)
  "Stop subprocess PROC cleanly with SIGTERM then delete."
  (when (and proc (process-live-p proc))
    (ignore-errors (signal-process proc 'SIGTERM))
    (let ((dl (+ (float-time) 3.0)))
      (while (and (process-live-p proc) (< (float-time) dl))
        (accept-process-output proc 0.05)))
    (when (process-live-p proc)
      (delete-process proc))))

(defun ecef-ewm-media--record-440 (proj-dir monitor-src &optional secs)
  "Measure (RMS . MAG440) on MONITOR-SRC over SECS via cuj/runner.py."
  (let* ((runner (expand-file-name "tests/cuj/runner.py" proj-dir))
         (dur (format "%.2f" (or secs 0.7)))
         (py "import importlib.util, json, sys; spec = importlib.util.spec_from_file_location('r', sys.argv[1]); r = importlib.util.module_from_spec(spec); spec.loader.exec_module(r); print(json.dumps(list(r.record_audio_rms_and_440(sys.argv[2], float(sys.argv[3])))))"))
    (with-temp-buffer
      (let* ((rc (call-process "python3" nil t nil "-c" py runner monitor-src dur))
             (out (string-trim (buffer-string)))
             (parsed (and (eql rc 0)
                          (ignore-errors
                            (json-parse-string out :array-type 'list
                                               :null-object nil :false-object nil)))))
        (if (= (length parsed) 2)
            (cons (float (nth 0 parsed)) (float (nth 1 parsed)))
          (cons 0.0 0.0))))))

(defun ecef-ewm-media--wait (pred &optional timeout)
  "Pump Emacs events until PRED returns non-nil or TIMEOUT seconds elapse."
  (let ((deadline (+ (float-time) (or timeout 20.0)))
        (val nil))
    (while (and (not (setq val (funcall pred)))
                (< (float-time) deadline))
      (accept-process-output nil 0.04)
      (redisplay)
      (sleep-for 0.02))
    val))

(defun ecef-ewm-media--pump (secs)
  "Pump Emacs events and redisplay for SECS seconds."
  (let ((deadline (+ (float-time) secs)))
    (while (< (float-time) deadline)
      (accept-process-output nil 0.03)
      (redisplay)
      (sleep-for 0.015))))

(defun ecef-ewm-media--find-surface-buf (vid)
  "Return the live `ewm-surface-mode' buffer paired to view VID, or nil."
  (let ((b (gethash vid ecef--views)))
    (and (buffer-live-p b)
         (with-current-buffer b
           (and (derived-mode-p 'ewm-surface-mode)
                (bound-and-true-p ecef-page-mode)))
         b)))

(defun ecef-ewm-media--open (url &optional timeout)
  "Open URL in a new EWM view and wait for its paired `ewm-surface-mode' buffer."
  (let* ((st (ecef-new url))
         (vid (buffer-local-value 'ecef--id st))
         (buf (ecef-ewm-media--wait
               (lambda () (ecef-ewm-media--find-surface-buf vid))
               (or timeout 25.0))))
    buf))

(defun ecef-ewm-media--eval-js (buf code &optional world)
  "Synchronously evaluate JS CODE in BUF (WORLD defaults to 0)."
  (let ((done nil) (val nil) (err nil))
    (with-current-buffer buf
      (ecef--eval-js ecef--id code
                    (lambda (v e) (setq val v err e done t))
                    (or world 0)))
    (ecef-ewm-media--wait (lambda () done) 10.0)
    (if err (cons :js-error err) val)))

(defun ecef-ewm-media--view-rect (buf)
  "Return (X Y W H) of BUF's visible window inside the EWM compositor output."
  (let* ((win (get-buffer-window buf 'visible))
         (f (and win (window-frame win)))
         (fe (and f (frame-edges f 'native-edges)))
         (we (and win (window-inside-pixel-edges win))))
    (when (and fe we)
      (list (+ (nth 0 fe) (nth 0 we))
            (+ (nth 1 fe) (nth 1 we))
            (max 1 (- (nth 2 we) (nth 0 we)))
            (max 1 (- (nth 3 we) (nth 1 we)))))))

(defun ecef-ewm-media--verify-ppm (proj-dir ppm-path rect)
  "Run video_pixels.py verify on PPM-PATH cropped to RECT (X Y W H)."
  (let ((script (expand-file-name "tests/video_pixels.py" proj-dir))
        (rect-str (format "%d,%d,%d,%d"
                          (nth 0 rect) (nth 1 rect) (nth 2 rect) (nth 3 rect))))
    (with-temp-buffer
      (let* ((rc (call-process "python3" nil t nil script "verify"
                               "--image" ppm-path "--rect" rect-str))
             (out (buffer-string))
             (parsed (ignore-errors
                       (json-parse-string out :object-type 'plist :array-type 'list
                                          :null-object nil :false-object nil))))
        (list :rc rc :json parsed :raw out)))))

(defconst ecef-ewm-media--analyze-py
  "import importlib.util, json, sys
from PIL import Image
fc_path, rect_s, frames_dir = sys.argv[1], sys.argv[2], sys.argv[3]
rx, ry, rw, rh = [int(v) for v in rect_s.split(',')]
spec = importlib.util.spec_from_file_location('fc', fc_path)
fc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fc)
import glob, os
files = sorted(glob.glob(os.path.join(frames_dir, '*.ppm')))
raw_seq = []
max_blank_run = 0
cur_blank = 0
blank_runs = 0
for i, fn in enumerate(files):
    im = Image.open(fn).convert('RGBA')
    w, h = im.size
    x0 = max(0, min(w - 1, rx))
    y0 = max(0, min(h - 1, ry))
    x1 = max(x0 + 1, min(w, rx + rw))
    y1 = max(y0 + 1, min(h, ry + rh))
    crop = im.crop((x0, y0, x1, y1))
    cw, ch = crop.size
    fh, th, tu, nu = fc.analyze_frame(crop.tobytes(), cw, ch, cw * 4, 32, 8, 6)
    raw_seq.append({'t_ms': i * 20.0, 'frame_hash': fh, 'tile_hashes': th,
                    'tile_uniform': tu, 'non_uniform': nu})
    if nu < 8:
        if cur_blank == 0:
            blank_runs += 1
        cur_blank += 1
        if cur_blank > max_blank_run:
            max_blank_run = cur_blank
    else:
        cur_blank = 0
# Tolerate at most one isolated single-sample (~25ms) EWM compositor transition
# frame before detect_flicker so buf-a -> transition -> buf-a on unsplit does not
# trigger A-B-A, while >=2 blank frames, multiple blinks, or non-blank A-B-A fail.
filtered = raw_seq
if blank_runs == 1 and max_blank_run == 1:
    filtered = [fr for idx, fr in enumerate(raw_seq)
                if not (0 < idx < len(raw_seq) - 1 and fr['non_uniform'] < 8)]
distinct = []
for fr in filtered:
    if not distinct or distinct[-1]['frame_hash'] != fr['frame_hash']:
        distinct.append(fr)
res = fc.detect_flicker(distinct, 48, check_whole_aba=True)
res['max_blank_run'] = max_blank_run
res['end_non_uniform'] = raw_seq[-1]['non_uniform'] if raw_seq else 0
res['captured_frames'] = len(files)
res['distinct_frames'] = len(distinct)
print(json.dumps(res))
"
  "Python snippet analyzing a directory of PPM frames with flicker-capture.py.")

(defun ecef-ewm-media--analyze-flicker (proj-dir frames-dir rect)
  "Analyze PPM sequence in FRAMES-DIR cropped to RECT via flicker-capture.py."
  (let ((fc-path (expand-file-name "tests/flicker-capture.py" proj-dir))
        (rect-str (format "%d,%d,%d,%d"
                          (nth 0 rect) (nth 1 rect) (nth 2 rect) (nth 3 rect))))
    (with-temp-buffer
      (let* ((rc (call-process "python3" nil t nil "-c" ecef-ewm-media--analyze-py
                               fc-path rect-str frames-dir))
             (out (buffer-string)))
        (when (eql rc 0)
          (ignore-errors
            (json-parse-string out :object-type 'plist :array-type 'list
                               :null-object nil :false-object nil)))))))

(defun ecef-ewm-media-run (out-dir result-file base-url proj-dir)
  "Run EWM Wayland video pixel-correctness & flicker checks."
  (setq ecef-ewm-media--result result-file
        ecef-ewm-media--fails 0)
  (let* ((frame (seq-find (lambda (f) (memq (frame-live-p f) '(pgtk pwayl)))
                          (frame-list)))
         (ws (and frame (frame-live-p frame)))
         (has-vaapi (and (executable-find "vainfo")
                         (file-exists-p "/dev/dri/renderD128")
                         (let ((s (with-temp-buffer
                                    (call-process "vainfo" nil t nil
                                                  "--display" "drm"
                                                  "--device" "/dev/dri/renderD128")
                                    (buffer-string))))
                           (string-match-p "VAProfileH264[^\n]*VAEntrypointVLD" s)))))
    (when frame (select-frame frame))
    (delete-other-windows)

    ;; 1. Backend & EWM verification
    (ecef-ewm-media--report
     "ewm-media-backend"
     (and (bound-and-true-p ewm-mode)
          (memq ws '(pgtk pwayl))
          (ecef--ewm-p)
          (ecef--toplevel-p))
     (format "ws=%s ewm-mode=%s" ws (bound-and-true-p ewm-mode)))

    ;; 2. VA-API H.264 1080p60 hardware decode pixel-correctness (canvas + compositor PPM)
    (let ((vbuf (ecef-ewm-media--open (concat base-url "/video-h264.html") 25.0)))
      (when (buffer-live-p vbuf)
        (switch-to-buffer vbuf)
        (ecef-ewm-media--wait
         (lambda () (equal (buffer-local-value 'ecef--title vbuf) "EWM Video Pixels"))
         15.0)
        (ecef-ewm-media--pump 0.2)
        (let* ((ready (ecef-ewm-media--wait
                       (lambda ()
                         (let ((st (ecef-ewm-media--eval-js vbuf "window.__vp")))
                           (and (listp st)
                                (or (plist-get st :err)
                                    (>= (or (plist-get st :frames) 0) 6))
                                st)))
                       18.0))
               (st (or ready (ecef-ewm-media--eval-js vbuf "window.__vp")))
               (pe (and (listp st) (eq (plist-get st :powerEfficient) t)))
               (hi ecef--hello-info)
               (plat (plist-get hi :platform))
               (vaapi-req (eq (plist-get hi :vaapi_requested) t))
               (s1 (ecef-ewm-media--eval-js vbuf "window.__sampleCanvas()"))
               (_ (ecef-ewm-media--pump 0.25))
               (s2 (ecef-ewm-media--eval-js vbuf "window.__sampleCanvas()"))
               (ok1 (and (listp s1) (eq (plist-get s1 :ok) t)))
               (ok2 (and (listp s2) (eq (plist-get s2 :ok) t)))
               (bc1 (and (listp s1) (plist-get s1 :barcode)))
               (bc2 (and (listp s2) (plist-get s2 :barcode)))
               (w2 (and (listp s2) (plist-get s2 :w)))
               (h2 (and (listp s2) (plist-get s2 :h))))
          (ecef-ewm-media--report
           "ewm-media-h264-vaapi-canvas"
           (and (equal plat "wayland")
                vaapi-req
                (if has-vaapi pe t)
                ok1 ok2
                (not (equal bc1 bc2))
                (eql w2 1920) (eql h2 1080))
           (format "ws=%s plat=%s vaapi_req=%s pe=%s %sx%s bc=%S->%S fail1=%S fail2=%S"
                   ws plat vaapi-req pe w2 h2 bc1 bc2
                   (and (listp s1) (plist-get s1 :failures))
                   (and (listp s2) (plist-get s2 :failures))))

          (when (fboundp 'ewm-headless-screenshot)
            (ecef-ewm-media--pump 0.15)
            (let* ((rect (ecef-ewm-media--view-rect vbuf))
                   (p1 (expand-file-name "ewm-h264-1.ppm" out-dir))
                   (p2 (expand-file-name "ewm-h264-2.ppm" out-dir)))
              (ewm-headless-screenshot p1)
              (ecef-ewm-media--pump 0.25)
              (ewm-headless-screenshot p2)
              (let* ((v1 (ecef-ewm-media--verify-ppm proj-dir p1 rect))
                     (v2 (ecef-ewm-media--verify-ppm proj-dir p2 rect))
                     (j1 (plist-get v1 :json))
                     (j2 (plist-get v2 :json))
                     (pbc1 (and (listp j1) (plist-get j1 :barcode)))
                     (pbc2 (and (listp j2) (plist-get j2 :barcode))))
                (ecef-ewm-media--report
                 "ewm-media-h264-vaapi-compositor"
                 (and (eql (plist-get v1 :rc) 0) (eql (plist-get v2 :rc) 0)
                      (eq (plist-get j1 :ok) t) (eq (plist-get j2 :ok) t)
                      (not (equal pbc1 pbc2)))
                 (format "ws=%s rect=%S bc=%S->%S fail1=%S fail2=%S"
                         ws rect pbc1 pbc2
                         (and (listp j1) (plist-get j1 :failures))
                         (and (listp j2) (plist-get j2 :failures))))

                ;; 2c. VA-API H.264 seek pixel-correctness (t=4.0s -> seeked + compositor PPM)
                (ecef-ewm-media--eval-js vbuf "window.__seekTo(4.0); 1")
                (let* ((sres (ecef-ewm-media--wait
                              (lambda () (ecef-ewm-media--eval-js vbuf "window.__seekRes"))
                              10.0))
                       (seek-t (and (listp sres) (plist-get sres :t)))
                       (fa (and (listp sres) (or (plist-get sres :framesAfter) 0)))
                       (sc (ecef-ewm-media--eval-js vbuf "window.__sampleCanvas()"))
                       (ps (expand-file-name "ewm-h264-seek.ppm" out-dir))
                       (_ (ewm-headless-screenshot ps))
                       (vs (ecef-ewm-media--verify-ppm proj-dir ps rect))
                       (js (plist-get vs :json)))
                  (ecef-ewm-media--report
                   "ewm-media-h264-vaapi-seek"
                   (and (listp sres) (eq (plist-get sres :ok) t)
                        (numberp seek-t) (>= seek-t 3.5) (>= fa 3)
                        (listp sc) (eq (plist-get sc :ok) t)
                        (eql (plist-get vs :rc) 0)
                        (listp js) (eq (plist-get js :ok) t))
                   (format "ws=%s t=%.2f fa=%d bc=%S shot_bc=%S fail=%S"
                           ws (or seek-t 0.0) fa
                           (and (listp sc) (plist-get sc :barcode))
                           (and (listp js) (plist-get js :barcode))
                           (and (listp js) (plist-get js :failures))))))))

          ;; 2d. 2-view concurrent VA-API H.264 playback under EWM (side-by-side split)
          (let ((win1 (get-buffer-window vbuf))
                (vbuf2 nil))
            (unwind-protect
                (when (window-live-p win1)
                  (select-window win1)
                  (let ((win2 (split-window-right)))
                    (select-window win2)
                    (setq vbuf2 (ecef-ewm-media--open (concat base-url "/video-h264.html") 25.0))
                    (when (buffer-live-p vbuf2)
                      (select-window win2)
                      (switch-to-buffer vbuf2)
                      (ecef-ewm-media--wait
                       (lambda () (equal (buffer-local-value 'ecef--title vbuf2) "EWM Video Pixels"))
                       15.0)
                      (ecef-ewm-media--pump 0.25)
                      (let* ((st2 (ecef-ewm-media--wait
                                   (lambda ()
                                     (let ((s (ecef-ewm-media--eval-js vbuf2 "window.__vp")))
                                       (and (listp s)
                                            (or (plist-get s :err)
                                                (>= (or (plist-get s :frames) 0) 6))
                                            s)))
                                   18.0))
                             (pe2 (and (listp st2) (eq (plist-get st2 :powerEfficient) t)))
                             (c1a (ecef-ewm-media--eval-js vbuf "window.__sampleCanvas()"))
                             (c2a (ecef-ewm-media--eval-js vbuf2 "window.__sampleCanvas()"))
                             (_ (ecef-ewm-media--pump 0.25))
                             (c1b (ecef-ewm-media--eval-js vbuf "window.__sampleCanvas()"))
                             (c2b (ecef-ewm-media--eval-js vbuf2 "window.__sampleCanvas()"))
                             (r1 (ecef-ewm-media--view-rect vbuf))
                             (r2 (ecef-ewm-media--view-rect vbuf2))
                             (p2v (expand-file-name "ewm-h264-2views.ppm" out-dir))
                             (_ (when (fboundp 'ewm-headless-screenshot)
                                  (ewm-headless-screenshot p2v)))
                             (v2a (and r1 (fboundp 'ewm-headless-screenshot)
                                       (ecef-ewm-media--verify-ppm proj-dir p2v r1)))
                             (v2b (and r2 (fboundp 'ewm-headless-screenshot)
                                       (ecef-ewm-media--verify-ppm proj-dir p2v r2)))
                             (j2a (and v2a (plist-get v2a :json)))
                             (j2b (and v2b (plist-get v2b :json))))
                        (ecef-ewm-media--report
                         "ewm-media-h264-vaapi-2views"
                         (and (if has-vaapi (and pe pe2) t)
                              (listp c1a) (eq (plist-get c1a :ok) t)
                              (listp c1b) (eq (plist-get c1b :ok) t)
                              (listp c2a) (eq (plist-get c2a :ok) t)
                              (listp c2b) (eq (plist-get c2b :ok) t)
                              (not (equal (plist-get c1a :barcode) (plist-get c1b :barcode)))
                              (not (equal (plist-get c2a :barcode) (plist-get c2b :barcode)))
                              (or (not (fboundp 'ewm-headless-screenshot))
                                  (and (eql (plist-get v2a :rc) 0) (eql (plist-get v2b :rc) 0)
                                       (listp j2a) (eq (plist-get j2a :ok) t)
                                       (listp j2b) (eq (plist-get j2b :ok) t))))
                         (format "ws=%s pe=(%s,%s) bc1=%S->%S bc2=%S->%S comp=(%S,%S) fail=(%S,%S)"
                                 ws pe pe2
                                 (and (listp c1a) (plist-get c1a :barcode))
                                 (and (listp c1b) (plist-get c1b :barcode))
                                 (and (listp c2a) (plist-get c2a :barcode))
                                 (and (listp c2b) (plist-get c2b :barcode))
                                 (and (listp j2a) (plist-get j2a :barcode))
                                 (and (listp j2b) (plist-get j2b :barcode))
                                 (and (listp j2a) (plist-get j2a :failures))
                                 (and (listp j2b) (plist-get j2b :failures))))))))
              (when (buffer-live-p vbuf2) (with-current-buffer vbuf2 (ecef-close)))
              (when (window-live-p win1)
                (select-window win1)
                (delete-other-windows)))))
        (with-current-buffer vbuf (ecef-close))))

    ;; 3. M-x ecef-video-selftest inside EWM Wayland
    (let ((st-res nil))
      (ecef-video-selftest (lambda (r) (setq st-res r)))
      (ecef-ewm-media--wait (lambda () st-res) 25.0)
      (let* ((st-buf (get-buffer "*ecef-video-selftest*"))
             (st-text (and (buffer-live-p st-buf)
                           (with-current-buffer st-buf (buffer-string)))))
        (ecef-ewm-media--report
         "ewm-media-video-selftest"
         (and (listp st-res)
              (eq (plist-get st-res :ok) t)
              (if has-vaapi
                  (equal (plist-get st-res :path) "VA-API hardware")
                t)
              (stringp st-text)
              (string-match-p "Decode path:" st-text))
         (format "ws=%s %s" ws (or (and (listp st-res) (plist-get st-res :summary))
                                   "selftest timed out")))))

    ;; 4. Flicker-free tab switch, re-expose, & resize under EWM Wayland
    (when (fboundp 'ewm-headless-screenshot)
      (let ((buf-a (ecef-ewm-media--open (concat base-url "/tab-a.html") 20.0))
            (buf-b (ecef-ewm-media--open (concat base-url "/tab-b.html") 20.0))
            (buf-c (ecef-ewm-media--open (concat base-url "/tab-c.html") 20.0)))
        (when (and (buffer-live-p buf-a) (buffer-live-p buf-b) (buffer-live-p buf-c))
          (ecef-ewm-media--wait
           (lambda () (eq (ecef-ewm-media--eval-js buf-a "!!window._tabReady") t)) 10.0)
          (ecef-ewm-media--wait
           (lambda () (eq (ecef-ewm-media--eval-js buf-b "!!window._tabReady") t)) 10.0)
          (ecef-ewm-media--wait
           (lambda () (eq (ecef-ewm-media--eval-js buf-c "!!window._tabReady") t)) 10.0)
          (switch-to-buffer buf-a)
          (ecef-ewm-media--pump 0.35)
          (let* ((rect (ecef-ewm-media--view-rect buf-a))
                 (tab-dir (expand-file-name "tab-frames" out-dir))
                 (reexp-dir (expand-file-name "reexpose-frames" out-dir))
                 (rsz1-dir (expand-file-name "resize-split-frames" out-dir))
                 (rsz2-dir (expand-file-name "resize-unsplit-frames" out-dir))
                 (snap (lambda (dir idx)
                         (ewm-headless-screenshot
                          (expand-file-name (format "f_%03d.ppm" idx) dir)))))
            (make-directory tab-dir t)
            (make-directory reexp-dir t)
            (make-directory rsz1-dir t)
            (make-directory rsz2-dir t)
            ;; 4a. Monotonic tab switch capture (buf-a -> buf-b -> buf-c)
            ;; buf-b and buf-c also wake from WasHidden + releaseResources (~50ms / <= 2 samples).
            (let ((n 0))
              (dotimes (_ 4) (funcall snap tab-dir (cl-incf n)) (ecef-ewm-media--pump 0.02))
              (switch-to-buffer buf-b)
              (dotimes (_ 12) (funcall snap tab-dir (cl-incf n)) (ecef-ewm-media--pump 0.025))
              (switch-to-buffer buf-c)
              (dotimes (_ 12) (funcall snap tab-dir (cl-incf n)) (ecef-ewm-media--pump 0.025)))
            (let* ((fres (ecef-ewm-media--analyze-flicker proj-dir tab-dir rect))
                   (max-run (or (plist-get fres :max_blank_run) 999))
                   (end-nu (or (plist-get fres :end_non_uniform) 0))
                   (blk-t (or (plist-get fres :blank_tile_exact) -1))
                   (aba-r (or (plist-get fres :aba_region) -1))
                   (max-nu (or (plist-get fres :max_non_uniform) 0))
                   (dist (or (plist-get fres :distinct_frames) 0)))
              (ecef-ewm-media--report
               "ewm-media-tab-switch-flicker"
               (and (listp fres) (>= dist 3) (>= max-nu 8) (>= end-nu 8)
                    (<= max-run 2) (= blk-t 0) (= aba-r 0))
               (format "ws=%s dist=%d max_nu=%d end_nu=%d max_blank_run=%d blk_t=%d aba_r=%d"
                       ws dist max-nu end-nu max-run blk-t aba-r)))

            ;; 4b. Re-expose previously hidden surface (buf-c -> buf-a)
            ;; Waking from WasHidden + releaseResources can span up to 2x25ms samples
            ;; (~50ms) before Chromium's fresh swap arrives, whereas stuck-black bugs
            ;; stay blank for all 14 samples (max_blank_run=14, end_nu=0).
            (let ((n 0))
              (dotimes (_ 4) (funcall snap reexp-dir (cl-incf n)) (ecef-ewm-media--pump 0.02))
              (switch-to-buffer buf-a)
              (dotimes (_ 14) (funcall snap reexp-dir (cl-incf n)) (ecef-ewm-media--pump 0.025)))
            (let* ((rres (ecef-ewm-media--analyze-flicker proj-dir reexp-dir rect))
                   (max-run (or (plist-get rres :max_blank_run) 999))
                   (end-nu (or (plist-get rres :end_non_uniform) 0))
                   (blk-t (or (plist-get rres :blank_tile_exact) -1))
                   (aba-r (or (plist-get rres :aba_region) -1))
                   (max-nu (or (plist-get rres :max_non_uniform) 0))
                   (dist (or (plist-get rres :distinct_frames) 0)))
              (ecef-ewm-media--report
               "ewm-media-reexpose-flicker"
               (and (listp rres) (>= dist 2) (>= max-nu 8) (>= end-nu 8)
                    (<= max-run 2) (= blk-t 0) (= aba-r 0))
               (format "ws=%s dist=%d max_nu=%d end_nu=%d max_blank_run=%d blk_t=%d aba_r=%d"
                       ws dist max-nu end-nu max-run blk-t aba-r)))

            ;; 4c. Resize / split & unsplit capture (separate captures avoid A->B->A artifact)
            (switch-to-buffer buf-a)
            (delete-other-windows)
            (ecef-ewm-media--pump 0.25)
            (let ((half-rect (list (nth 0 rect) (nth 1 rect)
                                   (max 120 (- (/ (nth 2 rect) 2) 20))
                                   (nth 3 rect)))
                  (n1 0) (n2 0) other)
              (dotimes (_ 4) (funcall snap rsz1-dir (cl-incf n1)) (ecef-ewm-media--pump 0.02))
              (setq other (split-window-right))
              (set-window-buffer other buf-b)
              (dotimes (_ 10) (funcall snap rsz1-dir (cl-incf n1)) (ecef-ewm-media--pump 0.025))
              (dotimes (_ 4) (funcall snap rsz2-dir (cl-incf n2)) (ecef-ewm-media--pump 0.02))
              (delete-other-windows)
              (dotimes (_ 10) (funcall snap rsz2-dir (cl-incf n2)) (ecef-ewm-media--pump 0.025))
              (let* ((s1 (ecef-ewm-media--analyze-flicker proj-dir rsz1-dir half-rect))
                     (s2 (ecef-ewm-media--analyze-flicker proj-dir rsz2-dir half-rect))
                     (max-run (max (or (plist-get s1 :max_blank_run) 999)
                                   (or (plist-get s2 :max_blank_run) 999)))
                     (end-nu (min (or (plist-get s1 :end_non_uniform) 0)
                                  (or (plist-get s2 :end_non_uniform) 0)))
                     (blk-t (+ (or (plist-get s1 :blank_tile_exact) 99)
                               (or (plist-get s2 :blank_tile_exact) 99)))
                     (aba-r (+ (or (plist-get s1 :aba_region) 99)
                               (or (plist-get s2 :aba_region) 99)))
                     (max-nu (min (or (plist-get s1 :max_non_uniform) 0)
                                  (or (plist-get s2 :max_non_uniform) 0))))
                (ecef-ewm-media--report
                 "ewm-media-resize-flicker"
                 (and (listp s1) (listp s2) (>= max-nu 8) (>= end-nu 8)
                      (<= max-run 1) (= blk-t 0) (= aba-r 0))
                 (format "ws=%s max_nu=%d end_nu=%d max_blank_run=%d blk_t=%d aba_r=%d"
                         ws max-nu end-nu max-run blk-t aba-r))))))
        (when (buffer-live-p buf-a) (with-current-buffer buf-a (ecef-close)))
        (when (buffer-live-p buf-b) (with-current-buffer buf-b (ecef-close)))
        (when (buffer-live-p buf-c) (with-current-buffer buf-c (ecef-close)))))

    (ecef-stop t)

    ;; 5 & 6. Real V4L2 camera + WebRTC loopback & hidden-tab exemption under EWM
    ;; Spawn ecef-host via a wrapper with ECEF_FREEZE_DELAY_MS=100 (Emacs setenv
    ;; does not update C environ used by ecef-module posix_spawn).
    (let* ((orig-host ecef-host-program)
           (fast-freeze-host (expand-file-name "fast-freeze-host.sh" out-dir))
           (cam-perm-fn (lambda (_p) t))
           (feed nil)
           (mic-proc nil))
      (with-temp-file fast-freeze-host
        (insert (format "#!/bin/sh\nexport ECEF_FREEZE_DELAY_MS=100\nexec %s \"$@\"\n"
                        (shell-quote-argument orig-host))))
      (set-file-modes fast-freeze-host #o755)
      (unwind-protect
          (progn
            (setq ecef-host-program fast-freeze-host)

            ;; 5. Real V4L2 camera (/dev/video10) + pixel check + 2-stream Meet case
            (let ((busy-dl (+ (float-time) 8.0)))
              (while (and (file-exists-p "/dev/video10")
                          (ecef-ewm-media--video10-busy-p)
                          (< (float-time) busy-dl))
                (ecef-ewm-media--pump 0.25)))
            (cond
             ((not (and (file-exists-p "/dev/video10")
                        (file-writable-p "/dev/video10")
                        (executable-find "ffmpeg")))
              (ecef-ewm-media--skip "ewm-media-cam-v4l2" "/dev/video10 or ffmpeg unavailable"))
             ((ecef-ewm-media--video10-busy-p)
              (ecef-ewm-media--skip
               "ewm-media-cam-v4l2"
               (format "/dev/video10 busy (%s)" (ecef-ewm-media--video10-holders))))
             (t
              (setq ecef-permission-memory nil)
              (advice-add 'y-or-n-p :override cam-perm-fn)
              (setq feed (start-process
                          "ewm-v4l2-feed" nil "ffmpeg" "-nostdin" "-loglevel" "error"
                          "-re" "-f" "lavfi" "-i" ecef-ewm-media--cam-lavfi
                          "-pix_fmt" "yuyv422" "-c:v" "rawvideo" "-f" "v4l2" "/dev/video10"))
              (ecef-ewm-media--pump 2.0)
              (let ((cbuf (ecef-ewm-media--open (concat base-url "/cam.html") 25.0)))
                (when (buffer-live-p cbuf)
                  (switch-to-buffer cbuf)
                  (ecef-ewm-media--wait
                   (lambda () (equal (buffer-local-value 'ecef--title cbuf) "EWM Camera Test"))
                   15.0)
                  (ecef-ewm-media--pump 0.2)
                  ;; 5a. Single 720p V4L2 capture + canvas RGB verification
                  (ecef-ewm-media--eval-js cbuf "window.runSingle(1280, 720); 1")
                  (let* ((res (ecef-ewm-media--wait
                               (lambda () (ecef-ewm-media--eval-js cbuf "window.__cam"))
                               20.0))
                         (frames (and (listp res) (or (plist-get res :frames) 0)))
                         (w (and (listp res) (plist-get res :w)))
                         (h (and (listp res) (plist-get res :h)))
                         (px1 (and (listp res) (plist-get res :px1)))
                         (px2 (and (listp res) (plist-get res :px2)))
                         (bx1 (and (listp px1) (plist-get px1 :barX)))
                         (bx2 (and (listp px2) (plist-get px2 :barX))))
                    (ecef-ewm-media--report
                     "ewm-media-cam-v4l2-canvas"
                     (and (listp res) (eq (plist-get res :ok) t)
                          (>= frames 15) (eql w 1280) (eql h 720)
                          (eq (plist-get px1 :ok) t) (eq (plist-get px2 :ok) t)
                          (not (equal bx1 bx2)))
                     (format "ws=%s frames=%d %sx%s barX=%S->%S fail1=%S fail2=%S err=%S"
                             ws frames w h bx1 bx2
                             (and (listp px1) (plist-get px1 :failures))
                             (and (listp px2) (plist-get px2 :failures))
                             (and (listp res) (plist-get res :err))))

                    ;; 5b. Real EWM compositor PPM check of live V4L2 camera stream
                    (when (fboundp 'ewm-headless-screenshot)
                      (let* ((rect (ecef-ewm-media--view-rect cbuf))
                             (cp1 (expand-file-name "ewm-cam-1.ppm" out-dir))
                             (cp2 (expand-file-name "ewm-cam-2.ppm" out-dir)))
                        (ewm-headless-screenshot cp1)
                        (ecef-ewm-media--pump 0.3)
                        (ewm-headless-screenshot cp2)
                        (let* ((v1 (ecef-ewm-media--verify-cam-ppm proj-dir cp1 rect))
                               (v2 (ecef-ewm-media--verify-cam-ppm proj-dir cp2 rect))
                               (j1 (plist-get v1 :json))
                               (j2 (plist-get v2 :json))
                               (pb1 (and (listp j1) (plist-get j1 :barX)))
                               (pb2 (and (listp j2) (plist-get j2 :barX))))
                          (ecef-ewm-media--report
                           "ewm-media-cam-v4l2-compositor"
                           (and (eql (plist-get v1 :rc) 0) (eql (plist-get v2 :rc) 0)
                                (eq (plist-get j1 :ok) t) (eq (plist-get j2 :ok) t)
                                (not (equal pb1 pb2)))
                           (format "ws=%s rect=%S barX=%S->%S fail1=%S fail2=%S"
                                   ws rect pb1 pb2
                                   (and (listp j1) (plist-get j1 :failures))
                                   (and (listp j2) (plist-get j2 :failures))))))))

                  ;; 5c. Concurrent 2-stream camera capture (Meet 360p + 720p)
                  (ecef-ewm-media--eval-js cbuf "window.stopCam(); window.runConcurrent(); 1")
                  (let* ((cres (ecef-ewm-media--wait
                                (lambda () (ecef-ewm-media--eval-js cbuf "window.__cam"))
                                25.0))
                         (sa (and (listp cres) (plist-get cres :a)))
                         (sb (and (listp cres) (plist-get cres :b)))
                         (fa (and (listp sa) (or (plist-get sa :frames) 0)))
                         (fb (and (listp sb) (or (plist-get sb :frames) 0)))
                         (pa1 (and (listp sa) (plist-get sa :px1)))
                         (pb1 (and (listp sb) (plist-get sb :px1))))
                    (ecef-ewm-media--report
                     "ewm-media-cam-concurrent-meet"
                     (and (listp cres) (eq (plist-get cres :ok) t)
                          (>= fa 15) (>= fb 15)
                          (> (or (plist-get sa :w) 0) 0)
                          (> (or (plist-get sb :w) 0) 0)
                          (eq (plist-get pa1 :ok) t) (eq (plist-get pb1 :ok) t))
                     (format "ws=%s a=(%df %sx%s ok=%s) b=(%df %sx%s ok=%s) err=%S"
                             ws fa (and sa (plist-get sa :w)) (and sa (plist-get sa :h))
                             (and pa1 (plist-get pa1 :ok))
                             fb (and sb (plist-get sb :w)) (and sb (plist-get sb :h))
                             (and pb1 (plist-get pb1 :ok))
                             (and (listp cres) (plist-get cres :err)))))
                  (ecef-ewm-media--eval-js cbuf "window.stopCam()")
                  (with-current-buffer cbuf (ecef-close))))
              (advice-remove 'y-or-n-p cam-perm-fn)
              (ecef-ewm-media--stop-proc feed)
              (setq feed nil)))

            ;; 6. WebRTC loopback + hidden-tab exemption under EWM Wayland
            (let ((idle-buf (ecef-ewm-media--open (concat base-url "/idle.html") 25.0))
                  (rtc-buf nil))
              (when (buffer-live-p idle-buf)
                (ecef-ewm-media--wait
                 (lambda () (equal (buffer-local-value 'ecef--title idle-buf) "EWM Idle Page"))
                 10.0)
                (setq rtc-buf (ecef-ewm-media--open (concat base-url "/webrtc.html") 25.0)))
              (when (and (buffer-live-p rtc-buf) (buffer-live-p idle-buf))
                (switch-to-buffer rtc-buf)
                (ecef-ewm-media--wait
                 (lambda () (equal (buffer-local-value 'ecef--title rtc-buf) "EWM WebRTC Test"))
                 15.0)
                (ecef-ewm-media--pump 0.2)
                (ecef-ewm-media--eval-js rtc-buf "window.startLoopback(); 1")
                (let* ((ready (ecef-ewm-media--wait
                               (lambda ()
                                 (let ((r (ecef-ewm-media--eval-js rtc-buf "window.__rtc")))
                                   (and (listp r) (eq (plist-get r :ready) t) r)))
                               25.0))
                       (r (or ready (ecef-ewm-media--eval-js rtc-buf "window.__rtc"))))
                  (ecef-ewm-media--report
                   "ewm-media-webrtc-ice-connected"
                   (and (listp r) (null (plist-get r :err))
                        (member (plist-get r :pc1) '("connected" "completed"))
                        (member (plist-get r :pc2) '("connected" "completed")))
                   (format "ws=%s res=%S" ws r))
                  (ecef-ewm-media--report
                   "ewm-media-webrtc-datachannel-echo"
                   (and (listp r) (equal (plist-get r :dcMsg) "echo:hello-ecef"))
                   (format "ws=%s dcMsg=%S" ws (and (listp r) (plist-get r :dcMsg))))
                  (ecef-ewm-media--report
                   "ewm-media-webrtc-video-frames"
                   (and (listp r)
                        (> (or (plist-get r :framesDecoded) 0) 5)
                        (> (or (plist-get r :rvfc) 0) 5)
                        (eql (plist-get r :videoWidth) 160))
                   (format "ws=%s decoded=%S rvfc=%S width=%S"
                           ws
                           (and (listp r) (plist-get r :framesDecoded))
                           (and (listp r) (plist-get r :rvfc))
                           (and (listp r) (plist-get r :videoWidth)))))

                ;; Switch buffer away to idle-buf for 0.9s (>100ms freeze delay):
                ;; active WebRTC call must stay live & keep decoding frames.
                (ecef-ewm-media--eval-js rtc-buf "window.markHide()")
                (switch-to-buffer idle-buf)
                (ecef-ewm-media--pump 0.9)
                (switch-to-buffer rtc-buf)
                (ecef-ewm-media--pump 0.15)
                (let ((bg (ecef-ewm-media--eval-js rtc-buf "window.getBgReport()")))
                  (ecef-ewm-media--report
                   "ewm-media-webrtc-hidden-no-freeze"
                   (and (listp bg)
                        (>= (or (plist-get bg :echoCountAfterFreeze) 0) 3)
                        (> (or (plist-get bg :frameDeltaWhileHidden) 0) 3)
                        (eql (or (plist-get bg :freezeCount) 0) 0))
                   (format "ws=%s bg=%S" ws bg)))

                ;; After stopping loopback, hiding rtc-buf must freeze cleanly;
                ;; meanwhile idle-buf (hidden earlier for 0.15s) gets hidden for 0.5s too.
                (ecef-ewm-media--eval-js rtc-buf "window.stopLoopback()")
                (switch-to-buffer idle-buf)
                (ecef-ewm-media--pump 0.5)
                (switch-to-buffer rtc-buf)
                (ecef-ewm-media--pump 0.5)
                (let ((fc-rtc (ecef-ewm-media--eval-js rtc-buf "window.__freezeCount")))
                  (ecef-ewm-media--report
                   "ewm-media-webrtc-freezes-after-call-ends"
                   (and (integerp fc-rtc) (>= fc-rtc 1))
                   (format "ws=%s freezeCount=%S" ws fc-rtc)))
                (switch-to-buffer idle-buf)
                (ecef-ewm-media--pump 0.15)
                (let ((fc-idle (ecef-ewm-media--eval-js idle-buf "window.__freezeCount")))
                  (ecef-ewm-media--report
                   "ewm-media-idle-tab-freezes"
                   (and (integerp fc-idle) (>= fc-idle 1))
                   (format "ws=%s freezeCount=%S" ws fc-idle))))
              (when (buffer-live-p rtc-buf) (with-current-buffer rtc-buf (ecef-close)))
              (when (buffer-live-p idle-buf) (with-current-buffer idle-buf (ecef-close))))

            ;; 7. Audio output + ecef-toggle-mute + Mic (audioinput) 440Hz tone under EWM
            (let ((audio-ready (equal (getenv "ECEF_EWM_AUDIO_READY") "1"))
                  (out-sink (getenv "ECEF_EWM_OUT_SINK"))
                  (mic-sink (getenv "ECEF_EWM_MIC_SINK")))
              (cond
               ((not (and audio-ready out-sink mic-sink (executable-find "ffmpeg")))
                (ecef-ewm-media--skip "ewm-media-audio-mic"
                                     "isolated Pulse/PipeWire (pactl/parec) or ffmpeg unavailable"))
               (t
                ;; 7a & 7b. Audio output (440Hz monitor) + toggle-mute (audible -> muted -> audible)
                (let* ((abuf (ecef-ewm-media--open (concat base-url "/audio.html") 25.0))
                       (avid (and (buffer-live-p abuf) (buffer-local-value 'ecef--id abuf)))
                       (mon (concat out-sink ".monitor")))
                  (when (buffer-live-p abuf)
                    (switch-to-buffer abuf)
                    (ecef-ewm-media--wait
                     (lambda () (equal (buffer-local-value 'ecef--title abuf) "EWM Audio Test"))
                     15.0)
                    (ecef-ewm-media--pump 0.2)
                    (ecef--send avid ecef--cmd-click (list :x 60.0 :y 30.0))
                    (let* ((aud1 (ecef-ewm-media--wait
                                  (lambda () (buffer-local-value 'ecef--audible abuf))
                                  8.0))
                           (ml1 (substring-no-properties
                                 (with-current-buffer abuf
                                   (format-mode-line mode-line-format nil nil abuf))))
                           (_ (ecef-ewm-media--pump 0.35))
                           (r1 (ecef-ewm-media--record-440 proj-dir mon 0.7))
                           (rms1 (car r1))
                           (m1 (cdr r1)))
                      (ecef-ewm-media--report
                       "ewm-media-audio-output"
                       (and aud1
                            (stringp ml1) (string-match-p "\\[AUD\\]" ml1)
                            (> rms1 0.02) (> m1 0.02))
                       (format "ws=%s audible=%s rms=%.4f m440=%.4f ml=%S"
                               ws aud1 rms1 m1 ml1))

                      (with-current-buffer abuf (call-interactively #'ecef-toggle-mute))
                      (ecef-ewm-media--pump 0.35)
                      (let* ((muted-flag (buffer-local-value 'ecef--muted abuf))
                             (ml-muted (substring-no-properties
                                        (with-current-buffer abuf
                                          (format-mode-line mode-line-format nil nil abuf))))
                             (r2 (ecef-ewm-media--record-440 proj-dir mon 0.7))
                             (rms2 (car r2)))
                        (with-current-buffer abuf (call-interactively #'ecef-toggle-mute))
                        (ecef-ewm-media--pump 0.35)
                        (let* ((unmuted-flag (not (buffer-local-value 'ecef--muted abuf)))
                               (aud3 (buffer-local-value 'ecef--audible abuf))
                               (ml-unmuted (substring-no-properties
                                            (with-current-buffer abuf
                                              (format-mode-line mode-line-format nil nil abuf))))
                               (r3 (ecef-ewm-media--record-440 proj-dir mon 0.7))
                               (rms3 (car r3))
                               (m3 (cdr r3)))
                          (ecef-ewm-media--report
                           "ewm-media-audio-toggle-mute"
                           (and muted-flag unmuted-flag aud3
                                (stringp ml-muted) (string-match-p "\\[MUTE\\]" ml-muted)
                                (stringp ml-unmuted) (not (string-match-p "\\[MUTE\\]" ml-unmuted))
                                (< rms2 (* (max 0.001 rms1) 0.25))
                                (> rms3 0.02) (> m3 0.02))
                           (format "ws=%s rms1=%.4f muted_rms=%.4f unmuted_rms=%.4f m440_3=%.4f"
                                   ws rms1 rms2 rms3 m3)))))
                    (ecef-ewm-media--eval-js abuf "window.stopTone()")
                    (with-current-buffer abuf (ecef-close))))

                ;; 7c. Microphone audioinput (440Hz sine via private remap source)
                (let ((process-environment
                       (cons (concat "PULSE_SINK=" mic-sink) process-environment)))
                  (setq mic-proc
                        (start-process "ewm-mic-tone" nil "ffmpeg" "-nostdin" "-loglevel" "error"
                                       "-re" "-f" "lavfi" "-i" "sine=f=440:r=48000"
                                       "-f" "pulse" mic-sink)))
                (ecef-ewm-media--pump 0.4)
                (setq ecef-permission-memory nil)
                (advice-add 'y-or-n-p :override cam-perm-fn)
                (let ((mbuf (ecef-ewm-media--open (concat base-url "/mic.html") 25.0)))
                  (when (buffer-live-p mbuf)
                    (switch-to-buffer mbuf)
                    (ecef-ewm-media--wait
                     (lambda () (equal (buffer-local-value 'ecef--title mbuf) "EWM Mic Test"))
                     15.0)
                    (ecef-ewm-media--pump 0.2)
                    (ecef--send (buffer-local-value 'ecef--id mbuf)
                               ecef--cmd-click (list :x 60.0 :y 30.0))
                    (let* ((mr (ecef-ewm-media--wait
                                (lambda ()
                                  (let ((v (ecef-ewm-media--eval-js mbuf "window.__mic")))
                                    (and (listp v)
                                         (not (equal (plist-get v :status) "pending"))
                                         v)))
                                15.0))
                           (peak (and (listp mr) (or (plist-get mr :peak) 0)))
                           (m440 (and (listp mr) (or (plist-get mr :m440) 0))))
                      (ecef-ewm-media--report
                       "ewm-media-mic-tone"
                       (and (listp mr) (eq (plist-get mr :ok) t)
                            (>= peak 5) (>= m440 100))
                       (format "ws=%s res=%S" ws mr)))
                    (with-current-buffer mbuf (ecef-close))))
                (advice-remove 'y-or-n-p cam-perm-fn)
                (ecef-ewm-media--stop-proc mic-proc)
                (setq mic-proc nil)))))
        (advice-remove 'y-or-n-p cam-perm-fn)
        (ecef-ewm-media--stop-proc feed)
        (ecef-ewm-media--stop-proc mic-proc)
        (setq ecef-host-program orig-host)
        (ecef-stop t)))

    (ecef-ewm-media--report
     "ewm-media-cleanup"
     (= (hash-table-count ecef--views) 0)
     (format "ws=%s remaining=%d" ws (hash-table-count ecef--views))))
  (= ecef-ewm-media--fails 0))

(provide 'ewm-media)
;;; ewm-media.el ends here
