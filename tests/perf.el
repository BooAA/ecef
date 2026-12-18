;;; perf.el --- Quantitative 10ms timer max-gap <= 100ms SLO under load & video -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Hermetic non-blocking performance SLO tests:
;; Measures gaps between firings of a 10ms Emacs timer (max, p99, p50,
;; gaps > 50ms) and asserts max <= 100ms across startup, idle, multi-view
;; creation/load/teardown storm, local video playback, 120-op resize storm
;; during video, stuck-JS renderer isolation, reverse Emacs-busy isolation,
;; and IPC flood drain.

;;; Code:

(require 'ecef-test-lib)

(declare-function ecef-module-stats "ecef-module" ())

(defvar ecef-perf-dir
  (file-name-as-directory (expand-file-name "perf" ecef-test-out-dir)))
(make-directory ecef-perf-dir t)

(defvar ecef-perf--timer nil)
(defvar ecef-perf--last 0.0)
(defvar ecef-perf--start 0.0)
(defvar ecef-perf--gaps nil)
(defvar ecef-perf--last-gcs 0)
(defvar ecef-perf--big nil)
(defvar ecef-perf--last-gce 0.0)

(defun ecef-perf--tick ()
  (let* ((now (float-time))
         (gap (- now ecef-perf--last)))
    (push gap ecef-perf--gaps)
    (when (> gap 0.05)
      (push (list (/ (round (* 10 (- now ecef-test-start-time))) 10.0)
                  (round (* 1000 gap))
                  (/= gcs-done ecef-perf--last-gcs)
                  (round (* 1000 (- gc-elapsed ecef-perf--last-gce))))
            ecef-perf--big))
    (setq ecef-perf--last now
          ecef-perf--last-gcs gcs-done
          ecef-perf--last-gce gc-elapsed)))

(defun ecef-perf-probe-start ()
  (when (timerp ecef-perf--timer)
    (cancel-timer ecef-perf--timer))
  (setq ecef-perf--last (float-time)
        ecef-perf--start ecef-perf--last
        ecef-perf--gaps nil
        ecef-perf--big nil
        ecef-perf--last-gcs gcs-done
        ecef-perf--last-gce gc-elapsed
        ecef-perf--timer (run-with-timer 0.01 0.01 #'ecef-perf--tick)))

(defun ecef-perf--pct (sorted p)
  (if sorted
      (nth (min (1- (length sorted)) (floor (* p (length sorted)))) sorted)
    0))

(defun ecef-perf-probe-stop ()
  (when (timerp ecef-perf--timer)
    (cancel-timer ecef-perf--timer))
  (setq ecef-perf--timer nil)
  (ecef-perf--tick)
  (let ((s (sort (copy-sequence ecef-perf--gaps) #'<)))
    (list :max (round (* 1000 (car (last s))))
          :p99 (round (* 1000 (ecef-perf--pct s 0.99)))
          :p50 (round (* 1000 (ecef-perf--pct s 0.5)))
          :n (length s)
          :over50 (cl-count-if (lambda (g) (> g 0.05)) s)
          :big (reverse ecef-perf--big)
          :secs (/ (round (* 10 (- (float-time) ecef-perf--start))) 10.0))))

(defun ecef-perf-lat-report (name res limit)
  (let ((d (format "max=%dms p99=%dms p50=%dms gaps>50ms=%d ticks=%d over %.1fs (limit <=%dms)%s"
                   (plist-get res :max)
                   (plist-get res :p99)
                   (plist-get res :p50)
                   (plist-get res :over50)
                   (plist-get res :n)
                   (plist-get res :secs)
                   limit
                   (if (plist-get res :big)
                       (format " big=(t ms gc? gc-ms)%S" (seq-take (plist-get res :big) 5))
                     ""))))
    (ecef-test-report name (<= (plist-get res :max) limit) d)))

(defun ecef-perf-bench (label n fn)
  (let ((times nil) (gcs 0) (gc-max 0.0) (start (float-time)))
    (dotimes (i n)
      (let ((g gcs-done) (a (float-time)))
        (funcall fn i)
        (let ((dt (- (float-time) a)))
          (if (= g gcs-done)
              (push dt times)
            (cl-incf gcs)
            (setq gc-max (max gc-max dt))))))
    (let* ((tot (- (float-time) start))
           (s (sort times #'<))
           (mx (car (last s)))
           (d (format "n=%d total=%.1fms avg=%.2fus p99.9=%.1fus max=%.3fms (excl. %d GCs, max %.1fms)"
                      n (* 1000 tot) (/ (* 1e6 tot) n)
                      (* 1e6 (ecef-perf--pct s 0.999))
                      (* 1000 mx) gcs (* 1000 gc-max))))
      (ecef-test-report label (< mx 0.002) (concat d " (limit <2ms)")))))

(defmacro ecef-perf-busy (secs)
  `(let ((end (+ (float-time) ,secs)))
     (while (< (float-time) end))))

(defun ecef-perf-kill (buf)
  (when (buffer-live-p buf)
    (ignore-errors (kill-buffer buf))))

(defun ecef-perf-kill-all ()
  (dolist (b (copy-sequence (ecef--buffer-list)))
    (ecef-perf-kill b))
  (delete-other-windows))

;; Write local test fixtures
(with-temp-file (expand-file-name "simple.html" ecef-perf-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>Simple</title></head><body><h1>Simple</h1></body></html>"))

(with-temp-file (expand-file-name "heavy.html" ecef-perf-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>Heavy</title></head>
<body><canvas id='c' width='400' height='240'></canvas><div id='list'></div>
<script>
const list = document.getElementById('list');
for (let i = 0; i < 400; i++) {
  const d = document.createElement('div');
  d.textContent = 'Item ' + i;
  list.appendChild(d);
}
const ctx = document.getElementById('c').getContext('2d');
let f = 0;
function draw() {
  f++;
  ctx.fillStyle = (f % 2) ? '#246' : '#462';
  ctx.fillRect(0, 0, 400, 240);
  requestAnimationFrame(draw);
}
requestAnimationFrame(draw);
</script></body></html>"))

(with-temp-file (expand-file-name "video.html" ecef-perf-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>Video</title></head>
<body style='margin:0'><video id='v' src='/clip.webm' autoplay muted loop playsinline width='640' height='360'></video></body></html>"))

(with-temp-file (expand-file-name "counter.html" ecef-perf-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>Counter</title></head>
<body><h1 id='h'>0</h1><script>window.c=0;setInterval(()=>{window.c++;document.getElementById('h').textContent=window.c;},100);</script></body></html>"))

(with-temp-file (expand-file-name "busy.html" ecef-perf-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>Busy</title></head>
<body><h1>Busy loop</h1><script>setTimeout(()=>{while(true){}},300);</script></body></html>"))

(with-temp-file (expand-file-name "flood.html" ecef-perf-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>Flood</title></head>
<body><h1>Flood</h1>
<script>
window.runFlood = function(n) {
  setTimeout(function() {
    for (var i = 0; i < n; i++) {
      document.title = 'F:' + i;
    }
    document.title = 'FDONE:' + (n - 1);
  }, 50);
  return 1;
};
</script></body></html>"))

(defconst ecef-perf-probe-js
  "(() => { const v = document.getElementById('v'); return v ? [v.currentTime, v.paused, v.readyState, v.videoWidth] : null; })()")

(iter-defun ecef-perf-scen-startup (base)
  (ecef-perf-probe-start)
  (let* ((t0 (float-time))
         (b0 (ecef-test-open (concat base "/simple.html") 20))
         (new-ms (* 1000 (- (float-time) t0))))
    (ecef-test-sleep 0.5)
    (ecef-test-report "perf-0-startup-open" t (format "first open=%.1fms" new-ms))
    (ecef-perf-lat-report "perf-0-startup-latency" (ecef-perf-probe-stop) 100)
    (ecef-perf-kill b0)))

(iter-defun ecef-perf-scen-idle-calls (base)
  (let ((b1 (ecef-test-open (concat base "/simple.html") 20)))
    (ecef-test-sleep 0.5)
    (ecef-perf-probe-start)
    (ecef-test-sleep 4.0)
    (ecef-perf-lat-report "perf-1-idle-latency" (ecef-perf-probe-stop) 100)
    (let ((id1 (buffer-local-value 'ecef--id b1)))
      (ecef-perf-bench "perf-2-call-buffer-list" 5000 (lambda (_i) (ecef--buffer-list)))
      (ecef-perf-bench "perf-2-call-stats" 1000 (lambda (_i) (ecef-module-stats)))
      (ecef-perf-bench "perf-2-call-eval-js-nocb" 500 (lambda (_i) (ecef--eval-js id1 "void 0")))
      (ecef-perf-bench "perf-2-call-resize" 500
                      (lambda (_i) (ecef--send id1 ecef--cmd-resize (list :x 0 :y 0 :w 600 :h 400 :scale 1.0))))
      (ecef-test-sleep 0.3)
      (let ((r (ecef-test-js id1 "document.title" 0)))
        (ecef-test-report "perf-2-view-alive-after-calls" (equal r "Simple") (format "%S" r))))
    (ecef-perf-kill b1)))

(defun ecef-perf--live-buf (entry)
  "Resolve buffer ENTRY ((VID . BUF) or BUF) to the currently live view buffer."
  (if (consp entry)
      (or (gethash (car entry) ecef--views) (cdr entry))
    entry))

(iter-defun ecef-perf-scen-storm (base)
  (delete-other-windows)
  (split-window-below) (split-window-below) (balance-windows)
  (split-window-right) (other-window 2) (split-window-right) (other-window -2)
  (let* ((wins (window-list nil 'nomini))
         (t0 (float-time))
         times views)
    (ecef-perf-probe-start)
    (cl-loop for w in wins for idx from 0 do
             (select-window w)
             (let* ((a (float-time))
                    (b (ecef-new (format "%s/heavy.html?n=%d" base idx)))
                    (id (buffer-local-value 'ecef--id b)))
               (push (cons id b) views)
               (push (* 1000 (- (float-time) a)) times)))
    (let ((d (format "ecef-new ms=%s max=%.2fms"
                     (mapconcat (lambda (x) (format "%.2f" x)) (reverse times) ",")
                     (apply #'max times))))
      (ecef-test-report "perf-3-storm-ecef-new" (< (apply #'max times) 25) (concat d " (limit <25ms)")))
    (let ((ok (ecef-test-await
               (cl-every (lambda (entry)
                           (let ((b (ecef-perf--live-buf entry)))
                             (and (buffer-live-p b)
                                  (or (not (ecef--toplevel-p))
                                      (with-current-buffer b
                                        (bound-and-true-p ecef-page-mode)))
                                  (equal (buffer-local-value 'ecef--title b) "Heavy"))))
                         views)
               20)))
      (ecef-test-report "perf-3-storm-loads" ok
                       (format "loaded in %.2fs" (- (float-time) t0))))
    (ecef-test-sleep 1.5)
    (ecef-perf-lat-report "perf-3-storm-latency" (ecef-perf-probe-stop) 100)
    (ecef-perf-probe-start)
    (dolist (entry views) (ecef-perf-kill (ecef-perf--live-buf entry)))
    (delete-other-windows)
    (ecef-test-sleep 1.0)
    (ecef-perf-lat-report "perf-3-storm-teardown-latency" (ecef-perf-probe-stop) 100)))

(iter-defun ecef-perf-scen-video (base has-video)
  (if (not has-video)
      (ecef-test-skip "perf-4-video" "ffmpeg unavailable")
    (ecef-perf-kill-all)
    (let* ((vb (ecef-test-open (concat base "/video.html") 20))
           (vid (buffer-local-value 'ecef--id vb))
           (xid (buffer-local-value 'ecef--xid vb))
           (started (ecef-test-await
                     (let ((p (ecef-test-js vid ecef-perf-probe-js 0)))
                       (and (listp p) (> (or (nth 3 p) 0) 0) (> (or (nth 0 p) 0) 0.1) p))
                     15)))
      (ecef-test-report "perf-4-video-started" (not (null started)) (format "%S" started))
      (when started
        (let ((p0 (ecef-test-js vid ecef-perf-probe-js 0))
              (w0 (float-time)))
          (ecef-perf-probe-start)
          (ecef-test-sleep 4.0)
          (let ((lat (ecef-perf-probe-stop))
                (p1 (ecef-test-js vid ecef-perf-probe-js 0))
                (wall (- (float-time) w0)))
            (ecef-perf-lat-report "perf-4-video-latency" lat 100)
            (let ((adv (if (and (listp p0) (listp p1))
                           (- (nth 0 p1) (nth 0 p0))
                         -1)))
              (ecef-test-report "perf-4-video-advance"
                               (>= adv (* 0.7 wall))
                               (format "+%.2fs over %.2fs wall" adv wall)))))

        (ecef-perf-probe-start)
        (dotimes (i 120)
          (condition-case nil
              (progn
                (pcase (% i 6)
                  (0 (split-window-below))
                  (1 (split-window-right))
                  (2 (enlarge-window 3))
                  (3 (enlarge-window 4 t))
                  (4 (shrink-window 2))
                  (5 (if (one-window-p) (split-window-below) (delete-window))))
                (when (= (% i 24) 23) (delete-other-windows)))
            (error nil))
          (iter-yield 0.005))
        (ecef-perf-lat-report "perf-5-resize-storm-latency" (ecef-perf-probe-stop) 100)
        (unless (eq (window-buffer) vb) (switch-to-buffer vb))
        (delete-other-windows)
        (split-window-right)
        (ecef-test-report "perf-5-geometry-after-storm"
                         (ecef-test-await-geom xid (get-buffer-window vb) 5)
                         (format "xid=0x%x" (or xid 0)))

        (let* ((p0 (ecef-test-js vid ecef-perf-probe-js 0))
               (t0 (and (listp p0) (nth 0 p0))))
          (ecef-perf-busy 2.0)
          (let* ((p1 (ecef-test-js vid ecef-perf-probe-js 0))
                 (t1 (and (listp p1) (nth 0 p1)))
                 (adv (if (and (numberp t0) (numberp t1))
                          (if (>= t1 t0) (- t1 t0) (+ (- 6.0 t0) t1))
                        -1)))
            (ecef-test-report "perf-7-reverse-video-advanced"
                             (>= adv 1.5)
                             (format "t=%.2f -> %.2f (adv=%.2fs over 2.0s Emacs busy)"
                                     (or t0 -1) (or t1 -1) adv))))))
    (ecef-perf-kill-all)))

(iter-defun ecef-perf-scen-busyjs (base)
  (let* ((cv (ecef-test-open (concat base "/counter.html") 20))
         (cid (buffer-local-value 'ecef--id cv))
         (w2 (split-window-right))
         (_ (progn
              ;; EXWM evicts one duplicate window when splitting a frame
              ;; displaying an EXWM buffer (`car' of window list wins, not
              ;; necessarily `selected-window').  Assign a non-view buffer to
              ;; the new split before selecting it so `cv' stays visible in
              ;; the original window under both EXWM and reparent mode.
              (set-window-buffer w2 (get-buffer-create " *ecef-perf-slot*"))
              (select-window w2)))
         (bv (ecef-test-open (concat base "/busy.html") 20))
         (bid (buffer-local-value 'ecef--id bv)))
    (ecef-test-sleep 0.8)
    (let ((c0 (ecef-test-js cid "window.c" 0))
          (w0 (float-time))
          (busy-reply :pending))
      (ecef--eval-js bid "'alive'" (lambda (val _err) (setq busy-reply val)))
      (ecef-perf-probe-start)
      (ecef-test-sleep 3.0)
      (let ((lat (ecef-perf-probe-stop))
            (c1 (ecef-test-js cid "window.c" 0))
            (wall (- (float-time) w0)))
        (ecef-perf-lat-report "perf-6-busyjs-latency" lat 100)
        (ecef-test-report "perf-6-busyjs-page-really-busy"
                         (eq busy-reply :pending)
                         (format "reply=%S" busy-reply))
        (ecef-test-report "perf-6-busyjs-other-view-runs"
                         (and (numberp c0) (numberp c1) (> (- c1 c0) (* 6 wall)))
                         (format "counter %S -> %S over %.1fs" c0 c1 wall))))
    (ecef-perf-probe-start)
    (with-current-buffer bv (ecef-open (concat base "/simple.html")))
    (ecef-test-await (equal (buffer-local-value 'ecef--title bv) "Simple") 12)
    (ecef-perf-kill bv)
    (ecef-test-sleep 0.5)
    (ecef-perf-lat-report "perf-6-busyjs-navigate-kill-latency" (ecef-perf-probe-stop) 100)
    (ecef-perf-kill-all)))

(iter-defun ecef-perf-scen-flood (base)
  (let* ((fb (ecef-test-open (concat base "/flood.html") 20))
         (fid (buffer-local-value 'ecef--id fb)))
    (ecef-test-js fid "window.runFlood(800)" 0)
    (ecef-perf-busy 1.5)
    (ecef-perf-probe-start)
    (let ((done (ecef-test-await (equal (buffer-local-value 'ecef--title fb) "FDONE:799") 15)))
      (ecef-perf-lat-report "perf-8-flood-drain-latency" (ecef-perf-probe-stop) 100)
      (ecef-test-report "perf-8-flood-drained" done
                       (format "title=%S" (buffer-local-value 'ecef--title fb))))
    (ecef-perf-kill-all)))

(ecef-test-deftest
  (let* ((srv (ecef-test-http-start ecef-perf-dir))
         (base (format "http://127.0.0.1:%d" (cdr srv)))
         (clip (expand-file-name "clip.webm" ecef-perf-dir))
         (has-video nil))
    (when (executable-find "ffmpeg")
      (let ((gen (ecef-test-run-proc
                  "ffmpeg" "-nostdin" "-y" "-loglevel" "error"
                  "-f" "lavfi" "-i" "testsrc2=size=640x360:rate=30:duration=6"
                  "-c:v" "libvpx" "-b:v" "400k" clip)))
        (setq has-video (and (eql (car gen) 0) (file-exists-p clip)))))
    (iter-yield-from (ecef-perf-scen-startup base))
    (iter-yield-from (ecef-perf-scen-idle-calls base))
    (iter-yield-from (ecef-perf-scen-storm base))
    (iter-yield-from (ecef-perf-scen-video base has-video))
    (iter-yield-from (ecef-perf-scen-busyjs base))
    (iter-yield-from (ecef-perf-scen-flood base))))

;;; perf.el ends here
