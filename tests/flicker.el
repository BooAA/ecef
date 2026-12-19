;;; flicker.el --- Visual-stability and flicker detection suite for ecef -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;
;; Run: tests/run-test.sh flicker
;;
;; Visual-stability (flicker) regression tests.  Captures frames of the
;; view's screen rectangle at ~60 fps via tests/flicker-capture.py (libX11
;; XGetImage) while exercising scrolling, lazy-loaded images,
;; IntersectionObserver swaps, CSS animations, hover previews,
;; resize-during-scroll, hide/show, and view create/frame-move.  Flags
;; A-B-A temporal regressions, large-region stale-tile regressions,
;; whole-frame blank flashes, and per-tile content->blank->same-content
;; blinks.

;;; Code:

(require 'ecef-test-lib)
(require 'json)

(defvar flk-scenarios
  (split-string
   (or (getenv "ECEF_FLICKER_SCENARIOS")
       "lazy-scroll,css-anim,hover-preview,wheel-key-scroll,resize-scroll,hide-show,tab-switch,create-move")
   "[, ]+" t))

(defvar flk-skip-no-capture
  (member (getenv "ECEF_FLICKER_SKIP_NO_CAPTURE") '("1" "t" "yes"))
  "Non-nil: report capture-based checks as skipped when no frame can be read.")

(defvar flk--proj-dir
  (or (getenv "ECEF_TEST_PROJ")
      (expand-file-name ".." (file-name-directory (or load-file-name buffer-file-name)))))

(defun flk-parse-json (str)
  "Parse JSON STR into an alist with symbol keys."
  (ignore-errors
    (json-parse-string str :object-type 'alist :array-type 'list
                       :null-object nil :false-object nil)))

(defun flk-view-rect (buf)
  "Return root-window screen rect \"X,Y,W,H\" for BUF's window."
  (let* ((win (get-buffer-window buf t))
         (e (window-inside-pixel-edges win))
         (fe (frame-edges (window-frame win) 'inner-edges))
         (x (+ (nth 0 fe) (nth 0 e)))
         (y (+ (nth 1 fe) (nth 1 e)))
         (w (- (nth 2 e) (nth 0 e)))
         (h (- (nth 3 e) (nth 1 e))))
    (format "%d,%d,%d,%d" x y w h)))

(defun flk-start-capture (name rect &optional extra-args)
  "Start flicker-capture.py for NAME on RECT; return (PROC STOP-FILE OUT-FILE)."
  (let* ((script (expand-file-name "tests/flicker-capture.py" flk--proj-dir))
         (stop-file (expand-file-name (format "flk-%s.stop" name) ecef-test-out-dir))
         (out-file (expand-file-name (format "flk-%s.json" name) ecef-test-out-dir))
         (args (append (list "python3" script
                             "--display" (or (getenv "DISPLAY") ":120")
                             "--rect" rect
                             "--out" out-file
                             "--stop-file" stop-file
                             "--max-secs" "20"
                             "--fps" "60"
                             "--window" (frame-parameter nil 'outer-window-id))
                       extra-args)))
    (when (file-exists-p stop-file) (delete-file stop-file))
    (when (file-exists-p out-file) (delete-file out-file))
    (let ((proc (apply #'start-process (concat "flk-" name)
                       (generate-new-buffer (format " *flk-%s*" name)) args)))
      (list proc stop-file out-file))))

(defmacro flk-stop-capture (cap)
  "Signal capture CAP to stop, await exit, and return parsed JSON alist."
  (let ((proc (make-symbol "proc"))
        (stop (make-symbol "stop"))
        (out (make-symbol "out")))
    `(let ((,proc (nth 0 ,cap))
           (,stop (nth 1 ,cap))
           (,out (nth 2 ,cap)))
       (write-region "stop\n" nil ,stop nil 'silent)
       (ecef-test-await (not (process-live-p ,proc)) 8)
       (when (process-live-p ,proc) (delete-process ,proc))
       (if (file-exists-p ,out)
           (flk-parse-json
            (with-temp-buffer (insert-file-contents ,out) (buffer-string)))
         (list (cons 'capture_unavailable
                     (format "flicker-capture.py exited %S without a result: %s"
                             (process-exit-status ,proc)
                             (if (buffer-live-p (process-buffer ,proc))
                                 (string-trim
                                  (with-current-buffer (process-buffer ,proc)
                                    (buffer-substring (max (point-min) (- (point-max) 300))
                                                      (point-max))))
                               ""))))))))

(defun flk-report-capture (name res &optional min-distinct)
  "Report flicker check for NAME from capture RES."
  (let* ((cap (or (alist-get 'captured_frames res) 0))
         (dist (or (alist-get 'distinct_frames res) 0))
         (fps (or (alist-get 'capture_fps res) 0))
         (aba-w (or (alist-get 'aba_whole res) 0))
         (aba-r (or (alist-get 'aba_region res) 0))
         (blk-w (or (alist-get 'blank_whole res) 0))
         (blk-t (or (alist-get 'blank_tile_exact res) 0))
         (tot (or (alist-get 'total_flickers res) 0))
         (max-nu (or (alist-get 'max_non_uniform res) 0))
         (need (or min-distinct 5))
         (ok (and res (>= cap 15) (>= dist need) (>= max-nu 8) (= tot 0)))
         (detail (format "flickers=%d (aba_w=%d aba_r=%d blank_w=%d blank_t=%d) cap=%d dist=%d fps=%.1f max_nu=%d"
                         tot aba-w aba-r blk-w blk-t cap dist fps max-nu)))
    (when (and res (> tot 0))
      (ecef-test-log "FLICKER EVENTS %s: %S" name (alist-get 'events res)))
    (let ((why (and (= cap 0)
                    (if res (alist-get 'capture_unavailable res)
                      "flicker-capture.py wrote no result"))))
      (cond
       ((and why flk-skip-no-capture)
        (ecef-test-skip (concat "flicker-" name)
                       (format "frame capture unavailable: %s" why)))
       (why
        (ecef-test-report (concat "flicker-" name) nil
                         (format "frame capture unavailable: %s %s" why detail)))
       (t
        (ecef-test-report (concat "flicker-" name) ok
                         (format "%s src=%s" detail (alist-get 'source res))))))))

(defconst flk-fixture-html
  "<!doctype html><html><head><meta charset=utf-8><title>Flicker Fixture</title><style>
*{box-sizing:border-box}
html,body{margin:0;padding:0;background:#181818;color:#eee;font:14px sans-serif}
#bar{position:fixed;top:0;left:0;height:6px;width:0;background:#ff3b30;z-index:10}
.grid{display:grid;grid-template-columns:repeat(4,1fr);gap:8px;padding:12px}
.card{background:#242424;border-radius:6px;overflow:hidden;border:1px solid #333}
.thumb{position:relative;width:100%;aspect-ratio:16/9;background:#202020;overflow:hidden}
.thumb img,.thumb canvas{width:100%;height:100%;display:block;object-fit:cover}
.meta{padding:6px 8px;font-size:12px;white-space:nowrap;overflow:hidden}
.anim-mode .card{animation:pulse 1.6s ease-in-out infinite alternate}
.anim-mode .thumb img{animation:zoom 2.0s linear infinite alternate}
@keyframes pulse{from{border-color:#444}to{border-color:#0af}}
@keyframes zoom{from{transform:scale(1.0)}to{transform:scale(1.06)}}
.hover-active{outline:2px solid #ff0;transform:scale(1.03)}
</style></head><body>
<div id=bar></div>
<div class=grid id=g></div>
<script>
function makeSvg(i, variant){
  var h1=(i*37+variant*90)%360, h2=(h1+110)%360, h3=(h1+220)%360;
  var svg='<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"320\" height=\"180\">'
    +'<defs><linearGradient id=\"g\" x1=\"0\" y1=\"0\" x2=\"1\" y2=\"1\">'
    +'<stop offset=\"0%\" stop-color=\"hsl('+h1+',70%,40%)\"/>'
    +'<stop offset=\"50%\" stop-color=\"hsl('+h2+',65%,35%)\"/>'
    +'<stop offset=\"100%\" stop-color=\"hsl('+h3+',75%,45%)\"/></linearGradient></defs>'
    +'<rect width=\"320\" height=\"180\" fill=\"url(#g)\"/>'
    +'<circle cx=\"'+(50+(i*19)%220)+'\" cy=\"'+(40+(i*13)%100)+'\" r=\"36\" fill=\"hsl('+h3+',80%,60%)\" opacity=\"0.85\"/>'
    +'<rect x=\"12\" y=\"132\" width=\"120\" height=\"32\" rx=\"4\" fill=\"rgba(0,0,0,0.65)\"/>'
    +'<text x=\"22\" y=\"154\" fill=\"#fff\" font-family=\"sans-serif\" font-size=\"20\">Card #'+i+(variant?' HD':'')+'</text>'
    +'</svg>';
  return 'data:image/svg+xml;charset=utf-8,'+encodeURIComponent(svg);
}
var g=document.getElementById('g'), bar=document.getElementById('bar');
var cards=[];
for(var i=0;i<140;i++){
  var c=document.createElement('div'); c.className='card'; c.dataset.idx=i;
  var th=document.createElement('div'); th.className='thumb';
  var img=document.createElement('img');
  img.loading='lazy';
  img.src=makeSvg(i,0);
  img.dataset.hd=makeSvg(i,1);
  th.appendChild(img);
  var m=document.createElement('div'); m.className='meta';
  m.textContent='Video Thumbnail Title #'+i+' — 12:34';
  c.appendChild(th); c.appendChild(m);
  g.appendChild(c);
  cards.push(c);
}
var io=new IntersectionObserver(function(entries){
  entries.forEach(function(e){
    if(e.isIntersecting){
      var img=e.target.querySelector('img');
      if(img && !img.dataset.swapped){
        img.dataset.swapped='1';
        img.src=img.dataset.hd;
      }
    }
  });
},{rootMargin:'120px'});
cards.forEach(function(c){io.observe(c);});

window._scrollStop=false;
window._tick=0;
window.startAutoScroll=function(pxPerFrame, maxMs){
  window._scrollStop=false;
  var t0=performance.now();
  function step(){
    window._tick++;
    bar.style.width=((window._tick*3)%100)+'%';
    window.scrollBy(0, pxPerFrame);
    if(!window._scrollStop && performance.now()-t0 < maxMs &&
       window.scrollY + window.innerHeight < document.documentElement.scrollHeight - 4){
      requestAnimationFrame(step);
    } else {
      window._scrollDone=true;
    }
  }
  window._scrollDone=false;
  requestAnimationFrame(step);
};

window.hoverCard=function(idx){
  cards.forEach(function(c){c.classList.remove('hover-active');});
  var c=cards[idx];
  if(!c) return;
  c.classList.add('hover-active');
  var th=c.querySelector('.thumb');
  var cv=th.querySelector('canvas');
  if(!cv){
    cv=document.createElement('canvas'); cv.width=320; cv.height=180;
    cv.style.position='absolute'; cv.style.inset='0';
    th.appendChild(cv);
  }
  var ctx=cv.getContext('2d'), f=0;
  clearInterval(window._hoverInt);
  window._hoverInt=setInterval(function(){
    f++;
    var g2=ctx.createLinearGradient(0,0,320,180);
    g2.addColorStop(0,'hsl('+((idx*37+f*15)%360)+',80%,40%)');
    g2.addColorStop(1,'hsl('+((idx*37+f*15+120)%360)+',80%,30%)');
    ctx.fillStyle=g2; ctx.fillRect(0,0,320,180);
    ctx.fillStyle='#fff'; ctx.font='22px sans-serif';
    ctx.fillText('Preview #'+idx+' f='+f, 24, 96);
  }, 33);
};
window.stopHover=function(){
  clearInterval(window._hoverInt);
  cards.forEach(function(c){c.classList.remove('hover-active');});
};
window._ready=true;
</script></body></html>")

(iter-defun flk-run-lazy-scroll (buf id)
  (ecef-test-js id "window.scrollTo(0,0); document.body.classList.remove('anim-mode'); 1" 0)
  (ecef-test-sleep 0.1)
  (let ((cap (flk-start-capture "lazy-scroll" (flk-view-rect buf))))
    (ecef-test-sleep 0.08)
    (ecef-test-js id "startAutoScroll(28, 1200); 1" 0)
    (ecef-test-await (eq (ecef-test-js id "!!window._scrollDone" 0) t) 6)
    (ecef-test-sleep 0.08)
    (flk-report-capture "lazy-scroll" (flk-stop-capture cap) 10)))

(iter-defun flk-run-css-anim (buf id)
  (ecef-test-js id "window.scrollTo(0,0); document.body.classList.add('anim-mode'); 1" 0)
  (ecef-test-sleep 0.1)
  (let ((cap (flk-start-capture "css-anim" (flk-view-rect buf))))
    (ecef-test-sleep 0.08)
    (ecef-test-js id "startAutoScroll(18, 1200); 1" 0)
    (ecef-test-await (eq (ecef-test-js id "!!window._scrollDone" 0) t) 6)
    (ecef-test-sleep 0.08)
    (let ((res (flk-stop-capture cap)))
      (ecef-test-js id "document.body.classList.remove('anim-mode'); 1" 0)
      (flk-report-capture "css-anim" res 10))))

(iter-defun flk-run-hover-preview (buf id)
  (ecef-test-js id "window.scrollTo(0,0); 1" 0)
  (ecef-test-sleep 0.1)
  (let ((cap (flk-start-capture "hover-preview" (flk-view-rect buf))))
    (ecef-test-sleep 0.08)
    (dolist (idx '(0 1 2 5 6 7))
      (ecef-test-js id (format "hoverCard(%d); window.scrollBy(0, 60); 1" idx) 0)
      (ecef-test-sleep 0.16))
    (ecef-test-js id "stopHover(); 1" 0)
    (ecef-test-sleep 0.08)
    (flk-report-capture "hover-preview" (flk-stop-capture cap) 8)))

(iter-defun flk-run-wheel-key-scroll (buf id)
  (ecef-test-js id "window.scrollTo(0,0); 1" 0)
  (ecef-test-sleep 0.1)
  (let* ((rect (flk-view-rect buf))
         (parts (mapcar #'string-to-number (split-string rect ",")))
         (cx (+ (nth 0 parts) (/ (nth 2 parts) 2)))
         (cy (+ (nth 1 parts) (/ (nth 3 parts) 2)))
         (cap (flk-start-capture "wheel-key-scroll" rect)))
    (ecef-test-sleep 0.08)
    (ecef-test-xdotool "mousemove" "--sync"
                      (number-to-string cx) (number-to-string cy))
    (dotimes (_ 10)
      (ecef-test-run-proc "xdotool" "click" "5")
      (ecef-test-sleep 0.04))
    (dotimes (_ 10)
      (with-current-buffer buf (ecef-scroll-down 2))
      (ecef-test-sleep 0.04))
    (ecef-test-sleep 0.08)
    (flk-report-capture "wheel-key-scroll" (flk-stop-capture cap) 8)))

(iter-defun flk-run-resize-scroll (buf id)
  (ecef-test-js id "window.scrollTo(0,0); 1" 0)
  (ecef-test-sleep 0.1)
  ;; Capture left half so the rect stays inside the view during C-x 3 split.
  (let* ((rect (flk-view-rect buf))
         (parts (mapcar #'string-to-number (split-string rect ",")))
         (half-rect (format "%d,%d,%d,%d" (nth 0 parts) (nth 1 parts)
                            (max 200 (- (/ (nth 2 parts) 2) 40)) (nth 3 parts)))
         (cap (flk-start-capture "resize-scroll" half-rect)))
    (ecef-test-sleep 0.08)
    (ecef-test-js id "startAutoScroll(20, 1500); 1" 0)
    (ecef-test-sleep 0.35)
    (let ((other (split-window-right)))
      (ecef-test-sleep 0.4)
      (when (window-live-p other) (delete-window other)))
    (ecef-test-await (eq (ecef-test-js id "!!window._scrollDone" 0) t) 6)
    (ecef-test-sleep 0.08)
    (flk-report-capture "resize-scroll" (flk-stop-capture cap) 8)))

(iter-defun flk-run-hide-show (buf id)
  (ecef-test-js id "window.scrollTo(0,200); 1" 0)
  (ecef-test-sleep 0.1)
  (let ((vx (buffer-local-value 'ecef--xid buf)))
    ;; In top-level EXWM mode, XWithdrawWindow / CEF top-level hide sends ICCCM Withdraw and causes
    ;; EXWM to unmanage and kill BUF; switch buffers via EXWM instead.
    (if (ecef--toplevel-p)
        (progn
          (switch-to-buffer (get-buffer-create "*scratch*"))
          (when vx (ecef-test-await-unmapped vx 5))
          (ecef-test-sleep 0.15)
          (switch-to-buffer buf)
          (when vx (ecef-test-await-geom vx (get-buffer-window buf) 5)))
      (ecef--send id ecef--cmd-set-visible (list :visible :false))
      (when vx (ecef-test-await-unmapped vx 5))
      (ecef-test-sleep 0.15)
      (ecef--send id ecef--cmd-set-visible (list :visible t))
      (when vx (ecef-test-await-geom vx (get-buffer-window buf) 5)))
    (ecef-test-sleep 0.1)
    (let ((cap (flk-start-capture "hide-show" (flk-view-rect buf))))
      (ecef-test-js id "startAutoScroll(22, 1000); 1" 0)
      (ecef-test-await (eq (ecef-test-js id "!!window._scrollDone" 0) t) 6)
      (ecef-test-sleep 0.08)
      (flk-report-capture "hide-show" (flk-stop-capture cap) 8))))

(defun flk-tab-html (title bg fg accent)
  "Return HTML for a dense tab-switch page using TITLE, BG, FG, and ACCENT."
  (concat
   "<!doctype html><html><head><meta charset=utf-8><title>" title "</title><style>"
   "html,body{margin:0;padding:12px;background:" bg ";color:" fg ";font:15px sans-serif}"
   ".hdr{padding:10px 14px;background:" accent ";color:#fff;font-weight:700;margin-bottom:10px;border-radius:6px}"
   ".grid{display:grid;grid-template-columns:repeat(4,1fr);gap:10px}"
   ".cell{padding:18px 10px;border:3px solid " accent ";border-radius:6px;background:rgba(255,255,255,0.12);font-weight:700}"
   "</style></head><body><div class='hdr'>" title "</div><div class='grid'>"
   (mapconcat (lambda (i)
                (format "<div class='cell'>%s Card %d</div>" title i))
              (number-sequence 1 20) "")
   "</div><script>window._tabReady=true;</script></body></html>"))

(iter-defun flk-run-tab-switch (buf srv-port)
  "Capture tab switches from BUF via SRV-PORT to catch blank flashes."
  (if (ecef--toplevel-p)
      ;; In top-level EXWM mode, EXWM itself executes XUnmapWindow before
      ;; XMapWindow; EXWM switch repaint is covered by `tests/exwm-switch.el'.
      (ecef-test-skip "flicker-tab-switch" "EXWM controls top-level map/unmap order")
    (let* ((url-b (format "http://127.0.0.1:%d/tab-b.html" srv-port))
         (url-c (format "http://127.0.0.1:%d/tab-c.html" srv-port))
         (buf-b (ecef-test-open url-b 15))
         (id-b (buffer-local-value 'ecef--id buf-b))
         (buf-c (ecef-test-open url-c 15))
         (id-c (buffer-local-value 'ecef--id buf-c))
         res)
    (ecef-test-await (eq (ecef-test-js id-b "!!window._tabReady" 0) t) 8)
    (ecef-test-await (eq (ecef-test-js id-c "!!window._tabReady" 0) t) 8)
    (switch-to-buffer buf)
    (ecef-test-await-geom (buffer-local-value 'ecef--xid buf) (get-buffer-window buf) 5)
    (ecef-test-sleep 0.25)
    (let ((cap (flk-start-capture "tab-switch" (flk-view-rect buf))))
      (unwind-protect
          (progn
            (ecef-test-sleep 0.1)
            (switch-to-buffer buf-b)
            (ecef-test-sleep 0.45)
            (switch-to-buffer buf-c)
            (ecef-test-sleep 0.45)
            (setq res (flk-stop-capture cap)))
        (when (process-live-p (car cap)) (delete-process (car cap)))
        (when (buffer-live-p buf) (switch-to-buffer buf))
        (let ((kill-buffer-query-functions nil))
          (when (buffer-live-p buf-b) (kill-buffer buf-b))
          (when (buffer-live-p buf-c) (kill-buffer buf-c)))))
    (let* ((min-nu (or (alist-get 'min_non_uniform res) 0))
           (tot (or (alist-get 'total_flickers res) 0))
           (cap-n (or (alist-get 'captured_frames res) 0))
           (dist (or (alist-get 'distinct_frames res) 0)))
      (flk-report-capture "tab-switch" res 2)
      (ecef-test-report "flicker-tab-switch-no-blank-frame"
                       (and res (>= cap-n 15) (>= dist 2) (= tot 0) (>= min-nu 8))
                       (format "min_nu=%d tot=%d cap=%d dist=%d" min-nu tot cap-n dist))))))

(iter-defun flk-run-create-move (srv-port)
  "Verify no root-level flash occurs during view creation and frame moves."
  (if (ecef--toplevel-p)
      ;; EXWM manages frames fullscreen over the root origin, ignoring set-frame-position.
      (ecef-test-skip "flicker-create-move-no-root-flash" "root region covered by EXWM")
    (let* ((f1 (selected-frame))
         (bright-url (format "http://127.0.0.1:%d/bright.html" srv-port)))
    (set-frame-position f1 220 0)
    (set-frame-size f1 960 700 t)
    (ecef-test-await (>= (car (frame-edges f1 'outer-edges)) 200) 3)
    (ecef-test-sleep 0.25)
    (let ((cap (flk-start-capture "create-move" "0,0,180,180"))
          f2 b2 res)
      (unwind-protect
          (progn
            (ecef-test-sleep 0.1)
            (setq b2 (ecef-test-open bright-url 15))
            (ecef-test-sleep 0.15)
            (setq f2 (make-frame '((left . 260) (top . 80) (width . 70) (height . 22))))
            (select-frame-set-input-focus f2)
            (switch-to-buffer b2)
            (ecef-test-sleep 0.25)
            (delete-frame f2)
            (setq f2 nil)
            (select-frame-set-input-focus f1)
            (ecef-test-sleep 0.2)
            (when (buffer-live-p b2)
              (let ((kill-buffer-query-functions nil))
                (kill-buffer b2)))
            (ecef-test-sleep 0.1)
            (setq res (flk-stop-capture cap)))
        (when (and f2 (frame-live-p f2)) (delete-frame f2))
        (when (process-live-p (car cap)) (delete-process (car cap)))
        (set-frame-position f1 0 0)
        (set-frame-size f1 100 35))
      (let* ((cap-n (or (alist-get 'captured_frames res) 0))
             (dist (or (alist-get 'distinct_frames res) 0))
             (tot (or (alist-get 'total_flickers res) 0))
             (src (alist-get 'source res))
             (ok (and res (>= cap-n 15) (= dist 1) (= tot 0))))
        (ecef-test-report "flicker-create-move-no-root-flash" ok
                         (format "cap=%d dist=%d flickers=%d src=%s"
                                 cap-n dist tot src)))))))

(ecef-test-deftest
  (blink-cursor-mode -1)
  (let* ((dir (file-name-as-directory (expand-file-name "flicker" ecef-test-out-dir))))
    (make-directory dir t)
    (with-temp-file (expand-file-name "fixture.html" dir)
      (insert flk-fixture-html))
    (with-temp-file (expand-file-name "bright.html" dir)
      (insert "<!doctype html><html><body style='margin:0;background:#ff00ff'></body></html>"))
    (with-temp-file (expand-file-name "tab-b.html" dir)
      (insert (flk-tab-html "TAB BETA" "#1b4332" "#d8f3dc" "#40916c")))
    (with-temp-file (expand-file-name "tab-c.html" dir)
      (insert (flk-tab-html "TAB GAMMA" "#1d3557" "#f1faee" "#e63946")))
    (let* ((srv (ecef-test-http-start dir))
           (url (format "http://127.0.0.1:%d/fixture.html" (cdr srv)))
           (buf (ecef-test-open url 25))
           (id (buffer-local-value 'ecef--id buf))
           (xid (buffer-local-value 'ecef--xid buf)))
      (ecef-test-await-geom xid (get-buffer-window buf) 8)
      (ecef-test-report "flicker-load"
                       (ecef-test-await (eq (ecef-test-js id "!!window._ready" 0) t) 10))
      (ecef-test-sleep 0.2)
      (when (member "lazy-scroll" flk-scenarios) (iter-yield-from (flk-run-lazy-scroll buf id)))
      (when (member "css-anim" flk-scenarios) (iter-yield-from (flk-run-css-anim buf id)))
      (when (member "hover-preview" flk-scenarios) (iter-yield-from (flk-run-hover-preview buf id)))
      (when (member "wheel-key-scroll" flk-scenarios) (iter-yield-from (flk-run-wheel-key-scroll buf id)))
      (when (member "resize-scroll" flk-scenarios) (iter-yield-from (flk-run-resize-scroll buf id)))
      (when (member "hide-show" flk-scenarios) (iter-yield-from (flk-run-hide-show buf id)))
      (when (member "tab-switch" flk-scenarios) (iter-yield-from (flk-run-tab-switch buf (cdr srv))))
      (when (member "create-move" flk-scenarios) (iter-yield-from (flk-run-create-move (cdr srv))))
      (when (process-live-p (car srv))
        (delete-process (car srv))))))

;;; flicker.el ends here
