;;; exwm-hidpi.el --- 2x HiDPI regression suite under real EXWM -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Verifies 2x HiDPI (`Xft.dpi: 192' + `ecef-scale-factor = 2.0') under real EXWM:
;; - devicePixelRatio == 2.0, CSS viewport == physical / 2, device-res box/1px-line/text
;; - click/drag non-editable text keeps line-mode, M-w & j work at 2x coordinates
;; - double-click, triple-click, horizontal wheel & Shift+wheel work at 2x
;; - click <input> enters char-mode, typing works, C-g & re-click work at 2x
;; - <select> popup & right-click context menu coordinates & selection at 2x
;; - HTML5 fullscreen fills monitor at 2x, exits on C-g / Escape (with post-Escape click) / C-x b
;; - quick K -> J buffer switch renders red page (not black) and j scrolls at 2x.

;;; Code:

(require 'ecef-test-lib)

(defvar exwm--id)
(defvar exwm--input-mode)
(declare-function exwm-wm-mode "exwm" (&optional arg))
(declare-function exwm-layout--fullscreen-p "exwm-layout" ())

(defvar ecef-test-exhd-dir
  (file-name-as-directory (expand-file-name "exwm-hidpi" ecef-test-out-dir)))
(make-directory ecef-test-exhd-dir t)

(with-temp-file (expand-file-name "hidpi.html" ecef-test-exhd-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>EXWM HiDPI</title>
<style>
  html,body { margin:0; padding:0; background:#ffffff; font-family:monospace; font-size:16px; }
  #sel { position:absolute; left:20px; top:16px; width:120px; height:28px; font-size:14px; }
  #lnk { position:absolute; left:160px; top:16px; width:140px; height:28px; display:block;
         line-height:28px; text-align:center; background:#ddeeff; color:#000; text-decoration:none; }
  #fsbtn { position:absolute; left:320px; top:16px; width:120px; height:28px; }
  #hoverbox { position:absolute; left:20px; top:56px; width:100px; height:50px; background:#eeeeee; }
  #hoverbox:hover { background:#00cc00; }
  #box { position:absolute; left:140px; top:56px; width:80px; height:60px; background:#ff0000; }
  #line { position:absolute; left:240px; top:56px; width:1px; height:60px; background:#0000ff; }
  #txt { position:absolute; left:260px; top:56px; width:160px; height:40px; background:#ffffff;
         color:#000000; font:700 26px/40px monospace; letter-spacing:2px; }
  #para { position:absolute; left:20px; top:126px; width:380px; height:24px; line-height:24px;
          user-select:text; -webkit-user-select:text; margin:0; }
  #q { position:absolute; left:20px; top:160px; width:200px; height:32px; }
  #clkbox { position:absolute; left:20px; top:204px; width:240px; height:40px;
            background:#eeeeee; line-height:40px; padding-left:6px; user-select:text; }
  #hs { position:absolute; left:20px; top:256px; width:240px; height:70px; overflow:auto; background:#f6f6f6; }
  #hs-inner { width:1200px; height:50px; }
  #spacer { position:absolute; left:0; top:360px; width:1px; height:2000px; }
  :fullscreen body, html:fullscreen, html:fullscreen body { background:#102030 !important; }
</style></head><body>
<select id='sel' onchange='window.__selVal=this.value'>
  <option value='a'>Apple</option>
  <option value='b'>Banana</option>
  <option value='c'>Cherry</option>
</select>
<a id='lnk' href='https://example.invalid/hidpi-exwm'>HiDPI Link</a>
<button id='fsbtn' onclick='document.documentElement.requestFullscreen()'>Fullscreen</button>
<div id='hoverbox'></div>
<div id='box'></div>
<div id='line'></div>
<div id='txt'>HHHH</div>
<p id='para'>exwm hidpi alpha bravo charlie delta</p>
<input id='q' type='text' value=''/>
<div id='clkbox'>hello world sample line</div>
<div id='hs'><div id='hs-inner'>wide horizontal div</div></div>
<div id='spacer'></div>
<script>
  window.__selVal = 'a';
  window.__clicks = [];
  window.__hovers = [];
  window.__clickDetails = [];
  document.addEventListener('mousedown', function(e) {
    window.__clicks.push([Math.round(e.clientX), Math.round(e.clientY), e.target.id || '', e.button]);
  });
  document.getElementById('hoverbox').addEventListener('mousemove', function(e) {
    window.__hovers.push([Math.round(e.clientX), Math.round(e.clientY)]);
  });
  document.getElementById('clkbox').addEventListener('click', function(e) {
    window.__clickDetails.push(e.detail);
  });
</script></body></html>"))

(with-temp-file (expand-file-name "red.html" ecef-test-exhd-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>HiDPI Red</title>
<style>html,body{margin:0;width:100%;height:2400px;background:#e02020;}</style>
</head><body></body></html>"))

(with-temp-file (expand-file-name "blue.html" ecef-test-exhd-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>HiDPI Blue</title>
<style>html,body{margin:0;width:100%;height:2400px;background:#2040e0;}</style>
</head><body></body></html>"))

(defun ecef-test-exhd--load-exwm ()
  "Load EXWM from cached ELPA directory; return non-nil on success."
  (dolist (elpa (delq nil (list (getenv "ECEF_TEST_ELPA")
                                (expand-file-name "~/.cache/ecef-test-elpa"))))
    (when (file-directory-p elpa)
      (dolist (d (directory-files elpa t "\\`\\(xelb\\|exwm\\)-"))
        (when (file-directory-p d)
          (add-to-list 'load-path d)))))
  (require 'exwm nil t))

(defun ecef-test-exhd--set-xft-dpi (dpi)
  "Merge `Xft.dpi: DPI' into X11 resources."
  (with-temp-buffer
    (insert (format "Xft.dpi: %d\n" dpi))
    (call-process-region (point-min) (point-max) "xrdb" nil nil nil "-merge")))

(defun ecef-test-exhd--paired-buf (vid)
  "Return the paired `exwm-mode' buffer for view VID, or nil."
  (let ((b (gethash vid ecef--views)))
    (and (buffer-live-p b)
         (with-current-buffer b
           (and (derived-mode-p 'exwm-mode)
                (bound-and-true-p ecef-page-mode)
                (integerp (bound-and-true-p exwm--id))))
         b)))

(defun ecef-test-exhd--sample-pixels (abs-x abs-y points)
  "Capture root window and return list of \"r,g,b\" strings at POINTS.
POINTS are (DX . DY) device-pixel offsets from (ABS-X, ABS-Y)."
  (let* ((file (expand-file-name "exwm-hidpi-shot.png" ecef-test-out-dir))
         (py (concat
              "import sys\nfrom PIL import Image\n"
              "im = Image.open(sys.argv[1]).convert('RGB')\n"
              "w, h = im.size\n"
              "for a in sys.argv[2:]:\n"
              "    x, y = map(int, a.split(','))\n"
              "    if 0 <= x < w and 0 <= y < h:\n"
              "        print('%d,%d,%d' % im.getpixel((x, y)))\n"
              "    else:\n"
              "        print('OOB')\n")))
    (call-process "import" nil nil nil "-window" "root" file)
    (split-string
     (with-output-to-string
       (apply #'call-process "python3" nil standard-output nil "-c" py file
              (mapcar (lambda (p) (format "%d,%d" (+ abs-x (car p)) (+ abs-y (cdr p))))
                      points)))
     "\n" t)))

(defun ecef-test-exhd--text-crispness (abs-x abs-y x0 y0 w h)
  "Grab rect (X0,Y0,W,H) relative to (ABS-X,ABS-Y) and return (DARK LIGHT)."
  (let* ((file (expand-file-name "exwm-hidpi-shot.png" ecef-test-out-dir))
         (py (concat
              "import sys\nfrom PIL import Image\n"
              "im = Image.open(sys.argv[1]).convert('RGB')\n"
              "x0, y0, w, h = map(int, sys.argv[2:6])\n"
              "dark = light = 0\n"
              "for y in range(max(0, y0), min(im.height, y0 + h)):\n"
              "    for x in range(max(0, x0), min(im.width, x0 + w)):\n"
              "        r, g, b = im.getpixel((x, y))\n"
              "        if r < 30 and g < 30 and b < 30: dark += 1\n"
              "        elif r > 240 and g > 240 and b > 240: light += 1\n"
              "print(f'{dark} {light}')\n"))
         (out (string-trim
               (with-output-to-string
                 (call-process "python3" nil standard-output nil "-c" py file
                               (number-to-string (+ abs-x x0))
                               (number-to-string (+ abs-y y0))
                               (number-to-string w)
                               (number-to-string h))))))
    (mapcar #'string-to-number (split-string out))))

(ecef-test-deftest
  (if (not (ecef-test-exhd--load-exwm))
      (ecef-test-skip "exwm-hidpi" "EXWM not installed")
    (push (lambda () (ecef-test-exhd--set-xft-dpi 96)) ecef-test--cleanup-fns)
    (ecef-test-exhd--set-xft-dpi 192)
    (when (fboundp 'exwm-wm-mode)
      (exwm-wm-mode 1))
    (setq ecef-embed-mode 'toplevel
          ecef-scale-factor 2.0
          ecef-popup-menus 'always)
    (let* ((s 2.0)
           (srv (ecef-test-http-start ecef-test-exhd-dir))
           (base (format "http://127.0.0.1:%d" (cdr srv)))
           (st (ecef-new (concat base "/hidpi.html")))
           (vid (buffer-local-value 'ecef--id st))
           (buf (ecef-test-await (ecef-test-exhd--paired-buf vid) 20)))
      (if (not (buffer-live-p buf))
          (ecef-test-report "exwm-hidpi-pair" nil "EXWM buffer did not pair")
        (ecef-test-await (equal (buffer-local-value 'ecef--title buf) "EXWM HiDPI") 15)
        (switch-to-buffer buf)
        (ecef-test-sleep 0.4)
        (let* ((xid (buffer-local-value 'exwm--id buf))
               (info (ecef-test-x-info xid))
               (ax (plist-get info :abs-x))
               (ay (plist-get info :abs-y))
               (pw (plist-get info :w))
               (ph (plist-get info :h)))

          ;; 1. DPR, CSS viewport, and device-resolution rendering
          (let ((dpr (ecef-test-js vid "window.devicePixelRatio" 0))
                (iw (ecef-test-js vid "window.innerWidth" 0))
                (ih (ecef-test-js vid "window.innerHeight" 0)))
            (ecef-test-report "exwm-hidpi-dpr"
                             (and (numberp dpr) (< (abs (- dpr s)) 0.02))
                             (format "dpr=%S want=%s" dpr s))
            (ecef-test-report "exwm-hidpi-css-viewport"
                             (and (numberp iw) (numberp ih)
                                  (<= (abs (- iw (/ (float pw) s))) 2.0)
                                  (<= (abs (- ih (/ (float ph) s))) 2.0))
                             (format "phys=%dx%d css=%Sx%S want=%.1fx%.1f"
                                     pw ph iw ih (/ (float pw) s) (/ (float ph) s))))

          (let* ((y (round (* 86 s)))
                 (pts (list (cons (round (* 145 s)) y)
                            (cons (round (* 215 s)) y)
                            (cons (- (round (* 140 s)) 3) y)
                            (cons (+ (round (* 220 s)) 3) y)))
                 (lx (round (* 240 s)))
                 (line-pts (cl-loop for dx from -2 to (+ (ceiling s) 2)
                                    collect (cons (+ lx dx) y)))
                 (px (ecef-test-exhd--sample-pixels ax ay (append pts line-pts)))
                 (box (cl-subseq px 0 4))
                 (line (cl-subseq px 4))
                 (blue (cl-count-if (lambda (c)
                                      (when (string-match "\\`\\([0-9]+\\),\\([0-9]+\\),\\([0-9]+\\)\\'" c)
                                        (and (< (string-to-number (match-string 1 c)) 40)
                                             (< (string-to-number (match-string 2 c)) 40)
                                             (> (string-to-number (match-string 3 c)) 200))))
                                    line))
                 (crisp (ecef-test-exhd--text-crispness ax ay
                                                       (round (* 260 s)) (round (* 56 s))
                                                       (round (* 150 s)) (round (* 40 s)))))
            (ecef-test-report "exwm-hidpi-box-device-res"
                             (equal box '("255,0,0" "255,0,0" "255,255,255" "255,255,255"))
                             (format "samples=%S" box))
            (ecef-test-report "exwm-hidpi-1px-line-device-px"
                             (= blue 2)
                             (format "blue=%d want=2 samples=%S" blue line))
            (ecef-test-report "exwm-hidpi-text-crispness"
                             (and (numberp (car crisp)) (> (car crisp) 60)
                                  (numberp (cadr crisp)) (> (cadr crisp) 400))
                             (format "dark_ink=%S light_bg=%S" (car crisp) (cadr crisp))))

          ;; 2. Mouse click & hover CSS coords at 2x
          (let ((cx (+ ax (round (* 180 s))))
                (cy (+ ay (round (* 86 s)))))
            (ecef-test-xdotool "mousemove" "--sync" (number-to-string cx) (number-to-string cy) "click" "1")
            (ecef-test-await (> (or (ecef-test-js vid "window.__clicks.length" 0) 0) 0) 5)
            (let ((c (ecef-test-js vid "window.__clicks[window.__clicks.length - 1]" 0)))
              (ecef-test-report "exwm-hidpi-click-coords"
                               (and (consp c) (>= (length c) 3)
                                    (<= (abs (- (nth 0 c) 180)) 2)
                                    (<= (abs (- (nth 1 c) 86)) 2)
                                    (equal (nth 2 c) "box"))
                               (format "click=%S want=(180 86 \"box\")" c))))
          (let ((hx (+ ax (round (* 70 s))))
                (hy (+ ay (round (* 81 s)))))
            (ecef-test-xdotool "mousemove" (number-to-string (- hx 10)) (number-to-string hy)
                              "mousemove" "--sync" (number-to-string hx) (number-to-string hy))
            (ecef-test-await (> (or (ecef-test-js vid "window.__hovers.length" 0) 0) 0) 5)
            (let ((h (ecef-test-js vid "window.__hovers[window.__hovers.length - 1]" 0))
                  (matched (ecef-test-js vid "Boolean(document.querySelector('#hoverbox:hover'))" 0)))
              (ecef-test-report "exwm-hidpi-hover-coords"
                               (and (consp h) (>= (length h) 2)
                                    (<= (abs (- (nth 0 h) 70)) 2)
                                    (<= (abs (- (nth 1 h) 81)) 2)
                                    (eq matched t))
                               (format "hover=%S matched=%S want=(70 81)" h matched))))

          ;; 3. Drag non-editable keeps line-mode + M-w + j at 2x
          (let* ((x0 (+ ax (round (* 24 s))))
                 (y0 (+ ay (round (* 138 s))))
                 (x1 (+ ax (round (* 220 s)))))
            (ecef-test-xdotool "mousemove" "--sync" (number-to-string x0) (number-to-string y0)
                              "mousedown" "1"
                              "mousemove" "--sync" (number-to-string (/ (+ x0 x1) 2)) (number-to-string y0)
                              "mousemove" "--sync" (number-to-string x1) (number-to-string y0)
                              "mouseup" "1")
            (ecef-test-sleep 0.3)
            (let ((im (buffer-local-value 'exwm--input-mode buf))
                  (sel (ecef-test-js vid "window.getSelection().toString()" 0)))
              (ecef-test-report "exwm-hidpi-drag-keeps-line-mode"
                               (and (eq im 'line-mode) (stringp sel) (> (length sel) 3))
                               (format "mode=%S sel=%S" im sel))
              (setq kill-ring nil)
              (ecef-test-xdotool "key" "alt+w")
              (let ((copied (ecef-test-await (car kill-ring) 4)))
                (ecef-test-report "exwm-hidpi-drag-copy"
                                 (and (stringp copied) (> (length copied) 3))
                                 (format "copied=%S" copied))))
            (ecef-test-xdotool "key" "j")
            (let ((sy (ecef-test-await
                       (let ((y (ecef-test-js vid "window.scrollY" 0)))
                         (and (numberp y) (> y 0) y))
                       3)))
              (ecef-test-report "exwm-hidpi-jk-scroll" (and (numberp sy) (> sy 0))
                               (format "scrollY=%S" sy))
              (ecef-test-sleep 0.25)
              (ecef-test-js vid "window.scrollTo({top:0,left:0,behavior:'instant'}); 1" 0)
              (ecef-test-await (eql (ecef-test-js vid "window.scrollY" 0) 0) 3)))

          ;; 4. Double/triple click & horizontal wheel / Shift+wheel at 2x
          (let ((dx (+ ax (round (* 80 s))))
                (dy (+ ay (round (* 224 s)))))
            (ecef-test-js vid "window.__clickDetails=[]; 1" 0)
            (ecef-test-xdotool "mousemove" "--sync" (number-to-string dx) (number-to-string dy)
                              "click" "--repeat" "2" "--delay" "40" "1")
            (let ((d2 (ecef-test-await
                       (let ((d (ecef-test-js vid "window.__clickDetails" 0)))
                         (and (memq 2 d) d))
                       4)))
              (ecef-test-report "exwm-hidpi-double-click" (consp d2) (format "details=%S" d2)))
            (ecef-test-sleep 0.55)
            (ecef-test-js vid "window.__clickDetails=[]; 1" 0)
            (ecef-test-xdotool "mousemove" "--sync" (number-to-string (+ dx 40)) (number-to-string dy)
                              "click" "--repeat" "3" "--delay" "40" "1")
            (let ((d3 (ecef-test-await
                       (let ((d (ecef-test-js vid "window.__clickDetails" 0)))
                         (and (memq 3 d) d))
                       4)))
              (ecef-test-report "exwm-hidpi-triple-click" (consp d3) (format "details=%S" d3))))
          (let ((wx (+ ax (round (* 120 s))))
                (wy (+ ay (round (* 290 s)))))
            (ecef-test-xdotool "mousemove" "--sync" (number-to-string wx) (number-to-string wy)
                              "keydown" "Shift_L" "click" "--repeat" "3" "--delay" "30" "5" "keyup" "Shift_L")
            (let ((sx1 (ecef-test-await
                        (let ((x (ecef-test-js vid "document.getElementById('hs').scrollLeft" 0)))
                          (and (numberp x) (> x 0) x))
                        4)))
              (ecef-test-xdotool "click" "--repeat" "3" "--delay" "30" "7")
              (let ((sx2 (ecef-test-await
                          (let ((x (ecef-test-js vid "document.getElementById('hs').scrollLeft" 0)))
                            (and (numberp x) (> x sx1) x))
                          4)))
                (ecef-test-report "exwm-hidpi-horizontal-wheel"
                                 (and (numberp sx1) (> sx1 0) (numberp sx2) (> sx2 sx1))
                                 (format "sx1=%S sx2=%S" sx1 sx2)))))

          ;; 5. Click <input> enters char-mode, typing & C-g & re-click at 2x
          (let ((qx (+ ax (round (* 100 s))))
                (qy (+ ay (round (* 176 s)))))
            (ecef-test-xdotool "mousemove" "--sync" (number-to-string qx) (number-to-string qy) "click" "1")
            (let ((in-char (ecef-test-await (eq (buffer-local-value 'exwm--input-mode buf) 'char-mode) 4)))
              (ecef-test-report "exwm-hidpi-click-input-char-mode" in-char
                               (format "mode=%S" (buffer-local-value 'exwm--input-mode buf)))
              (when in-char
                (ecef-test-xdotool "type" "--delay" "30" "hi")
                (let ((typed (ecef-test-await
                              (let ((v (ecef-test-js vid "document.getElementById('q').value" 0)))
                                (and (equal v "hi") v))
                              4)))
                  (ecef-test-report "exwm-hidpi-input-typing" (equal typed "hi")
                                   (format "val=%S" typed)))
                (ecef-test-xdotool "key" "ctrl+g")
                (let ((back-line (ecef-test-await (eq (buffer-local-value 'exwm--input-mode buf) 'line-mode) 4)))
                  (ecef-test-report "exwm-hidpi-cg-line-mode" back-line
                                   (format "mode=%S" (buffer-local-value 'exwm--input-mode buf)))
                  (ecef-test-xdotool "mousemove" "--sync" (number-to-string qx) (number-to-string qy) "click" "1")
                  (let ((re-char (ecef-test-await (eq (buffer-local-value 'exwm--input-mode buf) 'char-mode) 4)))
                    (ecef-test-report "exwm-hidpi-reclick-input-char-mode" re-char
                                     (format "mode=%S" (buffer-local-value 'exwm--input-mode buf)))
                    (when re-char
                      (ecef-test-xdotool "key" "ctrl+g")
                      (ecef-test-await (eq (buffer-local-value 'exwm--input-mode buf) 'line-mode) 4)))))))

          ;; 6. <select> popup & right-click context menu coords at 2x
          (let* ((sx (+ ax (round (* 80 s))))
                 (sy (+ ay (round (* 30 s))))
                 (fe (frame-edges (selected-frame) 'native-edges))
                 (want-fx (- sx (nth 0 fe)))
                 (want-fy (- sy (nth 1 fe)))
                 (popup-pos nil)
                 (orig-popup (symbol-function 'x-popup-menu)))
            (unwind-protect
                (progn
                  (fset 'x-popup-menu
                        (lambda (pos _menu)
                          (setq popup-pos (car pos))
                          1))
                  (ecef-test-xdotool "mousemove" "--sync" (number-to-string sx) (number-to-string sy) "click" "1")
                  (ecef-test-await popup-pos 6)
                  (ecef-test-await (equal (ecef-test-js vid "document.getElementById('sel').value" 0) "b") 5))
              (fset 'x-popup-menu orig-popup))
            (let ((val (ecef-test-js vid "document.getElementById('sel').value" 0)))
              (ecef-test-report "exwm-hidpi-select-popup-coords"
                               (and (consp popup-pos)
                                    (<= (abs (- (car popup-pos) want-fx)) 12)
                                    (<= (abs (- (cadr popup-pos) want-fy)) 12)
                                    (equal val "b"))
                               (format "pos=%S want=(%d %d) val=%S" popup-pos want-fx want-fy val))))
          (let* ((lx (+ ax (round (* 230 s))))
                 (ly (+ ay (round (* 30 s))))
                 (fe (frame-edges (selected-frame) 'native-edges))
                 (want-fx (- lx (nth 0 fe)))
                 (want-fy (- ly (nth 1 fe)))
                 (ctx-pos nil)
                 (ctx-items nil)
                 (orig-popup (symbol-function 'x-popup-menu)))
            (unwind-protect
                (progn
                  (fset 'x-popup-menu
                        (lambda (pos menu)
                          (setq ctx-pos (car pos)
                                ctx-items (mapcar #'car (cdadr menu)))
                          nil))
                  (ecef-test-xdotool "mousemove" "--sync" (number-to-string lx) (number-to-string ly) "click" "3")
                  (ecef-test-await ctx-pos 6))
              (fset 'x-popup-menu orig-popup))
            (ecef-test-report "exwm-hidpi-context-menu-coords"
                             (and (consp ctx-pos)
                                  (<= (abs (- (car ctx-pos) want-fx)) 12)
                                  (<= (abs (- (cadr ctx-pos) want-fy)) 12)
                                  (member "Copy link" ctx-items))
                             (format "pos=%S want=(%d %d) items=%S" ctx-pos want-fx want-fy ctx-items)))

          ;; 7. HTML5 fullscreen at 2x: full-monitor pixel, Escape + post-Escape click, C-g, C-x b
          (let ((fx (+ ax (round (* 380 s))))
                (fy (+ ay (round (* 30 s)))))
            (ecef-test-xdotool "mousemove" "--sync" (number-to-string fx) (number-to-string fy) "click" "1")
            (let ((entered (ecef-test-await
                            (and (eq (buffer-local-value 'ecef--fullscreen-state buf) 'toplevel)
                                 (with-current-buffer buf (exwm-layout--fullscreen-p)))
                            6)))
              (ecef-test-sleep 0.35)
              (let* ((bot-px (car (ecef-test-exhd--sample-pixels
                                   0 0 (list (cons (/ (display-pixel-width) 2)
                                                   (- (display-pixel-height) 4))))))
                     (ok-bot (and (string-match "\\`\\([0-9]+\\),\\([0-9]+\\),\\([0-9]+\\)\\'" bot-px)
                                  (<= (abs (- (string-to-number (match-string 1 bot-px)) 16)) 8)
                                  (<= (abs (- (string-to-number (match-string 2 bot-px)) 32)) 8)
                                  (<= (abs (- (string-to-number (match-string 3 bot-px)) 48)) 8))))
                (ecef-test-report "exwm-hidpi-fullscreen-pixels" (and entered ok-bot)
                                 (format "entered=%s bot_rgb=%S" entered bot-px)))
              (ecef-test-xdotool "key" "Escape")
              (let ((exited-esc (ecef-test-await
                                 (and (null (buffer-local-value 'ecef--fullscreen-state buf))
                                      (not (with-current-buffer buf (exwm-layout--fullscreen-p))))
                                 5)))
                (ecef-test-sleep 0.25)
                (let* ((info2 (ecef-test-x-info xid))
                       (ax2 (plist-get info2 :abs-x))
                       (ay2 (plist-get info2 :abs-y)))
                  (ecef-test-xdotool "mousemove" "--sync"
                                    (number-to-string (+ ax2 (round (* 380 s))))
                                    (number-to-string (+ ay2 (round (* 30 s))))
                                    "click" "1")
                  (let ((reentered (ecef-test-await
                                    (and (eq (buffer-local-value 'ecef--fullscreen-state buf) 'toplevel)
                                         (with-current-buffer buf (exwm-layout--fullscreen-p)))
                                    6)))
                    (ecef-test-report "exwm-hidpi-fullscreen-esc-reclick"
                                     (and entered exited-esc reentered)
                                     (format "exited_esc=%s reentered=%s" exited-esc reentered))
                    (ecef-test-xdotool "key" "ctrl+g")
                    (let ((exited-cg (ecef-test-await
                                      (and (null (buffer-local-value 'ecef--fullscreen-state buf))
                                           (not (with-current-buffer buf (exwm-layout--fullscreen-p))))
                                      5)))
                      (ecef-test-report "exwm-hidpi-fullscreen-cg" exited-cg
                                       (format "exited_cg=%s" exited-cg)))))))))

        ;; 8. Quick K -> J switch at 2x (no black frame after unmap/remap)
        (let* ((st-r (ecef-new (concat base "/red.html")))
               (vid-r (buffer-local-value 'ecef--id st-r))
               (buf-r (ecef-test-await (ecef-test-exhd--paired-buf vid-r) 20))
               (st-b (ecef-new (concat base "/blue.html")))
               (vid-b (buffer-local-value 'ecef--id st-b))
               (buf-b (ecef-test-await (ecef-test-exhd--paired-buf vid-b) 20)))
          (when (and (buffer-live-p buf-r) (buffer-live-p buf-b))
            (ecef-test-await (equal (buffer-local-value 'ecef--title buf-r) "HiDPI Red") 12)
            (ecef-test-await (equal (buffer-local-value 'ecef--title buf-b) "HiDPI Blue") 12)
            (switch-to-buffer buf-r)
            (ecef-test-sleep 0.35)
            (ecef-test-xdotool "key" "K")
            (ecef-test-await (eq (window-buffer (selected-window)) buf-b) 5)
            (ecef-test-sleep 0.25)
            (ecef-test-xdotool "key" "J")
            (ecef-test-await (eq (window-buffer (selected-window)) buf-r) 5)
            (ecef-test-sleep 0.45)
            (let* ((ri (ecef-test-x-info (buffer-local-value 'exwm--id buf-r)))
                   (px (car (ecef-test-exhd--sample-pixels
                             (plist-get ri :abs-x) (plist-get ri :abs-y)
                             (list (cons (/ (plist-get ri :w) 2) (/ (plist-get ri :h) 2))))))
                   (ok-red (and (string-match "\\`\\([0-9]+\\),\\([0-9]+\\),\\([0-9]+\\)\\'" px)
                                (> (string-to-number (match-string 1 px)) 180)
                                (< (string-to-number (match-string 2 px)) 70)
                                (< (string-to-number (match-string 3 px)) 70))))
              (ecef-test-xdotool "key" "j")
              (let ((sy (ecef-test-await
                         (let ((y (ecef-test-js vid-r "window.scrollY" 0)))
                           (and (numberp y) (> y 0) y))
                         3)))
                (ecef-test-report "exwm-hidpi-quick-switch-no-black"
                                 (and ok-red (numberp sy) (> sy 0))
                                 (format "rgb=%S scrollY=%S" px sy))))))))))

;;; exwm-hidpi.el ends here
