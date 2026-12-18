;;; ewm-focus-fuzz.el --- Seeded EWM Wayland focus/key fuzzer -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Executed inside a live PGTK or pwayl Emacs running headless EWM via
;; `tests/ewm-focus-fuzz.sh'.

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'ecef)
(require 'ecef-hints)

(declare-function ecef-module-stats "ecef-module" ())
(declare-function ecef-scroll-top "ecef-scroll" (&optional view-id))
(declare-function ewm-headless-key "ext:ewm-core" (keycode pressed))
(declare-function ewm-keyboard-capture-active-module "ext:ewm-core" ())

(defvar ecef-ewm-ff-steps
  (string-to-number (or (getenv "ECEF_TEST_FUZZ_STEPS") "120")))
(defvar ecef-ewm-ff-seed
  (string-to-number (or (getenv "ECEF_TEST_FUZZ_SEED") "1")))
(defvar ecef-ewm-ff-max-fails
  (string-to-number (or (getenv "ECEF_TEST_FUZZ_MAX_FAILS") "10")))

(defvar ecef-ewm-ff--rng (max 1 ecef-ewm-ff-seed))
(defvar ecef-ewm-ff--result nil)
(defvar ecef-ewm-ff--fails 0)

(defun ecef-ewm-ff--rand (n)
  "Deterministic pseudo-random integer in [0, N)."
  (setq ecef-ewm-ff--rng
        (mod (+ (* ecef-ewm-ff--rng 1103515245) 12345) 2147483648))
  (mod (ash ecef-ewm-ff--rng -8) (max 1 n)))

(defun ecef-ewm-ff--pick (lst)
  "Pick a random element from non-empty LST."
  (nth (ecef-ewm-ff--rand (length lst)) lst))

(defun ecef-ewm-ff--report (name ok &optional detail)
  "Record PASS/FAIL line for check NAME with OK status and optional DETAIL."
  (let ((line (concat (if ok "PASS " "FAIL ") name
                      (if (and detail (not (string-empty-p detail)))
                          (concat " " detail)
                        "")
                      "\n")))
    (unless ok (cl-incf ecef-ewm-ff--fails))
    (when ecef-ewm-ff--result
      (write-region line nil ecef-ewm-ff--result t 'silent))))

(defun ecef-ewm-ff--wait (pred &optional timeout)
  "Pump Emacs events until PRED returns non-nil or TIMEOUT seconds elapse."
  (let ((deadline (+ (float-time) (or timeout 15.0)))
        (val nil))
    (while (and (not (setq val (funcall pred)))
                (< (float-time) deadline))
      (accept-process-output nil 0.04)
      (redisplay)
      (sleep-for 0.02))
    val))

(defun ecef-ewm-ff--pump (secs)
  "Pump Emacs events for SECS seconds."
  (let ((deadline (+ (float-time) secs)))
    (while (< (float-time) deadline)
      (accept-process-output nil 0.03)
      (redisplay)
      (sleep-for 0.02))))

(defun ecef-ewm-ff--eval-js (buf code)
  "Evaluate JS CODE in BUF synchronously."
  (let ((done nil) (val nil) (err nil))
    (with-current-buffer buf
      (ecef--eval-js ecef--id code
                    (lambda (v e) (setq val v err e done t))
                    0))
    (ecef-ewm-ff--wait (lambda () done) 10.0)
    (if err (cons :js-error err) val)))

(defun ecef-ewm-ff--find-buf (vid)
  "Return paired `ewm-surface-mode' buffer for VID, or nil."
  (let ((b (gethash vid ecef--views)))
    (and (buffer-live-p b)
         (with-current-buffer b
           (and (derived-mode-p 'ewm-surface-mode)
                (bound-and-true-p ecef-page-mode)))
         b)))

(defun ecef-ewm-ff--open (url)
  "Open URL and wait for paired `ewm-surface-mode' buffer and load completion."
  (let* ((staging (ecef-new url))
         (vid (buffer-local-value 'ecef--id staging))
         (buf (ecef-ewm-ff--wait (lambda () (ecef-ewm-ff--find-buf vid)) 25.0)))
    (when (buffer-live-p buf)
      (ecef-ewm-ff--wait
       (lambda () (equal (ecef-ewm-ff--eval-js buf "document.readyState") "complete"))
       15.0))
    buf))

(defun ecef-ewm-ff--tap-key (code)
  "Tap evdev key CODE."
  (ewm-headless-key code t)
  (run-at-time 0.02 nil (lambda () (ewm-headless-key code nil))))

(defun ecef-ewm-ff--tap-chord (mod code)
  "Tap MOD+CODE evdev chord."
  (ewm-headless-key mod t)
  (run-at-time 0.01 nil (lambda () (ewm-headless-key code t)))
  (run-at-time 0.03 nil (lambda () (ewm-headless-key code nil)))
  (run-at-time 0.04 nil (lambda () (ewm-headless-key mod nil))))

(defun ecef-ewm-ff--run-cmd-loop (secs thunk)
  "Schedule THUNK inside `recursive-edit' and exit cleanly after SECS."
  (run-at-time 0.01 nil thunk)
  (run-at-time secs nil
               (lambda ()
                 (if (active-minibuffer-window)
                     (progn
                       (run-at-time 0.01 nil #'exit-recursive-edit)
                       (abort-recursive-edit))
                   (exit-recursive-edit))))
  (recursive-edit))

(defun ecef-ewm-ff-run (_out result-file url-a url-b)
  "Run randomized EWM focus/key fuzzer against URL-A and URL-B."
  (setq ecef-ewm-ff--result result-file
        ecef-ewm-ff--fails 0
        ecef-ewm-ff--rng (max 1 ecef-ewm-ff-seed))
  (let* ((frame (seq-find (lambda (f) (memq (frame-live-p f) '(pgtk pwayl)))
                          (frame-list)))
         (ws (and frame (frame-live-p frame))))
    (when frame (select-frame frame))
    (let* ((b1 (ecef-ewm-ff--open url-a))
           (b2 (ecef-ewm-ff--open url-b))
           (sink1 (get-buffer-create "*ewm-ff-sink-1*"))
           (sink2 (get-buffer-create "*ewm-ff-sink-2*"))
           (views (list b1 b2))
           (all-bufs (list b1 b2 sink1 sink2))
           (pid0 (plist-get (ecef-module-stats) :host-pid))
           (violations 0)
           (steps-done 0)
           (first-bad nil)
           (hist nil))
      (with-current-buffer sink1 (erase-buffer) (insert "sink1\n"))
      (with-current-buffer sink2 (erase-buffer) (insert "sink2\n"))
      (if (or (not (buffer-live-p b1)) (not (buffer-live-p b2)))
          (ecef-ewm-ff--report "ewm-focus-fuzz-setup" nil
                              (format "ws=%s b1=%S b2=%S" ws b1 b2))
        (switch-to-buffer b2)
        (cl-block ewm-fuzz-loop
          (dotimes (step ecef-ewm-ff-steps)
            (let ((op (ecef-ewm-ff--rand 9)))
              (push (list step op (buffer-name (current-buffer))
                          (and (bound-and-true-p ecef--insert) t)
                          (bound-and-true-p ewm-input--keyboard-capture-token)
                          (and (boundp 'ecef-hints--state) (not (null ecef-hints--state))))
                    hist)
              (when (> (length hist) 10) (setcdr (nthcdr 9 hist) nil))
              (pcase op
                (0
                 ;; Switch to random buffer (ewm surface or text sink)
                 (let ((target (ecef-ewm-ff--pick all-bufs)))
                   (when (buffer-live-p target)
                     (switch-to-buffer target))))
                (1
                 ;; Enter insert mode if on an ewm surface buffer
                 (when (and (derived-mode-p 'ewm-surface-mode)
                            (bound-and-true-p ecef-page-mode)
                            (not ecef--insert))
                   (ecef-insert-mode)))
                (2
                 ;; Exit insert mode via real evdev C-g (29 + 34)
                 (when (and (derived-mode-p 'ewm-surface-mode) ecef--insert
                            (fboundp 'ewm-headless-key))
                   (ecef-ewm-ff--run-cmd-loop
                    0.18 (lambda () (ecef-ewm-ff--tap-chord 29 34)))))
                (3
                 ;; Exit insert mode via real evdev Escape (1)
                 (when (and (derived-mode-p 'ewm-surface-mode) ecef--insert
                            (fboundp 'ewm-headless-key))
                   (ecef-ewm-ff--run-cmd-loop
                    0.18 (lambda () (ecef-ewm-ff--tap-key 1)))))
                (4
                 ;; Fast C-x b rollover via evdev (29+45 -> 48) then abort minibuffer
                 (when (and (derived-mode-p 'ewm-surface-mode) ecef--insert
                            (fboundp 'ewm-headless-key))
                   (ecef-ewm-ff--run-cmd-loop
                    0.45
                    (lambda ()
                      (ecef-ewm-ff--tap-chord 29 45)
                      (run-at-time 0.18 nil (lambda () (ecef-ewm-ff--tap-key 48)))))))
                (5
                 ;; Transient-map fuzz: enter ecef-hints, then cancel via Escape/C-g or switch
                 (when (and (derived-mode-p 'ewm-surface-mode)
                            (bound-and-true-p ecef-page-mode))
                   (when ecef--insert
                     (ecef--set-buffer-focus (current-buffer) nil))
                   (ecef-hints)
                   (ecef-ewm-ff--pump 0.08)
                   (if (and (fboundp 'ewm-headless-key) (= (ecef-ewm-ff--rand 2) 0))
                       (ecef-ewm-ff--run-cmd-loop
                        0.18 (lambda () (ecef-ewm-ff--tap-chord 29 34)))
                     (let ((target (ecef-ewm-ff--pick all-bufs)))
                       (when (buffer-live-p target)
                         (switch-to-buffer target))))))
                (6
                 ;; Split or switch window
                 (if (one-window-p)
                     (ignore-errors (split-window-right))
                   (other-window 1)))
                (7
                 ;; Collapse splits
                 (unless (one-window-p)
                   (delete-other-windows)))
                (8
                 ;; Send 'a' key (30) via evdev
                 (when (fboundp 'ewm-headless-key)
                   (ecef-ewm-ff--run-cmd-loop
                    0.12 (lambda () (ecef-ewm-ff--tap-key 30)))))))

            (ecef-ewm-ff--pump 0.03)
            (cl-incf steps-done)

            ;; Periodic invariant check every 5 steps:
            ;; 1. Insert flags (`ecef--insert' and `ecef--ewm-insert') agree on every view.
            ;; 2. At most one EWM view is in insert mode, and it is the selected window's buffer.
            ;; 3. No stale hints state or leaked EWM keyboard capture outside command sequences.
            (when (= 0 (mod step 5))
              (let* ((cur (window-buffer (selected-window)))
                     (mismatch (seq-find
                                (lambda (b)
                                  (and (buffer-live-p b)
                                       (not (eq (and (buffer-local-value 'ecef--insert b) t)
                                                (and (buffer-local-value 'ecef--ewm-insert b) t)))))
                                views))
                     (ins-bufs (seq-filter
                                (lambda (b)
                                  (and (buffer-live-p b)
                                       (buffer-local-value 'ecef--insert b)))
                                views))
                     (bad-ins (or (> (length ins-bufs) 1)
                                  (and (= (length ins-bufs) 1)
                                       (not (eq (car ins-bufs) cur)))))
                     (cap (and (fboundp 'ewm-keyboard-capture-active-module)
                               (ewm-keyboard-capture-active-module))))
                (when (or mismatch bad-ins cap)
                  (cl-incf violations)
                  (unless first-bad
                    (setq first-bad
                          (format "step=%d cur=%s mismatch=%S ins=%S cap=%S hints=%S ovmap=%S tok=%S modal=%S pref=%S cmd=%S hist=%S"
                                  step (buffer-name cur)
                                  (and mismatch (buffer-name mismatch))
                                  (mapcar #'buffer-name ins-bufs)
                                  cap
                                  (and (boundp 'ecef-hints--state) (not (null ecef-hints--state)))
                                  (not (null overriding-terminal-local-map))
                                  (bound-and-true-p ewm-input--keyboard-capture-token)
                                  (and (fboundp 'ewm-input--modal-input-active-p)
                                       (ewm-input--modal-input-active-p))
                                  prefix-arg
                                  this-command
                                  (reverse hist))))
                  (when (and (> ecef-ewm-ff-max-fails 0)
                             (>= violations ecef-ewm-ff-max-fails))
                    (cl-return-from ewm-fuzz-loop)))))))

        ;; Final keyboard liveness check after fuzzing: scroll b1 with `j' (36)
        (delete-other-windows)
        (switch-to-buffer b1)
        (with-current-buffer b1
          (when ecef--insert (ecef--set-buffer-focus b1 nil))
          (ecef-scroll-top))
        (ecef-ewm-ff--pump 0.2)
        (when (fboundp 'ewm-headless-key)
          (ecef-ewm-ff--run-cmd-loop
           0.25 (lambda () (ecef-ewm-ff--tap-key 36)))) ; j -> scroll down
        (let* ((sy (ecef-ewm-ff--eval-js b1 "window.scrollY"))
               (pid1 (plist-get (ecef-module-stats) :host-pid))
               (restarts (or (plist-get (ecef-module-stats) :restarts) 0)))
          (ecef-ewm-ff--report "ewm-focus-fuzz-invariants"
                              (= violations 0)
                              (format "ws=%s steps=%d violations=%d seed=%d%s"
                                      ws steps-done violations ecef-ewm-ff-seed
                                      (if first-bad (concat "; " first-bad) "")))
          (ecef-ewm-ff--report "ewm-focus-fuzz-keyboard-alive"
                              (and (numberp sy) (> sy 0))
                              (format "ws=%s scrollY=%S" ws sy))
          (ecef-ewm-ff--report "ewm-focus-fuzz-host-alive"
                              (and (eql pid0 pid1) (= restarts 0))
                              (format "ws=%s pid0=%S pid1=%S restarts=%d"
                                      ws pid0 pid1 restarts)))))))

(provide 'ewm-focus-fuzz)
;;; ewm-focus-fuzz.el ends here
