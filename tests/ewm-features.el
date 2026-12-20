;;; ewm-features.el --- EWM (PGTK & pwayl) parity for downloads, search-submit, and hook/echo hygiene  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Executed inside a live PGTK or pwayl Emacs daemon running real headless
;; EWM via `tests/ewm-features.sh'.  Covers remaining EWM parity gaps:
;; - Hook hygiene at 0 views (before first view & after last closes) and
;;   quiet echo area / *Messages* across load, insert mode, C-g, and nav
;; - Unsolicited popup blocking, form submit window.open(), <form target="_blank">
;; - Attachment PDF download, ecef-download-open, concurrent progress & cancel

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'ecef)
(require 'ecef-hints)
(require 'ecef-caret)

(defvar ecef--host-ready)
(defvar ecef--place-timer)
(defvar ecef--buffers)
(defvar ecef--views)
(defvar ecef--downloads)
(defvar ecef--evt-download)
(defvar ecef--evt-load-state)
(defvar ecef--evt-render-crash)
(defvar ecef--cmd-click)
(defvar ecef-download-directory)
(defvar ecef-download-action-alist)
(defvar ecef-hints--state)
(defvar ecef-caret--state)
(declare-function ecef--send "ecef" (view-id type payload &optional serial flags))
(declare-function ecef-devtools "ecef" (&optional action))
(declare-function ecef-module-stats "ecef-module" (&optional reset))
(declare-function ecef--active-download-indicator "ecef" ())
(declare-function ecef-download-cancel "ecef" (dl-id))
(declare-function ecef-caret-mode "ecef-caret" ())
(declare-function ecef-caret-toggle-visual "ecef-caret" ())
(declare-function ecef-caret-exit "ecef-caret" ())
(declare-function ewm-headless-key "ext:ewm-core" (keycode pressed))

(defvar ecef-ewm-feat--result nil)
(defvar ecef-ewm-feat--fails 0)
(defvar ecef-ewm-feat--events nil)

(defconst ecef-ewm-feat--evdev-table
  '((?a . 30) (?b . 48) (?c . 46) (?d . 32) (?e . 18) (?f . 33) (?g . 34)
    (?h . 35) (?i . 23) (?j . 36) (?k . 37) (?l . 38) (?m . 50) (?n . 49)
    (?o . 24) (?p . 25) (?q . 16) (?r . 19) (?s . 31) (?t . 20) (?u . 22)
    (?v . 47) (?w . 17) (?x . 45) (?y . 21) (?z . 44) (?\s . 57))
  "Map lowercase ASCII characters (and space) to Linux evdev keycodes.")

(defun ecef-ewm-feat--report (name ok &optional detail)
  "Record PASS/FAIL line for check NAME with OK status and optional DETAIL."
  (let ((line (concat (if ok "PASS " "FAIL ") name
                      (if (and detail (not (string-empty-p detail)))
                          (concat " " detail)
                        "")
                      "\n")))
    (unless ok (cl-incf ecef-ewm-feat--fails))
    (when ecef-ewm-feat--result
      (write-region line nil ecef-ewm-feat--result t 'silent))))

(defun ecef-ewm-feat--record-event (type view-id serial data)
  "Record IPC event dispatched through `ecef--dispatch'."
  (push (list (float-time) type view-id serial data) ecef-ewm-feat--events))

(defun ecef-ewm-feat--find-event (type &optional since view-id pred)
  "Find most recent recorded event of TYPE matching SINCE, VIEW-ID, and PRED."
  (cl-loop for ev in ecef-ewm-feat--events
           for (ts et vid _ser data) = ev
           when (and (= et type)
                     (or (null since) (>= ts since))
                     (or (null view-id) (= vid view-id))
                     (or (null pred) (funcall pred data)))
           return ev))

(defun ecef-ewm-feat--wait (pred &optional timeout)
  "Pump Emacs events until PRED returns non-nil or TIMEOUT seconds elapse."
  (let ((deadline (+ (float-time) (or timeout 15.0)))
        (val nil))
    (while (and (not (setq val (funcall pred)))
                (< (float-time) deadline))
      (accept-process-output nil 0.05)
      (redisplay)
      (sleep-for 0.02))
    val))

(defun ecef-ewm-feat--pump (secs)
  "Pump events and redisplay for SECS seconds."
  (let ((deadline (+ (float-time) secs)))
    (while (< (float-time) deadline)
      (accept-process-output nil 0.05)
      (redisplay)
      (sleep-for 0.02))))

(defun ecef-ewm-feat--find-surface-buf (vid)
  "Return the paired `ewm-surface-mode' buffer for view VID, or nil."
  (let ((b (gethash vid ecef--views)))
    (and (buffer-live-p b)
         (with-current-buffer b
           (and (derived-mode-p 'ewm-surface-mode)
                (bound-and-true-p ecef-page-mode)))
         b)))

(defun ecef-ewm-feat--eval-js (buf code &optional world)
  "Synchronously evaluate JS CODE in BUF (WORLD defaults to 0)."
  (let ((done nil) (val nil) (err nil))
    (with-current-buffer buf
      (ecef--eval-js ecef--id code
                    (lambda (v e) (setq val v err e done t))
                    (or world 0)))
    (ecef-ewm-feat--wait (lambda () done) 10.0)
    (if err (cons :js-error err) val)))

(defun ecef-ewm-feat--sel-coords (buf sel)
  "Return (X . Y) float coordinates of element matching SEL in BUF."
  (let ((rect (ecef-ewm-feat--eval-js
               buf
               (format "(function(){var e=document.querySelector(%S);if(!e)return null;var r=e.getBoundingClientRect();return [Math.round(r.left+r.width/2),Math.round(r.top+r.height/2)];})()"
                       sel)
               1)))
    (when (and (listp rect) (= (length rect) 2))
      (cons (float (nth 0 rect)) (float (nth 1 rect))))))

(defun ecef-ewm-feat--tap-key (code &optional hold)
  "Inject Linux evdev key CODE press and release into EWM."
  (ewm-headless-key code t)
  (run-at-time (or hold 0.02) nil (lambda () (ewm-headless-key code nil))))

(defun ecef-ewm-feat--tap-chord (mod code)
  "Inject Linux evdev MOD + CODE chord into EWM."
  (ewm-headless-key mod t)
  (run-at-time 0.02 nil (lambda () (ewm-headless-key code t)))
  (run-at-time 0.05 nil (lambda () (ewm-headless-key code nil)))
  (run-at-time 0.07 nil (lambda () (ewm-headless-key mod nil))))

(defun ecef-ewm-feat--tap-string (str)
  "Type lowercase ASCII characters in STR via `ewm-headless-key'."
  (dotimes (i (length str))
    (when-let* ((code (cdr (assq (aref str i) ecef-ewm-feat--evdev-table))))
      (let ((delay (* 0.04 i)))
        (if (= i 0)
            (ecef-ewm-feat--tap-key code)
          (run-at-time delay nil (lambda () (ecef-ewm-feat--tap-key code))))))))

(defun ecef-ewm-feat--run-in-cmdloop (steps)
  "Run STEPS sequentially inside `recursive-edit'.
Each step is (DELAY . FN) or (wait PRED TIMEOUT FN)."
  (let ((tag (make-symbol "ecef-ewm-feat-loop"))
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

(defun ecef-ewm-feat--window-hooks-p ()
  "Non-nil if any of ecef's global window/frame hooks are installed."
  (or (memq 'ecef--window-state-change window-state-change-functions)
      (memq 'ecef--on-frame-size-change window-size-change-functions)
      (memq 'ecef--delete-frame delete-frame-functions)
      (and (fboundp 'advice-member-p)
           (advice-member-p #'ecef--focus-change 'after-focus-change-function))))

(defun ecef-ewm-feat--messages ()
  "Return non-empty lines currently in `*Messages*'."
  (with-current-buffer "*Messages*"
    (cl-remove-if #'string-empty-p (split-string (buffer-string) "\n"))))

(defun ecef-ewm-feat--hint-for (buf selector)
  "Activate link hint for SELECTOR in BUF using real EWM evdev keys."
  (with-current-buffer buf
    (when (bound-and-true-p ecef--ewm-insert)
      (ecef--set-buffer-focus buf nil)))
  (ecef-ewm-feat--wait
   (lambda () (not (buffer-local-value 'ecef--ewm-insert buf)))
   3.0)
  (let ((label nil))
    (ecef-ewm-feat--run-in-cmdloop
     (list
      (cons 0.05 (lambda () (ecef-ewm-feat--tap-key 33))) ; f
      (list 'wait (lambda () (and ecef-hints--state t)) 5.0
            (lambda ()
              (setq label
                    (ecef-ewm-feat--eval-js
                     buf
                     (format "(function(){
  var el = document.querySelector(%S);
  var er = el ? el.getBoundingClientRect() : null;
  if (!er) return '';
  var best = '', bestD = 1e9;
  document.querySelectorAll('div[style*=\"2147483647\"] > div').forEach(function(l) {
    var r = l.getBoundingClientRect();
    var d = Math.hypot(r.left - er.left, r.top - er.top);
    if (d < bestD) { bestD = d; best = l.textContent.trim(); }
  });
  return best.toLowerCase();
})()" selector)
                     1))
              (when (and (stringp label) (not (string-empty-p label)))
                (ecef-ewm-feat--tap-string label))))
      (list 'wait (lambda () (null ecef-hints--state)) 5.0 #'ignore)))
    label))

(defun ecef-ewm-feat--type-and-enter (text)
  "Type TEXT followed by Enter (evdev 28) inside the EWM command loop."
  (let ((delay (+ 0.08 (* 0.04 (length text)))))
    (ecef-ewm-feat--run-in-cmdloop
     (list
      (cons 0.04 (lambda () (ecef-ewm-feat--tap-string text)))
      (cons delay (lambda () (ecef-ewm-feat--tap-key 28))) ; Enter
      (cons 0.10 #'ignore)))))

(defun ecef-ewm-feat--find-popup (opener-buf)
  "Return a live paired `ewm-surface-mode' buffer distinct from OPENER-BUF."
  (let (found)
    (maphash (lambda (_k b)
               (when (and (not found)
                          (not (eq b opener-buf))
                          (buffer-live-p b)
                          (with-current-buffer b
                            (and (derived-mode-p 'ewm-surface-mode)
                                 (bound-and-true-p ecef-page-mode))))
                 (setq found b)))
             ecef--views)
    found))

(defun ecef-ewm-feat--check-popup (name opener-buf want-substr ws)
  "Wait for popup from OPENER-BUF with WANT-SUBSTR URL, report NAME, and close it."
  (let* ((pop (ecef-ewm-feat--wait
               (lambda () (ecef-ewm-feat--find-popup opener-buf))
               10.0))
         (uri-ok (and pop
                      (ecef-ewm-feat--wait
                       (lambda ()
                         (let ((u (buffer-local-value 'ecef--url pop)))
                           (and (stringp u) (string-search want-substr u))))
                       8.0)))
         (uri (and pop (buffer-local-value 'ecef--url pop)))
         (selected (ecef-ewm-feat--wait
                    (lambda () (eq (window-buffer (selected-window)) pop))
                    4.0)))
    (when (buffer-live-p pop)
      (ecef-ewm-feat--wait
       (lambda () (equal (ecef-ewm-feat--eval-js pop "document.readyState") "complete"))
       6.0))
    (ecef-ewm-feat--report
     name
     (and pop uri-ok selected)
     (format "ws=%s pop=%S selected=%S uri=%S" ws (and pop t) (and selected t) uri))
    (when (buffer-live-p pop)
      (with-current-buffer pop (ecef-close)))
    (ecef-ewm-feat--wait (lambda () (not (buffer-live-p pop))) 6.0)
    (when (buffer-live-p opener-buf)
      (switch-to-buffer opener-buf)
      (ecef-ewm-feat--wait
       (lambda () (eq (window-buffer (selected-window)) opener-buf))
       5.0)
      (ecef-ewm-feat--wait
       (lambda () (eql (ecef-ewm-feat--eval-js opener-buf "1" 1) 1))
       5.0))))

(defun ecef-ewm-feat--dl-find (name)
  "Return the most recent download plist for NAME."
  (cdr (seq-find (lambda (cell) (equal (plist-get (cdr cell) :filename) name))
                 ecef--downloads)))

(defun ecef-ewm-feat--dl-events (since vid dl-id &optional state)
  "Return download events for VID and DL-ID since SINCE, matching STATE."
  (seq-filter (lambda (ev)
                (and (>= (car ev) since)
                     (= (nth 1 ev) ecef--evt-download)
                     (= (nth 2 ev) vid)
                     (let ((d (nth 4 ev)))
                       (and (eql (plist-get d :id) dl-id)
                            (or (null state)
                                (equal (plist-get d :state) state))))))
              ecef-ewm-feat--events))

(defun ecef-ewm-feat-run (out-dir result-file port)
  "Run EWM hook/echo hygiene, search-submit, and download checks."
  (setq ecef-ewm-feat--result result-file
        ecef-ewm-feat--fails 0
        ecef-ewm-feat--events nil)
  (let* ((frame (seq-find (lambda (f) (memq (frame-live-p f) '(pgtk pwayl)))
                          (frame-list)))
         (ws (and frame (frame-live-p frame)))
         (base (format "http://127.0.0.1:%d" port))
         (search-url (concat base "/search.html"))
         (dl-url (concat base "/dl-page.html"))
         (dl-dir (file-name-as-directory (expand-file-name "dl-files" out-dir)))
         (orig-dl-dir ecef-download-directory)
         (orig-dl-alist ecef-download-action-alist))
    (make-directory dl-dir t)
    (when frame (select-frame frame))
    (advice-add 'ecef--dispatch :before #'ecef-ewm-feat--record-event)
    (unwind-protect
        (progn
          ;; 1. 0-view hook hygiene before first view
          (ecef-ewm-feat--report
           "ewm-feat-no-hooks-before-first-view"
           (and (not (ecef-ewm-feat--window-hooks-p))
                (null ecef--place-timer)
                (= (hash-table-count ecef--views) 0)
                (null ecef--buffers))
           (format "ws=%s hooks=%S timer=%S views=%d"
                   ws (ecef-ewm-feat--window-hooks-p) ecef--place-timer
                   (hash-table-count ecef--views)))

          (let* ((msgs0 (ecef-ewm-feat--messages))
                 (_ (message nil))
                 (t0 (float-time))
                 (staging (ecef-new search-url))
                 (vid (buffer-local-value 'ecef--id staging))
                 (buf (ecef-ewm-feat--wait
                       (lambda () (ecef-ewm-feat--find-surface-buf vid))
                       25.0)))
            (ecef-ewm-feat--report "ewm-feat-pair" (buffer-live-p buf)
                                  (format "ws=%s vid=%S" ws vid))
            (when (buffer-live-p buf)
              (switch-to-buffer buf)
              (ecef-ewm-feat--wait
               (lambda () (equal (buffer-local-value 'ecef--title buf) "Search Fixtures"))
               15.0)
              (ecef-ewm-feat--pump 0.25)

              (ecef-ewm-feat--report "ewm-feat-hooks-with-view"
                                    (and (ecef-ewm-feat--window-hooks-p) t)
                                    (format "ws=%s" ws))
              (let ((new-msgs (nthcdr (length msgs0) (ecef-ewm-feat--messages))))
                (ecef-ewm-feat--report
                 "ewm-feat-no-echo-for-routine-events"
                 (and (null (current-message)) (null new-msgs))
                 (format "ws=%s echo=%S new=%S" ws (current-message) new-msgs)))

              ;; 2. Insert mode + real C-g leave echo area & *Messages* quiet
              (setq msgs0 (ecef-ewm-feat--messages))
              (message nil)
              (with-current-buffer buf (ecef-insert-mode))
              (ecef-ewm-feat--wait (lambda () (buffer-local-value 'ecef--ewm-insert buf)) 4.0)
              (ecef-ewm-feat--run-in-cmdloop
               (list
                (cons 0.05 (lambda () (ecef-ewm-feat--tap-chord 29 34))) ; C-g
                (list 'wait (lambda () (not (buffer-local-value 'ecef--ewm-insert buf))) 4.0 #'ignore)))
              (let ((new-msgs (nthcdr (length msgs0) (ecef-ewm-feat--messages))))
                (ecef-ewm-feat--report
                 "ewm-feat-insert-and-cg-quiet"
                 (and (not (buffer-local-value 'ecef--ewm-insert buf))
                      (null (current-message))
                      (null new-msgs))
                 (format "ws=%s ins=%S echo=%S new=%S"
                         ws (buffer-local-value 'ecef--ewm-insert buf)
                         (current-message) new-msgs)))

              ;; 3. Background navigation preserves user echo message
              (let ((notes (get-buffer-create "*ecef-feat-notes*")))
                (set-window-buffer (split-window nil nil 'right) notes)
                (other-window 1)
                (message "user message")
                (with-current-buffer buf
                  (ecef-open (concat search-url "#sec")))
                (ecef-ewm-feat--wait
                 (lambda () (string-suffix-p "#sec" (or (buffer-local-value 'ecef--url buf) "")))
                 5.0)
                (ecef-ewm-feat--report "ewm-feat-nav-echo-preserved"
                                      (equal (current-message) "user message")
                                      (format "ws=%s echo=%S" ws (current-message)))
                (delete-window)
                (kill-buffer notes))
              (switch-to-buffer buf)
              (ecef-ewm-feat--pump 0.2)

              ;; 4. Popup blocker & form submission parity (search-submit)
              (ecef-ewm-feat--wait
               (lambda () (eq (ecef-ewm-feat--eval-js buf "window.unsolicitedTried") t))
               5.0)
              (ecef-ewm-feat--pump 0.3)
              (ecef-ewm-feat--report
               "ewm-feat-unsolicited-popup-blocked"
               (and (= (hash-table-count ecef--views) 1)
                    (= (length ecef--buffers) 1))
               (format "ws=%s views=%d bufs=%d"
                       ws (hash-table-count ecef--views) (length ecef--buffers)))

              ;; 4a. Hint -> Bilibili-style form submit calling window.open() on Enter
              (ecef-ewm-feat--hint-for buf "#bili-inp")
              (ecef-ewm-feat--wait (lambda () (buffer-local-value 'ecef--ewm-insert buf)) 4.0)
              (ecef-ewm-feat--type-and-enter "hintquery")
              (ecef-ewm-feat--check-popup
               "ewm-feat-bili-hint-enter" buf "result.html?src=bili-submit&q=hintquery" ws)

              ;; 4b. Click -> Bilibili-style form submit calling window.open() on Enter
              (ecef-ewm-feat--eval-js buf "document.getElementById('bili-inp').value=''; 1")
              (when-let* ((pt (ecef-ewm-feat--sel-coords buf "#bili-inp")))
                (ecef--send vid ecef--cmd-click (list :x (car pt) :y (cdr pt))))
              (with-current-buffer buf (ecef-insert-mode))
              (ecef-ewm-feat--wait (lambda () (buffer-local-value 'ecef--ewm-insert buf)) 4.0)
              (ecef-ewm-feat--type-and-enter "clickquery")
              (ecef-ewm-feat--check-popup
               "ewm-feat-bili-click-enter" buf "result.html?src=bili-submit&q=clickquery" ws)

              ;; 4c. Click on search icon/button calling window.open()
              (when-let* ((pt (ecef-ewm-feat--sel-coords buf "#bili-btn")))
                (ecef--send vid ecef--cmd-click (list :x (car pt) :y (cdr pt))))
              (ecef-ewm-feat--check-popup
               "ewm-feat-bili-icon-click" buf "result.html?src=bili-click&q=clickquery" ws)

              ;; 4d. Hint click on search icon/button calling window.open()
              (ecef-ewm-feat--hint-for buf "#bili-btn")
              (ecef-ewm-feat--check-popup
               "ewm-feat-bili-icon-hint" buf "result.html?src=bili-click&q=clickquery" ws)

              ;; 4e. Hint -> keydown Enter listener calling window.open()
              (ecef-ewm-feat--hint-for buf "#kd-inp")
              (ecef-ewm-feat--wait (lambda () (buffer-local-value 'ecef--ewm-insert buf)) 4.0)
              (ecef-ewm-feat--type-and-enter "kdtest")
              (ecef-ewm-feat--check-popup
               "ewm-feat-keydown-hint-enter" buf "result.html?src=keydown&q=kdtest" ws)

              ;; 4f. Hint -> keypress and keyup Enter listeners
              (ecef-ewm-feat--hint-for buf "#kp-inp")
              (ecef-ewm-feat--wait (lambda () (buffer-local-value 'ecef--ewm-insert buf)) 4.0)
              (ecef-ewm-feat--type-and-enter "kptest")
              (ecef-ewm-feat--wait
               (lambda ()
                 (and (equal (ecef-ewm-feat--eval-js buf "window.kpFired") "kptest")
                      (equal (ecef-ewm-feat--eval-js buf "window.kuFired") "kptest")))
               5.0)
              (ecef-ewm-feat--report
               "ewm-feat-keypress-enter"
               (equal (ecef-ewm-feat--eval-js buf "window.kpFired") "kptest")
               (format "ws=%s kp=%S" ws (ecef-ewm-feat--eval-js buf "window.kpFired")))
              (ecef-ewm-feat--report
               "ewm-feat-keyup-enter"
               (equal (ecef-ewm-feat--eval-js buf "window.kuFired") "kptest")
               (format "ws=%s ku=%S" ws (ecef-ewm-feat--eval-js buf "window.kuFired")))

              ;; 4g. Hint -> <form target="_blank"> submit on Enter
              (ecef-ewm-feat--hint-for buf "#blank-inp")
              (ecef-ewm-feat--wait (lambda () (buffer-local-value 'ecef--ewm-insert buf)) 4.0)
              (ecef-ewm-feat--type-and-enter "formhint")
              (ecef-ewm-feat--check-popup
               "ewm-feat-form-blank-hint-enter" buf "result.html?q=formhint" ws)

              ;; 4h. Click -> <form target="_blank"> submit on Enter
              (ecef-ewm-feat--eval-js buf "document.getElementById('blank-inp').value=''; 1")
              (when-let* ((pt (ecef-ewm-feat--sel-coords buf "#blank-inp")))
                (ecef--send vid ecef--cmd-click (list :x (car pt) :y (cdr pt))))
              (with-current-buffer buf (ecef-insert-mode))
              (ecef-ewm-feat--wait (lambda () (buffer-local-value 'ecef--ewm-insert buf)) 4.0)
              (ecef-ewm-feat--type-and-enter "formclick")
              (ecef-ewm-feat--check-popup
               "ewm-feat-form-blank-click-enter" buf "result.html?q=formclick" ws)

              (with-current-buffer buf
                (when (bound-and-true-p ecef--ewm-insert)
                  (ecef--set-buffer-focus buf nil)))
              (let ((errs (ecef-ewm-feat--eval-js buf "window.__consoleErrors"))
                    (crashed (ecef-ewm-feat--find-event ecef--evt-render-crash t0)))
                (ecef-ewm-feat--report "ewm-feat-ss-no-console-errors" (null errs)
                                      (format "ws=%s errs=%S" ws errs))
                (ecef-ewm-feat--report "ewm-feat-ss-no-render-crash" (null crashed)
                                      (format "ws=%s crash=%S" ws crashed)))

              ;; 5. Downloads parity (attachment PDF, ecef-download-open, concurrent progress & cancel)
              (setq ecef-download-directory dl-dir
                    ecef-download-action-alist '((".*" . ecef-download-save)))
              (let ((t-dl (float-time)))
                (with-current-buffer buf (ecef-open dl-url))
                (ecef-ewm-feat--wait
                 (lambda ()
                   (and (equal (buffer-local-value 'ecef--title buf) "DLX")
                        (ecef-ewm-feat--find-event ecef--evt-load-state t-dl vid
                                                  (lambda (d) (equal (plist-get d :state) "succeeded")))))
                 10.0))

              ;; 5a. Attachment PDF
              (let ((t1 (float-time)))
                (with-current-buffer buf (ecef-open (concat base "/pdf-attach")))
                (let* ((ev (ecef-ewm-feat--wait
                            (lambda ()
                              (ecef-ewm-feat--find-event ecef--evt-download t1 vid
                                                        (lambda (d) (equal (plist-get d :state) "completed"))))
                            15.0))
                       (path (expand-file-name "statement.pdf" dl-dir))
                       (data (and (file-exists-p path)
                                  (with-temp-buffer
                                    (set-buffer-multibyte nil)
                                    (insert-file-contents-literally path)
                                    (buffer-string))))
                       (cur-url (buffer-local-value 'ecef--url buf)))
                  (ecef-ewm-feat--report
                   "ewm-feat-dl-pdf-attachment"
                   (and ev (stringp data) (string-prefix-p "%PDF-1.4" data)
                        (not (string-suffix-p "/pdf-attach" cur-url)))
                   (format "ws=%s ev=%S url=%S" ws (and ev t) cur-url))))

              ;; 5b. Attachment PDF -> ecef-download-open opens in Emacs
              (setq ecef-download-action-alist '(("\\.pdf\\'" . ecef-download-open)))
              (let ((t2 (float-time)))
                (with-current-buffer buf (ecef-open (concat base "/pdf-attach")))
                (let* ((ev (ecef-ewm-feat--wait
                            (lambda ()
                              (ecef-ewm-feat--find-event ecef--evt-download t2 vid
                                                        (lambda (d) (equal (plist-get d :state) "completed"))))
                            15.0))
                       (path (and ev (plist-get (nth 4 ev) :path)))
                       (pdf-buf (and path
                                     (ecef-ewm-feat--wait (lambda () (find-buffer-visiting path)) 5.0))))
                  (ecef-ewm-feat--report
                   "ewm-feat-dl-pdf-open-in-emacs"
                   (and ev (stringp path) (file-exists-p path) (buffer-live-p pdf-buf))
                   (format "ws=%s ev=%S path=%S buf=%S" ws (and ev t) path pdf-buf))
                  (when (buffer-live-p pdf-buf)
                    (kill-buffer pdf-buf))))
              (setq ecef-download-action-alist '((".*" . ecef-download-save)))
              (switch-to-buffer buf)

              ;; 5c. Concurrent downloads + independent progress + [dl N%] indicator
              (let ((t3 (float-time))
                    (saw-indicator nil)
                    (id1 nil) (id2 nil))
                (ecef-ewm-feat--eval-js buf "document.getElementById('c1').click(); document.getElementById('c2').click(); 1")
                (ecef-ewm-feat--wait
                 (lambda ()
                   (let ((e1 (ecef-ewm-feat--dl-find "conc-one.bin"))
                         (e2 (ecef-ewm-feat--dl-find "conc-two.bin")))
                     (when e1 (setq id1 (plist-get e1 :id)))
                     (when e2 (setq id2 (plist-get e2 :id)))
                     (when (ecef--active-download-indicator)
                       (setq saw-indicator (ecef--active-download-indicator)))
                     (and e1 e2
                          (eq (plist-get e1 :state) 'completed)
                          (eq (plist-get e2 :state) 'completed))))
                 20.0)
                (let* ((e1 (ecef-ewm-feat--dl-find "conc-one.bin"))
                       (e2 (ecef-ewm-feat--dl-find "conc-two.bin"))
                       (p1 (and e1 (plist-get e1 :path)))
                       (p2 (and e2 (plist-get e2 :path)))
                       (sz1 (and p1 (file-exists-p p1) (file-attribute-size (file-attributes p1))))
                       (sz2 (and p2 (file-exists-p p2) (file-attribute-size (file-attributes p2))))
                       (prog1 (and id1 (length (ecef-ewm-feat--dl-events t3 vid id1 "progress"))))
                       (prog2 (and id2 (length (ecef-ewm-feat--dl-events t3 vid id2 "progress"))))
                       (ind-after (ecef--active-download-indicator)))
                  (ecef-ewm-feat--report
                   "ewm-feat-dl-concurrent-progress-and-complete"
                   (and id1 id2 (not (eql id1 id2))
                        (eql sz1 (* 12 256 1024))
                        (eql sz2 (* 16 256 1024))
                        (> prog1 0) (> prog2 0)
                        (stringp saw-indicator)
                        (string-prefix-p "[dl " saw-indicator)
                        (null ind-after))
                   (format "ws=%s ids=%S/%S sz=%S/%S prog=%S/%S ind=%S->%S"
                           ws id1 id2 sz1 sz2 prog1 prog2 saw-indicator ind-after))
                  (ignore-errors (when p1 (delete-file p1)) (when p2 (delete-file p2)))))

              ;; 5d. Cancel one concurrent download while the other completes
              (let ((id-s1 nil))
                (ecef-ewm-feat--eval-js buf "document.getElementById('s1').click(); document.getElementById('s2').click(); 1")
                (ecef-ewm-feat--wait
                 (lambda ()
                   (let ((e1 (ecef-ewm-feat--dl-find "slow-one.bin")))
                     (and e1 (eq (plist-get e1 :state) 'downloading)
                          (> (plist-get e1 :received) 0)
                          (setq id-s1 (plist-get e1 :id)))))
                 10.0)
                (when id-s1
                  (ecef-download-cancel id-s1))
                (let ((done (ecef-ewm-feat--wait
                             (lambda ()
                               (let ((e1 (ecef-ewm-feat--dl-find "slow-one.bin"))
                                     (e2 (ecef-ewm-feat--dl-find "fast-two.bin")))
                                 (and e1 e2
                                      (eq (plist-get e1 :state) 'cancelled)
                                      (eq (plist-get e2 :state) 'completed))))
                             15.0)))
                  (ecef-ewm-feat--report
                   "ewm-feat-dl-concurrent-cancel-one"
                   (not (null done))
                   (format "ws=%s s1=%S f2=%S"
                           ws
                           (plist-get (ecef-ewm-feat--dl-find "slow-one.bin") :state)
                           (plist-get (ecef-ewm-feat--dl-find "fast-two.bin") :state)))))

              ;; 6. Interactive focus/hints/caret compat checks (focus.el, keyboard-coverage.el, caret.el)
              (let ((focus-url (concat base "/focus.html"))
                    (a11y-url (concat base "/a11y.html"))
                    (caret-url (concat base "/caret-basic.html"))
                    (iframe-url (concat base "/caret-iframe.html")))
                ;; 6a. ARIA menu Escape & keyup-driven ARIA modal Escape
                (with-current-buffer buf (ecef-open focus-url))
                (ecef-ewm-feat--wait
                 (lambda () (equal (buffer-local-value 'ecef--title buf) "ECEF EWM Focus"))
                 10.0)
                (ecef-ewm-feat--eval-js
                 buf "var pm=document.getElementById('pmenu');pm.style.display='block';document.getElementById('mitem').focus();1")
                (with-current-buffer buf (ecef-insert-mode))
                (ecef-ewm-feat--wait (lambda () (buffer-local-value 'ecef--ewm-insert buf)) 4.0)
                (ecef-ewm-feat--run-in-cmdloop
                 (list (cons 0.05 (lambda () (ecef-ewm-feat--tap-key 1 0.08)))
                       (list 'wait (lambda () (equal (ecef-ewm-feat--eval-js buf "document.getElementById('pmenu').style.display") "none"))
                             4.0 #'ignore)))
                (ecef-ewm-feat--report
                 "ewm-feat-aria-menu-escape-dismisses"
                 (and (equal (ecef-ewm-feat--eval-js buf "document.getElementById('pmenu').style.display") "none")
                      (buffer-local-value 'ecef--ewm-insert buf))
                 (format "ws=%s disp=%S ins=%S"
                         ws
                         (ecef-ewm-feat--eval-js buf "document.getElementById('pmenu').style.display")
                         (buffer-local-value 'ecef--ewm-insert buf)))
                (ecef-ewm-feat--run-in-cmdloop
                 (list (cons 0.05 (lambda () (ecef-ewm-feat--tap-key 1 0.08)))
                       (list 'wait (lambda () (not (buffer-local-value 'ecef--ewm-insert buf)))
                             4.0 #'ignore)))
                (ecef-ewm-feat--report
                 "ewm-feat-escape-unfocus-after-aria-menu"
                 (not (buffer-local-value 'ecef--ewm-insert buf))
                 (format "ws=%s ins=%S" ws (buffer-local-value 'ecef--ewm-insert buf)))

                ;; Keyup-driven ARIA modal after exiting insert mode via Escape
                (with-current-buffer buf (ecef-insert-mode))
                (ecef-ewm-feat--wait (lambda () (buffer-local-value 'ecef--ewm-insert buf)) 4.0)
                (ecef-ewm-feat--run-in-cmdloop
                 (list (cons 0.05 (lambda () (ecef-ewm-feat--tap-key 1 0.08)))
                       (list 'wait (lambda () (not (buffer-local-value 'ecef--ewm-insert buf)))
                             4.0 #'ignore)))
                (ecef-ewm-feat--eval-js
                 buf "window.escEvents=[];var mk=document.getElementById('modal-keyup');mk.style.display='block';document.getElementById('mkbtn').focus();1")
                (with-current-buffer buf (ecef-insert-mode))
                (ecef-ewm-feat--wait (lambda () (buffer-local-value 'ecef--ewm-insert buf)) 4.0)
                (ecef-ewm-feat--run-in-cmdloop
                 (list (cons 0.08 (lambda () (ecef-ewm-feat--tap-key 1 0.08)))
                       (list 'wait (lambda () (equal (ecef-ewm-feat--eval-js buf "document.getElementById('modal-keyup').style.display") "none"))
                             4.0 #'ignore)
                       (cons 0.05 #'ignore)))
                (let ((disp (ecef-ewm-feat--eval-js buf "document.getElementById('modal-keyup').style.display"))
                      (evs (ecef-ewm-feat--eval-js buf "window.escEvents.join(',')"))
                      (ins (buffer-local-value 'ecef--ewm-insert buf)))
                  (ecef-ewm-feat--report
                   "ewm-feat-aria-modal-keyup-first-escape"
                   (and (equal disp "none") (equal evs "keydown,keyup") ins)
                   (format "ws=%s disp=%S escEvents=%S ins=%S" ws disp evs ins)))
                (ecef-ewm-feat--eval-js buf "document.getElementById('modal-keyup').style.display='none';1")
                (ecef-ewm-feat--run-in-cmdloop
                 (list (cons 0.05 (lambda () (ecef-ewm-feat--tap-key 1 0.08)))
                       (list 'wait (lambda () (not (buffer-local-value 'ecef--ewm-insert buf)))
                             4.0 #'ignore)))
                (ecef-ewm-feat--report
                 "ewm-feat-escape-unfocus-after-keyup-modal"
                 (not (buffer-local-value 'ecef--ewm-insert buf))
                 (format "ws=%s ins=%S" ws (buffer-local-value 'ecef--ewm-insert buf)))

                ;; 6b. opacity:0 phantom hints skipped + contenteditable caret/typing
                (with-current-buffer buf (ecef-open a11y-url))
                (ecef-ewm-feat--wait
                 (lambda () (equal (buffer-local-value 'ecef--title buf) "ECEF EWM A11y"))
                 10.0)
                (let ((nhints 0) (ghost-hit t))
                  (ecef-ewm-feat--run-in-cmdloop
                   (list (cons 0.05 (lambda () (ecef-ewm-feat--tap-key 33))) ; f
                         (list 'wait (lambda () (and ecef-hints--state t)) 4.0
                               (lambda ()
                                 (setq nhints (ecef-ewm-feat--eval-js buf "document.querySelectorAll('[ecefhint=hint]').length" 1)
                                       ghost-hit (ecef-ewm-feat--eval-js buf "(function(){
                                         var g=document.getElementById('ghost').getBoundingClientRect(),hit=false;
                                         document.querySelectorAll('[ecefhint=hint]').forEach(function(l){
                                           var r=l.getBoundingClientRect();
                                           if(Math.abs(r.left-g.left)<6 && Math.abs(r.top-g.top)<6) hit=true;
                                         });
                                         return hit;
                                       })()" 0))
                                 (ecef-ewm-feat--tap-key 1)))
                         (list 'wait (lambda () (null ecef-hints--state)) 4.0 #'ignore)))
                  (ecef-ewm-feat--report
                   "ewm-feat-opacity-zero-skipped"
                   (and (eql nhints 2) (null ghost-hit))
                   (format "ws=%s n=%S ghost=%S" ws nhints ghost-hit)))
                (ecef-ewm-feat--hint-for buf "#ced")
                (ecef-ewm-feat--wait (lambda () (buffer-local-value 'ecef--ewm-insert buf)) 4.0)
                (let ((ins-ced (and (buffer-local-value 'ecef--ewm-insert buf)
                                    (equal (ecef-ewm-feat--eval-js buf "document.activeElement.id") "ced"))))
                  (ecef-ewm-feat--run-in-cmdloop
                   (list (cons 0.04 (lambda () (ecef-ewm-feat--tap-string " end")))
                         (list 'wait (lambda () (equal (ecef-ewm-feat--eval-js buf "document.getElementById('ced').textContent") "Texto inicial end"))
                               4.0 #'ignore)
                         (cons 0.04 (lambda () (ecef-ewm-feat--tap-key 1 0.08)))
                         (list 'wait (lambda () (not (buffer-local-value 'ecef--ewm-insert buf)))
                               4.0 #'ignore)))
                  (ecef-ewm-feat--report
                   "ewm-feat-contenteditable-caret-end"
                   (and ins-ced
                        (equal (ecef-ewm-feat--eval-js buf "document.getElementById('ced').textContent")
                               "Texto inicial end"))
                   (format "ws=%s insCed=%S text=%S" ws ins-ced
                           (ecef-ewm-feat--eval-js buf "document.getElementById('ced').textContent"))))

                ;; 6c. Rapid v -> v caret toggle race + same-origin <iframe> caret
                (with-current-buffer buf (ecef-open caret-url))
                (ecef-ewm-feat--wait
                 (lambda () (equal (buffer-local-value 'ecef--title buf) "CARET basic"))
                 10.0)
                (ecef-ewm-feat--eval-js buf "getSelection().removeAllRanges(); 1")
                (with-current-buffer buf
                  (ecef-caret-mode)
                  (ecef-caret-toggle-visual))
                (let* ((bg-js "(function(){var e=document.querySelector('[data-ecef-caret]');return e?getComputedStyle(e).backgroundColor:''})()")
                       (vis-ok (ecef-ewm-feat--wait
                                (lambda ()
                                  (and ecef-caret--state
                                       (not (plist-get ecef-caret--state :starting))
                                       (eq (plist-get ecef-caret--state :mode) 'visual)
                                       (equal (buffer-local-value 'ecef--caret-lighter buf) " [visual]")
                                       (equal (ecef-ewm-feat--eval-js buf bg-js 1) "rgb(30, 136, 229)")))
                                4.0)))
                  (ecef-ewm-feat--report
                   "ewm-feat-caret-inflight-vv-visual"
                   (not (null vis-ok))
                   (format "ws=%s state=%S lighter=%S"
                           ws (and ecef-caret--state (list (plist-get ecef-caret--state :mode)
                                                          (plist-get ecef-caret--state :starting)))
                           (buffer-local-value 'ecef--caret-lighter buf))))
                (setq kill-ring nil)
                (ecef-ewm-feat--run-in-cmdloop
                 (list (cons 0.03 (lambda () (ecef-ewm-feat--tap-key 17))) ; w
                       (cons 0.08 (lambda () (ecef-ewm-feat--tap-key 21))) ; y
                       (list 'wait (lambda () (and (stringp (car kill-ring)) (null ecef-caret--state)))
                             4.0 #'ignore)))
                (ecef-ewm-feat--report
                 "ewm-feat-caret-inflight-vv-yank"
                 (and (stringp (car kill-ring)) (> (length (car kill-ring)) 0)
                      (null ecef-caret--state))
                 (format "ws=%s kill=%S" ws (car kill-ring)))

                (let ((vv-ok t) (vv-fail ""))
                  (dotimes (i 5)
                    (when vv-ok
                      (ecef-ewm-feat--eval-js buf "getSelection().removeAllRanges(); 1")
                      (ecef-ewm-feat--run-in-cmdloop
                       (list (cons 0.02 (lambda () (ecef-ewm-feat--tap-key 47))) ; v
                             (cons 0.04 (lambda () (ecef-ewm-feat--tap-key 47))) ; v
                             (list 'wait (lambda ()
                                           (and ecef-caret--state
                                                (not (plist-get ecef-caret--state :starting))
                                                (eq (plist-get ecef-caret--state :mode) 'visual)))
                                   4.0 #'ignore)))
                      (if (not (and ecef-caret--state
                                    (not (plist-get ecef-caret--state :starting))
                                    (eq (plist-get ecef-caret--state :mode) 'visual)
                                    (equal (buffer-local-value 'ecef--caret-lighter buf) " [visual]")))
                          (setq vv-ok nil
                                vv-fail (format "iter=%d mode=%S lighter=%S" i
                                                (and ecef-caret--state (plist-get ecef-caret--state :mode))
                                                (buffer-local-value 'ecef--caret-lighter buf)))
                        (let ((sel-after-w ""))
                          (ecef-ewm-feat--run-in-cmdloop
                           (list (cons 0.03 (lambda () (ecef-ewm-feat--tap-key 17))) ; w
                                 (list 'wait (lambda () (> (length (or (ecef-ewm-feat--eval-js buf "window.getSelection().toString()") "")) 0))
                                       4.0
                                       (lambda ()
                                         (setq sel-after-w (or (ecef-ewm-feat--eval-js buf "window.getSelection().toString()") ""))))
                                 (cons 0.03 (lambda () (ecef-ewm-feat--tap-key 1 0.06))) ; Escape
                                 (list 'wait (lambda () (null ecef-caret--state)) 4.0 #'ignore)))
                          (when (or ecef-caret--state (= (length sel-after-w) 0))
                            (setq vv-ok nil
                                  vv-fail (format "iter=%d state=%S sel=%S" i
                                                  ecef-caret--state sel-after-w)))))))
                  (ecef-ewm-feat--report "ewm-feat-caret-rapid-vv-5x" vv-ok
                                        (format "ws=%s %s" ws vv-fail)))

                ;; Same-origin <iframe> caret fallback & yank
                (with-current-buffer buf (ecef-open iframe-url))
                (ecef-ewm-feat--wait
                 (lambda ()
                   (and (equal (buffer-local-value 'ecef--title buf) "CARET iframe")
                        (ecef-ewm-feat--eval-js
                         buf "Boolean(document.getElementById('fr') && document.getElementById('fr').contentDocument && document.getElementById('fr').contentDocument.getElementById('fp'))")))
                 10.0)
                (ecef-ewm-feat--run-in-cmdloop
                 (list (cons 0.04 (lambda () (ecef-ewm-feat--tap-key 47))) ; v
                       (list 'wait (lambda ()
                                     (and ecef-caret--state
                                          (not (plist-get ecef-caret--state :starting))
                                          (equal (ecef-ewm-feat--eval-js buf "document.querySelectorAll('[data-ecef-caret]').length" 1) 1)))
                             4.0 #'ignore)))
                (ecef-ewm-feat--report
                 "ewm-feat-caret-iframe-enter"
                 (and ecef-caret--state
                      (not (plist-get ecef-caret--state :starting))
                      (equal (buffer-local-value 'ecef--caret-lighter buf) " [caret]")
                      (equal (ecef-ewm-feat--eval-js buf "document.querySelectorAll('[data-ecef-caret]').length" 1) 1))
                 (format "ws=%s state=%S el=%S" ws (and ecef-caret--state t)
                         (ecef-ewm-feat--eval-js buf "document.querySelectorAll('[data-ecef-caret]').length" 1)))
                (ecef-ewm-feat--eval-js
                 buf "var f=document.getElementById('fr'),p=f.contentDocument.getElementById('fp').firstChild;f.contentWindow.getSelection().collapse(p,0);1")
                (setq kill-ring nil)
                (ecef-ewm-feat--run-in-cmdloop
                 (list (cons 0.03 (lambda () (ecef-ewm-feat--tap-key 47))) ; v
                       (cons 0.06 (lambda () (ecef-ewm-feat--tap-key 17))) ; w
                       (list 'wait (lambda ()
                                     (equal (ecef-ewm-feat--eval-js buf "document.getElementById('fr').contentWindow.getSelection().toString()") "iframe"))
                             4.0 #'ignore)
                       (cons 0.03 (lambda () (ecef-ewm-feat--tap-key 21))) ; y
                       (list 'wait (lambda () (and (equal (car kill-ring) "iframe") (null ecef-caret--state)))
                             4.0 #'ignore)))
                (ecef-ewm-feat--report
                 "ewm-feat-caret-iframe-yank"
                 (and (equal (car kill-ring) "iframe")
                      (null ecef-caret--state)
                      (equal (ecef-ewm-feat--eval-js buf "document.querySelectorAll('[data-ecef-caret]').length" 1) 0))
                 (format "ws=%s kill=%S state=%S" ws (car kill-ring) ecef-caret--state)))

              ;; 6b. EWM dialog popup (`width=400,height=300') opens via `display-buffer' without replacing opener
              (let ((dlg-url (concat base "/dl-page.html")))
                (ecef-ewm-feat--eval-js
                 buf (format "var b=document.createElement('button');b.id='ecef-dlg-btn';b.style.cssText='position:fixed;left:4px;top:4px;width:90px;height:36px;z-index:99999';b.onclick=function(){window.open(%S,'_blank','width=400,height=300');};document.body.appendChild(b);1" dlg-url))
                (ecef--send (buffer-local-value 'ecef--id buf) ecef--cmd-click (list :x 40.0 :y 20.0))
                (let* ((dlg (ecef-ewm-feat--wait
                             (lambda () (ecef-ewm-feat--find-popup buf))
                             10.0))
                       (both-vis (and dlg
                                      (ecef-ewm-feat--wait
                                       (lambda ()
                                         (let ((ow (get-buffer-window buf 'visible))
                                               (cw (get-buffer-window dlg 'visible)))
                                           (and ow cw (not (eq ow cw)))))
                                       6.0))))
                  (ecef-ewm-feat--report
                   "ewm-feat-dialog-popup-keeps-opener"
                   (and (buffer-live-p dlg) both-vis)
                   (format "ws=%s dlg=%S ow=%S cw=%S"
                           ws (and dlg t)
                           (get-buffer-window buf 'visible)
                           (and dlg (get-buffer-window dlg 'visible))))
                  (when (buffer-live-p dlg)
                    (with-current-buffer dlg (ecef-close)))
                  (ecef-ewm-feat--wait (lambda () (not (buffer-live-p dlg))) 6.0)
                  (delete-other-windows)))

              ;; 6c. `ecef-devtools' on EWM Wayland must not crash `ecef-host'
              ;; (Chrome runtime style required for DevTools popups) and main
              ;; view must continue evaluating JS after closing DevTools.
              (let* ((st0 (and (fboundp 'ecef-module-stats) (ecef-module-stats)))
                     (pid0 (plist-get st0 :host-pid))
                     (rst0 (or (plist-get st0 :restarts) 0)))
                (with-current-buffer buf (ecef-devtools))
                (let* ((dt-buf (ecef-ewm-feat--wait
                                (lambda ()
                                  (seq-find (lambda (b)
                                              (and (buffer-live-p b)
                                                   (string-prefix-p "*ecef-devtools*" (buffer-name b))))
                                            (buffer-list)))
                                6.0))
                       (st1 (and (fboundp 'ecef-module-stats) (ecef-module-stats)))
                       (pid1 (plist-get st1 :host-pid))
                       (rst1 (or (plist-get st1 :restarts) 0)))
                  (ecef-ewm-feat--report
                   "ewm-feat-devtools-open-no-crash"
                   (and ecef--host-ready
                        (buffer-live-p dt-buf)
                        (integerp pid0) (> pid0 0)
                        (eql pid1 pid0)
                        (= rst0 0) (= rst1 0))
                   (format "ws=%s ready=%S dt-buf=%S pid=%S->%S restarts=%d->%d"
                           ws ecef--host-ready (and (buffer-live-p dt-buf) (buffer-name dt-buf))
                           pid0 pid1 rst0 rst1)))
                (when (buffer-live-p buf)
                  (with-current-buffer buf (ecef-devtools)))
                (ecef-ewm-feat--pump 0.6)
                (let* ((st2 (and (fboundp 'ecef-module-stats) (ecef-module-stats)))
                       (pid2 (plist-get st2 :host-pid))
                       (rst2 (or (plist-get st2 :restarts) 0))
                       (js-val (and (buffer-live-p buf)
                                    (ecef-ewm-feat--eval-js buf "1 + 41"))))
                  (ecef-ewm-feat--report
                   "ewm-feat-devtools-close-and-js"
                   (and ecef--host-ready
                        (eql pid2 pid0)
                        (= rst2 0)
                        (equal js-val 42))
                   (format "ws=%s ready=%S pid=%S->%S restarts=%d js=%S"
                           ws ecef--host-ready pid0 pid2 rst2 js-val)))
                (delete-other-windows))

              ;; 6b. Link hints on blur-sensitive dropdown menu (role="menu"/"menuitem")
              ;;     Verify hint-focus hold prevents window.blur from closing the menu
              ;;     before ECEF_CMD_CLICK lands, and EWM restores layout after exit.
              (let* ((blur-file (expand-file-name "blur-menu.html" out-dir))
                     (blur-url (concat "file://" blur-file)))
                (with-temp-file blur-file
                  (insert "<!doctype html><html><head><meta charset='utf-8'><title>BlurMenu</title></head>"
                          "<body style='margin:24px;font:16px sans-serif'>"
                          "<button id='open-menu'>New meeting</button>"
                          "<div id='menu' role='menu' style='display:none;margin-top:12px;padding:8px;border:1px solid #333'>"
                          "<button id='mi-instant' role='menuitem'>Start an instant meeting</button>"
                          "</div>"
                          "<script>"
                          "window.__menuBlurs = 0; window.__menuClicked = 0;"
                          "var m = document.getElementById('menu');"
                          "document.getElementById('open-menu').addEventListener('click', function(){ m.style.display='block'; });"
                          "window.addEventListener('blur', function(){ if (m.style.display==='block') { window.__menuBlurs++; m.style.display='none'; } });"
                          "document.getElementById('mi-instant').addEventListener('click', function(){ window.__menuClicked++; });"
                          "</script></body></html>"))
                (let ((t-bm (float-time)))
                  (with-current-buffer buf (ecef-open blur-url))
                  (ecef-ewm-feat--wait
                   (lambda ()
                     (and (equal (buffer-local-value 'ecef--title buf) "BlurMenu")
                          (ecef-ewm-feat--find-event ecef--evt-load-state t-bm vid
                                                    (lambda (d) (equal (plist-get d :state) "succeeded")))))
                   10.0)
                  (ecef-ewm-feat--eval-js buf "document.getElementById('open-menu').click(); 1")
                  (ecef-ewm-feat--wait
                   (lambda () (equal (ecef-ewm-feat--eval-js buf "getComputedStyle(document.getElementById('menu')).display") "block"))
                   4.0)
                  (let* ((res (ecef-ewm-feat--hint-for buf "#mi-instant"))
                         (clicked (ecef-ewm-feat--wait
                                   (lambda () (eql (ecef-ewm-feat--eval-js buf "window.__menuClicked") 1))
                                   5.0))
                         (blurs (ecef-ewm-feat--eval-js buf "window.__menuBlurs")))
                    (ecef-ewm-feat--report
                     "ewm-feat-hints-blur-sensitive-menu"
                     (and res clicked (eql blurs 0))
                     (format "ws=%s hint=%S clicked=%S blurs=%S" ws res clicked blurs)))))

              ;; 7. Close all views -> verify global hooks & timer removed at 0 views
              (dolist (b (copy-sequence ecef--buffers))
                (when (buffer-live-p b)
                  (with-current-buffer b (ecef-close))))
              (let ((clean (ecef-ewm-feat--wait
                            (lambda ()
                              (and (not (ecef-ewm-feat--window-hooks-p))
                                   (null ecef--place-timer)
                                   (= (hash-table-count ecef--views) 0)
                                   (null ecef--buffers)))
                            8.0)))
                (ecef-ewm-feat--report
                 "ewm-feat-no-hooks-after-last-view"
                 (not (null clean))
                 (format "ws=%s hooks=%S timer=%S views=%d bufs=%S"
                         ws (ecef-ewm-feat--window-hooks-p) ecef--place-timer
                         (hash-table-count ecef--views) ecef--buffers))))))
      (advice-remove 'ecef--dispatch #'ecef-ewm-feat--record-event)
      (setq ecef-download-directory orig-dl-dir
            ecef-download-action-alist orig-dl-alist)))
  (= ecef-ewm-feat--fails 0))

(provide 'ewm-features)
;;; ewm-features.el ends here
