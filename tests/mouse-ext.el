;;; mouse-ext.el --- Mouse & horizontal scroll regression tests -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Mouse and horizontal-scroll regression tests:
;; - click immediately after `split-window-below' (v11-click-after-split)
;; - drag text selection + M-w copy
;; - double-click (detail=2) and triple-click (detail=3)
;; - horizontal wheel buttons 6/7, Shift+wheel 4/5, and horizontal div tilt.

;;; Code:

(require 'ecef-test-lib)

(defvar ecef-test-mext-dir
  (file-name-as-directory (expand-file-name "mouse-ext" ecef-test-out-dir)))
(make-directory ecef-test-mext-dir t)

(with-temp-file (expand-file-name "mouse.html" ecef-test-mext-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>MouseExt</title>
<style>
  html,body { margin:0; padding:12px; font-family:monospace; font-size:16px; }
  #splitbtn { display:block; width:220px; height:50px; margin-bottom:12px; }
  #selpara { user-select:text; -webkit-user-select:text; line-height:24px; margin:8px 0; }
  #clkbox { width:260px; height:60px; background:#eee; padding:8px; user-select:text; }
</style></head><body>
<button id='splitbtn' onclick='window.__splitClicks++'>Split Target</button>
<p id='selpara'>alpha bravo charlie delta echo foxtrot</p>
<div id='clkbox'>hello world sample line</div>
<script>
window.__splitClicks = 0;
window.__clickDetails = [];
document.getElementById('clkbox').addEventListener('click', function(e) {
  window.__clickDetails.push(e.detail);
});
</script></body></html>"))

(with-temp-file (expand-file-name "wide.html" ecef-test-mext-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>HScroll</title></head>
<body style='margin:0;width:6000px;height:6000px;background:linear-gradient(90deg,#fee,#eef)'>
<div id='hs' style='position:absolute;left:3100px;top:3100px;width:300px;height:120px;overflow:auto;background:#fff'>
  <div style='width:3000px;height:100px'>wide div</div>
</div>
<script>
window.__wheels = [];
document.addEventListener('wheel', function(e) {
  window.__wheels.push([e.deltaX, e.deltaY, e.shiftKey]);
}, {capture: true, passive: true});
</script></body></html>"))

(defun ecef-test-mext--view-origin (buf)
  "Return (ABS-X . ABS-Y) of the embedded view window for BUF on the X11 display."
  (let* ((xid (buffer-local-value 'ecef--xid buf))
         (out (ecef-test-call "xwininfo" "-id" (number-to-string xid)))
         (ax (if (string-match "Absolute upper-left X:[ \t]+\\(-?[0-9]+\\)" out)
                 (string-to-number (match-string 1 out)) 0))
         (ay (if (string-match "Absolute upper-left Y:[ \t]+\\(-?[0-9]+\\)" out)
                 (string-to-number (match-string 1 out)) 0)))
    (cons ax ay)))

(ecef-test-deftest
  (delete-other-windows)
  (let* ((srv (ecef-test-http-start ecef-test-mext-dir))
         (port (cdr srv))
         (murl (format "http://127.0.0.1:%d/mouse.html" port))
         (wurl (format "http://127.0.0.1:%d/wide.html" port))
         (buf (ecef-test-open murl))
         (vid (buffer-local-value 'ecef--id buf)))
    (ecef-test-await (equal (buffer-local-value 'ecef--title buf) "MouseExt") 15)
    (ecef-test-await (integerp (buffer-local-value 'ecef--xid buf)) 10)
    (ecef-test-sleep 0.3)

    ;; 1. Click immediately after split-window-below (v11-click-after-split)
    (let* ((win (selected-window))
           (other (split-window-below)))
      (ignore other)
      ;; Let the placement timer run once, then click #splitbtn right away.
      (ecef-test-sleep 0.25)
      (let* ((orig (ecef-test-mext--view-origin buf))
             (r (ecef-test-js vid "(function(){var b=document.getElementById('splitbtn').getBoundingClientRect();return [b.left+b.width/2,b.top+b.height/2];})()" 0))
             (cx (+ (car orig) (round (nth 0 r))))
             (cy (+ (cdr orig) (round (nth 1 r)))))
        (ecef-test-xdotool "mousemove" (number-to-string cx) (number-to-string cy) "click" "1")
        (let ((hits (ecef-test-await
                     (let ((n (ecef-test-js vid "window.__splitClicks" 0)))
                       (and (numberp n) (> n 0) n))
                     5)))
          (ecef-test-report "mouse-click-after-split" (and (numberp hits) (> hits 0))
                           (format "hits=%S at=(%d,%d)" hits cx cy)))))
    (delete-other-windows)
    (ecef-test-sleep 0.3)

    ;; 2. Drag text selection + M-w copy
    (let* ((win (selected-window))
           (orig (ecef-test-mext--view-origin buf))
           (r (ecef-test-js vid "(function(){var b=document.getElementById('selpara').getBoundingClientRect();return [b.left+4, b.top+b.height/2, b.left+180];})()" 0))
           (x0 (+ (car orig) (round (nth 0 r))))
           (y0 (+ (cdr orig) (round (nth 1 r))))
           (x1 (+ (car orig) (round (nth 2 r)))))
      (ecef-test-xdotool "mousemove" (number-to-string x0) (number-to-string y0)
                        "mousedown" "1"
                        "mousemove" "--sync" (number-to-string (/ (+ x0 x1) 2)) (number-to-string y0)
                        "mousemove" "--sync" (number-to-string x1) (number-to-string y0)
                        "mouseup" "1")
      (let ((sel (ecef-test-await
                  (let ((s (ecef-test-js vid "window.getSelection().toString()" 0)))
                    (and (stringp s) (> (length s) 3) s))
                  5)))
        (ecef-test-report "mouse-drag-select" (and (stringp sel) (> (length sel) 3))
                         (format "sel=%S" sel))))

    ;; 3. Double-click (detail=2) and triple-click (detail=3)
    (let* ((win (selected-window))
           (orig (ecef-test-mext--view-origin buf))
           (r (ecef-test-js vid "(function(){var b=document.getElementById('clkbox').getBoundingClientRect();return [b.left+30,b.top+20];})()" 0))
           (cx (+ (car orig) (round (nth 0 r))))
           (cy (+ (cdr orig) (round (nth 1 r)))))
      (ecef-test-js vid "window.__clickDetails=[]; 1" 0)
      (ecef-test-xdotool "mousemove" (number-to-string cx) (number-to-string cy)
                        "click" "--repeat" "2" "--delay" "60" "1")
      (let ((d2 (ecef-test-await
                 (let ((arr (ecef-test-js vid "window.__clickDetails" 0)))
                   (and (listp arr) (>= (length arr) 2) arr))
                 5)))
        (ecef-test-report "mouse-double-click" (equal d2 '(1 2))
                         (format "details=%S" d2)))
      ;; Wait past double-click threshold before triple-click
      (ecef-test-sleep 0.6)
      (ecef-test-js vid "window.__clickDetails=[]; 1" 0)
      (ecef-test-xdotool "mousemove" (number-to-string cx) (number-to-string cy)
                        "click" "--repeat" "3" "--delay" "60" "1")
      (let ((d3 (ecef-test-await
                 (let ((arr (ecef-test-js vid "window.__clickDetails" 0)))
                   (and (listp arr) (>= (length arr) 3) arr))
                 5)))
        (ecef-test-report "mouse-triple-click" (equal d3 '(1 2 3))
                         (format "details=%S" d3))))

    ;; 4. Horizontal scroll (buttons 6/7, Shift+wheel 4/5, and horizontal div tilt)
    (with-current-buffer buf (ecef-open wurl))
    (ecef-test-await (equal (buffer-local-value 'ecef--title buf) "HScroll") 15)
    (ecef-test-sleep 0.25)
    (let* ((win (selected-window))
           (orig (ecef-test-mext--view-origin buf))
           (edges (window-inside-pixel-edges win))
           (cx (+ (car orig) (/ (- (nth 2 edges) (nth 0 edges)) 2)))
           (cy (+ (cdr orig) (/ (- (nth 3 edges) (nth 1 edges)) 2))))
      (ecef-test-xdotool "mousemove" (number-to-string cx) (number-to-string cy))
      (dolist (spec '(("button7-right" ("click" "7") 1 0)
                      ("button6-left" ("click" "6") -1 0)
                      ("shift-wheel-down-right" ("keydown" "Shift_L" "click" "5" "keyup" "Shift_L") 1 0)
                      ("shift-wheel-up-left" ("keydown" "Shift_L" "click" "4" "keyup" "Shift_L") -1 0)))
        (ecef-test-js vid "window.scrollTo(1000,1000); window.__wheels=[]; 1" 0)
        (ecef-test-await (equal (ecef-test-js vid "[Math.round(window.scrollX), Math.round(window.scrollY)]" 0)
                               '(1000 1000))
                        5)
        (apply #'ecef-test-start-proc "xdotool" (nth 1 spec))
        (ecef-test-sleep 0.15)
        (let ((p1 (ecef-test-await
                   (let ((p (ecef-test-js vid "[Math.round(window.scrollX), Math.round(window.scrollY)]" 0)))
                     (and (listp p) (not (equal p '(1000 1000))) p))
                   5)))
          (let ((dx (if (listp p1) (- (nth 0 p1) 1000) 0))
                (dy (if (listp p1) (- (nth 1 p1) 1000) 0)))
            (ecef-test-report (concat "hscroll-" (car spec))
                             (and (= (cl-signum dx) (nth 2 spec))
                                  (= (cl-signum dy) (nth 3 spec)))
                             (format "pos=%S dx=%d dy=%d" p1 dx dy)))))

      ;; Horizontal div tilt: wait for any in-flight smooth wheel scroll to settle first.
      (let ((p-prev nil))
        (ecef-test-await
         (progn
           (ecef-test-sleep 0.08)
           (let ((p (ecef-test-js vid "[Math.round(window.scrollX), Math.round(window.scrollY)]" 0)))
             (prog1 (and (listp p) (equal p p-prev))
               (setq p-prev p))))
         5))
      (ecef-test-js vid "window.scrollTo({left:3000,top:3000,behavior:'instant'}); document.getElementById('hs').scrollLeft=500; 1" 0)
      (ecef-test-await
       (and (equal (ecef-test-js vid "[Math.round(window.scrollX), Math.round(window.scrollY)]" 0)
                   '(3000 3000))
            (equal (ecef-test-js vid "Math.round(document.getElementById('hs').scrollLeft)" 0) 500))
       5)
      (let* ((r (ecef-test-js vid "(function(){var b=document.getElementById('hs').getBoundingClientRect();return [b.left+150,b.top+60];})()" 0))
             (hx (+ (car orig) (round (nth 0 r))))
             (hy (+ (cdr orig) (round (nth 1 r)))))
        (ecef-test-xdotool "mousemove" (number-to-string hx) (number-to-string hy) "click" "7")
        (let ((sl (ecef-test-await
                   (let ((v (ecef-test-js vid "Math.round(document.getElementById('hs').scrollLeft)" 0)))
                     (and (numberp v) (> v 500) v))
                   5))
              (px (ecef-test-js vid "Math.round(window.scrollX)" 0)))
          (ecef-test-report "hscroll-div-tilt" (and (numberp sl) (> sl 500) (eql px 3000))
                           (format "div=%S pageX=%S" sl px)))))))

;;; mouse-ext.el ends here
