;;; ewm-ime.el --- Real EWM Wayland IME & focus-race test -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Executed inside a live PGTK or pwayl Emacs running headless EWM via
;; `tests/ewm-ime.sh'.

(require 'cl-lib)
(require 'seq)
(require 'ecef)

(defvar ewm-im--client-active)
(defvar ewm-text-input--client-active)
(declare-function ecef-module-stats "ecef-module" ())
(declare-function ewm-headless-key "ext:ewm-core" (keycode pressed))
(declare-function ewm-keyboard-capture-active-module "ext:ewm-core" ())
(declare-function ewm-im-commit "ext:ewm-im" (text surface-id))
(declare-function ewm-im-preedit "ext:ewm-im" (text surface-id))

(defun ecef-ewm-ime--client-active-p ()
  "Return non-nil when EWM reports an active `text-input-v3' client."
  (or (bound-and-true-p ewm-im--client-active)
      (bound-and-true-p ewm-text-input--client-active)))

(defvar ecef-ewm-ime--result nil)
(defvar ecef-ewm-ime--fails 0)
(defvar ecef-ewm-ime--buf nil)
(defvar ecef-ewm-ime--vid nil)

(defun ecef-ewm-ime--report (name ok &optional detail)
  "Record PASS/FAIL line for check NAME with OK status and optional DETAIL."
  (let ((line (concat (if ok "PASS " "FAIL ") name
                      (if (and detail (not (string-empty-p detail)))
                          (concat " " detail)
                        "")
                      "\n")))
    (unless ok (cl-incf ecef-ewm-ime--fails))
    (when ecef-ewm-ime--result
      (write-region line nil ecef-ewm-ime--result t 'silent))))

(defun ecef-ewm-ime--skip (name reason)
  "Record SKIP line for check NAME with REASON."
  (let ((line (concat "SKIP " name " " reason "\n")))
    (when ecef-ewm-ime--result
      (write-region line nil ecef-ewm-ime--result t 'silent))))

(defun ecef-ewm-ime--wait (pred &optional timeout)
  "Pump Emacs events until PRED returns non-nil or TIMEOUT seconds elapse."
  (let ((deadline (+ (float-time) (or timeout 20.0)))
        (val nil))
    (while (and (not (setq val (funcall pred)))
                (< (float-time) deadline))
      (accept-process-output nil 0.05)
      (redisplay)
      (sleep-for 0.02))
    val))

(defun ecef-ewm-ime--pump (secs)
  "Pump events and timers for SECS seconds."
  (let ((deadline (+ (float-time) secs)))
    (while (< (float-time) deadline)
      (accept-process-output nil 0.03)
      (redisplay)
      (sleep-for 0.02))))

(defun ecef-ewm-ime--eval-js (buf code)
  "Synchronously evaluate JS CODE in BUF (main world) and return value."
  (let ((done nil) (val nil) (err nil))
    (with-current-buffer buf
      (ecef--eval-js ecef--id code
                    (lambda (v e) (setq val v err e done t))
                    0))
    (ecef-ewm-ime--wait (lambda () done) 10.0)
    (if err (cons :js-error err) val)))

(defun ecef-ewm-ime--find-surface-buf (vid)
  "Return the paired `ewm-surface-mode' buffer for VID, or nil."
  (let ((b (gethash vid ecef--views)))
    (and (buffer-live-p b)
         (with-current-buffer b
           (and (derived-mode-p 'ewm-surface-mode)
                (bound-and-true-p ecef-page-mode)))
         b)))

(defun ecef-ewm-ime--tap-key (code)
  "Tap evdev key CODE."
  (ewm-headless-key code t)
  (run-at-time 0.02 nil (lambda () (ewm-headless-key code nil))))

(defun ecef-ewm-ime--tap-chord (mod code)
  "Tap MOD+CODE evdev chord."
  (ewm-headless-key mod t)
  (run-at-time 0.01 nil (lambda () (ewm-headless-key code t)))
  (run-at-time 0.03 nil (lambda () (ewm-headless-key code nil)))
  (run-at-time 0.04 nil (lambda () (ewm-headless-key mod nil))))

(defun ecef-ewm-ime-run (_out result-file url)
  "Run EWM IME (`text-input-v3') and focus-race checks against URL."
  (setq ecef-ewm-ime--result result-file
        ecef-ewm-ime--fails 0)
  (let* ((frame (seq-find (lambda (f) (memq (frame-live-p f) '(pgtk pwayl)))
                          (frame-list)))
         (ws (and frame (frame-live-p frame))))
    (when frame (select-frame frame))
    (let* ((staging (ecef-new url))
           (vid (buffer-local-value 'ecef--id staging))
           (buf (ecef-ewm-ime--wait
                 (lambda () (ecef-ewm-ime--find-surface-buf vid))
                 25.0)))
      (setq ecef-ewm-ime--buf buf
            ecef-ewm-ime--vid vid)
      (ecef-ewm-ime--report "ewm-ime-view-pair" (buffer-live-p buf)
                           (format "ws=%s vid=%S" ws vid))
      (when (buffer-live-p buf)
        (switch-to-buffer buf)
        (ecef-ewm-ime--wait
         (lambda () (equal (ecef-ewm-ime--eval-js buf "document.readyState") "complete"))
         15.0)

        ;; 1. IME via EWM text-input-v3 (`ewm-im-commit' / `ewm-im-preedit').
        (with-current-buffer buf
          (ecef-insert-mode))
        (ecef-ewm-ime--eval-js buf "document.getElementById('q').focus(); 1")
        (let ((ti-active (ecef-ewm-ime--wait
                          #'ecef-ewm-ime--client-active-p
                          4.0)))
          (ecef-ewm-ime--report "ewm-text-input-v3-active" (and ti-active t)
                               (format "ws=%s active=%S" ws ti-active))
          (when (and ti-active (fboundp 'ewm-im-commit) (boundp 'ewm-surface-id))
            (let ((sid (buffer-local-value 'ewm-surface-id buf)))
              (ewm-im-commit "你好" sid)
              (ecef-ewm-ime--pump 0.4)
              (let ((v (ecef-ewm-ime--eval-js buf "document.getElementById('q').value")))
                (ecef-ewm-ime--report "ewm-ime-commit"
                                     (and (stringp v) (string-match-p "你好" v))
                                     (format "val=%S" v)))

              ;; 1b. Mid-composition buffer switch must cancel preedit cleanly.
              (ecef-ewm-ime--eval-js
               buf
               "(function(){var d=document.getElementById('editor');d.focus();var r=document.createRange();r.selectNodeContents(d);r.collapse(false);var s=getSelection();s.removeAllRanges();s.addRange(r);return 1;})()")
              (ecef-ewm-ime--pump 0.3)
              (when (fboundp 'ewm-im-preedit)
                (ewm-im-preedit "wen zi" sid)
                (ecef-ewm-ime--pump 0.4)
                (let ((during (ecef-ewm-ime--eval-js buf "document.getElementById('editor').textContent")))
                  (ecef-ewm-ime--report "ewm-ime-preedit-active"
                                       (equal during "Initial text:wen zi")
                                       (format "during=%S" during)))
                (switch-to-buffer (get-buffer-create "*scratch*"))
                (ecef-ewm-ime--pump 0.5)
                (switch-to-buffer buf)
                (ecef-ewm-ime--pump 0.5)
                (let ((after (ecef-ewm-ime--eval-js buf "document.getElementById('editor').textContent")))
                  (ecef-ewm-ime--report "ewm-ime-switch-cancels-preedit"
                                       (equal after "Initial text:")
                                       (format "after=%S" after)))
                ;; Subsequent commit after returning still works.
                (with-current-buffer buf (ecef-insert-mode))
                (ecef-ewm-ime--eval-js
                 buf
                 "(function(){var d=document.getElementById('editor');d.focus();var r=document.createRange();r.selectNodeContents(d);r.collapse(false);var s=getSelection();s.removeAllRanges();s.addRange(r);return 1;})()")
                (ecef-ewm-ime--pump 0.3)
                (ewm-im-commit "好" sid)
                (ecef-ewm-ime--pump 0.4)
                (let ((after2 (ecef-ewm-ime--eval-js buf "document.getElementById('editor').textContent")))
                  (ecef-ewm-ime--report "ewm-ime-commit-after-cancel"
                                       (and (stringp after2)
                                            (string-match-p "好" after2)
                                            (not (string-match-p "wen zi" after2)))
                                       (format "after2=%S" after2)))))))

        ;; 2. EWM Focus-race: C-x b forward-key order under IPC pipe flood + M-x + C-x C-g.
        (when (fboundp 'ewm-headless-key)
          (ecef-ewm-ime--eval-js buf "document.getElementById('q').value=''; document.getElementById('q').focus(); window.flood(true); 1")
          (let ((bad 0)
                (first-bad nil)
                (recorded nil)
                (scratch (get-buffer-create "*scratch*")))
            (dotimes (round 4)
              (switch-to-buffer scratch)
              (switch-to-buffer buf)
              (with-current-buffer buf (ecef-insert-mode))
              (ecef-ewm-ime--pump 0.15)
              (setq recorded nil)
              (let ((fn (lambda () (push this-command recorded))))
                (add-hook 'pre-command-hook fn)
                (unwind-protect
                    (progn
                      (run-at-time 0.05 nil (lambda () (ecef-ewm-ime--tap-chord 29 45))) ; C-x
                      (run-at-time 0.18 nil (lambda () (ecef-ewm-ime--tap-key 48)))      ; b
                      (run-at-time 0.65 nil
                                   (lambda ()
                                     (if (active-minibuffer-window)
                                         (progn
                                           (run-at-time 0.01 nil #'exit-recursive-edit)
                                           (abort-recursive-edit))
                                       (exit-recursive-edit))))
                      (recursive-edit))
                  (remove-hook 'pre-command-hook fn)))
              (let ((cmds (reverse recorded))
                    (ins (buffer-local-value 'ecef--insert buf))
                    (cap (and (fboundp 'ewm-keyboard-capture-active-module)
                              (ewm-keyboard-capture-active-module))))
                (unless (and (memq 'switch-to-buffer cmds)
                             (not (memq 'ecef-back cmds))
                             (not ins)
                             (not cap))
                  (cl-incf bad)
                  (unless first-bad
                    (setq first-bad (format "round %d: cmds=%S ins=%S cap=%S"
                                            round cmds ins cap))))
                (when (active-minibuffer-window)
                  (run-at-time 0 nil #'abort-recursive-edit)
                  (ecef-ewm-ime--pump 0.15))))
            (ecef-ewm-ime--eval-js buf "window.flood(false); 1")
            (ecef-ewm-ime--report "ewm-focus-race-cxb-order"
                                 (= bad 0)
                                 (format "%d/4 failed%s" bad
                                         (if first-bad (concat "; " first-bad) "")))

            ;; M-x forward key clean exit without capture leak
            (switch-to-buffer buf)
            (with-current-buffer buf (ecef-insert-mode))
            (ecef-ewm-ime--pump 0.15)
            (let ((mb nil))
              (run-at-time 0.05 nil (lambda () (ecef-ewm-ime--tap-chord 56 45))) ; M-x
              (run-at-time 0.45 nil
                           (lambda ()
                             (setq mb (and (active-minibuffer-window) t))
                             (if mb
                                 (progn
                                   (run-at-time 0.01 nil #'exit-recursive-edit)
                                   (abort-recursive-edit))
                               (exit-recursive-edit))))
              (recursive-edit)
              (let ((foc (buffer-local-value 'ecef--insert buf))
                    (cap (and (fboundp 'ewm-keyboard-capture-active-module)
                              (ewm-keyboard-capture-active-module))))
                (ecef-ewm-ime--report "ewm-focus-race-mx-clean"
                                     (and mb (not foc) (not cap))
                                     (format "mb=%S foc=%S cap=%S" mb foc cap))
                (ecef-ewm-ime--pump 0.15)))

            ;; 3. Multi-frame (C-x 5 2 / C-x 5 0) text-input-v3 resilience under EWM
            (when (and (fboundp 'ewm-im-commit) (boundp 'ewm-surface-id))
              (let ((f1 (selected-frame))
                    (f2 nil)
                    (f2-val nil)
                    (f1-val nil)
                    (f2-del nil)
                    (sid (buffer-local-value 'ewm-surface-id buf)))
                (switch-to-buffer buf)
                (ecef-ewm-ime--eval-js buf "document.getElementById('q').value=''; 1")
                (run-at-time 0.05 nil (lambda () (ecef-ewm-ime--tap-chord 29 45))) ; C-x
                (run-at-time 0.18 nil (lambda () (ecef-ewm-ime--tap-key 6)))       ; 5
                (run-at-time 0.31 nil (lambda () (ecef-ewm-ime--tap-key 3)))       ; 2
                (run-at-time 1.20 nil #'exit-recursive-edit)
                (recursive-edit)
                (setq f2 (ecef-ewm-ime--wait
                          (lambda ()
                            (seq-find (lambda (f)
                                        (and (not (eq f f1))
                                             (memq (frame-live-p f) '(pgtk pwayl))
                                             (frame-parameter f 'ewm-surface-id)))
                                      (frame-list)))
                          6.0))
                (when (frame-live-p f2)
                  (select-frame-set-input-focus f2)
                  (switch-to-buffer buf)
                  (with-current-buffer buf (ecef-insert-mode))
                  (ecef-ewm-ime--pump 0.3)
                  (ecef-ewm-ime--eval-js buf "document.getElementById('q').focus(); 1")
                  (when (ecef-ewm-ime--wait
                         #'ecef-ewm-ime--client-active-p
                         4.0)
                    (ewm-im-commit "框" sid)
                    (ecef-ewm-ime--pump 0.4)
                    (setq f2-val (ecef-ewm-ime--eval-js buf "document.getElementById('q').value")))
                  (run-at-time 0.05 nil (lambda () (ecef-ewm-ime--tap-chord 29 34))) ; C-g
                  (run-at-time 0.25 nil (lambda () (ecef-ewm-ime--tap-chord 29 45))) ; C-x
                  (run-at-time 0.38 nil (lambda () (ecef-ewm-ime--tap-key 6)))       ; 5
                  (run-at-time 0.51 nil (lambda () (ecef-ewm-ime--tap-key 11)))      ; 0
                  (run-at-time 1.40 nil #'exit-recursive-edit)
                  (recursive-edit)
                  (setq f2-del (ecef-ewm-ime--wait (lambda () (not (frame-live-p f2))) 5.0)))
                (when (frame-live-p f1)
                  (select-frame-set-input-focus f1)
                  (switch-to-buffer buf)
                  (with-current-buffer buf (ecef-insert-mode))
                  (ecef-ewm-ime--pump 0.3)
                  (ecef-ewm-ime--eval-js buf "document.getElementById('q').focus(); 1")
                  (when (ecef-ewm-ime--wait
                         #'ecef-ewm-ime--client-active-p
                         4.0)
                    (ewm-im-commit "复" sid)
                    (ecef-ewm-ime--pump 0.4)
                    (setq f1-val (ecef-ewm-ime--eval-js buf "document.getElementById('q').value")))
                  (run-at-time 0.05 nil (lambda () (ecef-ewm-ime--tap-chord 29 34))) ; C-g
                  (run-at-time 0.30 nil #'exit-recursive-edit)
                  (recursive-edit)
                  (ecef-ewm-ime--pump 0.15))
                (ecef-ewm-ime--report
                 "ewm-ime-multi-frame"
                 (and f2 f2-del
                      (equal f2-val "框")
                      (equal f1-val "框复")
                      (not (buffer-local-value 'ecef--insert buf))
                      (not (and (fboundp 'ewm-keyboard-capture-active-module)
                                (ewm-keyboard-capture-active-module))))
                 (format "ws=%s f2=%S del=%S f2-val=%S f1-val=%S"
                         ws (and f2 t) f2-del f2-val f1-val))))))))))

(defun ecef-ewm-ime--fcitx-pids ()
  "Return PIDs of fcitx5 processes using this test's `ECEF_EWM_IME_HOME'."
  (let ((home (getenv "ECEF_EWM_IME_HOME")))
    (when (and home (not (string-empty-p home)))
      (seq-filter
       (lambda (pid)
         (let ((a (ignore-errors (process-attributes pid))))
           (and (equal (alist-get 'comm a) "fcitx5")
                (equal (alist-get 'user a) (user-login-name))
                (let ((env (ignore-errors
                             (with-temp-buffer
                               (insert-file-contents-literally (format "/proc/%d/environ" pid))
                               (buffer-string)))))
                  (and env (string-match-p (regexp-quote (concat "HOME=" home)) env))))))
       (list-system-processes)))))

(defun ecef-ewm-ime--start-fcitx ()
  "Start private fcitx5 against headless EWM Wayland display; return process."
  (let* ((home (getenv "ECEF_EWM_IME_HOME"))
         (default-directory "/")
         (process-environment
          (append (list (concat "HOME=" home)
                        (concat "XDG_CONFIG_HOME=" home "/config")
                        (concat "XDG_DATA_HOME=" home "/data")
                        (concat "XDG_CACHE_HOME=" home "/cache")
                        "XDG_SESSION_TYPE=wayland")
                  process-environment)))
    (start-process
     "ewm-fcitx5" nil
     "fcitx5"
     "--disable=xcb,xim,ibusfrontend,fcitx4frontend,kimpanel,notificationitem,clipboard")))

(defun ecef-ewm-ime--type-evdev (codes &optional gap extra-wait)
  "Send evdev CODES sequentially inside `recursive-edit', spaced by GAP."
  (let ((dt 0.05)
        (step (or gap 0.12)))
    (dolist (c codes)
      (let ((code c))
        (run-at-time dt nil (lambda () (ecef-ewm-ime--tap-key code))))
      (setq dt (+ dt step)))
    (run-at-time (+ dt (or extra-wait 0.6)) nil #'exit-recursive-edit)
    (recursive-edit)))

(defun ecef-ewm-ime--exit-insert-and-delete-frame (buf f2)
  "Exit insert mode in BUF via evdev C-g, then delete frame F2 via C-x 5 0."
  (let ((deadline (+ (float-time) 3.0))
        (sent-cg nil)
        (sent-close nil)
        (close-timer nil))
    (setq close-timer
          (run-with-timer
           0.04 0.05
           (lambda ()
             (cond
              ((not sent-cg)
               (setq sent-cg t)
               (ecef-ewm-ime--tap-chord 29 34)) ; C-g
              ((or (and (or (not (buffer-live-p buf))
                            (not (buffer-local-value 'ecef--insert buf)))
                        (not (ecef-ewm-ime--client-active-p)))
                   (> (float-time) deadline))
               (unless sent-close
                 (setq sent-close t)
                 (cancel-timer close-timer)
                 (run-at-time 0.20 nil (lambda () (ecef-ewm-ime--tap-chord 29 45))) ; C-x
                 (run-at-time 0.35 nil (lambda () (ecef-ewm-ime--tap-key 6)))       ; 5
                 (run-at-time 0.50 nil (lambda () (ecef-ewm-ime--tap-key 11)))      ; 0
                 (run-at-time 1.40 nil #'exit-recursive-edit)))))))
    (recursive-edit)
    (ecef-ewm-ime--wait (lambda () (not (frame-live-p f2))) 5.0)))

(defun ecef-ewm-ime--exit-insert (buf)
  "Exit insert mode in BUF via evdev C-g and wait until `ecef--insert' clears."
  (run-at-time 0.05 nil (lambda () (ecef-ewm-ime--tap-chord 29 34))) ; C-g
  (run-at-time 0.45 nil #'exit-recursive-edit)
  (recursive-edit)
  (ecef-ewm-ime--wait (lambda () (not (buffer-local-value 'ecef--insert buf))) 3.0))

(defun ecef-ewm-ime-run-fcitx (result-file)
  "Test external fcitx5 (`chewing') via Wayland input-method-v2 -> text-input-v3."
  (setq ecef-ewm-ime--result result-file)
  (let ((buf ecef-ewm-ime--buf)
        (restarted-proc nil))
    (when (and (buffer-live-p buf) (fboundp 'ewm-headless-key))
      (unwind-protect
          (progn
            (switch-to-buffer buf)
            (with-current-buffer buf (ecef-insert-mode))
            (ecef-ewm-ime--eval-js buf "document.getElementById('q').value=''; document.getElementById('q').focus(); 1")
            (ecef-ewm-ime--pump 0.4)
            (call-process "fcitx5-remote" nil nil nil "-o")
            (ecef-ewm-ime--pump 0.3)
            ;; su3cl3 + Return via evdev codes: s=31 u=22 3=4 c=46 l=38 3=4 Return=28
            (ecef-ewm-ime--type-evdev '(31 22 4 46 38 4 28))
            (ecef-ewm-ime--pump 0.4)
            (let ((v (ecef-ewm-ime--eval-js buf "document.getElementById('q').value")))
              (ecef-ewm-ime--report "ewm-fcitx5-chewing-commit"
                                   (and (stringp v) (string-match-p "你好" v))
                                   (format "value=%S" v)))
            ;; Mid-preedit C-x b: press C-x then b while fcitx5-chewing has active
            ;; preedit (do NOT call fcitx5-remote -c first). Under pwayl, Emacs
            ;; opens switch-to-buffer cleanly. Under upstream EWM + PGTK, EWM's
            ;; update_text_input_focus() activates GtkIMContextWayland on the
            ;; PGTK frame during keyboard capture, so fcitx5 steals `b` (allowlisted
            ;; upstream EWM skip on pgtk; see docs/compatibility.md).
            (if (eq (frame-live-p (selected-frame)) 'pgtk)
                (ecef-ewm-ime--skip
                 "ewm-fcitx5-mid-preedit-cxb"
                 "Upstream EWM update_text_input_focus activates GtkIMContextWayland on PGTK frame during keyboard capture")
              (ecef-ewm-ime--eval-js buf "document.getElementById('q').value=''; document.getElementById('q').focus(); 1")
              (ecef-ewm-ime--pump 0.25)
              (ecef-ewm-ime--type-evdev '(31 22)) ; su -> active Zhuyin preedit
              (ecef-ewm-ime--pump 0.25)
              (let ((mb-opened nil))
                (run-at-time 0.05 nil (lambda () (ecef-ewm-ime--tap-chord 29 45))) ; C-x
                (run-at-time 0.22 nil (lambda () (ecef-ewm-ime--tap-key 48)))      ; b
                (run-at-time 0.60 nil (lambda ()
                                        (setq mb-opened (and (active-minibuffer-window) t))
                                        (when (active-minibuffer-window)
                                          (ecef-ewm-ime--tap-chord 29 34))))       ; C-g
                (run-at-time 0.90 nil #'exit-recursive-edit)
                (recursive-edit)
                (when (active-minibuffer-window)
                  (ignore-errors (abort-recursive-edit)))
                (ecef-ewm-ime--report "ewm-fcitx5-mid-preedit-cxb"
                                     mb-opened
                                     (format "mb-opened=%S ins=%S"
                                             mb-opened (buffer-local-value 'ecef--insert buf)))))
            (call-process "fcitx5-remote" nil nil nil "-c")

            ;; Multi-frame (C-x 5 2 / C-x 5 0) with live external fcitx5
            (let ((f1 (selected-frame))
                  (f2 nil)
                  (f2-val nil)
                  (f1-val nil)
                  (f2-del nil)
                  (f2-diag nil))
              (ecef-ewm-ime--exit-insert buf)
              (ecef-ewm-ime--eval-js buf "document.getElementById('q').value=''; 1")
              (run-at-time 0.05 nil (lambda () (ecef-ewm-ime--tap-chord 29 45))) ; C-x
              (run-at-time 0.18 nil (lambda () (ecef-ewm-ime--tap-key 6)))       ; 5
              (run-at-time 0.31 nil (lambda () (ecef-ewm-ime--tap-key 3)))       ; 2
              (run-at-time 1.20 nil #'exit-recursive-edit)
              (recursive-edit)
              (setq f2 (ecef-ewm-ime--wait
                        (lambda ()
                          (seq-find (lambda (f)
                                      (and (not (eq f f1))
                                           (memq (frame-live-p f) '(pgtk pwayl))
                                           (frame-parameter f 'ewm-surface-id)))
                                    (frame-list)))
                        6.0))
              (when (frame-live-p f2)
                (select-frame-set-input-focus f2)
                (switch-to-buffer buf)
                (with-current-buffer buf (ecef-insert-mode))
                (ecef-ewm-ime--eval-js buf "document.getElementById('q').focus(); 1")
                (ecef-ewm-ime--pump 0.3)
                (call-process "fcitx5-remote" nil nil nil "-o")
                (ecef-ewm-ime--pump 0.3)
                (ecef-ewm-ime--type-evdev '(31 22 4 28)) ; su3 + Return -> 你
                (ecef-ewm-ime--pump 0.4)
                (setq f2-val (ecef-ewm-ime--eval-js buf "document.getElementById('q').value"))
                (call-process "fcitx5-remote" nil nil nil "-c")
                (ecef-ewm-ime--pump 0.15)
                (setq f2-del (ecef-ewm-ime--exit-insert-and-delete-frame buf f2))
                (unless f2-del
                  (setq f2-diag (format "ins=%S cap=%S frames=%d sel=%S cmd=%S"
                                        (buffer-local-value 'ecef--insert buf)
                                        (and (fboundp 'ewm-keyboard-capture-active-module)
                                             (ewm-keyboard-capture-active-module))
                                        (length (frame-list))
                                        (eq (selected-frame) f2)
                                        last-command))))
              (when (frame-live-p f1)
                (select-frame-set-input-focus f1)
                (switch-to-buffer buf)
                (with-current-buffer buf (ecef-insert-mode))
                (ecef-ewm-ime--eval-js buf "document.getElementById('q').focus(); 1")
                (ecef-ewm-ime--pump 0.3)
                (call-process "fcitx5-remote" nil nil nil "-o")
                (ecef-ewm-ime--pump 0.3)
                (ecef-ewm-ime--type-evdev '(46 38 4 28)) ; cl3 + Return -> 好
                (ecef-ewm-ime--pump 0.4)
                (setq f1-val (ecef-ewm-ime--eval-js buf "document.getElementById('q').value"))
                (call-process "fcitx5-remote" nil nil nil "-c")
                (ecef-ewm-ime--exit-insert buf))
              (ecef-ewm-ime--report
               "ewm-fcitx5-multi-frame"
               (and f2 f2-del
                    (stringp f2-val) (string-match-p "你" f2-val)
                    (stringp f1-val) (string-match-p "你好" f1-val))
               (format "f2=%S del=%S f2-val=%S f1-val=%S%s"
                       (and f2 t) f2-del f2-val f1-val
                       (if f2-diag (concat " " f2-diag) ""))))

            ;; fcitx5 SIGKILL+restart resilience mid-composition
            (let ((pid0 (plist-get (ecef-module-stats) :host-pid))
                  (killed 0)
                  (t0 nil)
                  (typing-dt nil)
                  (ascii-val nil)
                  (cg-clean nil)
                  (reconnected nil)
                  (after-val nil))
              (switch-to-buffer buf)
              (with-current-buffer buf (ecef-insert-mode))
              (ecef-ewm-ime--eval-js buf "document.getElementById('q').value=''; document.getElementById('q').focus(); 1")
              (ecef-ewm-ime--pump 0.3)
              (call-process "fcitx5-remote" nil nil nil "-o")
              (ecef-ewm-ime--pump 0.3)
              ;; Start chewing preedit ('su') then SIGKILL fcitx5
              (ecef-ewm-ime--type-evdev '(31 22) 0.10 0.25)
              (dolist (pid (ecef-ewm-ime--fcitx-pids))
                (ignore-errors (signal-process pid 'SIGKILL))
                (cl-incf killed))
              (setq t0 (float-time))
              (ecef-ewm-ime--type-evdev '(30 48 46) 0.08 0.35) ; a b c
              (setq ascii-val (ecef-ewm-ime--eval-js buf "document.getElementById('q').value"))
              (run-at-time 0.05 nil (lambda () (ecef-ewm-ime--tap-chord 29 34))) ; C-g
              (run-at-time 0.35 nil #'exit-recursive-edit)
              (recursive-edit)
              (setq typing-dt (- (float-time) t0)
                    cg-clean (and (not (buffer-local-value 'ecef--insert buf))
                                  (not (and (fboundp 'ewm-keyboard-capture-active-module)
                                            (ewm-keyboard-capture-active-module)))))
              (ecef-ewm-ime--report
               "ewm-fcitx5-sigkill-no-freeze"
               (and (> killed 0)
                    (stringp ascii-val) (string-match-p "abc" ascii-val)
                    (< typing-dt 3.0)
                    cg-clean)
               (format "killed=%d dt=%.2fs val=%S cg-clean=%S"
                       killed typing-dt ascii-val cg-clean))
              (let ((pid1 (plist-get (ecef-module-stats) :host-pid))
                    (restarts (or (plist-get (ecef-module-stats) :restarts) 0)))
                (ecef-ewm-ime--report
                 "ewm-fcitx5-restart-host-kept"
                 (and pid0 (eql pid0 pid1) (= restarts 0))
                 (format "pid0=%S pid1=%S restarts=%d" pid0 pid1 restarts)))
              ;; Restart fcitx5 and verify text-input-v3 reconnects and commits CJK
              (setq restarted-proc (ecef-ewm-ime--start-fcitx))
              (setq reconnected
                    (ecef-ewm-ime--wait
                     (lambda ()
                       (string-match-p
                        "^[12]$"
                        (string-trim (with-output-to-string
                                       (call-process "fcitx5-remote" nil standard-output nil)))))
                     10.0))
              (when reconnected
                (ecef-ewm-ime--pump 0.5)
                (switch-to-buffer buf)
                (with-current-buffer buf (ecef-insert-mode))
                (ecef-ewm-ime--eval-js buf "document.getElementById('q').value=''; document.getElementById('q').focus(); 1")
                (ecef-ewm-ime--pump 0.3)
                (call-process "fcitx5-remote" nil nil nil "-o")
                (ecef-ewm-ime--pump 0.3)
                (ecef-ewm-ime--type-evdev '(31 22 4 46 38 4 28))
                (ecef-ewm-ime--pump 0.4)
                (setq after-val (ecef-ewm-ime--eval-js buf "document.getElementById('q').value"))
                (call-process "fcitx5-remote" nil nil nil "-c"))
              (ecef-ewm-ime--report
               "ewm-fcitx5-restart-commit"
               (and reconnected (stringp after-val) (string-match-p "你好" after-val))
               (format "reconnected=%S value=%S" (and reconnected t) after-val))))
        (when (and restarted-proc (process-live-p restarted-proc))
          (ignore-errors (delete-process restarted-proc)))
        (dolist (pid (ecef-ewm-ime--fcitx-pids))
          (ignore-errors (signal-process pid 'SIGTERM)))))))

(provide 'ewm-ime)
;;; ewm-ime.el ends here
