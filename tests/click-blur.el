;;; click-blur.el --- Click-to-focus WM dropdown blur regression test -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ecef contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Reproduces the Google Meet "New meeting" -> "Start an instant meeting"
;; bug under a click-to-focus X11 WM (mutter on Xwayland / xfwm4):
;; clicking inside a focused reparented view must NOT trigger window.blur
;; or FOCUS_CHANGED {focused:false} (which closes dropdown menus before
;; the click lands), while clicking another Emacs window MUST still blur
;; the page and exit insert mode.

;;; Code:

(require 'ecef-test-lib)

(declare-function ecef-module-stats "ecef-module" ())

(defvar ecef-test-cb-dir
  (file-name-as-directory (expand-file-name "click-blur" ecef-test-out-dir)))
(make-directory ecef-test-cb-dir t)

(iter-defun ecef-test-cb--click-input (vid xid)
  "Click the center of `<input id=\"q\">' inside view VID/XID via xdotool."
  (let* ((pt (ecef-test-js
              vid
              "(function(){var r=document.getElementById('q').getBoundingClientRect();var s=window.devicePixelRatio||1;return [Math.round((r.left+40)*s),Math.round((r.top+r.height/2)*s)];})()"
              0))
         (info (ecef-test-x-info xid))
         (tx (+ (or (plist-get info :abs-x) 0) (nth 0 pt)))
         (ty (+ (or (plist-get info :abs-y) 0) (nth 1 pt))))
    (ecef-test-xdotool "mousemove" (number-to-string (max 0 (1- tx))) (number-to-string ty)
                      "mousemove" "--sync" (number-to-string tx) (number-to-string ty)
                      "click" "1")))

(with-temp-file (expand-file-name "frame.html" ecef-test-cb-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>Multi Frame</title></head>
<body style='margin:0;padding:16px;background:#00cc44;font-family:sans-serif'>
  <input id='q' style='width:260px;height:36px;font-size:18px'>
  <div style='height:3000px'>Tall content</div>
  <script>
    window.__modEvents = [];
    (function(){
      var mods = ['Shift','Control','Alt','Meta','CapsLock','NumLock','AltGraph','Hyper','Super','OS'];
      function snap(kind, e) {
        var m = {};
        for (var i = 0; i < mods.length; i++) {
          m[mods[i]] = !!e.getModifierState(mods[i]);
        }
        window.__modEvents.push({kind: kind, key: e.key || '', ts: e.timeStamp, mods: m});
      }
      var q = document.getElementById('q');
      q.addEventListener('mousedown', function(e) { snap('mousedown', e); });
      q.addEventListener('keydown', function(e) { snap('keydown', e); });
    })();
  </script>
</body></html>"))

(with-temp-file (expand-file-name "menu.html" ecef-test-cb-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>Meet Dropdown</title></head>
<body style='margin:0;padding:20px;font-family:sans-serif'>
  <button id='open-menu' style='width:240px;height:60px;font-size:18px'>New meeting</button>
  <div id='dropdown' style='display:none;margin-top:8px;border:2px solid #333;padding:8px;width:240px'>
    <button id='item-instant' style='width:220px;height:60px;font-size:16px'>Start an instant meeting</button>
  </div>
  <script>
    window.__blurCount = 0;
    window.__focusoutCount = 0;
    window.__itemClicks = 0;
    window.__menuOpen = false;
    var dd = document.getElementById('dropdown');
    function closeMenu() {
      dd.style.display = 'none';
      window.__menuOpen = false;
    }
    document.getElementById('open-menu').addEventListener('click', function() {
      dd.style.display = 'block';
      window.__menuOpen = true;
    });
    document.getElementById('item-instant').addEventListener('click', function() {
      window.__itemClicks++;
      closeMenu();
    });
    window.addEventListener('blur', function() {
      window.__blurCount++;
      closeMenu();
    });
    document.addEventListener('focusout', function(e) {
      if (!e.relatedTarget && !document.hasFocus()) {
        window.__focusoutCount++;
        closeMenu();
      }
    });
  </script>
</body></html>"))

(ecef-test-deftest
  (let ((wm-proc nil)
        (ext-wm (getenv "ECEF_TEST_WM")))
    ;; Start xfwm4 only when run standalone without an already-active test WM.
    (when (and (or (null ext-wm) (string-empty-p ext-wm) (equal ext-wm "none"))
               (executable-find "xfwm4"))
      (setq wm-proc (start-process "ecef-test-xfwm4" nil "xfwm4" "--compositor=off"))
      (ecef-test-sleep 0.6))
    (unwind-protect
        (let* ((srv (ecef-test-http-start ecef-test-cb-dir))
               (url (format "http://127.0.0.1:%d/menu.html" (cdr srv)))
               (buf (ecef-test-open url 20))
               (vid (buffer-local-value 'ecef--id buf))
               (xid (buffer-local-value 'ecef--xid buf)))
          (ecef-test-await-geom xid (selected-window) 8)
          ;; Enter insert mode first, then reset blur counters
          (with-current-buffer buf (ecef-insert-mode))
          (ecef-test-await (buffer-local-value 'ecef--insert buf) 4)
          (ecef-test-sleep 0.2)
          (ecef-test-js vid "window.__blurCount=0; window.__focusoutCount=0; window.__itemClicks=0; 1" 0)
          (let* ((info (ecef-test-x-info xid))
                 (ax (plist-get info :abs-x))
                 (ay (plist-get info :abs-y))
                 (t0 (float-time)))
            ;; Click 1: open "New meeting" dropdown (center of #open-menu ~ +140, +50)
            (ecef-test-xdotool "mousemove" "--sync"
                              (number-to-string (+ ax 140))
                              (number-to-string (+ ay 50))
                              "click" "1")
            (let ((opened (ecef-test-await (eq (ecef-test-js vid "window.__menuOpen" 0) t) 5)))
              ;; Click 2: simulate mutter's exact Xwayland click-to-focus sequence
              ;; (WM calls XSetInputFocus(Emacs toplevel) before replaying ButtonPress
              ;; while the pointer is inside our reparented view) on #item-instant.
              (ecef-test-sleep 0.1)
              (let ((outer-xid (ecef-test-frame-outer-xid)))
                (ecef-test-xdotool "mousemove" "--sync"
                                  (number-to-string (+ ax 140))
                                  (number-to-string (+ ay 125))
                                  "windowfocus" (number-to-string outer-xid)
                                  "click" "1"))
              (let* ((clicked (ecef-test-await
                               (eql (ecef-test-js vid "window.__itemClicks" 0) 1)
                               4))
                     (blurs (ecef-test-js vid "window.__blurCount" 0))
                     (fouts (ecef-test-js vid "window.__focusoutCount" 0))
                     (focus-false (ecef-test-find-event
                                   ecef--evt-focus-changed t0 vid
                                   (lambda (d) (not (plist-get d :focused))))))
                (ecef-test-report "click-dropdown-no-blur"
                                 (and opened clicked (eql blurs 0) (eql fouts 0)
                                      (null focus-false))
                                 (format "opened=%S itemClicks=%S blurs=%S focusout=%S focusFalse=%S"
                                         opened (ecef-test-js vid "window.__itemClicks" 0)
                                         blurs fouts (not (null focus-false)))))))

          ;; Now split window and click the OTHER Emacs window (*scratch*):
          ;; MUST blur the page and exit insert mode.
          (with-current-buffer buf (ecef-insert-mode))
          (ecef-test-await (buffer-local-value 'ecef--insert buf) 4)
          (let ((other-win (split-window-right)))
            (set-window-buffer other-win (get-buffer-create "*scratch*"))
            (select-window (get-buffer-window buf))
            (ecef-test-sleep 0.3)
            (ecef-test-js vid "window.__blurCount=0; 1" 0)
            (let* ((fe (frame-edges nil 'inner-edges))
                   (we (window-inside-pixel-edges other-win))
                   (cx (+ (nth 0 fe) (/ (+ (nth 0 we) (nth 2 we)) 2)))
                   (cy (+ (nth 1 fe) (/ (+ (nth 1 we) (nth 3 we)) 2))))
              (ecef-test-xdotool "mousemove" "--sync"
                                (number-to-string cx)
                                (number-to-string cy)
                                "click" "1")
              (let* ((left (ecef-test-await (not (buffer-local-value 'ecef--insert buf)) 5))
                     (blurs (ecef-test-await
                             (let ((b (ecef-test-js vid "window.__blurCount" 0)))
                               (and (integerp b) (>= b 1) b))
                             5)))
                (ecef-test-report "click-other-emacs-window-blurs"
                                 (and left (integerp blurs) (>= blurs 1))
                                 (format "left=%S blurs=%S sel=%S"
                                         left blurs (window-buffer (selected-window)))))))
          (delete-other-windows)
          (switch-to-buffer buf)
          (ecef-test-await-geom xid (selected-window) 8)

          ;; 3. External X11 app focus out/in under xfwm4: focusing an external
          ;;    X11 top-level window MUST blur the page and exit insert mode,
          ;;    and clicking back inside the ecef view MUST re-enter insert mode.
          (with-current-buffer buf (ecef-insert-mode))
          (ecef-test-await (buffer-local-value 'ecef--insert buf) 4)
          (ecef-test-js vid "window.__blurCount=0; 1" 0)
          (let* ((ext-py "import ctypes, sys, time
x = ctypes.CDLL('libX11.so.6')
x.XOpenDisplay.restype = ctypes.c_void_p
x.XOpenDisplay.argtypes = [ctypes.c_char_p]
x.XDefaultScreen.argtypes = [ctypes.c_void_p]
x.XRootWindow.restype = ctypes.c_ulong
x.XRootWindow.argtypes = [ctypes.c_void_p, ctypes.c_int]
x.XCreateSimpleWindow.restype = ctypes.c_ulong
x.XCreateSimpleWindow.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.c_int, ctypes.c_int, ctypes.c_uint, ctypes.c_uint, ctypes.c_uint, ctypes.c_ulong, ctypes.c_ulong]
x.XMapRaised.argtypes = [ctypes.c_void_p, ctypes.c_ulong]
x.XFlush.argtypes = [ctypes.c_void_p]
d = x.XOpenDisplay(None)
r = x.XRootWindow(d, x.XDefaultScreen(d))
w = x.XCreateSimpleWindow(d, r, 760, 40, 260, 200, 1, 0, 0xffffff)
x.XMapRaised(d, w); x.XFlush(d)
print(w, flush=True)
time.sleep(15)
")
                 (ext-proc (start-process "ecef-ext-x11" nil "python3" "-c" ext-py))
                 (ext-xid nil))
            (unwind-protect
                (progn
                  (with-temp-buffer
                    (set-process-buffer ext-proc (current-buffer))
                    (let ((t0 (float-time)))
                      (while (and (not (string-match-p "[0-9]+" (buffer-string)))
                                  (< (- (float-time) t0) 5))
                        (accept-process-output ext-proc 0.05 nil t)))
                    (let ((s (string-trim (buffer-string))))
                      (when (string-match-p "\\`[0-9]+\\'" s)
                        (setq ext-xid (string-to-number s))))
                    (set-process-buffer ext-proc nil))
                  (ecef-test-sleep 0.3)
                  (when ext-xid
                    ;; Focus external X11 window -> must blur ecef and leave insert mode
                    (ecef-test-xdotool "windowfocus" "--sync" (number-to-string ext-xid))
                    (let* ((left-ext (ecef-test-await (not (buffer-local-value 'ecef--insert buf)) 5))
                           (blurs-ext (ecef-test-await
                                       (let ((b (ecef-test-js vid "window.__blurCount" 0)))
                                         (and (integerp b) (>= b 1) b))
                                       5))
                           ;; Close external window so it cannot occlude ecef, then click ecef
                           (_ (when (process-live-p ext-proc)
                                (ignore-errors (delete-process ext-proc))
                                (ecef-test-sleep 0.3)))
                           (_ (ecef-test-xdotool "windowfocus" "--sync"
                                                (number-to-string (ecef-test-frame-outer-xid))))
                           (vinfo (ecef-test-x-info xid))
                           (vx (+ (plist-get vinfo :abs-x) (/ (plist-get vinfo :w) 2)))
                           (vy (+ (plist-get vinfo :abs-y) (/ (plist-get vinfo :h) 2))))
                      (ecef-test-xdotool "mousemove" "--sync"
                                        (number-to-string vx) (number-to-string vy)
                                        "click" "1")
                      (let ((regained (ecef-test-await (buffer-local-value 'ecef--insert buf) 5)))
                        (ecef-test-report "external-x11-app-focus-out-and-in"
                                         (and left-ext (integerp blurs-ext) (>= blurs-ext 1)
                                              regained)
                                         (format "left=%S blurs=%S regained=%S"
                                                 left-ext blurs-ext regained))))))
              (when (process-live-p ext-proc)
                (ignore-errors (delete-process ext-proc)))))
          (kill-buffer buf)

          ;; 4. Real X11 multi-frame (C-x 5 2 / click-switch F1<->F2 / C-x 5 0) under xfwm4:
          ;;    two frames with live ecef views, real click focus switching, insert typing on both,
          ;;    deleting Frame 2 via C-x 5 0, and verifying Frame 1 renders cleanly & handles
          ;;    clicks, typing, and normal-mode scroll with 0 focus loss or keyboard wedge.
          (let* ((f1 (selected-frame))
                 (furl (format "http://127.0.0.1:%d/frame.html" (cdr srv)))
                 (pid0 (plist-get (ecef-module-stats) :host-pid))
                 (_ (progn
                      (modify-frame-parameters f1 '((left . 20) (top . 30) (width . 52) (height . 24)))
                      (redisplay t)
                      (ecef-test-await (<= (nth 2 (frame-edges f1 'outer-edges)) 580) 5)))
                 (buf1 (ecef-test-open furl 20))
                 (vid1 (buffer-local-value 'ecef--id buf1))
                 (xid1 (buffer-local-value 'ecef--xid buf1))
                 (f2 nil)
                 (buf2 nil)
                 (vid2 nil)
                 (xid2 nil))
            (switch-to-buffer buf1)
            (delete-other-windows)
            (ecef-test-await-geom xid1 (frame-selected-window f1) 8)
            ;; Create Frame 2 via real C-x 5 2
            (ecef-test-xdotool "windowfocus" "--sync" (number-to-string (ecef-test-frame-outer-xid f1)))
            (ecef-test-xdotool "key" "ctrl+x")
            (ecef-test-sleep 0.05)
            (ecef-test-xdotool "key" "5")
            (ecef-test-sleep 0.05)
            (ecef-test-xdotool "key" "2")
            (ecef-test-await (> (length (frame-list)) 1) 6)
            (setq f2 (cl-find-if (lambda (fr) (not (eq fr f1))) (frame-list)))
            (when (frame-live-p f2)
              (select-frame f2)
              (modify-frame-parameters f2 '((left . 640) (top . 30) (width . 52) (height . 24)))
              (redisplay t)
              (ecef-test-await (>= (nth 0 (frame-edges f2 'outer-edges)) 620) 5)
              (setq buf2 (ecef-test-open (concat furl "?f=2") 20)
                    vid2 (buffer-local-value 'ecef--id buf2)
                    xid2 (buffer-local-value 'ecef--xid buf2))
              (set-window-buffer (frame-selected-window f2) buf2)
              (ecef-test-await-geom xid2 (frame-selected-window f2) 8)
              (ecef-test-sleep 0.25)
              ;; Click Frame 1 input -> focuses F1 & buf1, type "one"
              (iter-yield-from (ecef-test-cb--click-input vid1 xid1))
              (let ((f1-foc (ecef-test-await
                             (and (eq (selected-frame) f1)
                                  (buffer-local-value 'ecef--insert buf1))
                             5)))
                (ecef-test-xdotool "type" "--delay" "40" "one")
                (let* ((v1a (ecef-test-await
                             (let ((v (ecef-test-js vid1 "document.getElementById('q').value" 0)))
                               (and (equal v "one") v))
                             4))
                       ;; Click Frame 2 input -> switches focus to F2 & buf2, blurs F1, type "two"
                       (_ (iter-yield-from (ecef-test-cb--click-input vid2 xid2)))
                       (f2-foc (ecef-test-await
                                (and (eq (selected-frame) f2)
                                     (not (buffer-local-value 'ecef--insert buf1))
                                     (buffer-local-value 'ecef--insert buf2))
                                5))
                       (f2-snap (list (eq (selected-frame) f2)
                                      (buffer-local-value 'ecef--insert buf1)
                                      (buffer-local-value 'ecef--insert buf2)
                                      (ecef-test-x-info xid2))))
                  (ecef-test-xdotool "type" "--delay" "40" "two")
                  (let* ((v2 (ecef-test-await
                              (let ((v (ecef-test-js vid2 "document.getElementById('q').value" 0)))
                                (and (equal v "two") v))
                              4))
                         ;; Click back into Frame 1 input -> switches focus back to F1, type "!"
                         (_ (iter-yield-from (ecef-test-cb--click-input vid1 xid1)))
                         (f1-back (ecef-test-await
                                   (and (eq (selected-frame) f1)
                                        (not (buffer-local-value 'ecef--insert buf2))
                                        (buffer-local-value 'ecef--insert buf1))
                                   5)))
                    (ecef-test-xdotool "type" "--delay" "40" "!")
                    (let ((v1b (ecef-test-await
                                (let ((v (ecef-test-js vid1 "document.getElementById('q').value" 0)))
                                  (and (equal v "one!") v))
                                4)))
                      ;; Exit insert on F1, click F2, exit insert on F2 if active, delete F2 via C-x 5 0
                      (ecef-test-xdotool "key" "ctrl+g")
                      (ecef-test-await (not (buffer-local-value 'ecef--insert buf1)) 4)
                      (ecef-test-xdotool "windowfocus" "--sync" (number-to-string (ecef-test-frame-outer-xid f2)))
                      (select-frame f2)
                      (ecef-test-sleep 0.15)
                      (ecef-test-xdotool "key" "ctrl+x")
                      (ecef-test-sleep 0.05)
                      (ecef-test-xdotool "key" "5")
                      (ecef-test-sleep 0.05)
                      (ecef-test-xdotool "key" "0")
                      (let* ((f2-del (ecef-test-await (= (length (frame-list)) 1) 6))
                             (_ (select-frame f1))
                             (_ (switch-to-buffer buf1))
                             (_ (ecef-test-xdotool "windowfocus" "--sync"
                                                  (number-to-string (ecef-test-frame-outer-xid f1))))
                             (_ (ecef-test-await-geom xid1 (selected-window) 6))
                             ;; Verify F1 renders green, accepts click+typing, C-g, and normal scroll
                             (png (expand-file-name "f1-after.png" ecef-test-cb-dir))
                             (_ (ignore-errors (delete-file png)))
                             (info1 (ecef-test-x-info xid1))
                             (disp (or (getenv "DISPLAY") ":140"))
                             (_ (ecef-test-call
                                 "ffmpeg" "-nostdin" "-y" "-loglevel" "error"
                                 "-f" "x11grab" "-video_size" "120x120"
                                 "-i" (format "%s+%d,%d" disp
                                              (+ (plist-get info1 :abs-x) 200)
                                              (+ (plist-get info1 :abs-y) 200))
                                 "-frames:v" "1" png))
                             (green-ok (and (file-exists-p png)
                                            (string-match-p
                                             "OK"
                                             (ecef-test-call
                                              "python3" "-c"
                                              "import sys; from PIL import Image; r,g,b=Image.open(sys.argv[1]).convert('RGB').getpixel((60,60)); print('OK' if g>160 and r<60 and b<90 else f'{r},{g},{b}')"
                                              png))
                                            t))
                             (_ (iter-yield-from (ecef-test-cb--click-input vid1 xid1)))
                             (f1-click (ecef-test-await (buffer-local-value 'ecef--insert buf1) 5)))
                        (ecef-test-xdotool "type" "--delay" "40" "ok")
                        (let ((v1c (ecef-test-await
                                    (let ((v (ecef-test-js vid1 "document.getElementById('q').value" 0)))
                                      (and (equal v "one!ok") v))
                                    4)))
                          (ecef-test-xdotool "key" "ctrl+g")
                          (ecef-test-await (not (buffer-local-value 'ecef--insert buf1)) 4)
                          (ecef-test-xdotool "key" "j")
                          (let ((sy (ecef-test-await
                                     (let ((y (ecef-test-js vid1 "window.scrollY" 0)))
                                       (and (numberp y) (> y 0) y))
                                     4))
                                (pid1 (plist-get (ecef-module-stats) :host-pid))
                                (restarts (or (plist-get (ecef-module-stats) :restarts) 0)))
                            (ecef-test-report
                             "xfwm4-multi-frame-click-and-delete"
                             (and f1-foc (equal v1a "one")
                                  f2-foc (equal v2 "two")
                                  f1-back (equal v1b "one!")
                                  f2-del green-ok f1-click (equal v1c "one!ok")
                                  (numberp sy) (> sy 0)
                                  (eql pid0 pid1) (= restarts 0))
                             (format "f1=%S(%S) f2=%S(%S:%S) back=%S(%S) del=%S render=%S click=%S(%S) sy=%S pid=%S/%S r=%d"
                                     f1-foc v1a f2-foc v2 f2-snap
                                     f1-back v1b
                                     f2-del green-ok f1-click v1c sy pid0 pid1 restarts))

                            ;; Verify page-visible getModifierState() is unchanged across
                            ;; clicks & keys with and without Mod3 in X11 keymap.
                            (let ((base-snap nil)
                                  (mod3-snap nil)
                                  (mod3-set nil))
                              (ecef-test-js vid1 "window.scrollTo(0,0); window.__modEvents=[]; 1" 0)
                              (iter-yield-from (ecef-test-cb--click-input vid1 xid1))
                              (ecef-test-await (buffer-local-value 'ecef--insert buf1) 4)
                              (ecef-test-xdotool "key" "a")
                              (ecef-test-await
                               (let ((n (ecef-test-js vid1 "window.__modEvents.length" 0)))
                                 (and (numberp n) (>= n 2) n))
                               4)
                              (setq base-snap
                                    (ecef-test-js vid1 "JSON.stringify(window.__modEvents.map(function(x){return x.mods;}))" 0))
                              (ecef-test-xdotool "key" "ctrl+g")
                              (ecef-test-await (not (buffer-local-value 'ecef--insert buf1)) 4)
                              (ecef-test-js vid1 "window.__modEvents=[]; 1" 0)
                              (unwind-protect
                                  (progn
                                    (when (executable-find "xmodmap")
                                      (setq mod3-set
                                            (string= "OK"
                                                     (string-trim
                                                      (ecef-test-call
                                                       "sh" "-c"
                                                       "xmodmap -e 'remove mod3 = Hyper_L' 2>/dev/null || true; xmodmap -e 'add mod3 = Hyper_L' && echo OK || true")))))
                                    (iter-yield-from (ecef-test-cb--click-input vid1 xid1))
                                    (ecef-test-await (buffer-local-value 'ecef--insert buf1) 4)
                                    (ecef-test-xdotool "key" "a")
                                    (ecef-test-await
                                     (let ((n (ecef-test-js vid1 "window.__modEvents.length" 0)))
                                       (and (numberp n) (>= n 2) n))
                                     4)
                                    (setq mod3-snap
                                          (ecef-test-js vid1 "JSON.stringify(window.__modEvents.map(function(x){return x.mods;}))" 0))
                                    (ecef-test-xdotool "key" "ctrl+g")
                                    (ecef-test-await (not (buffer-local-value 'ecef--insert buf1)) 4))
                                (when mod3-set
                                  (ignore-errors
                                    (ecef-test-call "sh" "-c" "xmodmap -e 'remove mod3 = Hyper_L' 2>/dev/null || true"))))
                              (let* ((base-list (and (stringp base-snap) (ecef-test-parse-json base-snap)))
                                     (mod3-list (and (stringp mod3-snap) (ecef-test-parse-json mod3-snap)))
                                     (first-base (car base-list))
                                     (all-same-base (and (consp base-list)
                                                         (cl-every (lambda (m) (equal m first-base)) base-list)))
                                     (all-same-mod3 (and (consp mod3-list)
                                                         (cl-every (lambda (m) (equal m first-base)) mod3-list))))
                                (ecef-test-report
                                 "mod3-modifier-state-unchanged"
                                 (and all-same-base all-same-mod3)
                                 (format "mod3-mapped=%S n-base=%d n-mod3=%d sample=%S"
                                         mod3-set (length base-list) (length mod3-list) first-base)))))))))))
              (when (buffer-live-p buf2) (kill-buffer buf2))
              (when (frame-live-p f2) (ignore-errors (delete-frame f2))))
            (when (buffer-live-p buf1) (kill-buffer buf1))))
      (when (and wm-proc (process-live-p wm-proc))
        (ignore-errors (delete-process wm-proc))))))

(provide 'click-blur)
;;; click-blur.el ends here
