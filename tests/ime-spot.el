;;; ime-spot.el --- fcitx5 candidate window spot position (1x & 2x HiDPI) -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Run: tests/ime-run.sh ime-spot

(require 'ecef-test-lib)

(defvar ecef-test-spot-dir
  (file-name-as-directory (expand-file-name "ime-spot" ecef-test-out-dir)))
(make-directory ecef-test-spot-dir t)

(with-temp-file (expand-file-name "index.html" ecef-test-spot-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>ECEF IME spot</title></head>
<body style='margin:0;height:6000px;background:linear-gradient(#eef,#fee)'>
<div style='position:fixed;top:40px;left:200px'><input id='q' style='font-size:24px;width:400px'></div>
<script>window.scrollTo(0, 2500);</script></body></html>"))

(defun ecef-test-spot--fcitx-window ()
  "Return geometry (W H X Y) of fcitx5's visible (`IsViewable') input window."
  (let ((wins (ecef-test-call "sh" "-c" "xwininfo -root -tree | grep -i 'Fcitx5 Input Window'"))
        (pos 0)
        (found nil))
    (while (and (not found)
                (string-match
                 "\\(0x[0-9a-fA-F]+\\)[^\n]*?\\([0-9]+\\)x\\([0-9]+\\)\\+\\(-?[0-9]+\\)\\+\\(-?[0-9]+\\)"
                 wins pos))
      (let* ((end (match-end 0))
             (wid (match-string 1 wins))
             (geo (mapcar (lambda (i) (string-to-number (match-string i wins))) '(2 3 4 5))))
        (if (and (> (nth 0 geo) 1) (> (nth 1 geo) 1)
                 (string-match-p "Map State:[ \t]+IsViewable"
                                 (ecef-test-call "xwininfo" "-id" wid)))
            (setq found geo)
          (setq pos (or (string-match "\n" wins end) (length wins))))))
    found))

(defun ecef-test-spot--set-xft-dpi (dpi)
  "Merge `Xft.dpi: DPI' into Xrdb."
  (with-temp-buffer
    (insert (format "Xft.dpi: %d\n" dpi))
    (call-process-region (point-min) (point-max) "xrdb" nil nil nil "-merge")))

(defmacro ecef-test-spot--check-scale (scale-val tag url)
  "Run spot-location checks at SCALE-VAL (labeled TAG) on URL."
  `(progn
     (setq ecef-scale-factor ,scale-val)
     (ecef-test-spot--set-xft-dpi (round (* 96 ,scale-val)))
     (ecef-test-cleanup-views)
     (ecef-test-sleep 0.2)
     (let* ((buf (ecef-test-open ,url 20))
            (vid (buffer-local-value 'ecef--id buf))
            (vxid (buffer-local-value 'ecef--xid buf)))
       (switch-to-buffer buf)
       (delete-other-windows)
       (redisplay t)
       (ecef-test-await-geom vxid (selected-window) 8)
       (ecef-test-sleep 0.5)
       (let* ((r (ecef-test-js vid "(function(){var r=document.getElementById('q').getBoundingClientRect();
                                   var s=window.devicePixelRatio;
                                   return [r.left*s,r.right*s,r.top*s,r.bottom*s,scrollY,s];})()" 0))
              (vinfo (ecef-test-x-info vxid))
              (vx (plist-get vinfo :abs-x))
              (vy (plist-get vinfo :abs-y))
              (cx (+ vx (round (+ (nth 0 r) 20))))
              (cy (+ vy (round (/ (+ (nth 2 r) (nth 3 r)) 2)))))
         (ecef-test-log "scale=%s input (dev px, view coords) %S view +%s+%s"
                       ,tag r vx vy)
         (ecef-test-xdotool "mousemove" "--sync" (number-to-string cx) (number-to-string cy)
                           "click" "1")
         (ecef-test-report (format "ime-spot-%s-click-focuses" ,tag)
                          (ecef-test-await (buffer-local-value 'ecef--insert buf) 5))
         (ecef-test-sleep 0.4)
         (unless (equal (string-trim (ecef-test-call "fcitx5-remote")) "2")
           (ecef-test-xdotool "key" "ctrl+space"))
         (ecef-test-await
          (progn
            (ecef-test-call "fcitx5-remote" "-o")
            (equal (string-trim (ecef-test-call "fcitx5-remote")) "2"))
          5)
         (ecef-test-sleep 0.25)
         (ecef-test-await (not (ecef-test-spot--fcitx-window)) 3)
         ;; ClientSideInputPanel renders preedit inline; pressing Down opens
         ;; fcitx5's visible X11 candidate popup at the live caret spot, which
         ;; must stay aligned and advance horizontally across syllables.
         (let ((prev-wx nil)
               (wait-s (if (getenv "ECEF_TEST_SAN") 6 4)))
           (dolist (keys '("su3" "cl3" "su3"))
             (ecef-test-xdotool "type" "--delay" "100" keys)
             (ecef-test-xdotool "key" "--delay" "50" "Down")
             ;; fcitx5 reuses one Input Window across syllables and updates its
             ;; spot asynchronously after Down; wait for visibility (and past
             ;; prev-wx when advancing), then let ConfigureNotify settle so su3
             ;; cannot latch the pre-Down end-of-preedit X before moving left.
             (let* ((_shown (ecef-test-await
                             (let ((g (ecef-test-spot--fcitx-window)))
                               (and g
                                    (or (null prev-wx) (> (nth 2 g) prev-wx))
                                    g))
                             wait-s))
                    (geo (progn
                           (ecef-test-sleep 0.2)
                           (or (ecef-test-spot--fcitx-window) _shown)))
                    (wx (and geo (nth 2 geo)))
                    (wy (and geo (nth 3 geo)))
                    (ok (and geo vx vy
                             (<= (+ vx (nth 0 r) -20) wx (+ vx (nth 1 r) 20))
                             (<= (+ vy (nth 3 r) -20) wy (+ vy (nth 3 r) 60))
                             (or (null prev-wx) (> wx prev-wx)))))
               (when wx (setq prev-wx wx))
               (ecef-test-log "scale=%s after %s: fcitx window %S view +%s+%s scrollY %S"
                             ,tag keys geo vx vy (ecef-test-js vid "scrollY" 0))
               (ecef-test-report (format "ime-spot-%s-window-at-caret-%s" ,tag keys)
                                ok
                                (format "popup +%s+%s view +%s+%s input %S" wx wy vx vy r)))
             (ecef-test-xdotool "key" "Escape")
             (ecef-test-await (not (ecef-test-spot--fcitx-window)) 3)))
         (ecef-test-xdotool "key" "Return")
         (ecef-test-sleep 0.3)
         (ecef-test-call "fcitx5-remote" "-c")
         (ecef-test-xdotool "key" "ctrl+g")
         (ecef-test-await (not (buffer-local-value 'ecef--insert buf)) 5)))))

(ecef-test-deftest
  (let* ((srv (ecef-test-http-start ecef-test-spot-dir))
         (url (format "http://127.0.0.1:%d/index.html" (cdr srv))))
    (ecef-test-spot--check-scale 1.0 "1x" url)
    (ecef-test-spot--check-scale 2.0 "2x" url)
    (ecef-test-spot--set-xft-dpi 96)
    (ecef-test-cleanup-views)))

(provide 'ime-spot)
;;; ime-spot.el ends here
