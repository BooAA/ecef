;;; ecef-bench-driver.el --- Minimal TCP-driven harness for ecef benchmarks  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Loaded inside a GUI Emacs on GPU Xwayland by bench/bench-chrome.py,
;; bench/bench-std.py, and bench/bench-power.py.
;; Supports ECEF_BENCH_MODE=reparent (default) and ECEF_BENCH_MODE=exwm
;; (EXWM top-level window mode, using ECEF_BENCH_EXWM_DIR / ECEF_TEST_ELPA).
;;
;; Connects to a local TCP control port (ECEF_BENCH_CTRL_PORT) and
;; executes single-line commands:
;;   PING          -> health check
;;   OPEN <url>    -> open URL in a new view/buffer
;;   NAV <url>     -> load URL in the current view/buffer
;;   FOCUS         -> enter insert mode (or EXWM char-mode) on current view
;;   UNFOCUS       -> leave insert mode (or EXWM line-mode) on current view
;;   CLOSE_EXTRA   -> kill all views/buffers except the oldest one
;;   RESIZE <w> <h> -> resize the Emacs frame to WxH pixels
;;   INFO          -> return active rendering pipeline string
;;   MAX_STALL     -> return max Emacs main-thread 10ms timer excess stall (ms)
;;   STALL_START   -> start 10ms stall probe timer (off by default to avoid idle CPU)
;;   QUIT          -> exit Emacs cleanly
;; Replies with "OK ...\n" or "ERR <msg>\n".

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'ecef)

(defvar exwm--connection)
(defvar exwm--id)
(defvar exwm-layout-show-all-buffers)
(defvar exwm-manage-force-tiling)
(defvar exwm-workspace--current)
(defvar exwm-workspace--list)
(defvar exwm-workspace-number)
(defvar exwm-workspace-show-all-buffers)

(declare-function exwm-enable "exwm")
(declare-function exwm-init "exwm")
(declare-function exwm-wm-mode "exwm" (&optional arg))

(defvar ecef-bench--mode
  (or (getenv "ECEF_BENCH_MODE") "reparent")
  "Embedding mode: \"reparent\" or \"exwm\" (EXWM top-level window mode).")

(defvar ecef-bench--exwm-p (equal ecef-bench--mode "exwm"))

(setq ecef-embed-mode (if ecef-bench--exwm-p 'toplevel 'reparent))
(when (equal (getenv "ECEF_HW_VIDEO_DECODE") "0")
  (setq ecef-hardware-video-decode nil))

(menu-bar-mode -1)
(when (fboundp 'tool-bar-mode) (tool-bar-mode -1))
(when (fboundp 'scroll-bar-mode) (scroll-bar-mode -1))
(setq inhibit-startup-screen t
      inhibit-startup-message t
      confirm-kill-processes nil
      use-dialog-box nil
      ring-bell-function #'ignore
      resize-mini-windows nil)

(unless ecef-bench--exwm-p
  (set-frame-position (selected-frame) 0 0)
  (set-frame-size (selected-frame) 1280 1024 t))

;; In EXWM top-level mode, load xelb + exwm from ECEF_BENCH_EXWM_DIR / ECEF_TEST_ELPA.
(when ecef-bench--exwm-p
  (let* ((cache (or (getenv "XDG_CACHE_HOME") "~/.cache"))
         (ecef-elpa (expand-file-name "ecef-test-elpa" cache))
         (dir (file-name-as-directory
               (or (getenv "ECEF_BENCH_EXWM_DIR")
                   (getenv "ECEF_TEST_ELPA")
                   ecef-elpa))))
    (dolist (pkg '("xelb" "exwm"))
      (let ((d (car (last (sort (seq-filter #'file-directory-p
                                            (file-expand-wildcards
                                             (concat dir pkg "-[0-9]*")))
                                (lambda (a b)
                                  (let ((n (1+ (length pkg))))
                                    (ignore-errors
                                      (version< (substring (file-name-nondirectory a) n)
                                                (substring (file-name-nondirectory b) n))))))))))
        (if d (add-to-list 'load-path d)
          (error "ECEF_BENCH_MODE=exwm: no %s-VERSION package in %s" pkg dir)))))
  (require 'exwm)
  (require 'exwm-input)
  (require 'exwm-workspace)
  (setq exwm-workspace-number 1
        exwm-workspace-show-all-buffers nil
        exwm-layout-show-all-buffers nil
        exwm-manage-force-tiling t))

(defvar ecef-bench--bufs nil
  "Live ecef buffers in reparent mode (newest first).")
(defvar ecef-bench--proc nil)
(defvar ecef-bench--acc "")

;; 10 ms Emacs main-thread stall probe
(defvar ecef-bench--stall-last 0.0)
(defvar ecef-bench--stall-max-ms 0.0)
(defvar ecef-bench--stall-timer nil)

(defun ecef-bench--stall-tick ()
  "Record excess gap above 10 ms timer interval."
  (let ((now (float-time)))
    (when (> ecef-bench--stall-last 0.0)
      (let ((excess-ms (max 0.0 (* 1000.0 (- (- now ecef-bench--stall-last) 0.01)))))
        (when (> excess-ms ecef-bench--stall-max-ms)
          (setq ecef-bench--stall-max-ms excess-ms))))
    (setq ecef-bench--stall-last now)))

(defun ecef-bench--send (line)
  "Send LINE followed by newline over the control socket."
  (when (and ecef-bench--proc (process-live-p ecef-bench--proc))
    (process-send-string ecef-bench--proc (concat line "\n"))))

(defun ecef-bench--current-buf ()
  "Return the newest live reparent ecef buffer."
  (cl-find-if #'buffer-live-p ecef-bench--bufs))

;;;; EXWM top-level view management

(defun ecef-bench--tl-current ()
  "Return the newest live ecef buffer in EXWM top-level mode."
  (cl-find-if #'buffer-live-p ecef--buffers))

(defun ecef-bench--tl-paired-p (buf)
  "Return non-nil when BUF is a paired `exwm-mode' + `ecef-page-mode' buffer."
  (and (buffer-live-p buf)
       (with-current-buffer buf
         (and (derived-mode-p 'exwm-mode)
              (bound-and-true-p ecef-page-mode)
              (bound-and-true-p exwm--id)))))

(defun ecef-bench--tl-wait-paired (timeout)
  "Wait up to TIMEOUT seconds for the newest view to pair with EXWM."
  (let ((deadline (+ (float-time) timeout))
        buf)
    (while (and (< (float-time) deadline)
                (not (ecef-bench--tl-paired-p
                      (setq buf (ecef-bench--tl-current)))))
      (accept-process-output nil 0.02)
      (sit-for 0.01))
    (and (ecef-bench--tl-paired-p buf) buf)))

(defun ecef-bench--tl-close (buf)
  "Close top-level ecef buffer BUF via `ecef-close'."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (ecef-close))))

;;;; Command dispatch

(defun ecef-bench--handle-cmd (line)
  "Execute one control LINE from Python benchmark harness."
  (condition-case err
      (let* ((parts (split-string line " " t))
             (cmd (car parts))
             (arg (mapconcat #'identity (cdr parts) " ")))
        (pcase cmd
          ("PING"
           (ecef-bench--send "OK"))
          ("OPEN"
           (if ecef-bench--exwm-p
               (let ((buf (ecef-new arg)))
                 (ecef-bench--send (format "OK %s" (buffer-name buf))))
             (let ((buf (ecef-browse-url arg t)))
               (push buf ecef-bench--bufs)
               (ecef-bench--send (format "OK %s" (buffer-name buf))))))
          ("NAV"
           (if ecef-bench--exwm-p
               (let ((buf (ecef-bench--tl-current)))
                 (if buf
                     (let ((target (or (and (ecef-bench--tl-paired-p buf) buf)
                                       (ecef-bench--tl-wait-paired 5.0)
                                       buf)))
                       (when (ecef-bench--tl-paired-p target)
                         (switch-to-buffer target))
                       (with-current-buffer target
                         (ecef-open arg))
                       (ecef-bench--send "OK"))
                   (ecef-new arg)
                   (ecef-bench--send "OK")))
             (let ((buf (ecef-bench--current-buf)))
               (if buf
                   (progn
                     (switch-to-buffer buf)
                     (ecef-open arg)
                     (ecef-bench--send "OK"))
                 (push (ecef-browse-url arg t) ecef-bench--bufs)
                 (ecef-bench--send "OK")))))
          ("FOCUS"
           (if ecef-bench--exwm-p
               (let ((buf (ecef-bench--tl-wait-paired 5.0)))
                 (unless buf
                   (error "EXWM top-level buffer failed to pair with ecef-page-mode"))
                 (switch-to-buffer buf)
                 (ecef-insert-mode))
             (let ((buf (ecef-bench--current-buf)))
               (when buf
                 (switch-to-buffer buf)
                 (ecef-insert-mode))))
           (ecef-bench--send "OK"))
          ("UNFOCUS"
           (if ecef-bench--exwm-p
               (let ((buf (ecef-bench--tl-current)))
                 (when (ecef-bench--tl-paired-p buf)
                   (ecef--set-buffer-focus buf nil)))
             (let ((buf (ecef-bench--current-buf)))
               (when buf
                 (ecef--set-buffer-focus buf nil))))
           (ecef-bench--send "OK"))
          ("CLOSE_EXTRA"
           (if ecef-bench--exwm-p
               (let* ((live (cl-remove-if-not #'buffer-live-p ecef--buffers))
                      (keep (car (last live))))
                 (if (and keep (ecef-bench--tl-paired-p keep))
                     (switch-to-buffer keep)
                   (switch-to-buffer "*scratch*"))
                 (dolist (b live)
                   (unless (eq b keep)
                     (ecef-bench--tl-close b)))
                 (ecef-bench--send "OK"))
             (let* ((live (cl-remove-if-not #'buffer-live-p ecef-bench--bufs))
                    (keep (car (last live))))
               (dolist (b live)
                 (unless (eq b keep)
                   (with-current-buffer b
                     (ecef-close))))
               (setq ecef-bench--bufs (if keep (list keep) nil))
               (when keep (switch-to-buffer keep))
               (ecef-bench--send "OK"))))
          ("RESIZE"
           (let ((w (string-to-number (or (nth 1 parts) "1280")))
                 (h (string-to-number (or (nth 2 parts) "1024"))))
             (unless ecef-bench--exwm-p
               (set-frame-position (selected-frame) 0 0)
               (set-frame-size (selected-frame) w h t)
               (redisplay t))
             (ecef-bench--send (format "OK %dx%d"
                                      (frame-pixel-width (selected-frame))
                                      (frame-pixel-height (selected-frame))))))
          ("INFO"
           (let* ((hi ecef--hello-info)
                  (pipe (format "backend=%s platform=%s hw_accel=%s vaapi=%s"
                                (or (plist-get hi :backend) "cef")
                                (or (plist-get hi :platform) "xcb")
                                (if (plist-get hi :hw_accel) "yes" "no")
                                (if (plist-get hi :vaapi_requested) "yes" "no"))))
             (ecef-bench--send (format "OK %s" pipe))))
          ("DIAG"
           (if (not (fboundp 'ecef--request-diag))
               (ecef-bench--send "ERR ecef--request-diag unavailable")
             (let ((diag nil)
                   (deadline (+ (float-time) 10.0)))
               (when ecef--host-ready
                 (ecef--request-diag (lambda (d) (setq diag d)))
                 (while (and (null diag) (< (float-time) deadline))
                   (accept-process-output nil 0.05)
                   (sit-for 0.01)))
               (let* ((va (and (listp diag) (plist-get diag :vaapi)))
                      (fb (and (fboundp 'ecef--hw-decode-status-from-log)
                               (ecef--hw-decode-status-from-log)))
                      (fb-va (and (listp fb) (plist-get fb :vaapi)))
                      (path (or (and (listp va) (plist-get va :decode_path))
                                (and (listp fb-va) (plist-get fb-va :decode_path))
                                ""))
                      (mod (or (and (listp va) (plist-get va :vpp_modifier))
                               (and (listp fb-va) (plist-get fb-va :vpp_modifier))
                               ""))
                      (reason (or (and (listp va) (plist-get va :hw_decode_disabled_reason))
                                  (and (listp fb-va) (plist-get fb-va :hw_decode_disabled_reason))
                                  "")))
                 (ecef-bench--send
                  (format "OK %s"
                          (json-encode
                           `((hw_decode_path . ,path)
                             (vpp_modifier . ,mod)
                             (hw_decode_disabled_reason . ,reason)))))))))
          ("STALL_START"
           (when (timerp ecef-bench--stall-timer)
             (cancel-timer ecef-bench--stall-timer))
           (setq ecef-bench--stall-last (float-time)
                 ecef-bench--stall-max-ms 0.0
                 ecef-bench--stall-timer (run-with-timer 0.01 0.01 #'ecef-bench--stall-tick))
           (ecef-bench--send "OK"))
          ("MAX_STALL"
           (ecef-bench--send (format "OK %.3f" ecef-bench--stall-max-ms)))
          ("QUIT"
           (when (timerp ecef-bench--stall-timer)
             (cancel-timer ecef-bench--stall-timer)
             (setq ecef-bench--stall-timer nil))
           (when ecef-bench--exwm-p
             (switch-to-buffer "*scratch*")
             (dolist (b (copy-sequence ecef--buffers))
               (ecef-bench--tl-close b)))
           (ignore-errors (ecef-stop t))
           (ecef-bench--send "OK")
           (run-at-time 0.05 nil #'kill-emacs 0))
          (_
           (ecef-bench--send (format "ERR unknown-cmd %s" cmd)))))
    (error
     (ecef-bench--send (format "ERR %S" err)))))

(defun ecef-bench--filter (_proc chunk)
  "Accumulate CHUNK and dispatch complete command lines."
  (setq ecef-bench--acc (concat ecef-bench--acc chunk))
  (while (string-match "\n" ecef-bench--acc)
    (let ((line (substring ecef-bench--acc 0 (match-beginning 0))))
      (setq ecef-bench--acc (substring ecef-bench--acc (match-end 0)))
      (unless (string-empty-p line)
        (ecef-bench--handle-cmd line)))))

(defun ecef-bench--connect ()
  "Connect to the TCP control port and announce READY."
  (let ((port (string-to-number (or (getenv "ECEF_BENCH_CTRL_PORT") "0"))))
    (setq ecef-bench--stall-last (float-time)
          ecef-bench--stall-max-ms 0.0)
    (when (> port 0)
      (setq ecef-bench--proc
            (open-network-stream "ecef-bench-ctrl" nil "127.0.0.1" port))
      (set-process-coding-system ecef-bench--proc 'utf-8 'utf-8)
      (set-process-filter ecef-bench--proc #'ecef-bench--filter)
      (set-process-query-on-exit-flag ecef-bench--proc nil)
      (ecef-bench--send "READY"))))

(defun ecef-bench--exwm-ready-p ()
  "Non-nil once EXWM is initialized and owns the workspace frame."
  (and (bound-and-true-p exwm--connection)
       (bound-and-true-p exwm-workspace--current)
       (frame-parameter exwm-workspace--current 'exwm-id)
       (>= (length exwm-workspace--list) 1)))

(defun ecef-bench--start ()
  "Initialize EXWM (when requested) and connect to the Python harness."
  (if (not ecef-bench--exwm-p)
      (ewm-ready-fallback-connect)
    (if (fboundp 'exwm-wm-mode) (exwm-wm-mode 1) (exwm-enable))
    (unless (bound-and-true-p exwm--connection)
      (when (fboundp 'exwm-init) (exwm-init)))
    (let ((deadline (+ (float-time) 20.0)))
      (while (and (not (ecef-bench--exwm-ready-p))
                  (< (float-time) deadline))
        (accept-process-output nil 0.05)
        (sit-for 0.02)))
    (unless (ecef-bench--exwm-ready-p)
      (error "EXWM failed to initialize in bench driver"))
    (ecef-bench--connect)))

(defun ewm-ready-fallback-connect ()
  "Connect immediately when not running under EXWM."
  (ecef-bench--connect))

(if after-init-time
    (run-at-time 0.1 nil #'ecef-bench--start)
  (add-hook 'emacs-startup-hook (lambda () (run-at-time 0.1 nil #'ecef-bench--start))))

(provide 'ecef-bench-driver)
;;; ecef-bench-driver.el ends here
