;;; ecef-test-lib.el --- E2E test helpers for ecef  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Loaded by tests/run-test.sh into a GUI Emacs on a GPU X display.
;;
;; Tests are written as generator bodies with `ecef-test-deftest' so that,
;; between steps, control returns to the real Emacs command loop (redisplay,
;; key commands, process filters, timers all run normally).
;;
;; Inside a test body:
;;   (ecef-test-await FORM [TIMEOUT])       poll FORM until non-nil
;;   (ecef-test-sleep SECS)                 yield for SECS
;;   (ecef-test-js VIEW-ID CODE [WORLD] [TIMEOUT])  eval JS, return value
;;   (ecef-test-open URL [TIMEOUT])         open URL in ecef-new, wait for load
;;   (ecef-test-run-proc PROGRAM ARGS...)   run external program asynchronously
;;   (ecef-test-xdotool ARGS...)            run xdotool asynchronously

(require 'cl-lib)
(require 'generator)
(require 'subr-x)
(require 'seq)
(require 'json)

;; When Emacs was started with LD_PRELOAD (ASan/TSan for ecef-module.so),
;; do not pass LD_PRELOAD to helper subprocesses (ecef-host, xdotool, etc.).
(when (getenv "ECEF_TEST_SAN")
  (setenv "LD_PRELOAD" nil))

(declare-function ecef-test-ensure-packages "test-init" (&optional packages))

;;;; Configuration

(defvar ecef-test-name (or (getenv "ECEF_TEST_NAME") "adhoc"))
(defvar ecef-test-out-dir (file-name-as-directory (or (getenv "ECEF_TEST_OUT") "/tmp/ecef-test")))
(defvar ecef-test-result-file
  (or (getenv "ECEF_TEST_RESULT")
      (expand-file-name (concat ecef-test-name ".result") ecef-test-out-dir)))
(defvar ecef-test-project-dir
  (or (getenv "ECEF_TEST_PROJ")
      (file-name-directory
       (directory-file-name
        (file-name-directory (or load-file-name buffer-file-name default-directory))))))
(defvar ecef-test-timeout (string-to-number (or (getenv "ECEF_TEST_TIMEOUT") "120")))
(defvar ecef-test-start-time (float-time))
(defvar ecef-test-pass-count 0)
(defvar ecef-test-fail-count 0)
(defvar ecef-test-skip-count 0)

(make-directory ecef-test-out-dir t)
(add-to-list 'load-path (expand-file-name "lisp" ecef-test-project-dir))

;; Never touch ~/.emacs.d.
(setq user-emacs-directory (file-name-as-directory (expand-file-name "emacs.d" ecef-test-out-dir))
      auto-save-list-file-prefix nil
      make-backup-files nil
      use-dialog-box nil
      confirm-kill-processes nil
      inhibit-startup-screen t)
(make-directory user-emacs-directory t)

(require 'ecef)
(require 'ecef-hints)
(when-let* ((m (getenv "ECEF_TEST_MODULE")) ((not (string-empty-p m))))
  (setq ecef-module-file m))
(when-let* ((h (getenv "ECEF_TEST_HOST")) ((not (string-empty-p h))))
  (setq ecef-host-program h))

;;;; Logging / reporting

(defvar ecef-test-log-echo nil
  "Non-nil: `ecef-test-log' also echoes.")

(defun ecef-test-log (fmt &rest args)
  "Log to stderr (captured into NAME.stderr by run-test.sh)."
  (let ((s (format "[ecef-test %6.2f] %s\n" (- (float-time) ecef-test-start-time)
                   (apply #'format fmt args))))
    (princ s #'external-debugging-output)
    (when ecef-test-log-echo
      (message "%s" (string-trim-right s)))))

(defun ecef-test-report (name ok &optional detail)
  "Append a PASS or FAIL line to the results file."
  (let ((line (format "%s %s%s\n" (if ok "PASS" "FAIL") name
                      (if detail (concat " " (replace-regexp-in-string
                                              "\n" " " (format "%s" detail)))
                        ""))))
    (if ok (cl-incf ecef-test-pass-count) (cl-incf ecef-test-fail-count))
    (write-region line nil ecef-test-result-file t 'silent)
    (ecef-test-log "%s" (string-trim-right line))
    ok))

(defun ecef-test-skip (name reason)
  "Append a SKIP line to the results file."
  (let ((line (format "SKIP %s %s\n" name reason)))
    (cl-incf ecef-test-skip-count)
    (write-region line nil ecef-test-result-file t 'silent)
    (ecef-test-log "%s" (string-trim-right line))
    t))

;;;; Event spy (records all IPC events dispatched through `ecef--dispatch')

(defvar ecef-test--events nil
  "Reverse-chronological list of (TIME TYPE VIEW-ID SERIAL DATA).")

(defun ecef-test--record-event (type view-id serial data)
  (when (eql type ecef--evt-host-died)
    (ecef-test-log "HOST_DIED: %S" data))
  (push (list (float-time) type view-id serial data) ecef-test--events))

(advice-add 'ecef--dispatch :before #'ecef-test--record-event)

(defun ecef-test-find-event (type &optional since view-id pred)
  "Find the most recent recorded event of TYPE.
Optional SINCE, VIEW-ID, and PRED filter the match."
  (cl-loop for ev in ecef-test--events
           for (ts et vid _ser data) = ev
           when (and (= et type)
                     (or (null since) (>= ts since))
                     (or (null view-id) (= vid view-id))
                     (or (null pred) (funcall pred data)))
           return ev))

;;;; Generator-based test driver

(defvar ecef-test--current-iter nil)
(defvar ecef-test--finished nil)
(defvar ecef-test--cleanup-fns nil
  "List of zero-arg cleanup functions called on finish.")

(defmacro ecef-test-await (form &optional timeout)
  "Yield until FORM is non-nil or TIMEOUT (default 10s)."
  (let ((deadline (make-symbol "deadline")) (val (make-symbol "val")))
    `(let ((,deadline (+ (float-time) ,(or timeout 10)))
           (,val nil))
       (while (and (not (setq ,val ,form))
                   (< (float-time) ,deadline))
         (iter-yield 0.03))
       ,val)))

(defmacro ecef-test-sleep (secs)
  "Inside `ecef-test-deftest': yield to the command loop for SECS seconds."
  (let ((deadline (make-symbol "deadline")) (rem (make-symbol "rem")))
    `(let ((,deadline (+ (float-time) ,secs)) ,rem)
       (while (> (setq ,rem (- ,deadline (float-time))) 0)
         (iter-yield (min ,rem 0.05))))))

(defun ecef-test-cleanup-views ()
  "Kill all `ecef-mode' buffers and stop the ecef host cleanly."
  (dolist (buf (buffer-list))
    (when (and (buffer-live-p buf)
               (eq (buffer-local-value 'major-mode buf) 'ecef-mode))
      (ignore-errors (kill-buffer buf))))
  (ignore-errors (ecef-stop t)))

(defun ecef-test--finish ()
  (unless ecef-test--finished
    (setq ecef-test--finished t)
    (ecef-test-log "finished: %d PASS, %d FAIL, %d SKIP"
                  ecef-test-pass-count ecef-test-fail-count ecef-test-skip-count)
    (when (= 0 (+ ecef-test-pass-count ecef-test-fail-count ecef-test-skip-count))
      (ecef-test-report "harness-empty" nil "test produced no results"))
    (dolist (fn ecef-test--cleanup-fns)
      (ignore-errors (funcall fn)))
    (setq ecef-test--cleanup-fns nil)
    (ecef-test-cleanup-views)
    (run-with-timer 0.05 nil (lambda () (kill-emacs 0)))))

(defun ecef-test--step (it)
  (unless ecef-test--finished
    (condition-case err
        (let ((delay (iter-next it)))
          (run-with-timer (if (numberp delay) delay 0.03) nil #'ecef-test--step it))
      (iter-end-of-sequence (ecef-test--finish))
      (error (ecef-test-report "harness-error" nil (format "%S" err))
             (ecef-test--finish)))))

(defmacro ecef-test-deftest (&rest body)
  "Run BODY as the test, as a generator driven by timers after startup."
  (declare (indent 0))
  `(ecef-test--start (iter-lambda () ,@body)))

(defun ecef-test--elpa-has-exwm (dir)
  "Return non-nil when DIR exists and contains an installed exwm-* package."
  (and dir
       (file-directory-p dir)
       (cl-some #'file-directory-p
                (directory-files dir t "\\`exwm-"))))

(defun ecef-test-load-exwm (&optional no-ensure)
  "Add EXWM/XELB directories from test ELPA caches and require `exwm'.
Checks `ECEF_TEST_EXWM_DIR' first, then ELPA directories containing `exwm-*'
(`ECEF_TEST_ELPA', `~/.cache/ecef-test-elpa').
Unless NO-ENSURE is non-nil, invokes `ecef-test-ensure-packages' if needed."
  (let ((exwm-dir (getenv "ECEF_TEST_EXWM_DIR")))
    (when (and exwm-dir (file-directory-p exwm-dir))
      (add-to-list 'load-path exwm-dir)))
  (dolist (elpa (delq nil
                      (list (getenv "ECEF_TEST_ELPA")
                            (expand-file-name "~/.cache/ecef-test-elpa"))))
    (when (ecef-test--elpa-has-exwm elpa)
      (dolist (d (directory-files elpa t "\\`\\(xelb\\|exwm\\)-"))
        (when (file-directory-p d)
          (add-to-list 'load-path d)))))
  (when (and (not (and (locate-library "exwm") (locate-library "xcb")))
             (not no-ensure)
             (not (getenv "ECEF_TEST_EXWM_DIR"))
             (fboundp 'ecef-test-ensure-packages))
    (ignore-errors (ecef-test-ensure-packages))
    (when (and (boundp 'package-user-dir)
               (ecef-test--elpa-has-exwm package-user-dir))
      (dolist (d (directory-files package-user-dir t "\\`\\(xelb\\|exwm\\)-"))
        (when (file-directory-p d)
          (add-to-list 'load-path d)))))
  (require 'exwm nil t))

(defun ecef-test--start (iter-fn)
  (run-with-timer (max 5 (- ecef-test-timeout 8)) nil
                  (lambda ()
                    (ew-or-timeout-finish)))
  (let ((start (lambda ()
                 (when (equal (getenv "ECEF_TEST_EXWM") "1")
                   (if (ecef-test-load-exwm)
                       (progn
                         (when (fboundp 'exwm-wm-mode) (exwm-wm-mode 1))
                         (ecef-test-log "EXWM initialized for %s" ecef-test-name))
                     (ecef-test-skip "exwm-wm" "EXWM/XELB not installed")
                     (ecef-test--finish)))
                 (unless ecef-test--finished
                   (unless (equal (getenv "ECEF_TEST_EXWM") "1")
                     (set-frame-size (selected-frame) 100 35))
                   (ecef-test-log "starting test %s (display=%s wm=%s)"
                                 ecef-test-name (getenv "DISPLAY") (or (getenv "ECEF_TEST_WM") "none"))
                   (setq ecef-test--current-iter (funcall iter-fn))
                   (ecef-test--step ecef-test--current-iter)))))
    (if after-init-time
        (run-with-timer 0.1 nil start)
      (add-hook 'emacs-startup-hook (lambda () (run-with-timer 0.1 nil start))))))

(defun ew-or-timeout-finish ()
  (ecef-test-report "harness-internal-timeout" nil
                   (format "test exceeded %ss" (- ecef-test-timeout 8)))
  (ecef-test--finish))

;;;; JS evaluation helper

(defmacro ecef-test-js (view-id code &optional world timeout)
  "Evaluate JS CODE in VIEW-ID (WORLD default 1, TIMEOUT default 10s).
Returns decoded Lisp value, `(:ecef-js-error . ERR)', or `(:ecef-js-timeout)'."
  (let ((done (make-symbol "done"))
        (res (make-symbol "res")))
    `(let ((,done nil) (,res nil))
       (ecef--eval-js ,view-id ,code
                     (lambda (val err)
                       (setq ,res (if err (cons :ecef-js-error err) val)
                             ,done t))
                     ,(or world 1))
       (if (ecef-test-await ,done ,(or timeout 10))
           ,res
         '(:ecef-js-timeout)))))

(defmacro ecef-test-open (url &optional timeout)
  "Open URL via `ecef-new', wait for load-state succeeded and X window mapped.
Returns the `ecef-mode' (or paired EXWM `exwm-mode') buffer."
  (let ((st (make-symbol "st"))
        (buf (make-symbol "buf"))
        (vid (make-symbol "vid"))
        (t0 (make-symbol "t0")))
    `(let* ((,t0 (float-time))
            (,st (ecef-new ,url))
            (,vid (buffer-local-value 'ecef--id ,st))
            (,buf nil))
       (ecef-test-await
        (let ((cur (or (gethash ,vid ecef--views) ,st)))
          (and (buffer-live-p cur)
               (buffer-local-value 'ecef--xid cur)
               (or (not (ecef--toplevel-p))
                   (and (with-current-buffer cur (derived-mode-p 'exwm-mode))
                        (integerp (buffer-local-value 'exwm--id cur))))
               (ecef-test-find-event ecef--evt-load-state ,t0 ,vid
                                    (lambda (d) (equal (plist-get d :state) "succeeded")))
               (setq ,buf cur)))
        ,(or timeout 20))
       (ecef-test-sleep 0.15)
       (or ,buf (gethash ,vid ecef--views) ,st))))

;;;; External processes

(defvar ecef-test--proc-counter 0)

(defun ecef-test-start-proc (program &rest args)
  "Start PROGRAM with ARGS asynchronously; return the process."
  (let* ((buf (generate-new-buffer (format " *ecef-test-proc-%d*" (cl-incf ecef-test--proc-counter))))
         (p (make-process :name (format "ecef-test-%s" program)
                          :buffer buf
                          :command (cons program args)
                          :connection-type 'pipe
                          :noquery t
                          :sentinel (lambda (proc _e)
                                      (unless (process-live-p proc)
                                        (process-put proc 'ecef-test-done t))))))
    (process-put p 'ecef-test-managed t)
    p))

(defun ecef-test-proc-output (p)
  "Drain output from P and return its buffer contents."
  (let ((deadline (+ (float-time) 1.0)))
    (while (and (accept-process-output p 0 nil t) (< (float-time) deadline)))
    (when (and (not (process-live-p p))
               (process-get p 'ecef-test-managed)
               (not (process-get p 'ecef-test-done)))
      (accept-process-output nil 0.001)))
  (with-current-buffer (process-buffer p) (buffer-string)))

(defmacro ecef-test-run-proc (program &rest args)
  "Inside `ecef-test-deftest': run PROGRAM asynchronously, yield until exit.
Returns (EXIT-CODE . OUTPUT)."
  (let ((p (make-symbol "p")))
    `(let ((,p (ecef-test-start-proc ,program ,@args)))
       (ecef-test-await (not (process-live-p ,p)) 30)
       (cons (process-exit-status ,p) (ecef-test-proc-output ,p)))))

(defvar ecef-test-xdotool-no-nudge nil
  "When non-nil, `ecef-test-xdotool' passes `mousemove --sync' verbatim.")

(defun ecef-test--xdotool-args (args)
  "Prepend a 2px nudge when ARGS starts with `mousemove --sync X Y'.
Prevents `xdotool mousemove --sync' from stalling ~15s when the pointer
is already at (X, Y)."
  (if (and (not ecef-test-xdotool-no-nudge)
           (equal (nth 0 args) "mousemove")
           (equal (nth 1 args) "--sync")
           (stringp (nth 2 args))
           (stringp (nth 3 args))
           (string-match-p "\\`-?[0-9]+\\'" (nth 2 args))
           (string-match-p "\\`-?[0-9]+\\'" (nth 3 args)))
      (let* ((x (string-to-number (nth 2 args)))
             (nx (if (>= x 2) (- x 2) (+ x 2))))
        (append (list "mousemove" (number-to-string nx) (nth 3 args)) args))
    args))

(defmacro ecef-test-xdotool (&rest args)
  "Run xdotool asynchronously with ARGS."
  (let ((p (make-symbol "p")))
    `(let ((,p (apply #'ecef-test-start-proc "xdotool"
                      (ecef-test--xdotool-args (list ,@args)))))
       (ecef-test-await (not (process-live-p ,p)) 30)
       (cons (process-exit-status ,p) (ecef-test-proc-output ,p)))))

(defun ecef-test-call (program &rest args)
  "Synchronously run PROGRAM with ARGS, return stdout as string."
  (with-temp-buffer
    (apply #'call-process program nil '(t nil) nil args)
    (buffer-string)))

;;;; Local HTTP server helper

(defun ecef-test-http-start (dir)
  "Start a local HTTP server serving DIR on 127.0.0.1:0.
Returns (PROC . PORT) or nil on failure.  Registers cleanup automatically."
  (let* ((code (concat
                "import http.server, socketserver, sys\n"
                "class S(socketserver.ThreadingMixIn, http.server.HTTPServer):\n"
                "    allow_reuse_address = True\n"
                "    daemon_threads = True\n"
                "class H(http.server.SimpleHTTPRequestHandler):\n"
                "    def __init__(self, *a, **kw): super().__init__(*a, directory=sys.argv[1], **kw)\n"
                "    def log_message(self, *a): pass\n"
                "    def end_headers(self):\n"
                "        self.send_header('Cache-Control', 'no-store')\n"
                "        super().end_headers()\n"
                "    def do_GET(self):\n"
                "        if self.path.startswith('/__ua'):\n"
                "            b = self.headers.get('User-Agent', '').encode()\n"
                "            self.send_response(200); self.send_header('Content-Length', str(len(b))); self.end_headers(); self.wfile.write(b); return\n"
                "        super().do_GET()\n"
                "s = S(('127.0.0.1', 0), H)\n"
                "print('PORT', s.server_address[1], flush=True)\n"
                "s.serve_forever()\n"))
         (proc (ecef-test-start-proc "python3" "-u" "-c" code dir))
         (port nil)
         (deadline (+ (float-time) 10)))
    (push (lambda () (when (process-live-p proc) (delete-process proc)))
          ecef-test--cleanup-fns)
    (while (and (null port) (< (float-time) deadline))
      (accept-process-output proc 0.05)
      (with-current-buffer (process-buffer proc)
        (goto-char (point-min))
        (when (re-search-forward "^PORT \\([0-9]+\\)$" nil t)
          (setq port (string-to-number (match-string 1))))))
    (when port (cons proc port))))

;;;; Latency probe

(defvar ecef-test--lat-timer nil)
(defvar ecef-test--lat-last 0.0)
(defvar ecef-test--lat-max 0.0)
(defvar ecef-test--lat-count 0)
(defvar ecef-test--lat-start 0.0)
(defvar ecef-test--lat-gaps nil)

(defun ecef-test--lat-tick ()
  (let* ((now (float-time)) (gap (- now ecef-test--lat-last)))
    (when (> gap ecef-test--lat-max)
      (setq ecef-test--lat-max gap))
    (when (> gap 0.05)
      (push gap ecef-test--lat-gaps))
    (setq ecef-test--lat-last now)
    (cl-incf ecef-test--lat-count)))

(defun ecef-test-latency-start ()
  "Start a 10ms repeating timer recording the max gap between firings."
  (ecef-test-latency-stop)
  (setq ecef-test--lat-last (float-time)
        ecef-test--lat-start ecef-test--lat-last
        ecef-test--lat-max 0.0
        ecef-test--lat-count 0
        ecef-test--lat-gaps nil
        ecef-test--lat-timer (run-with-timer 0.01 0.01 #'ecef-test--lat-tick)))

(defun ecef-test-latency-stop ()
  "Stop the probe; return plist (:max-ms :count :secs :gaps-over-50ms)."
  (when (timerp ecef-test--lat-timer)
    (cancel-timer ecef-test--lat-timer)
    (setq ecef-test--lat-timer nil)
    (ecef-test--lat-tick)
    (list :max-ms (round (* 1000 ecef-test--lat-max))
          :count ecef-test--lat-count
          :secs (/ (round (* 10 (- (float-time) ecef-test--lat-start))) 10.0)
          :gaps-over-50ms (length ecef-test--lat-gaps))))

;;;; X11 window inspection

(defun ecef-test-frame-xid (&optional frame)
  (string-to-number (frame-parameter frame 'window-id)))

(defun ecef-test-frame-outer-xid (&optional frame)
  (string-to-number (frame-parameter frame 'outer-window-id)))

(defun ecef-test-x-children (parent-xid)
  "Return list of (XID W H X Y ABS-X ABS-Y) for children of PARENT-XID."
  (let ((text (ecef-test-call "xwininfo" "-children" "-id" (format "0x%x" parent-xid)))
        res)
    (dolist (line (split-string text "\n"))
      (when (string-match
             "^ +\\(0x[0-9a-f]+\\) .* +\\([0-9]+\\)x\\([0-9]+\\)\\+\\(-?[0-9]+\\)\\+\\(-?[0-9]+\\) +\\+\\(-?[0-9]+\\)\\+\\(-?[0-9]+\\) *$"
             line)
        (push (list (string-to-number (substring (match-string 1 line) 2) 16)
                    (string-to-number (match-string 2 line))
                    (string-to-number (match-string 3 line))
                    (string-to-number (match-string 4 line))
                    (string-to-number (match-string 5 line))
                    (string-to-number (match-string 6 line))
                    (string-to-number (match-string 7 line)))
              res)))
    (nreverse res)))

(defun ecef-test-x-info (xid)
  "Return plist (:map-state :w :h :x :y :abs-x :abs-y) for XID."
  (let ((text (ecef-test-call "xwininfo" "-id" (format "0x%x" xid)))
        plist)
    (when (string-match "Map State: \\([A-Za-z]+\\)" text)
      (setq plist (plist-put plist :map-state (match-string 1 text))))
    (when (string-match "Width: \\([0-9]+\\)" text)
      (setq plist (plist-put plist :w (string-to-number (match-string 1 text)))))
    (when (string-match "Height: \\([0-9]+\\)" text)
      (setq plist (plist-put plist :h (string-to-number (match-string 1 text)))))
    (when (string-match "Relative upper-left X: +\\(-?[0-9]+\\)" text)
      (setq plist (plist-put plist :x (string-to-number (match-string 1 text)))))
    (when (string-match "Relative upper-left Y: +\\(-?[0-9]+\\)" text)
      (setq plist (plist-put plist :y (string-to-number (match-string 1 text)))))
    (when (string-match "Absolute upper-left X: +\\(-?[0-9]+\\)" text)
      (setq plist (plist-put plist :abs-x (string-to-number (match-string 1 text)))))
    (when (string-match "Absolute upper-left Y: +\\(-?[0-9]+\\)" text)
      (setq plist (plist-put plist :abs-y (string-to-number (match-string 1 text)))))
    plist))

(defun ecef-test-x-focus ()
  "Return the currently focused X11 window ID as an integer."
  (let ((out (string-trim (ecef-test-call "xdotool" "getwindowfocus" "-f"))))
    (if (string-match-p "^[0-9]+$" out) (string-to-number out) 0)))

(defun ecef-test-geom-ok (xid win)
  "Non-nil if X window XID is mapped and matches WIN's inside pixel edges."
  (when (and xid (window-live-p win))
    (let* ((e (window-inside-pixel-edges win))
           (ww (- (nth 2 e) (nth 0 e)))
           (wh (- (nth 3 e) (nth 1 e)))
           (want (list ww wh (nth 0 e) (nth 1 e)))
           (fxid (ecef-test-frame-xid (window-frame win)))
           (c (assq xid (ecef-test-x-children fxid)))
           (info (ecef-test-x-info xid)))
      (and (equal (plist-get info :map-state) "IsViewable")
           (if c
               (equal (list (nth 1 c) (nth 2 c) (nth 3 c) (nth 4 c)) want)
             (let ((finfo (ecef-test-x-info fxid)))
               (and (bound-and-true-p exwm--connection)
                    (eql (plist-get info :w) ww)
                    (eql (plist-get info :h) wh)
                    (integerp (plist-get info :abs-x))
                    (integerp (plist-get info :abs-y))
                    (integerp (plist-get finfo :abs-x))
                    (integerp (plist-get finfo :abs-y))
                    (eql (plist-get info :abs-x)
                         (+ (plist-get finfo :abs-x) (nth 0 e)))
                    (eql (plist-get info :abs-y)
                         (+ (plist-get finfo :abs-y) (nth 1 e))))))))))

(defmacro ecef-test-await-geom (xid win &optional timeout)
  `(ecef-test-await (ecef-test-geom-ok ,xid ,win) ,(or timeout 8)))

(defmacro ecef-test-await-unmapped (xid &optional timeout)
  `(ecef-test-await
    (not (equal (plist-get (ecef-test-x-info ,xid) :map-state) "IsViewable"))
    ,(or timeout 5)))

(defun ecef-test-view-center (xid)
  "Return (ABS-X . ABS-Y) screen coordinates of the center of XID."
  (let ((info (ecef-test-x-info xid)))
    (cons (+ (or (plist-get info :abs-x) 0) (/ (or (plist-get info :w) 0) 2))
          (+ (or (plist-get info :abs-y) 0) (/ (or (plist-get info :h) 0) 2)))))

(defun ecef-test-parse-xwininfo-children (text)
  "Parse `xwininfo -children' TEXT into child window entries.
Each entry is (XID W H X Y ABS-X ABS-Y NAME-PART)."
  (let (res)
    (dolist (line (split-string text "\n"))
      (when (string-match
             "^ +\\(0x[0-9a-f]+\\) \\(.*\\) +\\([0-9]+\\)x\\([0-9]+\\)\\+\\(-?[0-9]+\\)\\+\\(-?[0-9]+\\) +\\+\\(-?[0-9]+\\)\\+\\(-?[0-9]+\\) *$"
             line)
        (push (list (string-to-number (substring (match-string 1 line) 2) 16)
                    (string-to-number (match-string 3 line))
                    (string-to-number (match-string 4 line))
                    (string-to-number (match-string 5 line))
                    (string-to-number (match-string 6 line))
                    (string-to-number (match-string 7 line))
                    (string-to-number (match-string 8 line))
                    (match-string 2 line))
              res)))
    (nreverse res)))

(defun ecef-test-new-child-windows (_before &optional frame)
  "Return foreign X children of FRAME's inner window."
  (let ((fxid (ecef-test-frame-xid frame)))
    (cl-remove-if (lambda (c) (= (ash (car c) -21) (ash fxid -21)))
                  (ecef-test-x-children fxid))))

;;;; JSON, screenshots, and WebDriver-style helpers

(defun ecef-test-parse-json (s)
  "Parse JSON string S into plists/lists with nil for null and false."
  (condition-case nil
      (json-parse-string s :object-type 'plist :array-type 'list
                         :null-object nil :false-object nil)
    (error s)))

(defun ecef-test-truthy (v)
  "Return non-nil if JS result V is truthy and not an error/timeout."
  (and v
       (not (eq v :false))
       (not (and (consp v) (memq (car v) '(:ecef-js-error :ecef-js-timeout))))))

(defun ecef-test-screenshot (&optional suffix window)
  "Asynchronously capture root window (or WINDOW) PNG to `ecef-test-out-dir'."
  (let ((file (expand-file-name (format "%s%s.png" ecef-test-name
                                        (if suffix (concat "-" suffix) ""))
                                ecef-test-out-dir)))
    (cons (ecef-test-start-proc "import" "-window" (or window "root") file) file)))

(defun ecef-test-focus-emacs-frame ()
  "Give X input focus to the selected Emacs frame."
  (ignore-errors (x-focus-frame (selected-frame)))
  (call-process "xdotool" nil 0 nil "windowfocus" "--sync"
                (number-to-string (ecef-test-frame-outer-xid))))

(defun ecef-test-frame-setup ()
  "Position and size the test frame deterministically unless under EXWM."
  (unless (equal (getenv "ECEF_TEST_EXWM") "1")
    (set-frame-position nil 0 0)
    (set-frame-size nil 1200 900 t))
  (sit-for 0.05))

(defun ecef-test--resolve-id (view)
  "Return the integer view ID for VIEW (buffer or view ID)."
  (if (bufferp view)
      (and (buffer-live-p view) (buffer-local-value 'ecef--id view))
    view))

(defun ecef-test-find-selector-js (selector &optional text-re nth)
  "Return JS for [x y w h text count] of NTH visible element matching SELECTOR."
  (format "(function(){var re=%s?new RegExp(%s,'i'):null;var els=document.querySelectorAll(%s);var hits=[];
for(var i=0;i<els.length;i++){var e=els[i];var r=e.getBoundingClientRect();if(r.width<3||r.height<3)continue;
var cs=getComputedStyle(e);if(cs.visibility=='hidden'||cs.display=='none'||cs.opacity=='0')continue;
if(e.disabled||e.readOnly)continue;
var t=((e.innerText||e.textContent||'')+' '+(e.getAttribute('aria-label')||'')+' '+(e.getAttribute('placeholder')||'')+' '+(e.getAttribute('title')||'')).trim();
if(re&&!re.test(t))continue;hits.push(e);}
var e=hits[Math.min(%d,hits.length-1)];if(!e)return null;var r=e.getBoundingClientRect();
if(r.top<0||r.bottom>innerHeight||r.left<0||r.right>innerWidth){e.scrollIntoView({block:'center',inline:'center'});r=e.getBoundingClientRect();}
var t=(e.innerText||e.getAttribute('aria-label')||e.getAttribute('placeholder')||e.value||'').trim().slice(0,50);
return [r.left,r.top,r.width,r.height,t,hits.length];})()"
          (if text-re "true" "false") (json-encode (or text-re "")) (json-encode selector) (or nth 0)))

(defun ecef-test-rect-abs (win rect)
  "Return root X coordinates (X . Y) of the center of client RECT in WIN."
  (let* ((e (window-inside-pixel-edges win))
         (info (ecef-test-x-info (ecef-test-frame-xid (window-frame win))))
         (ox (or (plist-get info :abs-x) 0))
         (oy (or (plist-get info :abs-y) 0)))
    (cons (+ ox (nth 0 e) (floor (+ (nth 0 rect) (/ (nth 2 rect) 2.0))))
          (+ oy (nth 1 e) (floor (+ (nth 1 rect) (/ (nth 3 rect) 2.0)))))))

(iter-defun ecef-test-wait-selector (view selector &optional timeout text-re nth)
  "Yield until SELECTOR matches a visible element in VIEW."
  (let* ((id (ecef-test--resolve-id view))
         (js (ecef-test-find-selector-js selector text-re nth))
         (res nil))
    (when id
      (ecef-test-await
       (let ((v (ecef-test-js id js 0 5)))
         (when (consp v) (setq res v)))
       (or timeout 10)))
    res))

(iter-defun ecef-test-click-selector (buf selector &optional timeout text-re nth button)
  "Yield until SELECTOR appears in BUF and click it via xdotool."
  (let* ((id (ecef-test--resolve-id buf))
         (win (and (bufferp buf) (get-buffer-window buf)))
         (r (and id win (iter-yield-from
                         (ecef-test-wait-selector id selector timeout text-re nth)))))
    (when (and (consp r) (numberp (car r)))
      (ecef-test-sleep 0.15)
      (let ((r2 (ecef-test-js id (ecef-test-find-selector-js selector text-re nth) 0 5)))
        (when (and (consp r2) (numberp (car r2))) (setq r r2)))
      (let ((pt (ecef-test-rect-abs win r)))
        (ecef-test-xdotool "mousemove" "--sync"
                          (number-to-string (car pt)) (number-to-string (cdr pt)))
        (ecef-test-sleep 0.05)
        (ecef-test-xdotool "click" (or button "1"))
        (ecef-test-sleep 0.25)
        r))))

(iter-defun ecef-test-wait-idle (view &optional timeout quiet-ms)
  "Yield until VIEW reaches readyState complete plus two rAFs and QUIET-MS."
  (let* ((id (ecef-test--resolve-id view))
         (to (or timeout 10))
         (q (or quiet-ms 50))
         (deadline (+ (float-time) to))
         (tok (format "idle-%d-%d" (emacs-pid) (cl-incf ecef-test--proc-counter))))
    (when id
      (when (ecef-test-await
             (equal (ecef-test-js id "document.readyState" 0 5) "complete")
             (max 0.5 (- deadline (float-time))))
        (ecef-test-js
         id
         (format "(function(){var k=%s;window.__ecefIdle=window.__ecefIdle||{};window.__ecefIdle[k]=false;requestAnimationFrame(function(){requestAnimationFrame(function(){setTimeout(function(){window.__ecefIdle[k]=true;},%d);});});return true;})()"
                 (json-encode tok) q)
         0 5)
        (ecef-test-await
         (eq (ecef-test-js id (format "!!(window.__ecefIdle&&window.__ecefIdle[%s])" (json-encode tok)) 0 5) t)
         (max 0.5 (- deadline (float-time))))))))

(defconst ecef-test--console-trap-js
  "(function(){if(window.__ecefErrTrap)return true;window.__ecefErrTrap=true;window.__ecefConsoleErrors=[];
var orig=console.error;console.error=function(){try{var m=[].slice.call(arguments).map(function(a){return(a&&a.stack)?String(a.stack):String(a);}).join(' ');window.__ecefConsoleErrors.push('console.error: '+m);}catch(e){}return orig.apply(console,arguments);};
window.addEventListener('error',function(e){window.__ecefConsoleErrors.push('error: '+(e.message||String(e)));});
window.addEventListener('unhandledrejection',function(e){var r=e.reason;window.__ecefConsoleErrors.push('unhandledrejection: '+((r&&r.stack)?String(r.stack):String(r)));});
return true;})()")

(iter-defun ecef-test-console-error-trap (view &optional action)
  "Install, read, or drain console/page error trap in VIEW."
  (let ((id (ecef-test--resolve-id view)))
    (when id
      (pcase (or action 'install)
        ('install (ecef-test-js id ecef-test--console-trap-js 0 5))
        ('read (ecef-test-js id "window.__ecefConsoleErrors || []" 0 5))
        ('drain (ecef-test-js id "(function(){var a=window.__ecefConsoleErrors||[];window.__ecefConsoleErrors=[];return a;})()" 0 5))
        (_ (error "Unknown ecef-test-console-error-trap action: %S" action))))))

(defconst ecef-test--vaapi-vmodule
  "vaapi_video_decoder=2,video_decoder_pipeline=2,vaapi_wrapper=1"
  "Chromium `--vmodule' filter for VA-API VPP/modifier runtime logs.")

(defun ecef-test-enable-vaapi-logging ()
  "Ensure `ECEF_CHROMIUM_FLAGS' logs VA-API VPP/modifier lines to host.log."
  (let ((cur (or (getenv "ECEF_CHROMIUM_FLAGS") ""))
        (extras nil))
    (unless (string-match-p "--enable-logging\\(?:=\\|\\b\\)" cur)
      (push "--enable-logging=stderr" extras))
    (unless (string-match-p "--vmodule=" cur)
      (push (concat "--vmodule=" ecef-test--vaapi-vmodule) extras))
    (when extras
      (let ((new-flags (string-trim (mapconcat #'identity (cons cur (nreverse extras)) " "))))
        (setenv "ECEF_CHROMIUM_FLAGS" new-flags)
        (setq ecef-host-extra-env
              (cons (concat "ECEF_CHROMIUM_FLAGS=" new-flags)
                    (cl-remove-if (lambda (e)
                                    (and (stringp e)
                                         (string-prefix-p "ECEF_CHROMIUM_FLAGS=" e)))
                                  ecef-host-extra-env)))))))

(iter-defun ecef-test-check-hw-decode-path (report-name &optional view-id)
  "Query `ECEF_EVT_DIAG' (and host.log fallback) and report decode-path validity.
Asserts that when `ecef-hardware-video-decode' is enabled, `vaapi.decode_path'
is \"hw + LINEAR\", \"hw + implicit\", \"hw + 0x...\" (native Wayland), or
\"sw-fallback\" with a non-empty `vaapi.hw_decode_disabled_reason'."
  (let ((diag nil))
    (when ecef--host-ready
      (ecef--request-diag (lambda (d) (setq diag d)) view-id)
      (ecef-test-await diag 15))
    (let* ((va (and (listp diag) (plist-get diag :vaapi)))
           (fb (and (fboundp 'ecef--hw-decode-status-from-log)
                    (ecef--hw-decode-status-from-log)))
           (fb-va (and (listp fb) (plist-get fb :vaapi)))
           (path (or (and (listp va) (plist-get va :decode_path))
                     (and (listp fb-va) (plist-get fb-va :decode_path))))
           (path (and (stringp path) (not (string-empty-p path)) path))
           (mod (or (and (listp va) (plist-get va :vpp_modifier))
                    (and (listp fb-va) (plist-get fb-va :vpp_modifier))))
           (reason (or (and (listp va) (plist-get va :hw_decode_disabled_reason))
                       (and (listp fb-va) (plist-get fb-va :hw_decode_disabled_reason))))
           (reason (and (stringp reason)
                        (not (string-empty-p (string-trim reason)))
                        reason))
           (hw-enabled (and (boundp 'ecef-hardware-video-decode)
                            ecef-hardware-video-decode))
           (ok (if hw-enabled
                   (or (member path '("hw + LINEAR" "hw + implicit"))
                       (and (stringp path) (string-prefix-p "hw + 0x" path))
                       (and (equal path "sw-fallback") reason))
                 (equal path "sw-fallback"))))
      (ecef-test-report
       report-name
       ok
       (format "decode_path=%S vpp_modifier=%S disabled_reason=%S hw_option=%S"
               path mod reason hw-enabled)))))

(provide 'ecef-test-lib)
;;; ecef-test-lib.el ends here
