;;; hover.el --- Seek-bar hover monotonicity and menu stability across 1x/1.5x/2x -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Hover link-preview tests:
;; Verifies hover sequences over a seek bar (monotonic coordinates, no spurious
;; mouseleave/mouseenter) and single-click toggle menus (exactly one click,
;; menu stays open, no spurious ungrab mousemove) across scales 1x, 1.5x, 2x.

;;; Code:

(require 'ecef-test-lib)

(defvar ecef-test-hover-dir
  (file-name-as-directory (expand-file-name "hover" ecef-test-out-dir)))
(make-directory ecef-test-hover-dir t)

(with-temp-file (expand-file-name "hover.html" ecef-test-hover-dir)
  (insert "<!doctype html><html><head><meta charset=utf-8><title>ECEF Hover</title>
<style>
html,body{margin:0;padding:0;background:#111;color:#fff;font:14px sans-serif;overflow:hidden}
#player{position:absolute;left:20px;top:20px;width:560px;height:315px;background:#222;user-select:none}
#controls{position:absolute;left:0;right:0;bottom:0;height:60px;background:rgba(0,0,0,0.6)}
#seekbar{position:absolute;left:12px;right:12px;top:4px;height:14px;background:#555;cursor:pointer}
#tooltip{position:absolute;top:-28px;left:0;padding:2px 6px;background:#000;border:1px solid #888;display:none;pointer-events:none}
#settings{position:absolute;right:16px;bottom:8px;width:40px;height:32px;background:#444;color:#fff;border:0;cursor:pointer}
#menu{position:absolute;right:16px;bottom:64px;width:180px;background:#282828;border:1px solid #666;display:none}
.mi{height:32px;line-height:32px;padding:0 12px;cursor:pointer}
.mi:hover{background:#444}
</style></head><body>
<div id=player>
  <div id=menu></div>
  <div id=controls>
    <div id=seekbar><div id=tooltip>0:00</div></div>
    <button id=settings type=button>&#9881;</button>
  </div>
</div>
<script>
window.__log = [];
window.__seekLeaves = 0;
window.__seekEnters = 0;
window.__tooltipVisible = false;
window.__menuOpen = false;
window.__speed = 1.0;

function rec(e) {
  window.__log.push({
    t: e.type,
    id: (e.target && e.target.id) || (e.target && e.target.tagName) || '',
    x: Math.round(e.clientX * 10) / 10,
    y: Math.round(e.clientY * 10) / 10,
    b: e.button,
    bs: e.buttons,
    ts: Math.round(e.timeStamp * 10) / 10,
    tr: !!e.isTrusted
  });
}

['mousemove','mousedown','mouseup','click','pointermove','pointerdown','pointerup'].forEach(function(ev) {
  document.addEventListener(ev, rec, true);
});

var seekbar = document.getElementById('seekbar');
var tooltip = document.getElementById('tooltip');
seekbar.addEventListener('mouseenter', function(e) {
  window.__seekEnters++;
  window.__tooltipVisible = true;
  tooltip.style.display = 'block';
  rec(e);
});
seekbar.addEventListener('mouseleave', function(e) {
  window.__seekLeaves++;
  window.__tooltipVisible = false;
  tooltip.style.display = 'none';
  rec(e);
});
seekbar.addEventListener('mousemove', function(e) {
  var r = seekbar.getBoundingClientRect();
  tooltip.style.left = Math.max(0, Math.min(r.width - 40, e.clientX - r.left)) + 'px';
  tooltip.textContent = Math.round(e.clientX - r.left) + 'px';
});

var menu = document.getElementById('menu');
function showMain() {
  menu.innerHTML = '';
  [['quality','Quality'], ['speed','Playback speed']].forEach(function(it) {
    var d = document.createElement('div');
    d.className = 'mi'; d.id = 'mi-' + it[0]; d.textContent = it[1];
    d.addEventListener('click', function() {
      if (it[0] === 'speed') showSpeed();
    });
    menu.appendChild(d);
  });
}
function showSpeed() {
  menu.innerHTML = '';
  [['1','Normal',1.0], ['125','1.25x',1.25], ['15','1.5x',1.5]].forEach(function(it) {
    var d = document.createElement('div');
    d.className = 'mi'; d.id = 'mi-s-' + it[0]; d.textContent = it[1];
    d.addEventListener('click', function() {
      window.__speed = it[2];
      window.__menuOpen = false;
      menu.style.display = 'none';
    });
    menu.appendChild(d);
  });
}
document.getElementById('settings').addEventListener('click', function() {
  if (window.__menuOpen) {
    window.__menuOpen = false;
    menu.style.display = 'none';
  } else {
    showMain();
    window.__menuOpen = true;
    menu.style.display = 'block';
  }
});
</script></body></html>"))

(defvar h--last-pos nil)

(defmacro h-move (x y)
  `(let ((_hx ,x) (_hy ,y)
         (ecef-test-xdotool-no-nudge t))
     (unless (equal h--last-pos (cons _hx _hy))
       (setq h--last-pos (cons _hx _hy))
       (ecef-test-xdotool "mousemove" "--sync" _hx _hy))))

(defun h-num (n) (number-to-string (round n)))

(defun h-to-root (ox oy scale cx cy)
  (cons (+ ox (round (* cx scale)))
        (+ oy (round (* cy scale)))))

(defun hover--set-xft-dpi (dpi)
  (with-temp-buffer
    (insert (format "Xft.dpi: %d\n" dpi))
    (call-process-region (point-min) (point-max) "xrdb" nil nil nil "-merge")))

(iter-defun hover--run-one (scale-val tag url)
  (let* ((s scale-val)
         (pfx (format "hover-%s" tag)))
    (setq ecef-scale-factor s)
    (hover--set-xft-dpi (round (* 96 s)))
    (ecef-test-cleanup-views)
    (ecef-test-sleep 0.15)
    (let* ((buf (ecef-test-open url 25))
           (id (buffer-local-value 'ecef--id buf))
           (xid (buffer-local-value 'ecef--xid buf)))
      (switch-to-buffer buf)
      (delete-other-windows)
      (redisplay t)
      (ecef-test-await-geom xid (get-buffer-window buf) 10)
      (ecef-test-sleep 0.3)
      (let* ((info (and xid (ecef-test-x-info xid)))
             (ox (plist-get info :abs-x))
             (oy (plist-get info :abs-y))
             (scale (or (ecef-test-js id "window.devicePixelRatio" 0) s))
             (sr (ecef-test-js id "(function(){var e=document.querySelector('#seekbar');var r=e.getBoundingClientRect();return [r.left,r.top,r.width,r.height];})()" 0)))
        (ecef-test-log "hover (%s): xid=%S origin=%S,%S scale=%S seekbar=%S" tag xid ox oy scale sr)
        ;; 1. Move to neutral area inside player first, then sweep across seekbar.
        (let ((p0 (h-to-root ox oy scale (+ (nth 0 sr) 10) (- (nth 1 sr) 60))))
          (h-move (h-num (car p0)) (h-num (cdr p0)))
          (ecef-test-sleep 0.1))
        (ecef-test-js id "window.__log=[]; window.__seekLeaves=0; window.__seekEnters=0; 1" 0)
        (let ((y (+ (nth 1 sr) (/ (nth 3 sr) 2.0)))
              (x0 (+ (nth 0 sr) 20.0))
              (dx (/ (- (nth 2 sr) 40.0) 10.0)))
          (dotimes (i 11)
            (let ((p (h-to-root ox oy scale (+ x0 (* i dx)) y)))
              (h-move (h-num (car p)) (h-num (cdr p)))
              (ecef-test-sleep 0.04))))
        (ecef-test-sleep 0.15)
        (let* ((res (ecef-test-js id "(function(){
var ms = window.__log.filter(function(e){return e.t==='mousemove'});
var xs = ms.map(function(e){return e.x});
var ys = ms.map(function(e){return e.y});
var nonMono = 0;
for (var i=1; i<xs.length; i++) if (xs[i] < xs[i-1] - 1) nonMono++;
var ySpread = ys.length ? (Math.max.apply(null,ys) - Math.min.apply(null,ys)) : 999;
var untrusted = window.__log.filter(function(e){return !e.tr}).length;
return {enters:window.__seekEnters, leaves:window.__seekLeaves, vis:window.__tooltipVisible,
        nMoves:ms.length, nonMono:nonMono, ySpread:ySpread, untrusted:untrusted,
        firstX:xs[0], lastX:xs[xs.length-1]};
})()" 0))
               (enters (plist-get res :enters))
               (leaves (plist-get res :leaves))
               (vis (eq (plist-get res :vis) t))
               (nmoves (plist-get res :nMoves))
               (non-mono (plist-get res :nonMono))
               (yspread (plist-get res :ySpread))
               (untrusted (plist-get res :untrusted)))
          (ecef-test-log "hover (%s) sweep res: %S" tag res)
          (ecef-test-report (format "%s-seekbar-no-spurious-leave" pfx)
                           (and (eql enters 1) (eql leaves 0) vis)
                           (format "enters=%S leaves=%S visible=%S" enters leaves vis))
          (ecef-test-report (format "%s-seekbar-monotonic-coords" pfx)
                           (and (numberp nmoves) (>= nmoves 3) (eql non-mono 0) (<= yspread 2) (eql untrusted 0))
                           (format "nMoves=%S nonMono=%S ySpread=%S untrusted=%S x:%S..%S"
                                   nmoves non-mono yspread untrusted
                                   (plist-get res :firstX) (plist-get res :lastX))))

        ;; 2. Click settings button -> menu must open and stay open, exactly 1 click.
        (let* ((br (ecef-test-js id "(function(){var e=document.querySelector('#settings');var r=e.getBoundingClientRect();return [r.left,r.top,r.width,r.height];})()" 0))
               (cx (+ (nth 0 br) (/ (nth 2 br) 2.0)))
               (cy (+ (nth 1 br) (/ (nth 3 br) 2.0)))
               (p (h-to-root ox oy scale cx cy)))
          (h-move (h-num (car p)) (h-num (cdr p)))
          (ecef-test-sleep 0.1)
          (ecef-test-js id "window.__log=[]; 1" 0)
          (ecef-test-xdotool "click" "1")
          (ecef-test-await (eq (ecef-test-js id "window.__menuOpen" 0) t) 3)
          (ecef-test-sleep 0.05)
          (let ((res (ecef-test-js id "(function(){
var cnt=function(t){return window.__log.filter(function(e){return e.t===t}).length};
return {open:window.__menuOpen, click:cnt('click'), md:cnt('mousedown'), mu:cnt('mouseup'),
        pd:cnt('pointerdown'), pu:cnt('pointerup'), mm:cnt('mousemove')};
})()" 0)))
            (ecef-test-report (format "%s-settings-single-click-opens-menu" pfx)
                             (and (eq (plist-get res :open) t)
                                  (eql (plist-get res :click) 1)
                                  (eql (plist-get res :md) 1)
                                  (eql (plist-get res :mu) 1)
                                  (eql (plist-get res :pd) 1)
                                  (eql (plist-get res :pu) 1))
                             (format "open=%S click=%S md=%S mu=%S pd=%S pu=%S"
                                     (plist-get res :open) (plist-get res :click)
                                     (plist-get res :md) (plist-get res :mu)
                                     (plist-get res :pd) (plist-get res :pu)))
            (ecef-test-report (format "%s-click-no-spurious-ungrab-mousemove" pfx)
                             (eql (plist-get res :mm) 0)
                             (format "mousemove=%S during stationary click"
                                     (plist-get res :mm)))))

        ;; 3. Click Playback speed -> click 1.5x -> speed becomes 1.5.
        (let ((r (ecef-test-js id "(function(){var e=document.querySelector('#mi-speed');if(!e)return null;var r=e.getBoundingClientRect();return [r.left,r.top,r.width,r.height];})()" 0)))
          (if (not (consp r))
              (ecef-test-report (format "%s-submenu-speed-select" pfx) nil "no #mi-speed (menu not open)")
            (let ((p (h-to-root ox oy scale (+ (nth 0 r) (/ (nth 2 r) 2.0)) (+ (nth 1 r) (/ (nth 3 r) 2.0)))))
              (h-move (h-num (car p)) (h-num (cdr p)))
              (ecef-test-sleep 0.05)
              (ecef-test-xdotool "click" "1")
              (ecef-test-await (consp (ecef-test-js id "(function(){var e=document.querySelector('#mi-s-15');if(!e)return null;var r=e.getBoundingClientRect();return [r.left,r.top,r.width,r.height];})()" 0)) 3))
            (let ((r2 (ecef-test-js id "(function(){var e=document.querySelector('#mi-s-15');if(!e)return null;var r=e.getBoundingClientRect();return [r.left,r.top,r.width,r.height];})()" 0)))
              (if (not (consp r2))
                  (ecef-test-report (format "%s-submenu-speed-select" pfx) nil "no #mi-s-15 (speed submenu did not open)")
                (let ((p2 (h-to-root ox oy scale (+ (nth 0 r2) (/ (nth 2 r2) 2.0)) (+ (nth 1 r2) (/ (nth 3 r2) 2.0)))))
                  (h-move (h-num (car p2)) (h-num (cdr p2)))
                  (ecef-test-sleep 0.05)
                  (ecef-test-xdotool "click" "1")
                  (ecef-test-await (let ((sp (ecef-test-js id "window.__speed" 0)))
                                    (and (numberp sp) (< (abs (- sp 1.5)) 0.01)))
                                  3))
                (let ((spd (ecef-test-js id "window.__speed" 0))
                      (open (ecef-test-js id "window.__menuOpen" 0)))
                  (ecef-test-report (format "%s-submenu-speed-select" pfx)
                                   (and (numberp spd) (< (abs (- spd 1.5)) 0.01) (null open))
                                   (format "speed=%S menuOpen=%S" spd open)))))))))))

(ecef-test-deftest
  (push (lambda () (hover--set-xft-dpi 96)) ecef-test--cleanup-fns)
  (set-frame-position nil 0 0)
  (set-frame-size nil (- (display-pixel-width) 20) (- (display-pixel-height) 60) t)
  (redisplay t)
  (ecef-test-sleep 0.1)
  (setq h--last-pos nil)
  (let* ((srv (ecef-test-http-start ecef-test-hover-dir))
         (url (format "http://127.0.0.1:%d/hover.html" (cdr srv)))
         (env-scale (getenv "ECEF_SCALE"))
         (scales (if (and env-scale (not (string-empty-p env-scale)))
                     (list (cons (string-to-number env-scale) (concat env-scale "x")))
                   '((1.0 . "1x") (1.5 . "1.5x") (2.0 . "2x")))))
    (dolist (sc scales)
      (iter-yield-from (hover--run-one (car sc) (cdr sc) url)))))

;;; hover.el ends here
