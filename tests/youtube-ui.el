;;; youtube-ui.el --- Drive the YouTube player UI with real mouse clicks  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Run: tests/run-test.sh youtube-ui      (needs network)
;; Env: ECEF_TEST_YT_URL, ECEF_TEST_YT_ROUNDS (default 2).

(require 'ecef-test-lib)

(defvar yt-url (or (getenv "ECEF_TEST_YT_URL") "https://www.youtube.com/watch?v=aqz-KE-bpKQ&hl=en&gl=US"))
(defvar yt-rounds (string-to-number (or (getenv "ECEF_TEST_YT_ROUNDS") "2")))
(defvar yt-plan
  '((:quality "480p" :qname "large" :subs "English" :lang "French" :lc "fr" :speed "1.5" :rate 1.5 :seek 0.5)
    (:quality "360p" :qname "medium" :subs "English" :lang "German" :lc "de" :speed "1.25" :rate 1.25 :seek 0.25)))

(defvar yt-id nil)
(defvar yt-buf nil)
(defvar yt-vxid nil)
(defvar yt-ox 0)
(defvar yt-oy 0)
(defvar yt-scale 1.0 "Device pixels per CSS pixel (window.devicePixelRatio).")
(defvar yt-shot 0)
(defvar yt-has-captions nil)

(defun yt-origin ()
  (let ((i (ecef-test-x-info yt-vxid)))
    (setq yt-ox (or (plist-get i :abs-x) 0)
          yt-oy (or (plist-get i :abs-y) 0))))

(defun yt-px (css) (floor (* css yt-scale)))
(defun yt-num (n) (number-to-string (round n)))

(defun yt-find-js (sel re &optional label-sel)
  (format "(function(){var re=new RegExp(%s);var els=document.querySelectorAll(%s);
for(var i=0;i<els.length;i++){var e=els[i];var r=e.getBoundingClientRect();
if(r.width<=0||r.height<=0)continue;var cs=getComputedStyle(e);if(cs.visibility=='hidden'||cs.display=='none')continue;
var l=%s?e.querySelector(%s):e;var t=((l&&(l.textContent||''))||e.getAttribute('aria-label')||'').trim();
if(re.test(t))return [r.left,r.top,r.width,r.height,t.slice(0,60)];}return null;})()"
          (json-encode re) (json-encode sel)
          (if label-sel "true" "false") (json-encode (or label-sel ""))))

(defconst yt-state-js
  "(function(){var p=document.getElementById('movie_player');var v=document.querySelector('#movie_player video')||document.querySelector('video');
var t=null;try{t=p&&p.getOption?p.getOption('captions','track'):null}catch(e){}
var menu=document.querySelector('.ytp-settings-menu');
return {q:p&&p.getPlaybackQuality?p.getPlaybackQuality():null,r:p&&p.getPlaybackRate?p.getPlaybackRate():null,
ct:v?v.currentTime:null,d:v?v.duration:null,paused:v?v.paused:null,rs:v?v.readyState:null,
lc:t&&t.languageCode?t.languageCode:'',tl:t&&t.translationLanguage?t.translationLanguage.languageCode:'',
ad:p?p.classList.contains('ad-showing'):null,menu:!!(menu&&menu.offsetParent&&getComputedStyle(menu).display!='none'),
url:location.href};})()")

(defun yt-shot-name (tag) (format "%02d-%s" (cl-incf yt-shot) tag))
(defvar yt-last-pos nil)

(iter-defun yt-click-rect (r)
  (let* ((rx (+ yt-ox (yt-px (+ (nth 0 r) (/ (nth 2 r) 2.0)))))
         (ry (+ yt-oy (yt-px (+ (nth 1 r) (/ (nth 3 r) 2.0)))))
         (from (or yt-last-pos (cons (- rx 60) (- ry 40)))))
    (dolist (f '(0.25 0.5 0.75 0.9))
      (ecef-test-run-proc "xdotool" "mousemove"
                         (yt-num (+ (car from) (* f (- rx (car from)))))
                         (yt-num (+ (cdr from) (* f (- ry (cdr from))))))
      (ecef-test-sleep 0.03))
    (ecef-test-run-proc "xdotool" "mousemove" (yt-num rx) (yt-num ry))
    (ecef-test-sleep 0.15)
    (ecef-test-run-proc "xdotool" "mousedown" "1")
    (ecef-test-sleep 0.04)
    (ecef-test-run-proc "xdotool" "mousemove" (yt-num (1+ rx)) (yt-num ry))
    (ecef-test-sleep 0.04)
    (ecef-test-run-proc "xdotool" "mouseup" "1")
    (setq yt-last-pos (cons (1+ rx) ry))
    (ecef-test-sleep 0.35)
    (cons rx ry)))

(iter-defun yt-hover-player ()
  (let ((r (ecef-test-js yt-id "(function(){var p=document.getElementById('movie_player');if(!p)return null;var r=p.getBoundingClientRect();return [r.left,r.top,r.width,r.height];})()" 0)))
    (when (consp r)
      (let ((rx (+ yt-ox (yt-px (+ (nth 0 r) (* 0.5 (nth 2 r))))))
            (ry (+ yt-oy (yt-px (+ (nth 1 r) (* 0.4 (nth 3 r)))))))
        (ecef-test-run-proc "xdotool" "mousemove" (yt-num rx) (yt-num ry))
        (ecef-test-sleep 0.1)
        (ecef-test-run-proc "xdotool" "mousemove" (yt-num (+ rx 7)) (yt-num (+ ry 3)))
        (ecef-test-sleep 0.3)))))

(iter-defun yt-click-find (sel re &optional label-sel timeout)
  (let ((r nil))
    (ecef-test-await (consp (setq r (ecef-test-js yt-id (yt-find-js sel re label-sel) 0))) (or timeout 4))
    (when (consp r)
      (iter-yield-from (yt-click-rect r))
      (nth 4 r))))

(iter-defun yt-dismiss-popups ()
  (dolist (spec '(("button, tp-yt-paper-button, a" "^(Accept all|I agree|Reject all)$")
                  ("button, tp-yt-paper-button, yt-button-renderer" "^(No thanks|Dismiss|Not now|Skip trial)$")))
    (let ((r (ecef-test-js yt-id (yt-find-js (nth 0 spec) (nth 1 spec)) 0)))
      (when (consp r)
        (ecef-test-log "dismissing popup via %S" (nth 4 r))
        (iter-yield-from (yt-click-rect r))
        (ecef-test-sleep 1.5)))))

(defun yt-st (st k) (and (listp st) (plist-get st k)))

(iter-defun yt-handle-ads (limit)
  (let ((deadline (+ (float-time) limit)) (st nil) (skipped 0))
    (while (and (< (float-time) deadline)
                (progn (setq st (ecef-test-js yt-id yt-state-js 0))
                       (and (consp st) (eq (yt-st st :ad) t))))
      (iter-yield-from (yt-hover-player))
      (let ((r (ecef-test-js yt-id (yt-find-js ".ytp-skip-ad-button, .ytp-ad-skip-button, .ytp-ad-skip-button-modern, .ytp-ad-skip-button-slot button, .ytp-ad-overlay-close-button" ".") 0)))
        (if (consp r)
            (progn (ecef-test-log "ad: clicking skip %S" (nth 4 r))
                   (iter-yield-from (yt-click-rect r))
                   (cl-incf skipped)
                   (ecef-test-sleep 1.0))
          (ecef-test-sleep 1.0))))
    skipped))

(iter-defun yt-close-menu ()
  (let ((st (ecef-test-js yt-id yt-state-js 0)))
    (when (and (consp st) (eq (yt-st st :menu) t))
      (iter-yield-from (yt-hover-player))
      (iter-yield-from (yt-click-find ".ytp-settings-button" "." nil 2))
      (ecef-test-sleep 0.4))))

(iter-defun yt-open-gear ()
  (iter-yield-from (yt-close-menu))
  (iter-yield-from (yt-hover-player))
  (iter-yield-from (yt-click-find ".ytp-settings-button" "." nil 3))
  (ecef-test-await (let ((st (ecef-test-js yt-id yt-state-js 0)))
                    (and (consp st) (eq (yt-st st :menu) t)))
                  3))

(iter-defun yt-menu-path (path)
  (let ((ok (iter-yield-from (yt-open-gear))) (trail nil))
    (if (not ok)
        (list nil "gear menu did not open")
      (catch 'fail
        (dolist (step path)
          (let* ((r nil) (tries 0)
                 (sel (if (consp step) (car step) ".ytp-settings-menu .ytp-menuitem"))
                 (re (if (consp step) (cadr step) step))
                 (lsel (if (consp step) nil ".ytp-menuitem-label")))
            (ecef-test-await (consp (setq r (ecef-test-js yt-id (yt-find-js sel re lsel) 0))) 3)
            (while (and (consp r) (< tries 25)
                        (let ((pr (ecef-test-js yt-id "(function(){var p=document.querySelector('.ytp-settings-menu .ytp-panel-menu');if(!p)return null;var r=p.parentNode.getBoundingClientRect();return [r.left,r.top,r.width,r.height];})()" 0)))
                          (and (consp pr)
                               (or (> (+ (nth 1 r) (nth 3 r)) (+ (nth 1 pr) (nth 3 pr) 1))
                                   (< (nth 1 r) (- (nth 1 pr) 1)))
                               (let ((rx (+ yt-ox (yt-px (+ (nth 0 pr) (/ (nth 2 pr) 2.0)))))
                                     (ry (+ yt-oy (yt-px (+ (nth 1 pr) (/ (nth 3 pr) 2.0))))))
                                 (ecef-test-start-proc "xdotool" "mousemove" (yt-num rx) (yt-num ry)
                                                      "click" (if (< (nth 1 r) (nth 1 pr)) "4" "5"))
                                 t))))
              (cl-incf tries)
              (ecef-test-sleep 0.35)
              (setq r (ecef-test-js yt-id (yt-find-js sel re lsel) 0)))
            (let ((prev nil) (n 0))
              (while (and (consp r) (< n 10) (not (equal prev r)))
                (setq prev r n (1+ n))
                (ecef-test-sleep 0.2)
                (setq r (ecef-test-js yt-id (yt-find-js sel re lsel) 0))))
            (if (not (consp r))
                (throw 'fail (list nil (format "no menu item %S after %S; items=%S" re (reverse trail)
                                               (ecef-test-js yt-id "[].map.call(document.querySelectorAll('.ytp-settings-menu .ytp-menuitem-label'),function(e){return e.textContent.trim()}).slice(0,40)" 0))))
              (push (nth 4 r) trail)
              (iter-yield-from (yt-click-rect r))
              (ecef-test-sleep 0.5))))
        (list t (reverse trail))))))

(iter-defun yt-round (n plan)
  (let ((tag (format "r%d" n)) res st ok)
    (iter-yield-from (yt-handle-ads 25))
    (let ((t0 (float-time)))
      (ecef-test-await (progn (setq st (ecef-test-js yt-id yt-state-js 0))
                             (and (consp st) (numberp (yt-st st :rs)) (>= (yt-st st :rs) 2)))
                      15)
      (ecef-test-log "round %d: video readyState=%S after %.1fs" n (yt-st st :rs) (- (float-time) t0)))
    ;; 1. Quality
    (setq res (iter-yield-from (yt-menu-path (list "^Quality" (concat "^" (regexp-quote (plist-get plan :quality)))))))
    (setq ok (and (car res)
                  (ecef-test-await (progn (setq st (ecef-test-js yt-id yt-state-js 0))
                                         (and (consp st) (equal (yt-st st :q) (plist-get plan :qname))))
                                  10)))
    (ecef-test-screenshot (yt-shot-name (concat tag "-quality")))
    (ecef-test-report (format "yt-%s-quality-%s" tag (plist-get plan :quality)) ok
                     (format "menu=%S quality=%S menu-open=%S" (cadr res) (yt-st st :q) (yt-st st :menu)))
    (let ((t0 (float-time)))
      (ecef-test-await (progn (setq st (ecef-test-js yt-id yt-state-js 0))
                             (and (consp st) (numberp (yt-st st :rs)) (>= (yt-st st :rs) 2)))
                      10)
      (ecef-test-report (format "yt-%s-media-after-quality" tag)
                       (and (numberp (yt-st st :rs)) (>= (yt-st st :rs) 2))
                       (format "readyState=%S duration=%S after %.1fs (not an input check)"
                               (yt-st st :rs) (yt-st st :d) (- (float-time) t0))))
    ;; 2. Subtitles/CC -> English (only if video has captions)
    (if (not yt-has-captions)
        (ecef-test-report (format "yt-%s-subtitles-skipped" tag) t "video has no caption tracks")
      (setq res (iter-yield-from (yt-menu-path (list "^Subtitles" (concat "^" (plist-get plan :subs) "$")))))
      (setq ok (and (car res)
                    (ecef-test-await (progn (setq st (ecef-test-js yt-id yt-state-js 0))
                                           (and (consp st) (equal (yt-st st :lc) "en") (equal (yt-st st :tl) "")))
                                    8)))
      (ecef-test-screenshot (yt-shot-name (concat tag "-subs")))
      (ecef-test-report (format "yt-%s-subtitles-english" tag) ok
                       (format "menu=%S track=%S/%S" (cadr res) (yt-st st :lc) (yt-st st :tl)))
      ;; 3. Auto-translate
      (setq res (iter-yield-from (yt-menu-path (list "^Subtitles" "^Auto-translate" (concat "^" (plist-get plan :lang) "$")))))
      (setq ok (and (car res)
                    (ecef-test-await (progn (setq st (ecef-test-js yt-id yt-state-js 0))
                                           (and (consp st)
                                                (or (equal (yt-st st :tl) (plist-get plan :lc))
                                                    (equal (yt-st st :lc) (plist-get plan :lc)))))
                                    8)))
      (ecef-test-screenshot (yt-shot-name (concat tag "-translate")))
      (ecef-test-report (format "yt-%s-auto-translate-%s" tag (plist-get plan :lc)) ok
                       (format "menu=%S track=%S/%S" (cadr res) (yt-st st :lc) (yt-st st :tl))))
    ;; 4. Playback speed
    (setq res (iter-yield-from (yt-menu-path (list "^Playback speed"
                                                   (list ".ytp-settings-menu .ytp-variable-speed-panel-preset-button, .ytp-settings-menu .ytp-menuitem"
                                                         (concat "^" (regexp-quote (plist-get plan :speed)) "$"))))))
    (setq ok (and (car res)
                  (ecef-test-await (progn (setq st (ecef-test-js yt-id yt-state-js 0))
                                         (and (consp st) (equal (yt-st st :r) (plist-get plan :rate))))
                                  5)))
    (ecef-test-screenshot (yt-shot-name (concat tag "-speed")))
    (ecef-test-report (format "yt-%s-speed-%s" tag (plist-get plan :speed)) ok
                     (format "menu=%S rate=%S" (cadr res) (yt-st st :r)))
    (iter-yield-from (yt-close-menu))
    (iter-yield-from (yt-dismiss-popups))
    (iter-yield-from (yt-handle-ads 20))
    ;; 5. Play/pause toggle twice
    (dotimes (i 2)
      (let* ((st0 (ecef-test-js yt-id yt-state-js 0))
             (p0 (and (yt-st st0 :paused) t)))
        (iter-yield-from (yt-hover-player))
        (iter-yield-from (yt-click-find ".ytp-play-button" "." nil 3))
        (setq ok (ecef-test-await (progn (setq st (ecef-test-js yt-id yt-state-js 0))
                                        (and (consp st) (not (eq (and (yt-st st :paused) t) p0))))
                                 4))
        (ecef-test-report (format "yt-%s-play-pause-%d" tag (1+ i)) ok
                         (format "paused %S -> %S" p0 (yt-st st :paused)))))
    ;; 6. Seek by clicking the progress bar
    (iter-yield-from (yt-hover-player))
    (let* ((r (ecef-test-js yt-id "(function(){var e=document.querySelector('.ytp-progress-bar');if(!e)return null;var r=e.getBoundingClientRect();return [r.left,r.top,r.width,r.height];})()" 0))
           (frac (plist-get plan :seek)) want)
      (if (not (consp r))
          (ecef-test-report (format "yt-%s-seek" tag) nil "no progress bar")
        (let ((rx (+ yt-ox (yt-px (+ (nth 0 r) (* frac (nth 2 r))))))
              (ry (+ yt-oy (yt-px (+ (nth 1 r) (/ (nth 3 r) 2.0))))))
          (ecef-test-run-proc "xdotool" "mousemove" (yt-num rx) (yt-num ry))
          (ecef-test-sleep 0.3)
          (ecef-test-run-proc "xdotool" "click" "1")
          (setq st (ecef-test-js yt-id yt-state-js 0)
                want (and (numberp (yt-st st :d)) (* frac (yt-st st :d))))
          (setq ok (ecef-test-await (progn (setq st (ecef-test-js yt-id yt-state-js 0))
                                          (and (consp st) want (numberp (yt-st st :ct))
                                               (< (abs (- (yt-st st :ct) want))
                                                  (max 10 (* 0.04 (yt-st st :d))))))
                                   6))
          (ecef-test-screenshot (yt-shot-name (concat tag "-seek")))
          (ecef-test-report (format "yt-%s-seek-%d%%" tag (round (* 100 frac))) ok
                           (format "currentTime=%S want~%S duration=%S"
                                   (yt-st st :ct) want (yt-st st :d))))))))

(ecef-test-deftest
  (ecef-test-frame-setup)
  (ecef-test-focus-emacs-frame)
  (let* ((buf (ecef-test-open "about:blank" 25)) st)
    (setq yt-buf buf yt-id (buffer-local-value 'ecef--id buf))
    (delete-other-windows)
    (ecef-test-sleep 0.5)
    (let ((t1 (float-time)))
      (with-current-buffer yt-buf (ecef-open yt-url))
      (ecef-test-report "yt-page-loaded"
                       (not (null (ecef-test-await
                                   (ecef-test-find-event ecef--evt-load-state t1 yt-id
                                                        (lambda (d) (equal (plist-get d :state) "succeeded")))
                                   30)))
                       (format "%.1fs" (- (float-time) t1))))
    (setq yt-vxid (buffer-local-value 'ecef--xid yt-buf))
    (yt-origin)
    (setq yt-scale (or (ecef-test-js yt-id "window.devicePixelRatio" 0) 1.0))
    (ecef-test-log "youtube-ui: device scale %S" yt-scale)
    (when (and (> yt-scale 1) (not (equal (getenv "ECEF_TEST_EXWM") "1")))
      (set-frame-size nil (min (round (* 1200 yt-scale)) (- (display-pixel-width) 20))
                      (min (round (* 900 yt-scale)) (- (display-pixel-height) 60)) t)
      (ecef-test-sleep 1.0)
      (yt-origin))
    (ecef-test-sleep 2)
    (iter-yield-from (yt-dismiss-popups))
    (ecef-test-await (progn (setq st (ecef-test-js yt-id yt-state-js 0))
                           (and (consp st) (numberp (yt-st st :d)) (> (yt-st st :d) 0)))
                    25)
    (ecef-test-report "yt-player-ready" (and (consp st) (numberp (yt-st st :d)))
                     (format "state=%S" st))
    (iter-yield-from (yt-dismiss-popups))
    (yt-origin)
    (iter-yield-from (yt-handle-ads 30))
    (setq yt-has-captions
          (ecef-test-truthy (ecef-test-js yt-id "(function(){var p=document.getElementById('movie_player');try{p.loadModule('captions')}catch(e){};try{var l=p.getOption('captions','tracklist');return !!(l&&l.length)}catch(e){return false}})()" 0)))
    (ecef-test-log "captions available: %s" yt-has-captions)
    (dotimes (i (min yt-rounds (length yt-plan)))
      (iter-yield-from (yt-round (1+ i) (nth i yt-plan))))
    (ecef-test-log "final state %S" (ecef-test-js yt-id yt-state-js 0))
    (ecef-test-run-proc "xdotool" "mousemove" "5" "5")))

;;; youtube-ui.el ends here
