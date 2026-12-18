;;; nonblocking.el --- Lisp busy loop does not freeze page; host flood does not freeze Emacs -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ecef-test-lib)

(defvar ecef-test-nb-dir
  (file-name-as-directory (expand-file-name "nonblocking" ecef-test-out-dir)))
(make-directory ecef-test-nb-dir t)

(with-temp-file (expand-file-name "index.html" ecef-test-nb-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>NonBlocking</title></head>
<body><div id='box' style='width:80px;height:80px;background:#36c'></div>
<script>
window.__raf = {frames: 0, maxGap: 0, last: 0};
function tick(t) {
  if (window.__raf.last) {
    const gap = t - window.__raf.last;
    if (gap > window.__raf.maxGap) window.__raf.maxGap = gap;
  }
  window.__raf.last = t;
  window.__raf.frames++;
  document.getElementById('box').style.transform = 'rotate(' + (window.__raf.frames * 3) + 'deg)';
  requestAnimationFrame(tick);
}
requestAnimationFrame(tick);
window.resetRaf = function() { window.__raf = {frames: 0, maxGap: 0, last: 0}; return 1; };
window.startFlood = function(count) {
  window.__floodDone = false;
  let i = 0;
  function step() {
    for (let k = 0; k < 10 && i < count; k++, i++) {
      document.title = 'Flood-' + i;
    }
    if (i < count) setTimeout(step, 5);
    else window.__floodDone = true;
  }
  step();
  return 1;
};
</script></body></html>"))

(ecef-test-deftest
  (let* ((srv (ecef-test-http-start ecef-test-nb-dir))
         (url (format "http://127.0.0.1:%d/index.html" (cdr srv)))
         (buf (ecef-test-open url 25))
         (vid (buffer-local-value 'ecef--id buf)))

    (ecef-test-sleep 0.3)

    ;; 1. Lisp busy loop (1.2s) does NOT freeze browser rAF rendering
    (ecef-test-js vid "window.resetRaf()" 0)
    (let ((deadline (+ (float-time) 1.2))
          (acc 0))
      (while (< (float-time) deadline)
        (setq acc (1+ acc))))
    (let ((raf (ecef-test-js vid "window.__raf" 0)))
      (let ((frames (and (listp raf) (plist-get raf :frames)))
            (max-gap (and (listp raf) (plist-get raf :maxGap))))
        (ecef-test-report "lisp-busy-does-not-freeze-page"
                         (and (numberp frames) (>= frames 40)
                              (numberp max-gap) (< max-gap 150))
                         (format "frames=%S maxGapMs=%S" frames max-gap))))

    ;; 2. Host event flood (300 title updates + 80 rapid JS evals) does NOT freeze Emacs
    (ecef-test-latency-start)
    (ecef-test-js vid "window.startFlood(300)" 0)
    (dotimes (i 80)
      (ecef--eval-js vid (format "%d + 1" i) (lambda (_v _e) nil)))
    (ecef-test-await (eq (ecef-test-js vid "window.__floodDone" 0) t) 10)
    (ecef-test-sleep 0.2)
    (let* ((lat (ecef-test-latency-stop))
           (max-ms (plist-get lat :max-ms))
           (count (plist-get lat :count)))
      (ecef-test-report "host-flood-does-not-freeze-emacs"
                       (and (numberp max-ms) (< max-ms 250)
                            (numberp count) (>= count 20))
                       (format "lat=%S" lat)))

    ;; Verify view is still responsive after flood
    (let ((ping (ecef-test-js vid "123 + 456" 1)))
      (ecef-test-report "responsive-after-flood" (eql ping 579)
                       (format "got=%S" ping)))))
