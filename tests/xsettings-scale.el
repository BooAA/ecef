;;; xsettings-scale.el --- Qt XSETTINGS HiDPI scale & live DPI transition test  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;
;; Compiles and runs tests/xsettings-provider.c publishing _XSETTINGS_S0
;; (Gdk/WindowScalingFactor=N and Xft/DPI=96*N*1024), verifies:
;; 1) Live 1 -> 2 XSETTINGS DPI transition updates `ecef-scale-factor = nil'
;;    auto views from DPR=1 to DPR=2 without restarting `ecef-host'.
;; 2) Existing explicit `ecef-scale-factor = 2.0' views stay at DPR=2 (not 4)
;;    across the live 1 -> 2 DPI transition (`DevicePixelRatioChange').
;; 3) Fresh start at XSETTINGS scale=2 picks up DPR=2 cleanly.

(require 'ecef-test-lib)

(defmacro xsettings-scale--wait-updated (proc target)
  "Send TARGET scale string to PROC and wait for its update confirmation."
  (let ((p (make-symbol "proc"))
        (tstr (make-symbol "target"))
        (pat (make-symbol "pat")))
    `(let* ((,p ,proc)
            (,tstr ,target)
            (,pat (format "xsettings: updated scale %s" ,tstr)))
       (with-current-buffer (process-buffer ,p)
         (erase-buffer))
       (process-send-string ,p (format "%s\n" ,tstr))
       (ecef-test-await
        (with-current-buffer (process-buffer ,p)
          (string-match-p ,pat (buffer-string)))
        5))))

(ecef-test-deftest
  (delete-other-windows)
  (let* ((src (expand-file-name "tests/xsettings-provider.c" ecef-test-project-dir))
         (bin (expand-file-name "xsettings-provider" ecef-test-out-dir))
         (cc-rc (call-process "cc" nil nil nil "-O2" "-o" bin src "-lX11"))
         (proc nil)
         (ready nil))
    (ecef-test-report "xsettings-compile" (eq cc-rc 0) (format "rc=%S" cc-rc))
    (when (eq cc-rc 0)
      (setq proc (ecef-test-start-proc bin "1"))
      (push (lambda () (when (process-live-p proc) (delete-process proc)))
            ecef-test--cleanup-fns)
      (setq ready
            (ecef-test-await
             (with-current-buffer (process-buffer proc)
               (string-match-p "xsettings: owner" (buffer-string)))
             5))
      (ecef-test-report "xsettings-provider-started" (not (null ready)))
      (when ready
        ;; 1. Live 1 -> 2 transition with auto scale (`ecef-scale-factor' nil)
        (ecef-stop t)
        (setq ecef-scale-factor nil)
        (let* ((buf (ecef-test-open "data:text/html,<title>xs-auto</title><body>auto</body>" 25))
               (vid (buffer-local-value 'ecef--id buf))
               (dpr1 (ecef-test-js vid "window.devicePixelRatio" 0)))
          (let ((upd (xsettings-scale--wait-updated proc "2"))
                (dpr2 (ecef-test-await
                       (let ((d (ecef-test-js vid "window.devicePixelRatio" 0)))
                         (and (numberp d) (< (abs (- d 2.0)) 0.05) d))
                       6)))
            (ecef-test-report "xsettings-live-transition-auto-1-to-2"
                             (and upd
                                  (numberp dpr1) (< (abs (- dpr1 1.0)) 0.05)
                                  (numberp dpr2) (< (abs (- dpr2 2.0)) 0.05))
                             (format "dpr1=%S dpr2=%S" dpr1 dpr2))))

        ;; 2. Live 1 -> 2 transition with explicit `ecef-scale-factor' 2.0: must stay DPR=2 (not 4)
        (xsettings-scale--wait-updated proc "1")
        (ecef-stop t)
        (setq ecef-scale-factor 2.0)
        (let* ((buf (ecef-test-open "data:text/html,<title>xs-exp</title><body>exp</body>" 25))
               (vid (buffer-local-value 'ecef--id buf))
               (dpr1 (ecef-test-js vid "window.devicePixelRatio" 0)))
          (let ((upd (xsettings-scale--wait-updated proc "2")))
            (ecef-test-sleep 0.5)
            (let ((dpr2 (ecef-test-js vid "window.devicePixelRatio" 0)))
              (ecef-test-report "xsettings-live-transition-explicit-2x-no-double-scale"
                               (and upd
                                    (numberp dpr1) (< (abs (- dpr1 2.0)) 0.05)
                                    (numberp dpr2) (< (abs (- dpr2 2.0)) 0.05))
                               (format "dpr1=%S dpr2=%S" dpr1 dpr2)))))

        ;; 3. Fresh restart at XSETTINGS scale=2 with auto (`ecef-scale-factor' nil) picks up DPR=2
        ;;    without double-dividing window.outerWidth/outerHeight (so <input type="file"> works).
        (set-frame-size (selected-frame) 1000 720 t)
        (redisplay t)
        (ecef-stop t)
        (setq ecef-scale-factor nil)
        (let* ((buf (ecef-test-open "data:text/html,<title>xs</title><body style='margin:0'><input id='f1' type='file' style='width:220px;height:40px'></body>" 25))
               (vid (buffer-local-value 'ecef--id buf))
               (xid (buffer-local-value 'ecef--xid buf))
               (dpr (ecef-test-js vid "window.devicePixelRatio" 0))
               (iw (ecef-test-js vid "window.innerWidth" 0))
               (ih (ecef-test-js vid "window.innerHeight" 0))
               (ow (ecef-test-js vid "window.outerWidth" 0))
               (oh (ecef-test-js vid "window.outerHeight" 0)))
          (ecef-test-report "xsettings-qt-auto-dpr-2"
                           (and (numberp dpr) (< (abs (- dpr 2.0)) 0.05))
                           (format "dpr=%S" dpr))
          (ecef-test-report "xsettings-2x-outer-bounds-not-double-divided"
                           (and (numberp iw) (numberp ih) (numberp ow) (numberp oh)
                                (>= ow (- iw 2)) (>= oh (- ih 2)))
                           (format "inner=%Sx%S outer=%Sx%S" iw ih ow oh))
          (ecef-test-await-geom xid (selected-window) 6)
          (let ((saw-file-dlg nil)
                (t-fc (float-time)))
            (cl-letf (((symbol-function 'read-file-name)
                       (lambda (&rest _)
                         (setq saw-file-dlg t)
                         (signal 'quit nil))))
              (let* ((info (ecef-test-x-info xid))
                     (cx (+ (or (plist-get info :abs-x) 0) 60))
                     (cy (+ (or (plist-get info :abs-y) 0) 40)))
                (ecef-test-xdotool "mousemove" "--sync"
                                  (number-to-string cx) (number-to-string cy)
                                  "click" "1")
                (let ((ev (ecef-test-await
                           (ecef-test-find-event
                            ecef--evt-ui-request t-fc vid
                            (lambda (d) (equal (plist-get d :kind) "file_dialog")))
                           6)))
                  (ecef-test-report "xsettings-2x-file-input-not-suppressed"
                                   (and ev saw-file-dlg)
                                   (format "ev=%S prompted=%S outer=%Sx%S"
                                           (and ev t) saw-file-dlg ow oh)))))))))))

;;; xsettings-scale.el ends here
