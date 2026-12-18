;;; scale.el --- HiDPI device-scale E2E test (2x and 1.5x)  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; HiDPI scale tests covering both 2.0x and 1.5x
;; HiDPI scaling: devicePixelRatio, CSS viewport = physical / scale,
;; device-resolution box/1-CSS-px-line/text-crispness rendering via X11
;; framebuffer capture, mouse click & hover CSS coordinates, <select> popup
;; coordinates & selection, and right-click context-menu coordinates.
;;
;; Run: ECEF_TEST_DISPLAY=:170 ECEF_TEST_WM=xfwm4 tests/run-test.sh scale

(require 'ecef-test-lib)

(defconst scale--page-html
  (concat
   "<!doctype html><html><head><meta charset=utf-8><title>scale</title><style>"
   "html,body{margin:0;padding:0;background:#ffffff;overflow:hidden;}"
   "#sel{position:absolute;left:40px;top:30px;width:140px;height:36px;font-size:16px;}"
   "#lnk{position:absolute;left:220px;top:30px;width:160px;height:36px;display:block;"
   "     line-height:36px;text-align:center;background:#ddeeff;color:#000;text-decoration:none;}"
   "#hoverbox{position:absolute;left:40px;top:120px;width:120px;height:80px;background:#eeeeee;}"
   "#hoverbox:hover{background:#00cc00;}"
   "#box{position:absolute;left:200px;top:120px;width:100px;height:100px;background:#ff0000;}"
   "#line{position:absolute;left:340px;top:120px;width:1px;height:100px;background:#0000ff;}"
   "#txt{position:absolute;left:40px;top:240px;width:240px;height:48px;background:#ffffff;"
   "     color:#000000;font:700 28px/48px monospace;letter-spacing:2px;}"
   "</style></head><body>"
   "<select id=sel onchange='window.__selVal=this.value'>"
   "  <option value=a>Apple</option>"
   "  <option value=b>Banana</option>"
   "  <option value=c>Cherry</option>"
   "</select>"
   "<a id=lnk href='https://example.invalid/hidpi'>HiDPI Link</a>"
   "<div id=hoverbox></div>"
   "<div id=box></div>"
   "<div id=line></div>"
   "<div id=txt>HHHH</div>"
   "<script>"
   "window.__clicks=[];"
   "window.__hovers=[];"
   "window.__selVal='a';"
   "document.addEventListener('mousedown', e => {"
   "  window.__clicks.push([Math.round(e.clientX), Math.round(e.clientY), e.target.id || '', e.button]);"
   "});"
   "document.getElementById('hoverbox').addEventListener('mousemove', e => {"
   "  window.__hovers.push([Math.round(e.clientX), Math.round(e.clientY)]);"
   "});"
   "</script></body></html>")
  "HiDPI test page with box, 1 CSS px line, text, hover, <select>, and link.")

(defun scale--sample-pixels (abs-x abs-y points)
  "Capture root window and return list of \"r,g,b\" strings at POINTS.
POINTS are (DX . DY) device-pixel offsets from (ABS-X, ABS-Y)."
  (let* ((file (expand-file-name "scale-shot.png" ecef-test-out-dir))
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

(defun scale--text-crispness (abs-x abs-y x0 y0 w h)
  "Grab rect (X0,Y0,W,H) relative to (ABS-X,ABS-Y) and return (DARK LIGHT)."
  (let* ((file (expand-file-name "scale-shot.png" ecef-test-out-dir))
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

(defun scale--set-xft-dpi (dpi)
  "Merge `Xft.dpi: DPI' into the X11 resource database on DISPLAY."
  (with-temp-buffer
    (insert (format "Xft.dpi: %d\n" dpi))
    (call-process-region (point-min) (point-max) "xrdb" nil nil nil "-merge")))

(defmacro scale--run-one (scale-val tag url)
  "Run HiDPI checks at SCALE-VAL (tagged TAG) on URL inside `ecef-test-deftest'."
  `(let* ((s ,scale-val)
          (pfx (format "scale-%s" ,tag)))
     (setq ecef-scale-factor s
           ecef-popup-menus 'always)
     (scale--set-xft-dpi (round (* 96 s)))
     (ecef-test-cleanup-views)
     (ecef-test-sleep 0.2)
     (let* ((buf (ecef-test-open ,url 25))
            (id (buffer-local-value 'ecef--id buf))
            (xid (buffer-local-value 'ecef--xid buf)))
       (switch-to-buffer buf)
       (delete-other-windows)
       (redisplay t)
       (ecef-test-await-geom xid (get-buffer-window buf) 10)
       (ecef-test-sleep 0.5)

       ;; 1. window.devicePixelRatio
       (let ((dpr (ecef-test-js id "window.devicePixelRatio" 0)))
         (ecef-test-report (format "%s-dpr" pfx)
                          (and (numberp dpr) (< (abs (- dpr s)) 0.02))
                          (format "dpr=%S want=%s" dpr s)))

       ;; 2. CSS viewport = physical / scale
       (let* ((info (ecef-test-x-info xid))
              (pw (plist-get info :w))
              (ph (plist-get info :h))
              (ax (plist-get info :abs-x))
              (ay (plist-get info :abs-y))
              (iw (ecef-test-js id "window.innerWidth" 0))
              (ih (ecef-test-js id "window.innerHeight" 0))
              (ow (ecef-test-js id "window.outerWidth" 0))
              (oh (ecef-test-js id "window.outerHeight" 0)))
         (ecef-test-report (format "%s-css-viewport" pfx)
                          (and (numberp iw) (numberp ih)
                               (numberp ow) (numberp oh)
                               (<= (abs (- iw (/ (float pw) s))) 2.0)
                               (<= (abs (- ih (/ (float ph) s))) 2.0)
                               (>= ow (- iw 2))
                               (>= oh (- ih 2)))
                          (format "phys=%dx%d css=%Sx%S outer=%Sx%S want=%.1fx%.1f"
                                  pw ph iw ih ow oh (/ (float pw) s) (/ (float ph) s)))

         ;; 3. Device-resolution rendering: red box + 1 CSS px blue line + crisp text
         (let* ((y (round (* 170 s)))
                (pts (list (cons (round (* 205 s)) y)
                           (cons (round (* 295 s)) y)
                           (cons (- (round (* 200 s)) 3) y)
                           (cons (+ (round (* 300 s)) 3) y)))
                (lx (round (* 340 s)))
                (line-pts (cl-loop for dx from -2 to (+ (ceiling s) 2)
                                   collect (cons (+ lx dx) y)))
                (px (scale--sample-pixels ax ay (append pts line-pts)))
                (box (cl-subseq px 0 4))
                (line (cl-subseq px 4))
                (blue (cl-count-if (lambda (c)
                                     (when (string-match "\\`\\([0-9]+\\),\\([0-9]+\\),\\([0-9]+\\)\\'" c)
                                       (and (< (string-to-number (match-string 1 c)) 40)
                                            (< (string-to-number (match-string 2 c)) 40)
                                            (> (string-to-number (match-string 3 c)) 200))))
                                   line))
                (crisp (scale--text-crispness ax ay
                                              (round (* 40 s)) (round (* 240 s))
                                              (round (* 200 s)) (round (* 48 s)))))
           (ecef-test-report (format "%s-box-device-res" pfx)
                            (equal box '("255,0,0" "255,0,0" "255,255,255" "255,255,255"))
                            (format "samples=%S" box))
           (ecef-test-report (format "%s-1px-line-device-px" pfx)
                            (and (>= blue (floor s)) (<= blue (ceiling s)))
                            (format "blue=%d want=%d..%d samples=%S"
                                    blue (floor s) (ceiling s) line))
           (ecef-test-report (format "%s-text-crispness" pfx)
                            (and (numberp (car crisp)) (> (car crisp) 80)
                                 (numberp (cadr crisp)) (> (cadr crisp) 500))
                            (format "dark_ink=%S light_bg=%S" (car crisp) (cadr crisp))))

         ;; 4. Mouse click CSS coordinates at HiDPI
         (let ((cx (+ ax (round (* 250 s))))
               (cy (+ ay (round (* 170 s)))))
           (ecef-test-xdotool "mousemove" "--sync"
                             (number-to-string cx) (number-to-string cy)
                             "click" "1")
           (ecef-test-await (> (or (ecef-test-js id "window.__clicks.length" 0) 0) 0) 5)
           (let ((c (ecef-test-js id "window.__clicks[window.__clicks.length - 1]" 0)))
             (ecef-test-report (format "%s-click-coords" pfx)
                              (and (consp c) (>= (length c) 3)
                                   (<= (abs (- (nth 0 c) 250)) 2)
                                   (<= (abs (- (nth 1 c) 170)) 2)
                                   (equal (nth 2 c) "box"))
                              (format "click=%S want=(250 170 \"box\")" c))))

         ;; 5. Mouse hover CSS coordinates at HiDPI
         (let ((hx (+ ax (round (* 100 s))))
               (hy (+ ay (round (* 160 s)))))
           (ecef-test-xdotool "mousemove"
                             (number-to-string (- hx 10)) (number-to-string hy)
                             "mousemove" "--sync"
                             (number-to-string hx) (number-to-string hy))
           (ecef-test-await (> (or (ecef-test-js id "window.__hovers.length" 0) 0) 0) 5)
           (let ((h (ecef-test-js id "window.__hovers[window.__hovers.length - 1]" 0))
                 (matched (ecef-test-js id "Boolean(document.querySelector('#hoverbox:hover'))" 0)))
             (ecef-test-report (format "%s-hover-coords" pfx)
                              (and (consp h) (>= (length h) 2)
                                   (<= (abs (- (nth 0 h) 100)) 2)
                                   (<= (abs (- (nth 1 h) 160)) 2)
                                   (eq matched t))
                              (format "hover=%S matched=%S want=(100 160)" h matched))))

         ;; 6. <select> popup menu coordinates & selection at HiDPI
         (let* ((sx (+ ax (round (* 110 s))))
                (sy (+ ay (round (* 48 s))))
                (fe (frame-edges (selected-frame) 'native-edges))
                (want-fx (- sx (nth 0 fe)))
                (want-fy (- sy (nth 1 fe)))
                (popup-pos nil)
                (popup-items nil)
                (orig-popup (symbol-function 'x-popup-menu)))
           (unwind-protect
               (progn
                 (fset 'x-popup-menu
                       (lambda (pos menu)
                         (setq popup-pos (car pos)
                               popup-items (cdadr menu))
                         ;; Pick index 1 ("Banana")
                         1))
                 (ecef-test-xdotool "mousemove" "--sync"
                                   (number-to-string sx) (number-to-string sy)
                                   "click" "1")
                 (ecef-test-await popup-pos 6)
                 (ecef-test-await (equal (ecef-test-js id "document.getElementById('sel').value" 0) "b") 5))
             (fset 'x-popup-menu orig-popup))
           (let ((val (ecef-test-js id "document.getElementById('sel').value" 0)))
             (ecef-test-report (format "%s-select-popup-coords-and-pick" pfx)
                              (and (consp popup-pos)
                                   (<= (abs (- (car popup-pos) want-fx)) 12)
                                   (<= (abs (- (cadr popup-pos) want-fy)) 12)
                                   (equal val "b"))
                              (format "pos=%S want=(%d %d) val=%S items=%S"
                                      popup-pos want-fx want-fy val popup-items))))

         ;; 7. Right-click context menu coordinates at HiDPI
         (let* ((lx (+ ax (round (* 300 s))))
                (ly (+ ay (round (* 48 s))))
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
                 (ecef-test-xdotool "mousemove" "--sync"
                                   (number-to-string lx) (number-to-string ly)
                                   "click" "3")
                 (ecef-test-await ctx-pos 6))
             (fset 'x-popup-menu orig-popup))
           (ecef-test-report (format "%s-context-menu-coords" pfx)
                            (and (consp ctx-pos)
                                 (<= (abs (- (car ctx-pos) want-fx)) 12)
                                 (<= (abs (- (cadr ctx-pos) want-fy)) 12)
                                 (member "Copy link" ctx-items))
                            (format "pos=%S want=(%d %d) items=%S"
                                    ctx-pos want-fx want-fy ctx-items)))))))

(ecef-test-deftest
  (push (lambda () (scale--set-xft-dpi 96)) ecef-test--cleanup-fns)
  ;; Maximize frame so 2x HiDPI has plenty of CSS viewport (>400x300).
  (set-frame-position nil 0 0)
  (set-frame-size nil (- (display-pixel-width) 20) (- (display-pixel-height) 60) t)
  (redisplay t)
  (ecef-test-sleep 0.1)
  (let* ((dir (expand-file-name "scale-www" ecef-test-out-dir))
         (_ (make-directory dir t))
         (_ (with-temp-file (expand-file-name "index.html" dir)
              (insert scale--page-html)))
         (srv (ecef-test-http-start dir)))
    (if (not srv)
        (ecef-test-report "scale-http-server" nil "failed to start HTTP server")
      (let ((url (format "http://127.0.0.1:%d/index.html" (cdr srv))))
        (scale--run-one 2.0 "2x" url)
        (scale--run-one 1.5 "1.5x" url)))))

;;; scale.el ends here
