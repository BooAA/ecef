;;; ewm-perm-edge.el --- EWM (PGTK & pwayl) parity for permissions, clipboard, Pointer Lock, CSP sandbox  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Executed inside a live PGTK or pwayl Emacs daemon running real headless
;; EWM via `tests/ewm-perm-edge.sh'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'ecef)

(defvar ecef-permission-memory)
(defvar ecef--cmd-clipboard)
(defvar ecef--cmd-click)
(defvar ecef--isearch-overlay)
(defvar ecef-caret--state)
(declare-function ecef-clear-permissions "ecef" (&optional origin))
(declare-function ecef--send "ecef" (view-id type payload &optional serial flags))
(declare-function ecef-scroll-down "ecef-scroll" (&optional n))
(declare-function ecef-scroll-top "ecef-scroll" (&optional view-id))
(declare-function ecef-hints "ecef-hints" (&optional action))
(declare-function ecef-hints-key "ecef-hints" ())
(declare-function ecef-caret-mode "ecef-caret" ())
(declare-function ewm-headless-key "ext:ewm-core" (keycode pressed))

(defvar ecef-ewm-pe--result nil)
(defvar ecef-ewm-pe--fails 0)

(defconst ecef-ewm-pe--evdev-table
  '((?a . 30) (?b . 48) (?c . 46) (?d . 32) (?e . 18) (?f . 33) (?g . 34)
    (?h . 35) (?i . 23) (?j . 36) (?k . 37) (?l . 38) (?m . 50) (?n . 49)
    (?o . 24) (?p . 25) (?q . 16) (?r . 19) (?s . 31) (?t . 20) (?u . 22)
    (?v . 47) (?w . 17) (?x . 45) (?y . 21) (?z . 44) (?/ . 53))
  "Map lowercase ASCII characters to Linux evdev keycodes.")

(defun ecef-ewm-pe--report (name ok &optional detail)
  "Record PASS/FAIL line for check NAME with OK status and optional DETAIL."
  (let ((line (concat (if ok "PASS " "FAIL ") name
                      (if (and detail (not (string-empty-p detail)))
                          (concat " " detail)
                        "")
                      "\n")))
    (unless ok (cl-incf ecef-ewm-pe--fails))
    (when ecef-ewm-pe--result
      (write-region line nil ecef-ewm-pe--result t 'silent))))

(defun ecef-ewm-pe--wait (pred &optional timeout)
  "Pump Emacs events until PRED returns non-nil or TIMEOUT seconds elapse."
  (let ((deadline (+ (float-time) (or timeout 15.0)))
        (val nil))
    (while (and (not (setq val (funcall pred)))
                (< (float-time) deadline))
      (accept-process-output nil 0.05)
      (redisplay)
      (sleep-for 0.02))
    val))

(defun ecef-ewm-pe--pump (secs)
  "Pump events and redisplay for SECS seconds."
  (let ((deadline (+ (float-time) secs)))
    (while (< (float-time) deadline)
      (accept-process-output nil 0.05)
      (redisplay)
      (sleep-for 0.02))))

(defun ecef-ewm-pe--find-surface-buf (vid)
  "Return the paired `ewm-surface-mode' buffer for view VID, or nil."
  (let ((b (gethash vid ecef--views)))
    (and (buffer-live-p b)
         (with-current-buffer b
           (and (derived-mode-p 'ewm-surface-mode)
                (bound-and-true-p ecef-page-mode)))
         b)))

(defun ecef-ewm-pe--eval-js (buf code &optional world)
  "Synchronously evaluate JS CODE in BUF (WORLD defaults to 0)."
  (let ((done nil) (val nil) (err nil))
    (with-current-buffer buf
      (ecef--eval-js ecef--id code
                    (lambda (v e) (setq val v err e done t))
                    (or world 0)))
    (ecef-ewm-pe--wait (lambda () done) 10.0)
    (if err (cons :js-error err) val)))

(defun ecef-ewm-pe--fire-js (buf code)
  "Trigger JS CODE in BUF asynchronously without waiting for a reply."
  (with-current-buffer buf
    (ecef--eval-js ecef--id code #'ignore 0)))

(defun ecef-ewm-pe--sel-coords (buf sel)
  "Return (X . Y) float coordinates of element matching SEL in BUF."
  (let ((rect (ecef-ewm-pe--eval-js
               buf
               (format "(function(){var r=document.querySelector(%S).getBoundingClientRect();return [Math.round(r.left+r.width/2),Math.round(r.top+r.height/2)];})()" sel)
               1)))
    (when (and (listp rect) (= (length rect) 2))
      (cons (float (nth 0 rect)) (float (nth 1 rect))))))

(defun ecef-ewm-pe--click-coords (vid coords)
  "Send synthetic click at COORDS (X . Y) to view VID without blocking."
  (when coords
    (ecef--send vid ecef--cmd-click (list :x (car coords) :y (cdr coords)))))

(defun ecef-ewm-pe--click-sel (buf sel)
  "Send synthetic click to center of element matching SEL in BUF."
  (let ((vid (buffer-local-value 'ecef--id buf))
        (coords (ecef-ewm-pe--sel-coords buf sel)))
    (ecef-ewm-pe--click-coords vid coords)))

(defun ecef-ewm-pe--tap-key (code)
  "Inject Linux evdev key CODE press and release into EWM."
  (ewm-headless-key code t)
  (run-at-time 0.02 nil (lambda () (ewm-headless-key code nil))))

(defun ecef-ewm-pe--tap-chord (mod code)
  "Inject Linux evdev MOD + CODE chord into EWM with staggered timers."
  (ewm-headless-key mod t)
  (run-at-time 0.02 nil (lambda () (ewm-headless-key code t)))
  (run-at-time 0.05 nil (lambda () (ewm-headless-key code nil)))
  (run-at-time 0.07 nil (lambda () (ewm-headless-key mod nil))))

(defun ecef-ewm-pe--tap-string (str)
  "Type lowercase ASCII characters in STR via `ewm-headless-key'."
  (dotimes (i (length str))
    (when-let* ((code (cdr (assq (aref str i) ecef-ewm-pe--evdev-table))))
      (let ((delay (* 0.03 i)))
        (if (= i 0)
            (ecef-ewm-pe--tap-key code)
          (run-at-time delay nil (lambda () (ecef-ewm-pe--tap-key code))))))))

(defun ecef-ewm-pe--run-in-cmdloop (steps)
  "Run STEPS sequentially inside `recursive-edit'.
Each step is (DELAY . FN) or (wait PRED TIMEOUT FN)."
  (let ((tag (make-symbol "ecef-ewm-pe-loop"))
        next poll)
    (setq poll
          (lambda (pred deadline fn rest)
            (if (or (funcall pred) (>= (float-time) deadline))
                (progn
                  (funcall fn)
                  (funcall next rest))
              (run-at-time 0.05 nil poll pred deadline fn rest))))
    (setq next
          (lambda (rem)
            (if (null rem)
                (throw tag t)
              (let ((step (car rem))
                    (rest (cdr rem)))
                (if (eq (car step) 'wait)
                    (run-at-time 0.05 nil poll
                                 (nth 1 step) (+ (float-time) (nth 2 step))
                                 (nth 3 step) rest)
                  (run-at-time (car step) nil
                               (lambda ()
                                 (funcall (cdr step))
                                 (funcall next rest))))))))
    (catch tag
      (funcall next steps)
      (while t
        (condition-case nil
            (recursive-edit)
          (quit nil))))))

(defun ecef-ewm-pe--prompt ()
  "Return active minibuffer prompt string, or nil."
  (let ((w (active-minibuffer-window)))
    (and w (with-current-buffer (window-buffer w) (minibuffer-prompt)))))

(defun ecef-ewm-pe--clear-memory ()
  "Clear `ecef-permission-memory' safely."
  (if (hash-table-p ecef-permission-memory)
      (clrhash ecef-permission-memory)
    (setq ecef-permission-memory nil)))

(defun ecef-ewm-pe-run (_out-dir result-file port)
  "Run EWM permission, clipboard, Pointer Lock, and CSP sandbox checks."
  (setq ecef-ewm-pe--result result-file
        ecef-ewm-pe--fails 0)
  (let* ((frame (seq-find (lambda (f) (memq (frame-live-p f) '(pgtk pwayl)))
                          (frame-list)))
         (ws (and frame (frame-live-p frame)))
         (url-ip (format "http://127.0.0.1:%d/edge.html" port))
         (url-lh (format "http://localhost:%d/edge.html" port))
         (csp-url (format "http://localhost:%d/csp-html" port))
         (csp-target (format "http://localhost:%d/csp-target" port)))
    (when frame (select-frame frame))
    (let* ((staging (ecef-new url-ip))
           (vid (buffer-local-value 'ecef--id staging))
           (buf (ecef-ewm-pe--wait
                 (lambda () (ecef-ewm-pe--find-surface-buf vid))
                 25.0)))
      (ecef-ewm-pe--report "ewm-pe-pair" (buffer-live-p buf)
                          (format "ws=%s vid=%S" ws vid))
      (when (buffer-live-p buf)
        (switch-to-buffer buf)
        (ecef-ewm-pe--wait
         (lambda () (equal (buffer-local-value 'ecef--title buf) "EWM-PERM-EDGE"))
         15.0)
        (ecef-ewm-pe--clear-memory)
        (ecef-ewm-pe--pump 0.3)

        (let ((stray-xy (ecef-ewm-pe--sel-coords buf "#stray"))
              (cb-xy (ecef-ewm-pe--sel-coords buf "#cb"))
              (pl-xy (ecef-ewm-pe--sel-coords buf "#pl")))
          ;; 1. Stray click while permission prompt is open keeps prompt alive & grants on 'y'
          (let ((p-before nil) (p-after nil) (still-pending nil) (not-ins nil) (val nil))
            (ecef-ewm-pe--run-in-cmdloop
             (list
              (cons 0.05 (lambda () (ecef-ewm-pe--fire-js buf "askNotif(); 1")))
              (list 'wait #'ecef-ewm-pe--prompt 6.0
                    (lambda ()
                      (setq p-before (ecef-ewm-pe--prompt))
                      (ecef-ewm-pe--click-coords vid stray-xy)))
              (cons 0.25
                    (lambda ()
                      (setq p-after (ecef-ewm-pe--prompt)
                            still-pending (equal (ecef-ewm-pe--eval-js buf "window.__notif") "pending")
                            not-ins (not (buffer-local-value 'ecef--insert buf)))
                      (when p-after (ecef-ewm-pe--tap-key 21)))) ; y
              (list 'wait (lambda ()
                            (let ((v (ecef-ewm-pe--eval-js buf "window.__notif")))
                              (and (stringp v) (not (equal v "pending")))))
                    6.0
                    (lambda () (setq val (ecef-ewm-pe--eval-js buf "window.__notif"))))
              (list 'wait (lambda () (not (active-minibuffer-window))) 3.0 #'ignore)))
            (ecef-ewm-pe--report
             "ewm-perm-stray-click-keeps-prompt"
             (and p-before p-after still-pending not-ins (equal val "granted"))
             (format "ws=%s before=%S after=%S pending=%S notIns=%S val=%S"
                     ws p-before p-after still-pending not-ins val)))

          ;; 2. Clipboard readText deny on 127.0.0.1
          (ecef--send vid ecef--cmd-clipboard (list :text "secret-clip-text" :paste :false))
          (ecef-ewm-pe--pump 0.15)
          (let ((p-deny nil) (val nil))
            (ecef-ewm-pe--run-in-cmdloop
             (list
              (cons 0.05 (lambda () (ecef-ewm-pe--click-coords vid cb-xy)))
              (list 'wait #'ecef-ewm-pe--prompt 6.0
                    (lambda ()
                      (setq p-deny (ecef-ewm-pe--prompt))
                      (when p-deny (ecef-ewm-pe--tap-key 49)))) ; n
              (list 'wait (lambda ()
                            (let ((v (ecef-ewm-pe--eval-js buf "window.__cb")))
                              (and (stringp v) (not (equal v "pending")))))
                    6.0
                    (lambda () (setq val (ecef-ewm-pe--eval-js buf "window.__cb"))))
              (list 'wait (lambda () (not (active-minibuffer-window))) 3.0 #'ignore)))
            (ecef-ewm-pe--report
             "ewm-perm-clipboard-denied"
             (and (stringp p-deny) (equal val "err:NotAllowedError"))
             (format "ws=%s prompt=%S val=%S" ws p-deny val)))

          ;; 2b. Pointer Lock deny on 127.0.0.1
          (let ((p-pl-deny nil) (val-deny nil))
            (ecef-ewm-pe--run-in-cmdloop
             (list
              (cons 0.05 (lambda ()
                           (with-current-buffer buf (ecef-insert-mode))
                           (ecef-ewm-pe--click-coords vid pl-xy)))
              (list 'wait #'ecef-ewm-pe--prompt 6.0
                    (lambda ()
                      (setq p-pl-deny (ecef-ewm-pe--prompt))
                      (when p-pl-deny (ecef-ewm-pe--tap-key 49)))) ; n
              (list 'wait (lambda ()
                            (let ((v (ecef-ewm-pe--eval-js buf "window.__pl")))
                              (and (stringp v) (not (equal v "pending")))))
                    6.0
                    (lambda () (setq val-deny (ecef-ewm-pe--eval-js buf "window.__pl"))))
              (list 'wait (lambda () (not (active-minibuffer-window))) 3.0 #'ignore)))
            (ecef-ewm-pe--report
             "ewm-perm-pointer-lock-denied"
             (and (stringp p-pl-deny) (stringp val-deny)
                  (string-match-p "^\\(error\\|err:\\)" val-deny))
             (format "ws=%s prompt=%S val=%S" ws p-pl-deny val-deny))))

        ;; 3. Clipboard readText allow on localhost (insert mode -> foc=t, blurs=0) + remembered + revoke
        (with-current-buffer buf (ecef-open url-lh))
        (ecef-ewm-pe--wait
         (lambda () (equal (ecef-ewm-pe--eval-js buf "document.getElementById('cb') ? true : false") t))
         15.0)
        (let ((cb-xy (ecef-ewm-pe--sel-coords buf "#cb"))
              (dm-xy (ecef-ewm-pe--sel-coords buf "#dm"))
              (pl-xy (ecef-ewm-pe--sel-coords buf "#pl")))
          (ecef--send vid ecef--cmd-clipboard (list :text "secret-clip-text" :paste :false))
          (ecef-ewm-pe--pump 0.2)
          (let ((p-cb nil) (val nil) (foc nil) (blurs nil))
            (ecef-ewm-pe--run-in-cmdloop
             (list
              (cons 0.05 (lambda ()
                           (with-current-buffer buf (ecef-insert-mode))
                           (ecef-ewm-pe--fire-js buf "window.__cb_blurs = 0; 1")
                           (ecef-ewm-pe--click-coords vid cb-xy)))
              (list 'wait #'ecef-ewm-pe--prompt 6.0
                    (lambda () (setq p-cb (ecef-ewm-pe--prompt))))
              (cons 0.2 (lambda () (when p-cb (ecef-ewm-pe--tap-key 21)))) ; y
              (list 'wait (lambda ()
                            (let ((v (ecef-ewm-pe--eval-js buf "window.__cb")))
                              (and (stringp v) (not (equal v "pending")))))
                    6.0
                    (lambda ()
                      (setq val (ecef-ewm-pe--eval-js buf "window.__cb")
                            foc (ecef-ewm-pe--eval-js buf "window.__cb_foc")
                            blurs (ecef-ewm-pe--eval-js buf "window.__cb_blurs"))))
              (list 'wait (lambda () (not (active-minibuffer-window))) 3.0 #'ignore)))
            (ecef-ewm-pe--report
             "ewm-perm-clipboard-allowed"
             (and (stringp p-cb) (equal val "ok:secret-clip-text") (eq foc t) (eql blurs 0))
             (format "ws=%s prompt=%S val=%S foc=%S blurs=%S" ws p-cb val foc blurs)))

          ;; Remembered allow (no prompt)
          (ecef-ewm-pe--eval-js buf "window.__cb = 'pending'; 1")
          (ecef-ewm-pe--click-coords vid cb-xy)
          (let ((val2 (ecef-ewm-pe--wait
                       (lambda ()
                         (let ((v (ecef-ewm-pe--eval-js buf "window.__cb")))
                           (and (stringp v) (not (equal v "pending")) v)))
                       6.0))
                (p2 (ecef-ewm-pe--prompt)))
            (ecef-ewm-pe--report
             "ewm-perm-clipboard-remembered"
             (and (null p2) (equal val2 "ok:secret-clip-text"))
             (format "ws=%s prompt=%S val=%S" ws p2 val2)))

          ;; Revoke via `ecef-clear-permissions' and verify re-prompt
          (ecef-clear-permissions)
          (let ((p-rev nil) (val-rev nil))
            (ecef-ewm-pe--run-in-cmdloop
             (list
              (cons 0.05 (lambda ()
                           (ecef-ewm-pe--fire-js buf "window.__cb = 'pending'; 1")
                           (ecef-ewm-pe--click-coords vid cb-xy)))
              (list 'wait #'ecef-ewm-pe--prompt 6.0
                    (lambda ()
                      (setq p-rev (ecef-ewm-pe--prompt))
                      (when p-rev (ecef-ewm-pe--tap-key 21)))) ; y
              (list 'wait (lambda ()
                            (let ((v (ecef-ewm-pe--eval-js buf "window.__cb")))
                              (and (stringp v) (not (equal v "pending")))))
                    6.0
                    (lambda () (setq val-rev (ecef-ewm-pe--eval-js buf "window.__cb"))))
              (list 'wait (lambda () (not (active-minibuffer-window))) 3.0 #'ignore)))
            (ecef-ewm-pe--report
             "ewm-perm-revoke-reprompts"
             (and (stringp p-rev) (equal val-rev "ok:secret-clip-text"))
             (format "ws=%s prompt=%S val=%S" ws p-rev val-rev)))

          ;; 3b. Switching to another Emacs buffer during an active prompt MUST blur
          (ecef-clear-permissions)
          (let ((p-sw nil) (blurs-during nil) (blurs-after nil))
            (ecef-ewm-pe--run-in-cmdloop
             (list
              (cons 0.05 (lambda ()
                           (with-current-buffer buf (ecef-insert-mode))
                           (ecef-ewm-pe--fire-js buf "window.__cb = 'pending'; window.__cb_blurs = 0; 1")
                           (ecef-ewm-pe--click-coords vid cb-xy)))
              (list 'wait #'ecef-ewm-pe--prompt 6.0
                    (lambda ()
                      (setq p-sw (ecef-ewm-pe--prompt)
                            blurs-during (ecef-ewm-pe--eval-js buf "window.__cb_blurs"))
                      (when-let* ((mw (minibuffer-selected-window)))
                        (with-selected-window mw
                          (switch-to-buffer "*scratch*")))))
              (list 'wait (lambda ()
                            (let ((b (ecef-ewm-pe--eval-js buf "window.__cb_blurs")))
                              (and (numberp b) (>= b 1))))
                    4.0
                    (lambda ()
                      (setq blurs-after (ecef-ewm-pe--eval-js buf "window.__cb_blurs"))
                      (when (active-minibuffer-window)
                        (ecef-ewm-pe--tap-chord 29 34)))) ; C-g
              (list 'wait (lambda () (not (active-minibuffer-window))) 3.0
                    (lambda () (switch-to-buffer buf)))))
            (ecef-ewm-pe--report
             "ewm-perm-switch-buffer-blurs"
             (and (stringp p-sw) (eql blurs-during 0) (numberp blurs-after) (>= blurs-after 1))
             (format "ws=%s prompt=%S during=%S after=%S" ws p-sw blurs-during blurs-after)))

          ;; 4. getDisplayMedia on headless Wayland (no ScreenCast portal):
          ;; must reject cleanly with NotAllowedError without opening a prompt.
          (let ((p-dm nil) (val-dm nil))
            (ecef-ewm-pe--run-in-cmdloop
             (list
              (cons 0.05 (lambda () (ecef-ewm-pe--click-coords vid dm-xy)))
              (list 'wait (lambda ()
                            (let ((v (ecef-ewm-pe--eval-js buf "window.__dm")))
                              (and (stringp v) (not (equal v "pending")))))
                    6.0
                    (lambda ()
                      (setq p-dm (ecef-ewm-pe--prompt)
                            val-dm (ecef-ewm-pe--eval-js buf "window.__dm"))
                      (when p-dm (ecef-ewm-pe--tap-chord 29 34)))) ; C-g if unexpected prompt
              (list 'wait (lambda () (not (active-minibuffer-window))) 3.0 #'ignore)))
            (ecef-ewm-pe--report
             "ewm-perm-getdisplaymedia-cancel"
             (and (null p-dm) (not (active-minibuffer-window))
                  (equal val-dm "err:NotAllowedError"))
             (format "ws=%s prompt=%S val=%S" ws p-dm val-dm)))

          ;; 5. Pointer Lock in EWM on localhost: allow, Escape unlock, M-x unlock, C-g unlock
          (let ((p-pl nil) (val-allow nil)
                (esc-unlk nil) (mx-mb nil) (mx-unfoc nil) (mx-unlk nil)
                (cg-lk nil) (cg-unlk nil) (cg-unfoc nil))
            (ecef-ewm-pe--run-in-cmdloop
             (list
              (cons 0.05 (lambda ()
                           (ecef-clear-permissions)
                           (with-current-buffer buf (ecef-insert-mode))
                           (ecef-ewm-pe--fire-js buf "window.__pl = 'pending'; 1")))
              (list 'wait (lambda () (equal (ecef-ewm-pe--eval-js buf "document.hasFocus()") t))
                    3.0
                    (lambda () (ecef-ewm-pe--click-coords vid pl-xy)))
              (list 'wait #'ecef-ewm-pe--prompt 6.0
                    (lambda ()
                      (setq p-pl (ecef-ewm-pe--prompt))
                      (when p-pl (ecef-ewm-pe--tap-key 21)))) ; y
              (list 'wait (lambda ()
                            (let ((v (ecef-ewm-pe--eval-js buf "window.__pl")))
                              (and (stringp v) (not (equal v "pending")))))
                    6.0
                    (lambda ()
                      (setq val-allow (ecef-ewm-pe--eval-js buf "window.__pl"))
                      (when (equal val-allow "locked")
                        (ecef-ewm-pe--tap-key 1)))) ; ESC
              (list 'wait (lambda ()
                            (or (not (equal val-allow "locked"))
                                (equal (ecef-ewm-pe--eval-js buf "window.__pl") "unlocked")))
                    4.0
                    (lambda ()
                      (setq esc-unlk (equal (ecef-ewm-pe--eval-js buf "window.__pl") "unlocked"))
                      (when (equal val-allow "locked")
                        (with-current-buffer buf (ecef-insert-mode))
                        (ecef-ewm-pe--fire-js buf "window.__pl = 'pending'; 1"))))
              (list 'wait (lambda ()
                            (or (not (equal val-allow "locked"))
                                (equal (ecef-ewm-pe--eval-js buf "document.hasFocus()") t)))
                    3.0
                    (lambda ()
                      (when (equal val-allow "locked")
                        (ecef-ewm-pe--click-coords vid pl-xy))))
              (list 'wait (lambda ()
                            (or (not (equal val-allow "locked"))
                                (equal (ecef-ewm-pe--eval-js buf "window.__pl") "locked")))
                    5.0
                    (lambda ()
                      (when (equal val-allow "locked")
                        (ecef-ewm-pe--tap-chord 56 45)))) ; M-x
              (list 'wait (lambda () (or (not (equal val-allow "locked")) (active-minibuffer-window)))
                    4.0
                    (lambda ()
                      (setq mx-mb (and (active-minibuffer-window) t)
                            mx-unfoc (not (buffer-local-value 'ecef--insert buf)))
                      (when (active-minibuffer-window)
                        (ecef-ewm-pe--tap-chord 29 34)))) ; C-g
              (list 'wait (lambda () (not (active-minibuffer-window))) 3.0
                    (lambda ()
                      (setq mx-unlk (equal (ecef-ewm-pe--eval-js buf "window.__pl") "unlocked"))
                      (when (equal val-allow "locked")
                        (with-current-buffer buf (ecef-insert-mode))
                        (ecef-ewm-pe--fire-js buf "window.__pl = 'pending'; 1"))))
              (list 'wait (lambda ()
                            (or (not (equal val-allow "locked"))
                                (equal (ecef-ewm-pe--eval-js buf "document.hasFocus()") t)))
                    3.0
                    (lambda ()
                      (when (equal val-allow "locked")
                        (ecef-ewm-pe--click-coords vid pl-xy))))
              (list 'wait (lambda ()
                            (or (not (equal val-allow "locked"))
                                (equal (ecef-ewm-pe--eval-js buf "window.__pl") "locked")))
                    5.0
                    (lambda ()
                      (setq cg-lk (equal (ecef-ewm-pe--eval-js buf "window.__pl") "locked"))
                      (when cg-lk
                        (ecef-ewm-pe--tap-chord 29 34)))) ; C-g
              (list 'wait (lambda ()
                            (or (not cg-lk)
                                (and (equal (ecef-ewm-pe--eval-js buf "window.__pl") "unlocked")
                                     (not (buffer-local-value 'ecef--insert buf)))))
                    4.0
                    (lambda ()
                      (setq cg-unlk (equal (ecef-ewm-pe--eval-js buf "window.__pl") "unlocked")
                            cg-unfoc (not (buffer-local-value 'ecef--insert buf)))))))
            (ecef-ewm-pe--report
             "ewm-perm-pointer-lock-allowed"
             (and (stringp p-pl) (equal val-allow "locked"))
             (format "ws=%s prompt=%S val=%S" ws p-pl val-allow))
            (ecef-ewm-pe--report
             "ewm-perm-pointer-lock-unlocks"
             (and esc-unlk mx-mb mx-unfoc mx-unlk cg-lk cg-unlk cg-unfoc)
             (format "ws=%s esc=%S mx=(%S,%S,%S) cg=(%S,%S,%S)"
                     ws esc-unlk mx-mb mx-unfoc mx-unlk cg-lk cg-unlk cg-unfoc))))

        ;; 6. Strict CSP sandbox under EWM: scroll, find, caret, copy-selection, hints
        (with-current-buffer buf (ecef-open csp-url))
        (ecef-ewm-pe--wait
         (lambda () (equal (buffer-local-value 'ecef--title buf) "EWM CSP"))
         15.0)
        (ecef-ewm-pe--wait
         (lambda ()
           (let ((h (ecef-ewm-pe--eval-js buf "document.documentElement ? document.documentElement.scrollHeight : 0" 1)))
             (and (numberp h) (> h 2000))))
         6.0)
        (when (buffer-local-value 'ecef--insert buf)
          (with-current-buffer buf (ecef--set-buffer-focus buf nil)))
        (ecef-ewm-pe--pump 0.2)

        ;; Scroll
        (with-current-buffer buf (ecef-scroll-down 3))
        (let ((y-down (ecef-ewm-pe--wait
                       (lambda ()
                         (let ((y (ecef-ewm-pe--eval-js buf "Math.round(window.scrollY)" 1)))
                           (and (numberp y) (> y 0) y)))
                       5.0)))
          (with-current-buffer buf (ecef-scroll-top))
          (let ((y-top (ecef-ewm-pe--wait
                        (lambda ()
                          (let ((y (ecef-ewm-pe--eval-js buf "Math.round(window.scrollY)" 1)))
                            (and (eql y 0) y)))
                        5.0)))
            (ecef-ewm-pe--report
             "ewm-csp-scroll" (and (numberp y-down) (> y-down 0) (eql y-top 0))
             (format "ws=%s down=%S top=%S" ws y-down y-top))))

        ;; Find-in-page count via evdev '/'
        (let ((cnt nil))
          (ecef-ewm-pe--run-in-cmdloop
           (list
            (cons 0.05 (lambda () (ecef-ewm-pe--tap-key 53))) ; /
            (list 'wait (lambda () (active-minibuffer-window)) 4.0
                  (lambda () (ecef-ewm-pe--tap-string "cspneedle")))
            (list 'wait (lambda ()
                          (and (overlayp ecef--isearch-overlay)
                               (string-match-p "/3\\]"
                                               (or (overlay-get ecef--isearch-overlay 'after-string) ""))))
                  5.0
                  (lambda ()
                    (setq cnt (and (overlayp ecef--isearch-overlay)
                                   (overlay-get ecef--isearch-overlay 'after-string)))
                    (ecef-ewm-pe--tap-chord 29 34))) ; C-g
            (list 'wait (lambda () (not (active-minibuffer-window))) 3.0 #'ignore)))
          (ecef-ewm-pe--report
           "ewm-csp-isearch"
           (and (stringp cnt) (string-match-p "\\[[0-9]+/3\\]" cnt))
           (format "ws=%s overlay=%S" ws cnt)))

        ;; Caret yank
        (setq kill-ring nil)
        (let ((yanked nil))
          (ecef-ewm-pe--run-in-cmdloop
           (list
            (cons 0.05 (lambda () (ecef-ewm-pe--tap-key 47))) ; v
            (list 'wait (lambda () (bound-and-true-p ecef-caret--state)) 4.0
                  (lambda () (ecef-ewm-pe--tap-chord 42 47))) ; V
            (cons 0.15 (lambda () (ecef-ewm-pe--tap-key 21))) ; y
            (list 'wait (lambda () (car kill-ring)) 5.0
                  (lambda () (setq yanked (car kill-ring))))))
          (ecef-ewm-pe--report
           "ewm-csp-caret-yank"
           (and (stringp yanked) (> (length yanked) 0))
           (format "ws=%s yanked=%S" ws yanked)))

        ;; Copy-selection (M-w) in isolated world
        (setq kill-ring nil)
        (ecef-ewm-pe--eval-js
         buf
         "(function(){var r=document.createRange();r.selectNodeContents(document.getElementById('top'));var s=window.getSelection();s.removeAllRanges();s.addRange(r);return s.toString();})()"
         1)
        (let ((copied nil))
          (ecef-ewm-pe--run-in-cmdloop
           (list
            (cons 0.05 (lambda () (ecef-ewm-pe--tap-chord 56 17))) ; M-w
            (list 'wait (lambda () (car kill-ring)) 5.0
                  (lambda () (setq copied (car kill-ring))))
            (cons 0.12 #'ignore)))
          (ecef-ewm-pe--report
           "ewm-csp-copy-selection"
           (and (stringp copied) (string-match-p "EWM_CSP_LINE" copied))
           (format "ws=%s copied=%S" ws copied)))

        ;; Link hints (f) -> navigate to /csp-target
        (with-current-buffer buf (ecef-scroll-top))
        (ecef-ewm-pe--wait
         (lambda ()
           (let ((y (ecef-ewm-pe--eval-js buf "Math.round(window.scrollY)" 1)))
             (eql y 0)))
         4.0)
        (let ((lbl nil) (nav-ok nil))
          (ecef-ewm-pe--run-in-cmdloop
           (list
            (cons 0.05 (lambda () (ecef-ewm-pe--tap-key 33))) ; f
            (list 'wait (lambda ()
                          (let ((s (ecef-ewm-pe--eval-js
                                    buf
                                    "(function(){var h=document.querySelector('[ecefhint=hint]');return h?h.textContent:null;})()"
                                    1)))
                            (and (stringp s) (> (length s) 0) (setq lbl s))))
                  5.0
                  (lambda () (when lbl (ecef-ewm-pe--tap-string lbl))))
            (list 'wait (lambda () (equal (buffer-local-value 'ecef--url buf) csp-target))
                  8.0
                  (lambda () (setq nav-ok (equal (buffer-local-value 'ecef--url buf) csp-target))))))
          (ecef-ewm-pe--report
           "ewm-csp-hints-navigate"
           (and (stringp lbl) nav-ok)
           (format "ws=%s lbl=%S url=%S" ws lbl (buffer-local-value 'ecef--url buf))))

        ;; World 0 still sandboxed
        (let ((w0 (ecef-ewm-pe--eval-js buf "1+1" 0)))
          (ecef-ewm-pe--report
           "ewm-csp-page-world-sandboxed" (not (eql w0 2))
           (format "ws=%s world0=%S" ws w0)))

        (kill-buffer buf)))))

(provide 'ewm-perm-edge)
;;; ewm-perm-edge.el ends here
