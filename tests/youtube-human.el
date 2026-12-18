;;; youtube-human.el --- YouTube settings > Quality at human speed  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Run: tests/run-test.sh youtube-human      (needs network)
;;
;; Env:
;;   ECEF_TEST_YTH_N=2           videos (each a fresh search)
;;   ECEF_TEST_YTH_SEED=1        seed of the result pick and of the paths
;;   ECEF_TEST_YTH_STYLE=human   human | teleport | both
;;   ECEF_TEST_YTH_QUERY=emacs
;;   ECEF_TEST_YTH_AD_WAIT=150   seconds to wait for ads to finish
;;   ECEF_TEST_YTH_SHOTS=DIR     screenshots + yth-summary.jsonl
;;   ECEF_TEST_YTH_FRAME=WxH     frame size in X pixels ("max": whole screen)
;;   ECEF_TEST_YTH_VIDEOS=ID,..  open these videos directly instead of searching
;;   ECEF_TEST_YTH_ATTEMPTS=1    gear > Quality attempts per video (and style)

(require 'ecef-test-lib)

(defvar yth-home "https://www.youtube.com/?hl=en&gl=US")
(defvar yth-n (string-to-number (or (getenv "ECEF_TEST_YTH_N") "2")))
(defvar yth-seed (or (getenv "ECEF_TEST_YTH_SEED") "1"))
(defvar yth-style (or (getenv "ECEF_TEST_YTH_STYLE") "human"))
(defvar yth-query (or (getenv "ECEF_TEST_YTH_QUERY") "emacs"))
(defvar yth-ad-wait (string-to-number (or (getenv "ECEF_TEST_YTH_AD_WAIT") "150")))
(defvar yth-shots (file-name-as-directory (or (getenv "ECEF_TEST_YTH_SHOTS") ecef-test-out-dir)))
(defvar yth-videos (split-string (or (getenv "ECEF_TEST_YTH_VIDEOS") "") "[, ]+" t))
(defvar yth-attempts (max 1 (string-to-number (or (getenv "ECEF_TEST_YTH_ATTEMPTS") "1"))))
(defvar yth-results nil "List of (STYLE . OK) per attempt.")
(defvar yth-seen nil "Videos already opened.")
(defvar yth-ad-stuck nil "Player state when an ad did not finish in time.")
(defvar yth-think (string-to-number (or (getenv "ECEF_TEST_YTH_THINK") "3"))
  "Up to this many seconds of reading the open menu before moving to Quality.")

(defvar yth-buf nil)
(defvar yth-id nil)
(defvar yth-vxid nil)
(defvar yth-ox 0)
(defvar yth-oy 0)
(defvar yth-scale 1.0)
(defvar yth-pos nil "Where the pointer is (root coordinates).")
(defvar yth-tag "v0" "Prefix of screenshot names and report names.")
(defvar yth-shot-n 0)

(defun yth-origin ()
  (let ((i (ecef-test-x-info yth-vxid)))
    (setq yth-ox (or (plist-get i :abs-x) 0)
          yth-oy (or (plist-get i :abs-y) 0))))

(defun yth-num (n) (number-to-string (max 0 (round n))))
(defun yth-rand (lo hi) (+ lo (* (- hi lo) (/ (random 1000000) 1000000.0))))

(defun yth-abs (r fx fy)
  "Root coordinates of the point at fractions FX, FY of client rect R."
  (cons (+ yth-ox (floor (* yth-scale (+ (nth 0 r) (* fx (nth 2 r))))))
        (+ yth-oy (floor (* yth-scale (+ (nth 1 r) (* fy (nth 3 r))))))))

(defun yth-shot (what)
  (make-directory yth-shots t)
  (ecef-test-start-proc "import" "-window" "root"
                       (expand-file-name (format "yth-%s-%02d-%s.png" yth-tag (cl-incf yth-shot-n) what)
                                         yth-shots)))

(defun yth-path-args (tx ty)
  "xdotool commands moving the pointer to TX, TY like a hand would."
  (let* ((from (or yth-pos (cons (max 0 (- tx 180)) (+ ty 120))))
         (fx (car from)) (fy (cdr from)) (dx (- tx fx)) (dy (- ty fy))
         (n (+ 15 (random 16))) (bow (yth-rand -0.12 0.12)) args)
    (dotimes (i n)
      (let* ((s (/ (1+ i) (float n)))
             (e (- (* 3 s s) (* 2 s s s)))
             (b (* bow (sin (* float-pi s))))
             (j (if (< i (1- n)) 1.0 0.0))
             (x (+ fx (* e dx) (* b (- dy)) (* j (yth-rand -1 1))))
             (y (+ fy (* e dy) (* b dx) (* j (yth-rand -1 1)))))
        (setq args (nconc args (list "mousemove" (yth-num x) (yth-num y)
                                     "sleep" (format "%.3f" (yth-rand 0.010 0.020)))))))
    (setq yth-pos (cons tx ty))
    (nconc args (list "mousemove" (yth-num tx) (yth-num ty)))))

(iter-defun yth-xdotool (args)
  (let ((p (apply #'ecef-test-start-proc "xdotool" args)))
    (iter-yield-from (yth-await-proc p))))

(iter-defun yth-await-proc (p)
  (ecef-test-await (not (process-live-p p)) 30))

(iter-defun yth-hover (pt style)
  "Bring the pointer to PT (root coordinates) and rest there."
  (if (equal style "teleport")
      (progn (iter-yield-from (yth-xdotool (list "mousemove" (yth-num (car pt)) (yth-num (cdr pt)))))
             (setq yth-pos pt)
             (ecef-test-sleep 0.1)
             (iter-yield-from (yth-xdotool (list "mousemove" (yth-num (+ (car pt) 7)) (yth-num (+ (cdr pt) 3)))))
             (setq yth-pos (cons (+ (car pt) 7) (+ (cdr pt) 3)))
             (ecef-test-sleep 0.3))
    (iter-yield-from (yth-xdotool (nconc (yth-path-args (car pt) (cdr pt))
                                         (list "sleep" (format "%.3f" (yth-rand 0.2 0.5))))))))

(iter-defun yth-click (pt style)
  "Click at PT: human = path, dwell, press, hold 80-150 ms, release."
  (if (equal style "teleport")
      (progn (iter-yield-from (yth-xdotool (list "mousemove" (yth-num (car pt)) (yth-num (cdr pt)) "click" "1")))
             (setq yth-pos pt))
    (iter-yield-from (yth-xdotool (nconc (yth-path-args (car pt) (cdr pt))
                                         (list "sleep" (format "%.3f" (yth-rand 0.2 0.5))
                                               "mousedown" "1"
                                               "sleep" (format "%.3f" (yth-rand 0.08 0.15))
                                               "mouseup" "1")))))
  (ecef-test-sleep 0.3))

(defun yth-find-js (sel re &optional label-sel)
  (format "(function(){var re=new RegExp(%s);var els=document.querySelectorAll(%s);
for(var i=0;i<els.length;i++){var e=els[i];var r=e.getBoundingClientRect();
if(r.width<=0||r.height<=0)continue;var cs=getComputedStyle(e);if(cs.visibility=='hidden'||cs.display=='none')continue;
var l=%s?e.querySelector(%s):e;var t=((l&&(l.textContent||''))||e.getAttribute('aria-label')||'').trim();
if(re.test(t))return [r.left,r.top,r.width,r.height,t.slice(0,60)];}return null;})()"
          (json-encode re) (json-encode sel)
          (if label-sel "true" "false") (json-encode (or label-sel ""))))

(defconst yth-state-js
  "(function(){var p=document.getElementById('movie_player');var v=document.querySelector('#movie_player video');
var m=document.querySelector('.ytp-settings-menu');
return {ad:p?p.classList.contains('ad-showing'):null,d:v?v.duration:null,rs:v?v.readyState:null,
menu:!!(m&&m.offsetParent&&getComputedStyle(m).display!='none'),url:location.href};})()")

(defconst yth-results-js
  "(function(){var sel='ytd-video-renderer a#video-title, a.yt-lockup-metadata-view-model__title';var out=[],seen={};
var els=document.querySelectorAll(sel);for(var i=0;i<els.length&&out.length<10;i++){var a=els[i];var h=a.getAttribute('href')||'';
var m=h.match(/\\/watch\\?v=([^&]+)/);if(!m||seen[m[1]])continue;
var c=a.closest('ytd-video-renderer,yt-lockup-view-model');var b=c&&c.querySelector('badge-shape,ytd-badge-supported-renderer,yt-thumbnail-badge-view-model');
if(b&&/LIVE/.test(b.textContent||''))continue;seen[m[1]]=1;out.push(m[1]);}return out;})()")

(defun yth-result-rect-js (vid)
  (format "(function(){var els=document.querySelectorAll('ytd-video-renderer a#video-title, a.yt-lockup-metadata-view-model__title');
for(var i=0;i<els.length;i++){var h=els[i].getAttribute('href')||'';if(h.indexOf('v='+%s)<0)continue;var r=els[i].getBoundingClientRect();
if(r.width<=0)continue;return [r.left,r.top,r.width,r.height,innerHeight];}return null;})()" (json-encode vid)))

(defconst yth-evlog-js
  "(function(){window.__ythLog=[];window.__ythT0=performance.now();
var m=document.querySelector('.ytp-settings-menu');
if(m&&!window.__ythObs){window.__ythObs=new MutationObserver(function(){var L=window.__ythLog;var d=getComputedStyle(m).display;
if(d!==window.__ythMenuD){window.__ythMenuD=d;L.push('menu-display:'+d+'@'+Math.round(performance.now()-window.__ythT0));}});
window.__ythObs.observe(m,{attributes:true,attributeFilter:['style','class']});window.__ythMenuD=getComputedStyle(m).display;}
if(window.__ythHooked)return 1;window.__ythHooked=1;
function d(e){var t=e.target;var c=t&&t.closest?t.closest('.ytp-menuitem,.ytp-settings-button,.ytp-panel,.ytp-settings-menu,.ytp-chrome-bottom,#movie_player'):null;
var n=(c||t);var s=(n&&n.className&&n.className.baseVal===undefined?String(n.className):(n&&n.id)||'').slice(0,34);
var l=c&&c.querySelector?c.querySelector('.ytp-menuitem-label'):null;
return s+(l?'['+l.textContent.trim().slice(0,12)+']':'');}
function inMenu(n){return !!(n&&n.closest&&n.closest('.ytp-settings-menu'));}
function log(s){var L=window.__ythLog;if(L.length<120)L.push(s);}
function T(){return Math.round(performance.now()-window.__ythT0);}
['pointerdown','pointerup','mousedown','mouseup','click','pointercancel','contextmenu','dragstart','lostpointercapture','gotpointercapture'].forEach(function(ty){
window.addEventListener(ty,function(e){log(ty+'@'+T()+' '+e.clientX+','+e.clientY+' b'+e.buttons+' d'+e.detail+' '+(e.isTrusted?'':'UNTRUSTED ')+d(e));},true);});
window.addEventListener('pointermove',function(e){if(e.buttons)log('drag-move@'+T()+' '+e.clientX+','+e.clientY+' '+d(e));},true);
window.addEventListener('mouseout',function(e){if(inMenu(e.target)&&!inMenu(e.relatedTarget))log('leave-menu@'+T()+' '+e.clientX+','+e.clientY+' to '+(e.relatedTarget?d({target:e.relatedTarget}):'null'));},true);
window.addEventListener('mouseover',function(e){if(inMenu(e.target)&&!inMenu(e.relatedTarget))log('enter-menu@'+T()+' '+e.clientX+','+e.clientY);},true);
window.addEventListener('focusout',function(e){if(inMenu(e.target)&&!inMenu(e.relatedTarget))log('focus-left-menu@'+T()+' to '+(e.relatedTarget?d({target:e.relatedTarget}):'null'));},true);
['blur','focus'].forEach(function(ty){window.addEventListener(ty,function(e){if(e.target===window)log('window-'+ty+'@'+T());},true);});
return 1;})()")

(defconst yth-evlog-read-js "JSON.stringify(window.__ythLog||[])")

(defconst yth-diag-js
  "JSON.stringify((function(){var p=document.getElementById('movie_player');var m=document.querySelector('.ytp-settings-menu');
var o={dpr:devicePixelRatio,vw:innerWidth,vh:innerHeight};function R(r){return [Math.round(r.left),Math.round(r.top),Math.round(r.width),Math.round(r.height)];}
if(p){o.player=R(p.getBoundingClientRect());o.ad=p.classList.contains('ad-showing');o.adint=p.classList.contains('ad-interrupting');
try{o.levels=p.getAvailableQualityLevels();}catch(e){o.levels='ERR '+e;}try{o.q=p.getPlaybackQuality();}catch(e){}}
if(!m)return o;var cs=getComputedStyle(m);var mr=m.getBoundingClientRect();
o.menu={display:cs.display,vis:cs.visibility,op:cs.opacity,rect:R(mr),ch:m.clientHeight,sh:m.scrollHeight,cw:m.clientWidth,sw:m.scrollWidth,style:(m.getAttribute('style')||'').slice(0,120)};
o.panels=[].map.call(m.querySelectorAll('.ytp-panel'),function(pn){var t=pn.querySelector('.ytp-panel-title');var pm=pn.querySelector('.ytp-panel-menu');var pr=pn.getBoundingClientRect();
var items=[].map.call(pn.querySelectorAll('.ytp-menuitem'),function(e){var l=e.querySelector('.ytp-menuitem-label');var r=e.getBoundingClientRect();
var vis=r.width>0&&r.height>0&&r.top>=mr.top-1&&r.bottom<=mr.bottom+1&&r.left>=mr.left-1&&r.right<=mr.right+1;
return (l?l.textContent:e.textContent).trim().slice(0,30)+(vis?'':'(hidden)');});
return {cls:String(pn.className).slice(0,60),title:t?t.textContent.trim():'',rect:R(pr),style:(pn.getAttribute('style')||'').slice(0,80),
ch:pm?pm.clientHeight:null,sh:pm?pm.scrollHeight:null,st:pm?pm.scrollTop:null,items:items.slice(0,24)};});
var q=o.panels.filter(function(x){return /Quality/.test(x.title);})[0];
o.qpanel=!!q;o.res_visible=q?q.items.filter(function(s){return /^\\d{3,4}p/.test(s)&&!/hidden/.test(s);}).length:0;
o.res_total=q?q.items.filter(function(s){return /^\\d{3,4}p/.test(s);}).length:0;
o.mainitems=o.panels.length?o.panels[0].items:[];
var a=document.activeElement;o.active=a?(a.tagName+'.'+String(a.className).slice(0,30)):null;return o;})())")

(defun yth-js-json (v)
  (if (stringp v) (ecef-test-parse-json v) v))

(defconst yth-menu-pixels-py
  "import sys;from PIL import Image
im=Image.open(sys.argv[1]).convert('RGB');px=list(im.getdata())
n=sum(1 for r,g,b in px if max(r,g,b)<100 or min(r,g,b)>200)
print(round(n/max(1,len(px)),3))")

(iter-defun yth-screen-menu-score (r)
  (let* ((x0 (yth-abs r 0.05 0.1)) (x1 (yth-abs r 0.95 0.9))
         (f (expand-file-name (format "yth-%s-crop.png" yth-tag) yth-shots))
         (w (- (car x1) (car x0))) (h (- (cdr x1) (cdr x0))))
    (make-directory yth-shots t)
    (when (and (> w 0) (> h 0))
      (let ((p (ecef-test-start-proc "import" "-window" "root" "-crop"
                                    (format "%dx%d+%d+%d" w h (car x0) (cdr x0)) "+repage" f)))
        (ecef-test-await (not (process-live-p p)) 10))
      (let ((p (ecef-test-start-proc "python3" "-W" "ignore" "-c" yth-menu-pixels-py f)))
        (ecef-test-await (not (process-live-p p)) 10)
        (string-to-number (ecef-test-proc-output p))))))

(iter-defun yth-dismiss-popups (style)
  (dolist (spec '(("button, tp-yt-paper-button, a" "^(Accept all|I agree|Reject all)$")
                  ("button, tp-yt-paper-button, yt-button-renderer" "^(No thanks|Dismiss|Not now|Skip trial)$")))
    (let ((r (ecef-test-js yth-id (yth-find-js (nth 0 spec) (nth 1 spec)) 0)))
      (when (consp r)
        (ecef-test-log "dismissing popup via %S" (nth 4 r))
        (iter-yield-from (yth-click (yth-abs r 0.5 0.5) style))
        (ecef-test-sleep 1.5)))))

(defun yth-player-rect-js ()
  "Return JS snippet reading `#movie_player' bounding client rect."
  "(function(){var p=document.getElementById('movie_player');if(!p)return null;var r=p.getBoundingClientRect();return [r.left,r.top,r.width,r.height];})()")

(defun yth-st (st k) (and (listp st) (plist-get st k)))

(iter-defun yth-search-and-open (k style)
  (let ((t1 (float-time)) r ids vid)
    (with-current-buffer yth-buf (ecef-open yth-home))
    (ecef-test-await (ecef-test-find-event ecef--evt-load-state t1 yth-id
                                         (lambda (d) (equal (plist-get d :state) "succeeded")))
                    30)
    (ecef-test-sleep 2)
    (iter-yield-from (yth-dismiss-popups style))
    (ecef-test-await (consp (setq r (ecef-test-js yth-id (yth-find-js "input[name=search_query]" "") 0)))
                    15)
    (if (not (consp r))
        (progn (ecef-test-report (format "yth-%s-search-box" yth-tag) nil "no search box") nil)
      (iter-yield-from (yth-click (yth-abs r 0.3 0.5) style))
      (ecef-test-sleep 0.4)
      (iter-yield-from (yth-xdotool (list "type" "--delay" "120" yth-query)))
      (ecef-test-sleep 0.5)
      (iter-yield-from (yth-xdotool (list "key" "Return")))
      (ecef-test-await (let ((u (ecef-test-js yth-id "location.href" 0)))
                        (and (stringp u) (string-match-p "results\\?search_query=" u)))
                      15)
      (ecef-test-await (and (consp (setq ids (ecef-test-js yth-id yth-results-js 0))) (>= (length ids) 5)) 15)
      (ecef-test-sleep 1.5)
      (setq ids (ecef-test-js yth-id yth-results-js 0))
      (if (not (consp ids))
          (progn (ecef-test-report (format "yth-%s-results" yth-tag) nil (format "no results %S" ids)) nil)
        (setq vid (or (cl-find-if-not (lambda (v) (member v yth-seen))
                                      (append (nthcdr (mod k (length ids)) ids) ids))
                      (nth (mod k (length ids)) ids)))
        (push vid yth-seen)
        (ecef-test-log "%s: results %S -> picking #%d %s" yth-tag ids (mod k (length ids)) vid)
        (let ((tries 0))
          (while (and (< tries 30)
                      (consp (setq r (ecef-test-js yth-id (yth-result-rect-js vid) 0)))
                      (or (> (+ (nth 1 r) (nth 3 r)) (- (nth 4 r) 30)) (< (nth 1 r) 70)))
            (let ((pt (cons (+ yth-ox (floor (* yth-scale (+ (nth 0 r) 20)))) (+ yth-oy (floor (* yth-scale 300))))))
              (iter-yield-from (yth-xdotool (list "mousemove" (yth-num (car pt)) (yth-num (cdr pt))
                                                  "click" (if (< (nth 1 r) 70) "4" "5"))))
              (setq yth-pos pt))
            (cl-incf tries)
            (ecef-test-sleep 0.25)))
        (ecef-test-sleep 0.5)
        (setq r (ecef-test-js yth-id (yth-result-rect-js vid) 0))
        (when (and (consp r) (or (> (+ (nth 1 r) (nth 3 r)) (- (nth 4 r) 30)) (< (nth 1 r) 70)))
          (ecef-test-js yth-id (format "(function(){var e=[].filter.call(document.querySelectorAll('a#video-title, a.yt-lockup-metadata-view-model__title'),function(a){return (a.getAttribute('href')||'').indexOf('v='+%s)>=0})[0];if(e)e.scrollIntoView({block:'center'});return 1;})()" (json-encode vid)) 0)
          (ecef-test-sleep 0.8)
          (setq r (ecef-test-js yth-id (yth-result-rect-js vid) 0)))
        (yth-shot "results")
        (if (not (consp r))
            (progn (ecef-test-report (format "yth-%s-click-result" yth-tag) nil "result vanished") nil)
          (iter-yield-from (yth-click (yth-abs r 0.3 0.5) style))
          (let ((ok (ecef-test-await (let ((u (ecef-test-js yth-id "location.href" 0)))
                                      (and (stringp u) (string-match-p (regexp-quote vid) u)))
                                    15)))
            (unless ok
              (ecef-test-report (format "yth-%s-click-result" yth-tag) nil (format "did not navigate to %s" vid)))
            (and ok vid)))))))

(iter-defun yth-wait-ads ()
  (let ((t0 (float-time)) (ads 0.0) st)
    (ecef-test-await (progn (setq st (ecef-test-js yth-id yth-state-js 0))
                           (and (consp st) (numberp (yth-st st :d)) (> (yth-st st :d) 0)))
                    25)
    (while (and (< (- (float-time) t0) yth-ad-wait)
                (progn (setq st (ecef-test-js yth-id yth-state-js 0))
                       (and (consp st) (eq (yth-st st :ad) t))))
      (when (= ads 0.0) (yth-shot "ad"))
      (cl-incf ads 1.0)
      (ecef-test-sleep 1.0))
    (ecef-test-await (progn (setq st (ecef-test-js yth-id yth-state-js 0))
                           (and (consp st) (numberp (yth-st st :rs)) (>= (yth-st st :rs) 2)))
                    15)
    (when (and (consp st) (eq (yth-st st :ad) t))
      (ecef-test-log "%s: ad still showing after %.0fs: %S" yth-tag ads st)
      (setq yth-ad-stuck st))
    ads))

(iter-defun yth-menu-quality (style vid ads)
  (let ((tag (format "%s-%s" yth-tag style)) r st diag log main qvis aim score)
    (ecef-test-js yth-id yth-evlog-js 0)
    (setq r (ecef-test-js yth-id (yth-player-rect-js) 0))
    (when (consp r)
      (iter-yield-from (yth-hover (yth-abs r (yth-rand 0.35 0.65) (yth-rand 0.3 0.5)) style)))
    (yth-shot (concat style "-controls"))
    (setq r nil)
    (ecef-test-await (consp (setq r (ecef-test-js yth-id (yth-find-js ".ytp-settings-button" ".") 0))) 3)
    (when (consp r)
      (iter-yield-from (yth-click (yth-abs r 0.5 0.5) style)))
    (ecef-test-await (progn (setq st (ecef-test-js yth-id yth-state-js 0))
                           (and (consp st) (eq (yth-st st :menu) t)))
                    3)
    (yth-shot (concat style "-gear"))
    (if (not (and (consp st) (eq (yth-st st :menu) t)))
        (ecef-test-report (format "yth-%s-gear" tag) nil (format "settings menu did not open (gear=%S)" r))
      (let ((think (if (equal style "teleport") 0.3 (yth-rand 0.3 (max 0.3 yth-think)))))
        (ecef-test-log "%s: reading the menu for %.1fs" tag think)
        (ecef-test-sleep think))
      (setq main (yth-st (yth-js-json (ecef-test-js yth-id yth-diag-js 0)) :mainitems))
      (let ((tries 0))
        (ecef-test-await (consp (setq r (ecef-test-js yth-id (yth-find-js ".ytp-settings-menu .ytp-menuitem" "^Quality" ".ytp-menuitem-label") 0))) 3)
        (setq qvis (and (consp r) (cl-some (lambda (s) (string-match-p "\\`Quality\\'" s)) main)))
        (while (and (consp r) (< tries 10)
                    (let ((pr (ecef-test-js yth-id "(function(){var m=document.querySelector('.ytp-settings-menu');if(!m)return null;var r=m.getBoundingClientRect();return [r.left,r.top,r.width,r.height];})()" 0)))
                      (and (consp pr)
                           (or (> (+ (nth 1 r) (nth 3 r)) (+ (nth 1 pr) (nth 3 pr) 1)) (< (nth 1 r) (- (nth 1 pr) 1)))
                           (let ((pt (yth-abs pr 0.5 0.5)))
                             (ecef-test-start-proc "xdotool" "mousemove" (yth-num (car pt)) (yth-num (cdr pt))
                                                  "click" (if (< (nth 1 r) (nth 1 pr)) "4" "5"))
                             (setq yth-pos pt)
                             t))))
          (cl-incf tries)
          (ecef-test-sleep 0.4)
          (setq r (ecef-test-js yth-id (yth-find-js ".ytp-settings-menu .ytp-menuitem" "^Quality" ".ytp-menuitem-label") 0))))
      (if (not (consp r))
          (ecef-test-report (format "yth-%s-quality-item" tag) nil (format "no Quality item; main=%S" main))
        (setq score (iter-yield-from (yth-screen-menu-score r)))
        (ecef-test-js yth-id "(window.__ythLog=[],window.__ythT0=performance.now(),1)" 0)
        (let ((fx (if (equal style "teleport") 0.5 (yth-rand 0.15 0.85)))
              (fy (if (equal style "teleport") 0.5 (yth-rand 0.2 0.8))))
          (setq aim (list (+ (nth 0 r) (* fx (nth 2 r))) (+ (nth 1 r) (* fy (nth 3 r)))
                          (nth 0 r) (nth 1 r) (nth 2 r) (nth 3 r)))
          (iter-yield-from (yth-click (yth-abs r fx fy) style)))
        (ecef-test-await (let ((d (yth-js-json (ecef-test-js yth-id yth-diag-js 0))))
                          (and (consp d) (eq (yth-st d :qpanel) t)
                               (> (or (yth-st d :res_visible) 0) 0)))
                        3)
        (ecef-test-sleep 0.6)
        (let ((raw (ecef-test-js yth-id yth-diag-js 0)))
          (setq diag (yth-js-json raw)
                log (yth-js-json (ecef-test-js yth-id yth-evlog-read-js 0)))
          (yth-shot (concat style "-quality"))
          (make-directory yth-shots t)
          (write-region (format "{\"tag\":%S,\"style\":%S,\"video\":%S,\"ads\":%s,\"quality_visible_in_main\":%s,\"screen_menu\":%s,\"aim\":%s,\"diag\":%s,\"events\":%s}\n"
                                yth-tag style vid ads (if qvis "true" "false") (or score "null") (json-encode (mapcar #'round aim))
                                (if (stringp raw) raw "null") (json-encode log))
                        nil (expand-file-name "yth-summary.jsonl" yth-shots) t 'silent))
        (let* ((q (cl-find-if (lambda (p) (string-match-p "Quality" (or (yth-st p :title) "")))
                              (yth-st diag :panels)))
               (ok (and q (> (or (yth-st diag :res_visible) 0) 0))))
          (push (cons style ok) yth-results)
          (ecef-test-report (format "yth-%s-quality-submenu" tag) ok
                           (format "video=%s ads=%ss screen-menu=%S aim=%S main=%S panel=%S items=%S panel-rect=%S menu-ch/sh=%S/%S panel-ch/sh/st=%S/%S/%S levels=%S ad=%S player=%S dpr=%S menu=%S events=%S"
                                   vid ads score (mapcar #'round aim) main (yth-st q :title) (yth-st q :items) (yth-st q :rect)
                                   (yth-st (yth-st diag :menu) :ch) (yth-st (yth-st diag :menu) :sh)
                                   (yth-st q :ch) (yth-st q :sh) (yth-st q :st)
                                   (yth-st diag :levels) (yth-st diag :ad) (yth-st diag :player)
                                   (yth-st diag :dpr) (yth-st diag :menu) log))))
      (setq st (ecef-test-js yth-id yth-state-js 0))
      (when (and (consp st) (eq (yth-st st :menu) t))
        (setq r (ecef-test-js yth-id (yth-find-js ".ytp-settings-button" ".") 0))
        (when (consp r) (iter-yield-from (yth-click (yth-abs r 0.5 0.5) style)))
        (ecef-test-sleep 0.6)))))

(ecef-test-deftest
  (ecef-test-frame-setup)
  (ecef-test-focus-emacs-frame)
  (random (format "yth-%s" yth-seed))
  (let* ((buf (ecef-test-open "about:blank" 25))
         (picks (let (l) (while (< (length l) (max 1 yth-n))
                           (let ((k (random 10))) (unless (memq k l) (setq l (append l (list k))))))
                      l)))
    (setq yth-buf buf yth-id (buffer-local-value 'ecef--id buf))
    (delete-other-windows)
    (ecef-test-sleep 0.5)
    (setq yth-vxid (buffer-local-value 'ecef--xid buf))
    (setq yth-scale (or (ecef-test-js yth-id "window.devicePixelRatio" 0) 1.0))
    (let* ((fs (getenv "ECEF_TEST_YTH_FRAME"))
           (wh (if (and fs (not (equal fs "max"))) (mapcar #'string-to-number (split-string fs "x"))
                 (list (round (* 1200 (max 1 yth-scale))) (round (* 900 (max 1 yth-scale)))))))
      (unless (equal (getenv "ECEF_TEST_EXWM") "1")
        (if (equal fs "max")
            (let ((dims (split-string (ecef-test-call "sh" "-c" "xdpyinfo | sed -n 's/.*dimensions: *\\([0-9]*\\)x\\([0-9]*\\) pixels.*/\\1 \\2/p'"))))
              (setq frame-resize-pixelwise t)
              (ecef-test-call "xdotool" "windowsize" (number-to-string (ecef-test-frame-outer-xid))
                             (car dims) (cadr dims)))
          (set-frame-size nil (min (car wh) (- (display-pixel-width) 20))
                          (min (cadr wh) (- (display-pixel-height) 60)) t))
        (ecef-test-sleep 1.0)))
    (yth-origin)
    (ecef-test-log "youtube-human: scale=%S style=%s seed=%s picks=%S frame=%Sx%S"
                  yth-scale yth-style yth-seed picks (frame-pixel-width) (frame-pixel-height))
    (let ((i 0))
      (dolist (k (or yth-videos picks))
        (setq yth-tag (format "v%d" (cl-incf i)) yth-shot-n 0)
        (let* ((open-style (if (equal yth-style "teleport") "teleport" "human"))
               (vid (if (stringp k)
                        (let ((t1 (float-time)))
                          (with-current-buffer yth-buf
                            (ecef-open (format "https://www.youtube.com/watch?v=%s&hl=en&gl=US" k)))
                          (ecef-test-await (ecef-test-find-event ecef--evt-load-state t1 yth-id
                                                               (lambda (d) (equal (plist-get d :state) "succeeded")))
                                          30)
                          (ecef-test-sleep 2)
                          (iter-yield-from (yth-dismiss-popups open-style))
                          k)
                      (iter-yield-from (yth-search-and-open k open-style)))))
          (when vid
            (yth-origin)
            (setq yth-ad-stuck nil)
            (let ((ads (iter-yield-from (yth-wait-ads))))
              (ecef-test-log "%s: %s ads=%ss" yth-tag vid ads)
              (if yth-ad-stuck
                  (ecef-test-report (format "yth-%s-skipped" yth-tag) t
                                   (format "%s: ad still showing after %ss (readyState=%S)"
                                           vid ads (yth-st yth-ad-stuck :rs)))
                (ecef-test-sleep 1.5)
                (iter-yield-from (yth-dismiss-popups open-style))
                (dotimes (a yth-attempts)
                  (dolist (style (cond ((equal yth-style "both")
                                        (if (cl-oddp (+ i a)) '("human" "teleport") '("teleport" "human")))
                                       (t (list yth-style))))
                    (when (> yth-attempts 1)
                      (setq yth-tag (format "v%d.%d" i (1+ a))))
                    (iter-yield-from (yth-menu-quality style vid ads)))))))))
      (dolist (style '("human" "teleport"))
        (let ((n (cl-count style yth-results :key #'car :test #'equal))
              (bad (cl-count-if (lambda (x) (and (equal (car x) style) (not (cdr x)))) yth-results)))
          (when (> n 0)
            (ecef-test-log "youtube-human: %s failures %d/%d" style bad n)))))
    (iter-yield-from (yth-xdotool (list "mousemove" "5" "5")))))

;;; youtube-human.el ends here
