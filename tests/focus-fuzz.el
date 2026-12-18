;;; focus-fuzz.el --- seeded random focus-transition fuzzer for ecef  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Exercises reparent mode (plain, xfwm4, IME) and EXWM top-level mode
;; (`exwm-mode' + `ecef-page-mode' when ECEF_TEST_EXWM=1) under seeded random
;; focus, buffer-switch, window-split, insert-mode, and IME transitions.
;;
;; Env knobs:
;;   ECEF_TEST_FUZZ_STEPS=200      number of random steps (default 200)
;;   ECEF_TEST_FUZZ_SEED=1         PRNG seed (default 1)
;;   ECEF_TEST_FUZZ_MAX_FAILS=10   stop early after this many violations (0 = never)

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'ecef-test-lib)

(declare-function ecef-module-stats "ecef-module" ())
(declare-function exwm-workspace-add "exwm-workspace" (&optional index))
(declare-function exwm-workspace-switch "exwm-workspace" (frame-or-index &optional force))
(defvar exwm--id)
(defvar exwm-workspace--list)

(defvar ecef-ff-minutes
  (let ((s (getenv "ECEF_TEST_FUZZ_MINUTES")))
    (and s (not (string-empty-p s)) (string-to-number s)))
  "Optional duration cap in minutes (when set, overrides step limit).")
(defvar ecef-ff-steps
  (string-to-number (or (getenv "ECEF_TEST_FUZZ_STEPS") "200")))
(defvar ecef-ff-seed
  (string-to-number (or (getenv "ECEF_TEST_FUZZ_SEED") "1")))
(defvar ecef-ff-max-fails
  (string-to-number (or (getenv "ECEF_TEST_FUZZ_MAX_FAILS") "10")))
(defvar ecef-ff-exwm-req
  (let ((v (getenv "ECEF_TEST_EXWM")))
    (and v (not (string-empty-p v)) (not (equal v "0")))))
(defvar ecef-ff-ime-p
  (let ((v (getenv "ECEF_TEST_IME_FCITX_PID")))
    (and v (not (string-empty-p v)))))

(defvar ecef-ff--rng (max 1 ecef-ff-seed))

(defun ecef-ff--rand (n)
  "Deterministic pseudo-random integer in [0, N)."
  (setq ecef-ff--rng
        (mod (+ (* ecef-ff--rng 1103515245) 12345) 2147483648))
  (mod (ash ecef-ff--rng -8) (max 1 n)))

(defun ecef-ff--pick (lst)
  "Pick a random element from non-empty LST."
  (nth (ecef-ff--rand (length lst)) lst))

(defvar ecef-ff-dir
  (file-name-as-directory (expand-file-name "focus-fuzz" ecef-test-out-dir)))
(make-directory ecef-ff-dir t)

(defun ecef-ff--make-pages ()
  "Create two local HTML pages served over HTTP."
  (dolist (spec '(("a" "#eef") ("b" "#efe")))
    (let ((tag (car spec))
          (bg (cadr spec)))
      (with-temp-file (expand-file-name (format "page-%s.html" tag) ecef-ff-dir)
        (insert (format "<!doctype html><html><head><meta charset='utf-8'><title>FF-%s</title></head>
<body style='margin:0;padding:12px;background:%s;height:2000px'>
<input id='q' autofocus style='position:fixed;left:12px;top:12px;width:240px;height:32px;font-size:20px'>
<p style='margin-top:56px'>focus-fuzz view %s</p>
<script>
window.__keys = 0;
document.addEventListener('keydown', function (e) {
  if (e.key === 'a') window.__keys++;
}, true);
</script></body></html>" tag bg tag)))))
  (let* ((srv (ecef-test-http-start ecef-ff-dir))
         (port (cdr srv)))
    (list (format "http://127.0.0.1:%d/page-a.html" port)
          (format "http://127.0.0.1:%d/page-b.html" port))))

(defun ecef-ff--view-buf-p (&optional buf)
  "Return non-nil if BUF (default current) is a live ecef browser buffer."
  (with-current-buffer (or buf (current-buffer))
    (or (derived-mode-p 'ecef-mode)
        (bound-and-true-p ecef-page-mode))))

(defun ecef-ff--view-xid (&optional buf)
  "Return the active X11 window ID for BUF, or nil."
  (with-current-buffer (or buf (current-buffer))
    (if ecef--toplevel
        (bound-and-true-p exwm--id)
      (and ecef--shown ecef--xid))))

(iter-defun ecef-ff--open (url)
  "Open URL and return the live buffer (paired EXWM buffer in toplevel mode)."
  (if (not (ecef--toplevel-p))
      (ecef-test-open url 25)
    (let* ((t0 (float-time))
           (st (ecef-new url))
           (vid (buffer-local-value 'ecef--id st))
           (paired
            (ecef-test-await
             (let ((b (gethash vid ecef--views)))
               (and (buffer-live-p b)
                    (with-current-buffer b
                      (and (derived-mode-p 'exwm-mode)
                           (bound-and-true-p ecef-page-mode)
                           (integerp (bound-and-true-p exwm--id))))
                    b))
             20)))
      (when (buffer-live-p paired)
        (ecef-test-await
         (ecef-test-find-event ecef--evt-load-state t0 vid
                              (lambda (d) (equal (plist-get d :state) "succeeded")))
         15))
      (ecef-test-sleep 0.15)
      paired)))

(ecef-test-deftest
  (if (and ecef-ff-exwm-req (not (featurep 'exwm)))
      (ecef-test-skip "focus-fuzz-exwm" "exwm not installed in load-path")
    (when (ecef--toplevel-p)
      (setq ecef-embed-mode 'toplevel)
      (when (fboundp 'exwm-workspace-add)
        (while (< (length exwm-workspace--list) 2)
          (exwm-workspace-add))
        (exwm-workspace-switch 0)))
    (let* ((urls (ecef-ff--make-pages))
           (b1 (iter-yield-from (ecef-ff--open (nth 0 urls))))
           (b2 (iter-yield-from (ecef-ff--open (nth 1 urls))))
           (sink1 (get-buffer-create "*ff-sink-1*"))
           (sink2 (get-buffer-create "*ff-sink-2*"))
           (views (list b1 b2))
           (sinks (list sink1 sink2))
           (all-bufs (append views sinks))
           (pid0 (plist-get (ecef-module-stats) :host-pid))
           (violations 0)
           (steps-done 0)
           (outer-xid (ecef-test-frame-outer-xid))
           (mode-tag (cond ((ecef--toplevel-p) "exwm")
                           (ecef-ff-ime-p "ime")
                           ((getenv "ECEF_TEST_WM"))
                           (t "plain"))))
      (with-current-buffer sink1 (erase-buffer) (insert "sink1\n"))
      (with-current-buffer sink2 (erase-buffer) (insert "sink2\n"))
      (if (or (not (buffer-live-p b1)) (not (buffer-live-p b2)))
          (ecef-test-report "focus-fuzz-setup" nil
                           (format "failed to open views b1=%S b2=%S mode=%s" b1 b2 mode-tag))
        (unless (ecef--toplevel-p)
          (ecef-test-await-geom (buffer-local-value 'ecef--xid b2) (selected-window) 8))

        (let ((deadline (and ecef-ff-minutes (+ (float-time) (* ecef-ff-minutes 60.0)))))
          (cl-block fuzz-loop
            (let ((step 0))
              (while (if deadline (< (float-time) deadline) (< step ecef-ff-steps))
                (let ((op (ecef-ff--rand (cond (ecef-ff-ime-p 9)
                                              ((ecef--toplevel-p) 9)
                                              (t 8)))))
              (pcase op
                (0
                 ;; Switch to a random buffer (ecef view or text sink)
                 (let ((target (ecef-ff--pick all-bufs)))
                   (when (buffer-live-p target)
                     (switch-to-buffer target))))
                (1
                 ;; Enter insert mode if on an ecef view
                 (when (and (ecef-ff--view-buf-p) (not ecef--insert))
                   (ecef-insert-mode)))
                (2
                 ;; Exit insert mode via C-g if in insert mode
                 (when (and (ecef-ff--view-buf-p) ecef--insert)
                   (ecef-test-xdotool "key" "ctrl+g")))
                (3
                 ;; Split window if single, else switch other-window
                 (if (one-window-p)
                     (ignore-errors (split-window-right))
                   (other-window 1)))
                (4
                 ;; Collapse to single window occasionally
                 (unless (one-window-p)
                   (delete-other-windows)))
                (5
                 ;; Park pointer over current view or neutral corner
                 (let ((xid (and (ecef-ff--view-buf-p) (ecef-ff--view-xid))))
                   (if xid
                       (let ((ctr (ignore-errors (ecef-test-view-center xid))))
                         (when (and ctr (> (car ctr) 0) (> (cdr ctr) 0))
                           (ecef-test-xdotool "mousemove"
                                             (number-to-string (car ctr))
                                             (number-to-string (cdr ctr)))))
                     (ecef-test-xdotool "mousemove" "5" "5"))))
                (6
                 ;; Focus Emacs outer frame explicitly (reparent mode only)
                 (when (and outer-xid (not (ecef--toplevel-p)))
                   (ecef-test-xdotool "windowfocus" (number-to-string outer-xid))))
                (7
                 ;; Click inside current ecef view to exercise click-to-focus
                 (let ((xid (and (ecef-ff--view-buf-p) (ecef-ff--view-xid))))
                   (when xid
                     (let ((ctr (ignore-errors (ecef-test-view-center xid))))
                       (when (and ctr (> (car ctr) 0) (> (cdr ctr) 0))
                         (ecef-test-xdotool "mousemove"
                                           (number-to-string (car ctr))
                                           (number-to-string (cdr ctr))
                                           "click" "1"))))))
                (8
                 ;; IME toggle (under ime-run.sh) or EXWM workspace switch
                 (cond
                  (ecef-ff-ime-p
                   (when (and (ecef-ff--view-buf-p) ecef--insert)
                     (ecef-test-xdotool "key" "--delay" "0" "ctrl+space")
                     (ecef-test-sleep 0.03)
                     (ecef-test-xdotool "key" "--delay" "0" "ctrl+space")))
                  ((and (ecef--toplevel-p) (fboundp 'exwm-workspace-switch))
                   (ignore-errors (exwm-workspace-switch (ecef-ff--rand 2))))))))

            (ecef-test-sleep 0.04)
            (cl-incf steps-done)

            ;; Periodic invariant check (every 10 steps):
            ;; 1. At most one buffer has `ecef--insert' non-nil, and if one does,
            ;;    it must be the current buffer in the selected window.
            ;; 2. When not in insert mode, `ecef--focused-buffer' must be nil.
            (when (= 0 (mod step 10))
              (let* ((cur (window-buffer (selected-window)))
                     (ins-bufs (seq-filter (lambda (b)
                                             (and (buffer-live-p b)
                                                  (buffer-local-value 'ecef--insert b)))
                                           views))
                     (bad-ins (or (> (length ins-bufs) 1)
                                  (and (= (length ins-bufs) 1)
                                       (not (eq (car ins-bufs) cur)))))
                     (bad-foc (and (null ins-bufs)
                                   (buffer-live-p ecef--focused-buffer)
                                   (not (buffer-local-value 'ecef--insert ecef--focused-buffer)))))
                (when (or bad-ins bad-foc)
                  (cl-incf violations)
                  (ecef-test-log "VIOLATION step=%d cur=%s ins-bufs=%S focused=%S"
                                step (buffer-name cur)
                                (mapcar #'buffer-name ins-bufs)
                                ecef--focused-buffer)
                  (when (and (> ecef-ff-max-fails 0) (>= violations ecef-ff-max-fails))
                    (cl-return-from fuzz-loop)))))
              (cl-incf step)))))

        ;; Ensure we exit cleanly back to normal mode and host stayed alive
        (switch-to-buffer sink1)
        (ecef-test-sleep 0.1)
        (let* ((pid1 (plist-get (ecef-module-stats) :host-pid))
               (restarts (or (plist-get (ecef-module-stats) :restarts) 0)))
          (ecef-test-report "focus-fuzz-invariants"
                           (= violations 0)
                           (format "mode=%s steps=%d violations=%d seed=%d"
                                   mode-tag steps-done violations ecef-ff-seed))
          (ecef-test-report "focus-fuzz-host-alive"
                           (and (eql pid0 pid1) (= restarts 0))
                           (format "mode=%s pid0=%S pid1=%S restarts=%d"
                                   mode-tag pid0 pid1 restarts)))))))

;;; focus-fuzz.el ends here
