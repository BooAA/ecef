;;; ime-hang.el --- hung XIM server must not hang or kill ecef-host -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Hermetic: tests/xim-hung-server.py owns "@server=NAME" and lists it in
;; XIM_SERVERS, answers the host's first LOCALES request and then hangs.
;; Only ecef-host gets XMODIFIERS=@im=NAME (via ECEF_TEST_HOST wrapper).

(require 'ecef-test-lib)

(declare-function ecef-module-stats "ecef-module" ())

(defvar ecef-test-ih-name (format "ewehang%d" (emacs-pid)))
(defvar ecef-test-ih-dir
  (file-name-as-directory (expand-file-name "ime-hang" ecef-test-out-dir)))
(make-directory ecef-test-ih-dir t)
(defvar ecef-test-ih-wrapper (expand-file-name "ime-hang-host" ecef-test-ih-dir))

(with-temp-file (expand-file-name "index.html" ecef-test-ih-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>ECEF IME hang</title></head>
<body style='font-size:24px;margin:20px'><input id='q' style='font-size:24px;width:600px'></body></html>"))

(with-temp-file ecef-test-ih-wrapper
  (insert (format "#!/bin/sh\nXMODIFIERS=@im=%s exec %s \"$@\"\n"
                  ecef-test-ih-name
                  (shell-quote-argument ecef-host-program))))
(set-file-modes ecef-test-ih-wrapper #o755)

(defmacro ecef-test-ih-value (vid)
  "Return value of #q in view VID."
  `(ecef-test-js ,vid "document.getElementById('q').value" 0))

(ecef-test-deftest
  (let* ((srv (ecef-test-http-start ecef-test-ih-dir))
         (url (format "http://127.0.0.1:%d/index.html" (cdr srv)))
         (server (ecef-test-start-proc
                  "python3"
                  (expand-file-name "tests/xim-hung-server.py" ecef-test-project-dir)
                  ecef-test-ih-name "--answer-once"))
         (orig-host ecef-host-program))
    (push (lambda ()
            (setq ecef-host-program orig-host)
            (when (process-live-p server)
              (delete-process server)))
          ecef-test--cleanup-fns)
    (ecef-test-report
     "ime-hang-fake-server"
     (ecef-test-await
      (string-match-p (concat "@server=" ecef-test-ih-name)
                      (ecef-test-call "xprop" "-root" "XIM_SERVERS"))
      10))
    (ecef-test-cleanup-views)
    (setq ecef-host-program ecef-test-ih-wrapper)
    (let* ((t0 (float-time))
           (buf (ecef-test-open url 20))
           (vid (buffer-local-value 'ecef--id buf))
           (vxid (buffer-local-value 'ecef--xid buf))
           (dt (- (float-time) t0))
           (pid0 (plist-get (ecef-module-stats) :host-pid)))
      (ecef-test-await-geom vxid (selected-window) 8)
      (ecef-test-sleep 0.5)
      (ecef-test-report "ime-hang-page-loads-no-stall"
                       (and (buffer-live-p buf) (< dt 8.0))
                       (format "%.2fs" dt))
      (when (and (buffer-live-p buf) (integerp vxid))
        (let* ((r (ecef-test-js vid "(function(){var r=document.getElementById('q').getBoundingClientRect();
                                    var s=window.devicePixelRatio;
                                    return [Math.round((r.left+20)*s),Math.round((r.top+r.height/2)*s),r.left,r.top,r.width,r.height];})()" 0))
               (info (ecef-test-x-info vxid)))
          (ecef-test-log "click target r=%S info=%S" r info)
          (ecef-test-xdotool "mousemove" "--sync"
                            (number-to-string (+ (plist-get info :abs-x) (nth 0 r)))
                            (number-to-string (+ (plist-get info :abs-y) (nth 1 r)))
                            "click" "1"))
        (let ((ins (ecef-test-await (buffer-local-value 'ecef--insert buf) 5)))
          (ecef-test-sleep 0.2)
          (ecef-test-log "after click: insert=%S active=%S xfocus=%S xid=%S"
                        ins (ecef-test-js vid "document.activeElement && document.activeElement.id" 0)
                        (ecef-test-x-focus) vxid))
        (ecef-test-xdotool "type" "--delay" "50" "abc")
        (ecef-test-report "ime-hang-typing"
                         (ecef-test-await (equal (ecef-test-ih-value vid) "abc") 5)
                         (format "value=%S" (ecef-test-ih-value vid)))
        (ecef-test-sleep 2.0)
        (ecef-test-xdotool "type" "--delay" "50" "def")
        (ecef-test-report "ime-hang-typing-later"
                         (ecef-test-await (equal (ecef-test-ih-value vid) "abcdef") 5)
                         (format "value=%S" (ecef-test-ih-value vid)))
        (let ((pid1 (plist-get (ecef-module-stats) :host-pid))
              (restarts (or (plist-get (ecef-module-stats) :restarts) 0)))
          (ecef-test-report "ime-hang-host-never-restarted"
                           (and pid0 (eql pid0 pid1) (= restarts 0))
                           (format "pid0=%S pid1=%S restarts=%d" pid0 pid1 restarts)))
        (ecef-test-xdotool "key" "ctrl+g")
        (ecef-test-await (not (buffer-local-value 'ecef--insert buf)) 5))
      (kill-buffer buf))))

(provide 'ime-hang)
;;; ime-hang.el ends here
