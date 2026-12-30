;;; ewm-real.el --- Real EWM end-to-end test for ecef (PGTK and pwayl) -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ecef contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Executed inside a live PGTK or pwayl (native Wayland) Emacs session
;; running real headless EWM via `tests/ewm-real.sh'.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'ecef)
(require 'ecef-hints)
(require 'ecef-caret)
(require 'ecef-report)

(declare-function ewm-get-focused-id "ext:ewm-core" ())
(declare-function ewm-headless-key "ext:ewm-core" (keycode pressed))
(declare-function ewm-headless-screenshot "ext:ewm-core" (path))
(declare-function ewm-keyboard-capture-active-module "ext:ewm-core" ())

(defvar ecef-ewm-real--result nil)
(defvar ecef-ewm-real--fails 0)

(defun ecef-ewm-real--report (name ok &optional detail)
  "Record PASS/FAIL line for check NAME with OK status and optional DETAIL."
  (let ((line (concat (if ok "PASS " "FAIL ") name
                      (if (and detail (not (string-empty-p detail)))
                          (concat " " detail)
                        "")
                      "\n")))
    (unless ok (cl-incf ecef-ewm-real--fails))
    (when ecef-ewm-real--result
      (write-region line nil ecef-ewm-real--result t 'silent))))

(defun ecef-ewm-real--wait (pred &optional timeout)
  "Pump Emacs events until PRED returns non-nil or TIMEOUT seconds elapse."
  (let ((deadline (+ (float-time) (or timeout 20.0)))
        (val nil))
    (while (and (not (setq val (funcall pred)))
                (< (float-time) deadline))
      (accept-process-output nil 0.05)
      (redisplay)
      (sleep-for 0.02))
    val))

(defun ecef-ewm-real--pump (secs)
  "Pump Emacs events and redisplay for SECS seconds."
  (let ((deadline (+ (float-time) secs)))
    (while (< (float-time) deadline)
      (accept-process-output nil 0.05)
      (redisplay)
      (sleep-for 0.02))))

(defun ecef-ewm-real--ppm-pixel-rgb (path x-frac y-frac)
  "Return (R G B) at (X-FRAC, Y-FRAC) in binary P6 PPM file PATH, or nil."
  (when (file-readable-p path)
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert-file-contents-literally path)
      (goto-char (point-min))
      (when (looking-at
             "P6[ \t\n\r]+\\([0-9]+\\)[ \t\n\r]+\\([0-9]+\\)[ \t\n\r]+\\([0-9]+\\)[ \t\n\r]")
        (let* ((w (string-to-number (match-string 1)))
               (h (string-to-number (match-string 2)))
               (x (max 0 (min (1- w) (floor (* x-frac w)))))
               (y (max 0 (min (1- h) (floor (* y-frac h)))))
               (hdr-end (match-end 0))
               (idx (+ hdr-end (* 3 (+ (* y w) x)))))
          (when (and (> w 0) (> h 0) (<= (+ idx 3) (point-max)))
            (list (char-after idx)
                  (char-after (+ idx 1))
                  (char-after (+ idx 2)))))))))

(defun ecef-ewm-real--ppm-center-rgb (path)
  "Return (R G B) of the center pixel in binary P6 PPM file PATH, or nil."
  (ecef-ewm-real--ppm-pixel-rgb path 0.5 0.5))

(defun ecef-ewm-real--archive-member (archive file)
  "Return raw contents of FILE inside tar.gz ARCHIVE, or nil."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (and (eq 0 (call-process "tar" nil t nil "-xOzf" archive
                             (concat (file-name-base (file-name-base archive))
                                     "/" file)))
         (buffer-string))))

(defun ecef-ewm-real--find-surface-buf (vid)
  "Return the live `ewm-surface-mode' buffer paired to view VID, or nil."
  (let ((b (gethash vid ecef--views)))
    (and (buffer-live-p b)
         (with-current-buffer b
           (and (derived-mode-p 'ewm-surface-mode)
                (bound-and-true-p ecef-page-mode)))
         b)))

(defun ecef-ewm-real--eval-js (buf code &optional world)
  "Synchronously evaluate JS CODE in BUF (WORLD defaults to 0)."
  (let ((done nil) (val nil) (err nil))
    (with-current-buffer buf
      (ecef--eval-js ecef--id code
                    (lambda (v e) (setq val v err e done t))
                    (or world 0)))
    (ecef-ewm-real--wait (lambda () done) 10.0)
    (if err (cons :js-error err) val)))

(defun ecef-ewm-real--tap-key (code)
  "Inject Linux evdev key CODE press and release into EWM."
  (ewm-headless-key code t)
  (ewm-headless-key code nil))

(defun ecef-ewm-real--tap-chord (mod code)
  "Inject Linux evdev MOD + CODE chord into EWM."
  (ewm-headless-key mod t)
  (ewm-headless-key code t)
  (ewm-headless-key code nil)
  (ewm-headless-key mod nil))

(defun ecef-ewm-real--tap-text (text)
  "Inject ASCII TEXT via evdev keycodes into EWM."
  (let ((tbl '((?1 . 2) (?2 . 3) (?3 . 4) (?4 . 5) (?5 . 6)
               (?6 . 7) (?7 . 8) (?8 . 9) (?9 . 10) (?0 . 11)
               (?- . 12) (?. . 52) (?/ . 53) (?q . 16) (?w . 17)
               (?e . 18) (?r . 19) (?t . 20) (?y . 21) (?u . 22)
               (?i . 23) (?o . 24) (?p . 25) (?a . 30) (?s . 31)
               (?d . 32) (?f . 33) (?g . 34) (?h . 35) (?j . 36)
               (?k . 37) (?l . 38) (?z . 44) (?x . 45) (?c . 46)
               (?v . 47) (?b . 48) (?n . 49) (?m . 50))))
    (seq-doseq (ch text)
      (cond
       ((eql ch ?_) (ecef-ewm-real--tap-chord 42 12))
       ((and (>= ch ?A) (<= ch ?Z))
        (when-let* ((kc (alist-get (downcase ch) tbl)))
          (ecef-ewm-real--tap-chord 42 kc)))
       (t (when-let* ((kc (alist-get ch tbl)))
            (ecef-ewm-real--tap-key kc)))))))

(defun ecef-ewm-real--elem-center (buf selector)
  "Return (X . Y) center coordinates of DOM SELECTOR in BUF, or nil."
  (let ((pt (ecef-ewm-real--eval-js
             buf
             (format "(function(){var e=document.querySelector(%S);if(!e)return null;var r=e.getBoundingClientRect();return [Math.round(r.left+r.width/2),Math.round(r.top+r.height/2)];})()"
                     selector))))
    (when (and (listp pt) (= (length pt) 2))
      (cons (float (nth 0 pt)) (float (nth 1 pt))))))

(defun ecef-ewm-real--run-in-cmdloop (steps)
  "Run STEPS sequentially inside `recursive-edit'.
Each step is (DELAY . FN) or (wait PRED TIMEOUT FN)."
  (let ((tag (make-symbol "ecef-ewm-cmdloop"))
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

(defun ecef-ewm-real--url-sibling (url file)
  "Return URL with its final path component replaced by FILE."
  (replace-regexp-in-string "/[^/]*\\'" (concat "/" file) url))

(defun ecef-ewm-real-run (out-dir result-file url &optional video-url tls-url)
  "Run the real-EWM test suite against URL in OUT-DIR, writing to RESULT-FILE.
Optional VIDEO-URL and TLS-URL point to local hermetic video and TLS fixtures."
  (setq ecef-ewm-real--result result-file
        ecef-ewm-real--fails 0)
  (let* ((frame (seq-find (lambda (f) (memq (frame-live-p f) '(pgtk pwayl)))
                          (frame-list)))
         (ws (and frame (frame-live-p frame))))
    (when frame
      (select-frame frame))
    ;; 1. Backend & EWM detection
    (ecef-ewm-real--report
     "ewm-backend"
     (and (bound-and-true-p ewm-mode)
          (memq ws '(pgtk pwayl))
          (ecef--ewm-p)
          (ecef--toplevel-p))
     (format "ws=%s ewm-mode=%s" ws (bound-and-true-p ewm-mode)))

    ;; 2. Create view and verify pairing into ewm-surface-mode
    (let* ((staging (ecef-new url))
           (vid (buffer-local-value 'ecef--id staging))
           (buf (ecef-ewm-real--wait
                 (lambda () (ecef-ewm-real--find-surface-buf vid))
                 25.0)))
      (ecef-ewm-real--report
       "ewm-view-pair"
       (and (buffer-live-p buf)
            (not (buffer-live-p staging))
            (buffer-local-value 'ecef--toplevel buf))
       (format "vid=%s buf=%s staging-gone=%s"
               vid (and buf (buffer-name buf)) (not (buffer-live-p staging))))

      (when (buffer-live-p buf)
        (switch-to-buffer buf)

        ;; 3. Page load + title + buffer rename
        (let ((title (ecef-ewm-real--wait
                      (lambda ()
                        (let ((ti (buffer-local-value 'ecef--title buf)))
                          (and (equal ti "Ecef EWM Home") ti)))
                      25.0)))
          (ecef-ewm-real--report
           "ewm-page-load"
           (and (equal title "Ecef EWM Home")
                (string-prefix-p "*ecef: Ecef EWM Home*" (buffer-name buf)))
           (format "title=%S buf=%s" title (buffer-name buf))))

        ;; 4. Scroll down with j and verify scrollY > 0
        (with-current-buffer buf
          (ecef-scroll-down))
        (sleep-for 0.3)
        (let ((sy nil))
          (with-current-buffer buf
            (ecef--eval-js vid "window.scrollY" (lambda (v _e) (setq sy v))))
          (ecef-ewm-real--wait (lambda () (and (numberp sy) (> sy 0))) 10.0)
          (ecef-ewm-real--report
           "ewm-scroll"
           (and (numberp sy) (> sy 0))
           (format "scrollY=%S" sy)))

        ;; 5. Insert mode & EWM intercept key specs
        (with-current-buffer buf
          (ecef-insert-mode)
          (let* ((in-ins (and ecef--insert ecef--ewm-insert))
                 (ins-specs (ecef--ewm-buffer-specs))
                 (ins-ok (and in-ins (> (length ins-specs) 0) (< (length ins-specs) 10))))
            (ecef--ewm-exit-insert)
            (let* ((out-ins (and (not ecef--insert) (not ecef--ewm-insert)))
                   (norm-specs (ecef--ewm-buffer-specs))
                   (norm-ok (and out-ins (> (length norm-specs) 30))))
              (ecef-ewm-real--report
               "ewm-insert-intercept"
               (and ins-ok norm-ok)
               (format "ins=%s(n=%d) norm=%s(n=%d)"
                       ins-ok (length ins-specs) norm-ok (length norm-specs))))))

        ;; 6. Link hints with EWM transient-map interception
        (with-current-buffer buf
          (ecef-scroll-top))
        (sleep-for 0.2)
        (let ((tmap-ok nil))
          (with-current-buffer buf
            (ecef-hints)
            (ecef-ewm-real--wait (lambda () (and ecef-hints--state t)) 5.0)
            (setq tmap-ok (and (consp (ecef--ewm-active-transient-maps)) t))
            (sleep-for 0.3)
            (let ((last-command-event ?a))
              (ecef-hints-key)))
          (let ((target (ecef-ewm-real--wait
                         (lambda ()
                           (let ((ti (buffer-local-value 'ecef--title buf)))
                             (and (equal ti "Ecef EWM Target") ti)))
                         15.0)))
            (ecef-ewm-real--report
             "ewm-hints"
             (and tmap-ok (equal target "Ecef EWM Target"))
             (format "tmap=%s target=%S" tmap-ok target))))

        ;; 6b. Multi-key prefix sequences via real evdev keys (z i, z o, y y)
        ;;     while Wayland keyboard focus is on the browser surface.
        ;;     Run inside `recursive-edit' so Emacs's real command loop processes
        ;;     both EWM `intercepted-command' events and Wayland key events.
        (when (fboundp 'ewm-headless-key)
          (with-current-buffer buf
            (ecef-zoom-reset)
            (setq kill-ring nil)
            (let ((z-in nil)
                  (z-out nil)
                  (copied nil)
                  (send-key (lambda (code)
                              (ewm-headless-key code t)
                              (run-at-time 0.03 nil
                                           (lambda () (ewm-headless-key code nil))))))
              (dolist (step
                       (list (cons 0.10 (lambda () (funcall send-key 44))) ; z
                             (cons 0.25 (lambda () (funcall send-key 23))) ; i
                             (cons 0.50 (lambda ()
                                          (when (buffer-live-p buf)
                                            (setq z-in (buffer-local-value 'ecef--zoom buf)))))
                             (cons 0.60 (lambda () (funcall send-key 44))) ; z
                             (cons 0.75 (lambda () (funcall send-key 24))) ; o
                             (cons 1.00 (lambda ()
                                          (when (buffer-live-p buf)
                                            (setq z-out (buffer-local-value 'ecef--zoom buf)))))
                             (cons 1.10 (lambda () (funcall send-key 21))) ; y
                             (cons 1.25 (lambda () (funcall send-key 21))) ; y
                             (cons 1.50 (lambda ()
                                          (setq copied (car kill-ring))
                                          (exit-recursive-edit)))))
                (run-at-time (car step) nil (cdr step)))
              (recursive-edit)
              (ecef-ewm-real--report
               "ewm-prefix-keys"
               (and (numberp z-in) (> z-in 1.01)
                    (numberp z-out) (< (abs (- z-out 1.0)) 0.05)
                    (stringp copied) (string-match-p "target\\.html" copied))
               (format "ws=%s z-in=%S z-out=%S copied=%S"
                       ws z-in z-out copied)))))

        ;; 6c. HTML5 fullscreen in EWM: entry-id fullscreen + Escape and C-g exit
        (when (fboundp 'ewm-headless-key)
          (with-current-buffer buf
            (let* ((win (get-buffer-window buf 'visible))
                   (expected-entry (and (window-live-p win)
                                        (window-parameter win 'ewm-entry-id)))
                   (send-key (lambda (code)
                               (ewm-headless-key code t)
                               (run-at-time 0.03 nil
                                            (lambda () (ewm-headless-key code nil)))))
                   (send-cg (lambda ()
                              (ewm-headless-key 29 t) ; KEY_LEFTCTRL
                              (run-at-time 0.02 nil (lambda () (ewm-headless-key 34 t))) ; KEY_G
                              (run-at-time 0.05 nil (lambda () (ewm-headless-key 34 nil)))
                              (run-at-time 0.07 nil (lambda () (ewm-headless-key 29 nil)))))
                   (enter-fs (lambda ()
                               (ecef--send vid ecef--cmd-click (list :x 80.0 :y 110.0))
                               (ecef-ewm-real--wait
                                (lambda ()
                                  (and (buffer-live-p buf)
                                       (eq (buffer-local-value 'ecef--fullscreen-state buf) 'toplevel)))
                                8.0)))
                   (fs1 (funcall enter-fs))
                   (used-entry (buffer-local-value 'ecef--ewm-fullscreen-entry-id buf))
                   (esc-exited nil)
                   (cg-exited nil))
              ;; Exit via Escape (evdev keycode 1)
              (when fs1
                (run-at-time 0.15 nil (lambda () (funcall send-key 1)))
                (run-at-time 0.70 nil #'exit-recursive-edit)
                (recursive-edit)
                (setq esc-exited
                      (ecef-ewm-real--wait
                       (lambda ()
                         (and (buffer-live-p buf)
                              (null (buffer-local-value 'ecef--fullscreen-state buf))))
                       5.0)))
              ;; Re-enter fullscreen and exit via C-g (evdev 29+34)
              (let ((fs2 (and esc-exited (funcall enter-fs))))
                (when fs2
                  (run-at-time 0.15 nil send-cg)
                  (run-at-time 0.70 nil #'exit-recursive-edit)
                  (recursive-edit)
                  (setq cg-exited
                        (ecef-ewm-real--wait
                         (lambda ()
                           (and (buffer-live-p buf)
                                (null (buffer-local-value 'ecef--fullscreen-state buf))))
                         5.0))))
              (ecef-ewm-real--report
               "ewm-fullscreen"
               (and fs1
                    (integerp expected-entry)
                    (eql used-entry expected-entry)
                    esc-exited
                    cg-exited)
               (format "ws=%s fs1=%s entry=%S/%S esc=%s cg=%s"
                       ws fs1 used-entry expected-entry esc-exited cg-exited))
              ;; 6c2. HTML5 fullscreen exit via C-x b *scratch* RET
              (let ((fs3 (and cg-exited (funcall enter-fs)))
                    (cxb-cur nil)
                    (cxb-fs nil)
                    (cxb-st nil))
                (when fs3
                  (ecef-ewm-real--run-in-cmdloop
                   (list
                    (cons 0.10 (lambda () (ecef-ewm-real--tap-chord 29 45))) ; C-x
                    (cons 0.12 (lambda () (ecef-ewm-real--tap-key 48)))      ; b
                    (list 'wait (lambda () (active-minibuffer-window)) 3.0
                          (lambda ()
                            (when (active-minibuffer-window)
                              (ecef-ewm-real--tap-chord 42 9) ; *
                              (dolist (kc '(31 46 19 30 20 46 35)) ; scratch
                                (ecef-ewm-real--tap-key kc))
                              (ecef-ewm-real--tap-chord 42 9) ; *
                              (ecef-ewm-real--tap-key 28)))) ; RET
                    (list 'wait
                          (lambda ()
                            (and (equal (buffer-name (window-buffer (selected-window))) "*scratch*")
                                 (not (buffer-local-value 'ecef--fullscreen-state buf))))
                          4.0
                          (lambda ()
                            (setq cxb-cur (buffer-name (window-buffer (selected-window)))
                                  cxb-st (buffer-local-value 'ecef--fullscreen-state buf)
                                  cxb-fs (ecef-ewm-real--eval-js buf "Boolean(document.fullscreenElement)"))))))
                  (switch-to-buffer buf)
                  (ecef-ewm-real--pump 0.2))
                (ecef-ewm-real--report
                 "ewm-fullscreen-cxb"
                 (and fs3
                      (equal cxb-cur "*scratch*")
                      (not cxb-st)
                      (not (eq cxb-fs t)))
                 (format "ws=%s fs3=%s cur=%S fs=%S st=%S"
                         ws fs3 cxb-cur cxb-fs cxb-st))))))

        ;; 6d. Buffer switch away and back preserves rendered page pixels
        (when (fboundp 'ewm-headless-screenshot)
          (ecef-ewm-real--pump 0.4)
          (let* ((ppm-before (expand-file-name "switch-before.ppm" out-dir))
                 (ppm-away (expand-file-name "switch-away.ppm" out-dir))
                 (ppm-back (expand-file-name "switch-back.ppm" out-dir))
                 (_ (ignore-errors (ewm-headless-screenshot ppm-before)))
                 (rgb-before (ecef-ewm-real--ppm-center-rgb ppm-before))
                 (st2 (ecef-new url))
                 (vid2 (buffer-local-value 'ecef--id st2))
                 (buf2 (ecef-ewm-real--wait
                        (lambda () (ecef-ewm-real--find-surface-buf vid2))
                        25.0))
                 (rgb-away nil)
                 (rgb-back nil))
            (when (buffer-live-p buf2)
              (switch-to-buffer buf2)
              (ecef-ewm-real--wait
               (lambda ()
                 (equal (buffer-local-value 'ecef--title buf2) "Ecef EWM Home"))
               20.0)
              (ecef-ewm-real--pump 0.4)
              (ignore-errors (ewm-headless-screenshot ppm-away))
              (setq rgb-away (ecef-ewm-real--ppm-center-rgb ppm-away))
              (switch-to-buffer buf)
              (ecef-ewm-real--wait
               (lambda () (eq (window-buffer (selected-window)) buf))
               5.0)
              (ecef-ewm-real--pump 0.6)
              (ignore-errors (ewm-headless-screenshot ppm-back))
              (setq rgb-back (ecef-ewm-real--ppm-center-rgb ppm-back))
              (with-current-buffer buf2
                (ecef-close)))
            (let ((red-p (lambda (rgb)
                           (and (= (length rgb) 3)
                                (> (nth 0 rgb) 150)
                                (< (nth 1 rgb) 80)
                                (< (nth 2 rgb) 80))))
                  (green-p (lambda (rgb)
                             (and (= (length rgb) 3)
                                  (< (nth 0 rgb) 80)
                                  (> (nth 1 rgb) 150)
                                  (< (nth 2 rgb) 80)))))
              (ecef-ewm-real--report
               "ewm-buffer-switch-pixels"
               (and (funcall red-p rgb-before)
                    (funcall green-p rgb-away)
                    (funcall red-p rgb-back))
               (format "ws=%s before=%S away=%S back=%S"
                       ws rgb-before rgb-away rgb-back)))

            ;; 6d2. Tab-bar switch back from *scratch* must not flash blank (#f6f5f4)
            ;; on the immediate compositor frame before host IPC/repaint completes.
            (let ((orig-tb (bound-and-true-p tab-bar-mode))
                  (flash-count 0)
                  (samples nil))
              (unwind-protect
                  (progn
                    (tab-bar-mode 1)
                    (switch-to-buffer buf)
                    (ecef-ewm-real--pump 0.3)
                    (tab-new)
                    (switch-to-buffer "*scratch*")
                    (ecef-ewm-real--pump 0.4)
                    (dotimes (iter 5)
                      (tab-bar-select-tab 1)
                      (when (fboundp 'ewm-layout--refresh)
                        (funcall #'ewm-layout--refresh))
                      (redisplay t)
                      (let* ((ppm (expand-file-name
                                   (format "tab-bar-immediate-%d.ppm" iter) out-dir))
                             (_ (ignore-errors (ewm-headless-screenshot ppm)))
                             (rgb (ecef-ewm-real--ppm-center-rgb ppm)))
                        (push rgb samples)
                        (unless (and (= (length rgb) 3)
                                     (> (nth 0 rgb) 150)
                                     (< (nth 1 rgb) 80)
                                     (< (nth 2 rgb) 80))
                          (cl-incf flash-count)))
                      (ecef-ewm-real--pump 0.25)
                      (tab-bar-select-tab 2)
                      (when (fboundp 'ewm-layout--refresh)
                        (funcall #'ewm-layout--refresh))
                      (ecef-ewm-real--pump 0.35)))
                (when (> (length (funcall #'tab-bar-tabs)) 1)
                  (ignore-errors (tab-bar-select-tab 1))
                  (ignore-errors (tab-bar-close-other-tabs)))
                (unless orig-tb
                  (tab-bar-mode -1))
                (when (buffer-live-p buf)
                  (switch-to-buffer buf))
                (ecef-ewm-real--pump 0.2))
              (ecef-ewm-real--report
               "ewm-tab-bar-switch-no-flash"
               (= flash-count 0)
               (format "ws=%s flashes=%d/5 rgbs=%S"
                       ws flash-count (nreverse samples))))))

        ;; 6e. Fast C-x b forward race after typing in insert mode + transient keymaps
        (when (fboundp 'ewm-headless-key)
          (let ((parity-url (ecef-ewm-real--url-sibling url "parity.html")))
            (with-current-buffer buf
              (ecef-open parity-url))
            (ecef-ewm-real--wait
             (lambda () (equal (buffer-local-value 'ecef--title buf) "Ecef EWM Parity"))
             15.0)
            (ecef-ewm-real--pump 0.3)

            ;; Fast C-x b immediately after typing in insert mode (no leak of 'b', no ecef-back).
            (ecef-ewm-real--eval-js
             buf "var q=document.getElementById('q'); q.value=''; q.focus(); 1")
            (let ((fast-ok nil)
                  (fast-detail ""))
              (ecef-ewm-real--run-in-cmdloop
               (list
                (cons 0.05 (lambda ()
                             (setq last-command nil)
                             (ecef-ewm-real--tap-key 23))) ; i
                (list 'wait
                      (lambda ()
                        (and (buffer-local-value 'ecef--insert buf)
                             (eql (and (fboundp 'ewm-get-focused-id) (ewm-get-focused-id))
                                  (buffer-local-value 'ewm-surface-id buf))))
                      2.0
                      (lambda ()
                        (ecef-ewm-real--wait
                         (lambda () (eq (ecef-ewm-real--eval-js buf "document.hasFocus()") t))
                         2.0)))
                (cons 0.05
                      (lambda ()
                        (dolist (kc '(35 18 38 38 24)) ; hello
                          (ecef-ewm-real--tap-key kc))))
                (cons 0.05 (lambda () (ecef-ewm-real--tap-chord 29 45))) ; immediate C-x
                (cons 0.08 (lambda () (ecef-ewm-real--tap-key 48))) ; b
                (list 'wait
                      (lambda ()
                        (and (not (buffer-local-value 'ecef--insert buf))
                             (active-minibuffer-window)))
                      2.0
                      (lambda ()
                        (let* ((mb (active-minibuffer-window))
                               (prompt (and mb (with-current-buffer (window-buffer mb)
                                                 (minibuffer-prompt))))
                               (ins (buffer-local-value 'ecef--insert buf))
                               (ewm-ins (buffer-local-value 'ecef--ewm-insert buf))
                               (lcmd last-command)
                               (qval (ecef-ewm-real--eval-js buf "document.getElementById('q').value")))
                          (setq fast-ok (and (not ins) (not ewm-ins) mb
                                             (stringp prompt)
                                             (string-match-p "Switch to buffer" prompt)
                                             (not (eq lcmd 'ecef-back))
                                             (equal qval "hello"))
                                fast-detail (format "ws=%s ins=%S/%S mb=%S cmd=%S q=%S"
                                                    ws ins ewm-ins (and mb t) lcmd qval)))
                        (when (active-minibuffer-window)
                          (ecef-ewm-real--tap-chord 29 34)))) ; C-g
                (list 'wait
                      (lambda ()
                        (and (not (active-minibuffer-window))
                             (not (and (fboundp 'ewm-keyboard-capture-active-module)
                                       (ewm-keyboard-capture-active-module)))))
                      2.0
                      (lambda ()
                        (when (active-minibuffer-window)
                          (run-at-time 0 nil #'abort-recursive-edit))
                        (when (buffer-local-value 'ecef--insert buf)
                          (ecef--set-buffer-focus buf nil))))))
              (ecef-ewm-real--report "ewm-insert-fast-cxb" fast-ok fast-detail))

            ;; 6f. Hints & caret transient keymaps via real evdev keys + C-x b during transient map.
            (ecef-ewm-real--eval-js buf "var q=document.getElementById('q'); q.value=''; q.focus(); 1")
            (let ((ecef-hints-chars "aswe")
                  (t-a nil) (t-s nil) (esc-ok nil) (act-ok nil) (h-cxb-ok nil)
                  (kc-for (lambda (ch) (pcase ch (?a 30) (?s 31) (?w 17) (?e 18)))))
              (ecef-ewm-real--run-in-cmdloop
               (list
                ;; Hints -> type 'a', DEL, 's', ESC -> zero key leaks into focused <input>.
                (cons 0.05 (lambda () (ecef-ewm-real--tap-key 33))) ; f
                (list 'wait (lambda () (and ecef-hints--state t)) 3.0
                      (lambda () (ecef-ewm-real--tap-key 30))) ; a
                (list 'wait (lambda () (equal (plist-get ecef-hints--state :typed) "a")) 2.0
                      (lambda ()
                        (setq t-a (plist-get ecef-hints--state :typed))
                        (ecef-ewm-real--tap-key 14))) ; DEL
                (cons 0.15 (lambda () (ecef-ewm-real--tap-key 31))) ; s
                (list 'wait (lambda () (equal (plist-get ecef-hints--state :typed) "s")) 2.0
                      (lambda ()
                        (setq t-s (plist-get ecef-hints--state :typed))
                        (ecef-ewm-real--tap-key 1))) ; ESC
                (list 'wait (lambda () (not ecef-hints--state)) 2.0
                      (lambda ()
                        (let ((dom (ecef-ewm-real--eval-js buf "document.querySelectorAll('[ecefhint=hint]').length"))
                              (qv (ecef-ewm-real--eval-js buf "document.getElementById('q').value")))
                          (setq esc-ok (and (equal t-a "a") (equal t-s "s")
                                            (not ecef-hints--state) (eql dom 0) (equal qv ""))))))
                ;; Hints -> activate #hint-aswe via real evdev label keys.
                (cons 0.05 (lambda () (ecef-ewm-real--tap-key 33))) ; f
                (list 'wait (lambda () (and ecef-hints--state t)) 3.0
                      (lambda ()
                        (let ((lbl (ecef-ewm-real--eval-js
                                    buf
                                    "(function(){var lr=document.getElementById('hint-aswe').getBoundingClientRect();var best='',bd=1e9;document.querySelectorAll('[ecefhint=hint]').forEach(function(h){var r=h.getBoundingClientRect();var d=Math.hypot(r.left-lr.left,r.top-lr.top);if(d<bd){bd=d;best=h.textContent;}});return best;})()")))
                          (when (stringp lbl)
                            (seq-doseq (ch (downcase lbl))
                              (when-let* ((kc (funcall kc-for ch)))
                                (ecef-ewm-real--tap-key kc)))))))
                (list 'wait (lambda () (eq (ecef-ewm-real--eval-js buf "window.__asweClicked === 1") t)) 3.0
                      (lambda ()
                        (let ((qv (ecef-ewm-real--eval-js buf "document.getElementById('q').value")))
                          (setq act-ok (and (not ecef-hints--state)
                                            (eq (ecef-ewm-real--eval-js buf "window.__asweClicked === 1") t)
                                            (equal qv ""))))))
                ;; Hints -> C-x b *scratch* RET exits hints and switches buffer.
                (cons 0.05 (lambda () (ecef-ewm-real--tap-key 33))) ; f
                (list 'wait (lambda () (and ecef-hints--state t)) 3.0
                      (lambda () (ecef-ewm-real--tap-chord 29 45))) ; C-x
                (cons 0.12 (lambda () (ecef-ewm-real--tap-key 48))) ; b
                (list 'wait (lambda () (active-minibuffer-window)) 3.0
                      (lambda ()
                        (when (active-minibuffer-window)
                          (ecef-ewm-real--tap-chord 42 9)
                          (dolist (kc '(31 46 19 30 20 46 35)) (ecef-ewm-real--tap-key kc))
                          (ecef-ewm-real--tap-chord 42 9)
                          (ecef-ewm-real--tap-key 28))))
                (list 'wait (lambda () (equal (buffer-name (window-buffer (selected-window))) "*scratch*")) 3.0
                      (lambda ()
                        (setq h-cxb-ok (and (equal (buffer-name (window-buffer (selected-window))) "*scratch*")
                                            (not ecef-hints--state)))))))
              (switch-to-buffer buf)
              (ecef-ewm-real--pump 0.2)
              (ecef-ewm-real--report "ewm-hints-transient"
                                    (and esc-ok act-ok h-cxb-ok)
                                    (format "ws=%s esc=%s act=%s cxb=%s" ws esc-ok act-ok h-cxb-ok)))

            ;; Caret transient keymap: w/e/$/0, V+y yank, q/ESC exit, and C-x b during caret.
            (ecef-ewm-real--eval-js
             buf
             "(function(){document.getElementById('q').blur();var n=document.getElementById('caret-p').firstChild;var s=getSelection();s.collapse(n,0);return s.focusOffset;})()")
            (let ((off-w -1) (off-e -1) (off-end -1) (off-zero -1)
                  (line-mode nil) (yank-ok nil) (exit-q nil) (exit-esc nil) (c-cxb-ok nil))
              (setq kill-ring nil)
              (ecef-ewm-real--run-in-cmdloop
               (list
                (cons 0.05 (lambda () (ecef-ewm-real--tap-key 47))) ; v
                (list 'wait (lambda () (and ecef-caret--state (not (plist-get ecef-caret--state :starting)))) 3.0
                      (lambda () (ecef-ewm-real--tap-key 17))) ; w
                (cons 0.15 (lambda ()
                             (setq off-w (ecef-ewm-real--eval-js buf "getSelection().focusOffset"))
                             (ecef-ewm-real--tap-key 18))) ; e
                (cons 0.15 (lambda ()
                             (setq off-e (ecef-ewm-real--eval-js buf "getSelection().focusOffset"))
                             (ecef-ewm-real--tap-chord 42 5))) ; $
                (cons 0.15 (lambda ()
                             (setq off-end (ecef-ewm-real--eval-js buf "getSelection().focusOffset"))
                             (ecef-ewm-real--tap-key 11))) ; 0
                (cons 0.15 (lambda ()
                             (setq off-zero (ecef-ewm-real--eval-js buf "getSelection().focusOffset"))
                             (ecef-ewm-real--tap-chord 42 47))) ; V
                (cons 0.15 (lambda ()
                             (setq line-mode (eq (plist-get ecef-caret--state :mode) 'line))
                             (ecef-ewm-real--tap-key 21))) ; y
                (list 'wait (lambda () (and (not ecef-caret--state) (stringp (car kill-ring)))) 3.0
                      (lambda ()
                        (setq yank-ok (and (not ecef-caret--state)
                                           (string-match-p "alpha beta gamma delta"
                                                           (or (car kill-ring) ""))
                                           t))
                        (ecef-ewm-real--tap-key 47))) ; v
                (list 'wait (lambda () (and ecef-caret--state (not (plist-get ecef-caret--state :starting)))) 3.0
                      (lambda () (ecef-ewm-real--tap-key 16))) ; q
                (cons 0.15 (lambda ()
                             (setq exit-q (not ecef-caret--state))
                             (ecef-ewm-real--tap-key 47))) ; v
                (list 'wait (lambda () (and ecef-caret--state (not (plist-get ecef-caret--state :starting)))) 3.0
                      (lambda () (ecef-ewm-real--tap-key 1))) ; ESC
                (cons 0.15 (lambda ()
                             (setq exit-esc (not ecef-caret--state))
                             (ecef-ewm-real--tap-key 47))) ; v
                (list 'wait (lambda () (and ecef-caret--state (not (plist-get ecef-caret--state :starting)))) 3.0
                      (lambda () (ecef-ewm-real--tap-chord 29 45))) ; C-x
                (cons 0.12 (lambda () (ecef-ewm-real--tap-key 48))) ; b
                (list 'wait (lambda () (active-minibuffer-window)) 3.0
                      (lambda ()
                        (when (active-minibuffer-window)
                          (ecef-ewm-real--tap-chord 42 9)
                          (dolist (kc '(31 46 19 30 20 46 35)) (ecef-ewm-real--tap-key kc))
                          (ecef-ewm-real--tap-chord 42 9)
                          (ecef-ewm-real--tap-key 28))))
                (list 'wait (lambda () (equal (buffer-name (window-buffer (selected-window))) "*scratch*")) 3.0
                      (lambda ()
                        (setq c-cxb-ok (and (equal (buffer-name (window-buffer (selected-window))) "*scratch*")
                                            (not ecef-caret--state)))))))
              (switch-to-buffer buf)
              (ecef-ewm-real--pump 0.2)
              (ecef-ewm-real--report
               "ewm-caret-transient"
               (and (numberp off-w) (> off-w 0)
                    (numberp off-e) (>= off-e off-w)
                    (numberp off-end) (> off-end off-e)
                    (eql off-zero 0)
                    line-mode yank-ok exit-q exit-esc c-cxb-ok)
               (format "ws=%s off=%S/%S/%S/%S line=%S yank=%S q=%S esc=%S cxb=%S"
                       ws off-w off-e off-end off-zero line-mode yank-ok exit-q exit-esc c-cxb-ok)))

            ;; 7b. <select> minibuffer selection in EWM (0 x-popup-menu calls under default t).
            (let* ((popup-calls 0)
                   (sel-mb nil)
                   (sel-val nil)
                   (adv (lambda (f &rest a) (setq popup-calls (1+ popup-calls)) (apply f a))))
              (advice-add 'x-popup-menu :around adv)
              (unwind-protect
                  (progn
                    (ecef-ewm-real--eval-js buf "document.getElementById('sel').focus(); 1")
                    (ecef-ewm-real--run-in-cmdloop
                     (list
                      (cons 0.05 (lambda () (ecef-ewm-real--tap-key 23))) ; i
                      (list 'wait (lambda () (buffer-local-value 'ecef--insert buf)) 2.0
                            (lambda () (ecef-ewm-real--tap-key 57))) ; SPC opens <select>
                      (list 'wait (lambda () (active-minibuffer-window)) 4.0
                            (lambda ()
                              (setq sel-mb (and (active-minibuffer-window) t))
                              (when sel-mb
                                (ecef-ewm-real--tap-chord 42 46) ; C
                                (ecef-ewm-real--tap-key 35)      ; h
                                (ecef-ewm-real--tap-key 15)      ; TAB
                                (ecef-ewm-real--tap-key 28))))   ; RET
                      (list 'wait (lambda () (not (active-minibuffer-window))) 3.0
                            (lambda ()
                              (setq sel-val (ecef-ewm-real--eval-js buf "document.getElementById('sel').value"))
                              (when (buffer-local-value 'ecef--insert buf)
                                (ecef-ewm-real--tap-chord 29 34))))
                      (list 'wait (lambda () (not (buffer-local-value 'ecef--insert buf))) 2.0
                            #'ignore))))
                (advice-remove 'x-popup-menu adv))
              (ecef-ewm-real--report
               "ewm-select-minibuffer"
               (and sel-mb (= popup-calls 0) (equal sel-val "c"))
               (format "ws=%s mb=%S calls=%d val=%S" ws sel-mb popup-calls sel-val)))))

        ;; 7c. OAuth window.open / window.close popup lifecycle in EWM
        (let ((oauth-url (ecef-ewm-real--url-sibling url "oauth.html")))
          (with-current-buffer buf
            (ecef-open oauth-url))
          (ecef-ewm-real--wait
           (lambda () (equal (buffer-local-value 'ecef--title buf) "Ecef EWM OAuth"))
           15.0)
          (ecef-ewm-real--pump 0.2)
          (let ((before-cnt (hash-table-count ecef--views)))
            (ecef--send vid ecef--cmd-click (list :x 80.0 :y 45.0))
            (let ((pop-buf
                   (ecef-ewm-real--wait
                    (lambda ()
                      (let (found)
                        (maphash (lambda (_k b)
                                   (when (and (not (eq b buf))
                                              (buffer-live-p b)
                                              (with-current-buffer b
                                                (and (derived-mode-p 'ewm-surface-mode)
                                                     (bound-and-true-p ecef-page-mode)
                                                     (equal ecef--title "OAuth Popup"))))
                                     (setq found b)))
                                 ecef--views)
                        found))
                    15.0))
                  (pop-closed nil)
                  (tok nil))
              (when (buffer-live-p pop-buf)
                (switch-to-buffer pop-buf)
                (ecef-ewm-real--pump 0.2)
                (let ((pvid (buffer-local-value 'ecef--id pop-buf)))
                  (ecef--send pvid ecef--cmd-click (list :x 80.0 :y 45.0)))
                (setq pop-closed
                      (ecef-ewm-real--wait (lambda () (not (buffer-live-p pop-buf))) 10.0))
                (when (buffer-live-p buf)
                  (switch-to-buffer buf)
                  (setq tok (ecef-ewm-real--wait
                             (lambda ()
                               (let ((v (ecef-ewm-real--eval-js buf "window.__oauthToken")))
                                 (and (stringp v) v)))
                             5.0))))
              (ecef-ewm-real--report
               "ewm-oauth-popup"
               (and (> (hash-table-count ecef--views) 0)
                    (= before-cnt (hash-table-count ecef--views))
                    (bufferp pop-buf)
                    pop-closed
                    (equal tok "oauth-ok-777"))
               (format "ws=%s pop=%S closed=%S tok=%S"
                       ws (and pop-buf t) pop-closed tok)))))

        ;; 7d. Video playback & switch-back non-black frame check in EWM
        (when (and (stringp video-url) (not (string-empty-p video-url)))
          (let* ((vst (ecef-new video-url))
                 (vvid (buffer-local-value 'ecef--id vst))
                 (vbuf (ecef-ewm-real--wait
                        (lambda () (ecef-ewm-real--find-surface-buf vvid))
                        25.0))
                 (playing nil)
                 (t1 nil)
                 (t2 nil)
                 (vrgb nil))
            (when (buffer-live-p vbuf)
              (switch-to-buffer vbuf)
              (setq playing
                    (ecef-ewm-real--wait
                     (lambda ()
                       (eq (ecef-ewm-real--eval-js
                            vbuf
                            "(function(){var v=document.getElementById('v');return !!(v && !v.paused && v.currentTime > 0.2 && v.videoWidth > 0);})()")
                           t))
                     12.0))
              (when playing
                (setq t1 (ecef-ewm-real--eval-js vbuf "document.getElementById('v').currentTime"))
                (switch-to-buffer (get-buffer-create "*scratch*"))
                (ecef-ewm-real--pump 0.5)
                (switch-to-buffer vbuf)
                (ecef-ewm-real--pump 0.5)
                (when (fboundp 'ewm-headless-screenshot)
                  (let ((vppm (expand-file-name "video-back.ppm" out-dir)))
                    (ignore-errors (ewm-headless-screenshot vppm))
                    ;; ffmpeg testsrc puts a white bar/box at (0.5, 0.5) near t=1s;
                    ;; fall back to (0.25, 0.25) (color bars) if center is pure white.
                    (setq vrgb (ecef-ewm-real--ppm-center-rgb vppm))
                    (when (or (equal vrgb '(255 255 255)) (equal vrgb '(0 0 0)))
                      (setq vrgb (ecef-ewm-real--ppm-pixel-rgb vppm 0.25 0.25)))))
                (setq t2 (ecef-ewm-real--eval-js vbuf "document.getElementById('v').currentTime"))
                ;; 7d2. Video tab-bar switch-back after >500ms hidden must not flash
                ;; the container background (VideoFrameSubmitter::SubmitEmptyFrame).
                (when (fboundp 'ewm-headless-screenshot)
                  (ignore-errors
                    (ecef-ewm-real--eval-js
                     vbuf
                     "document.body.style.background='#701070';var v=document.getElementById('v');if(v)v.style.background='#701070';"))
                  (let ((orig-tb (bound-and-true-p tab-bar-mode))
                        (vflashes 0)
                        (vsamples nil))
                    (unwind-protect
                        (progn
                          (tab-bar-mode 1)
                          (switch-to-buffer vbuf)
                          (ecef-ewm-real--pump 0.3)
                          (tab-new)
                          (switch-to-buffer "*scratch*")
                          (when (fboundp 'ewm-layout--refresh)
                            (funcall #'ewm-layout--refresh))
                          (ecef-ewm-real--pump 0.85)
                          (dotimes (iter 5)
                            (tab-bar-select-tab 1)
                            (when (fboundp 'ewm-layout--refresh)
                              (funcall #'ewm-layout--refresh))
                            (redisplay t)
                            (let* ((ppm (expand-file-name
                                         (format "tab-bar-video-immediate-%d.ppm" iter) out-dir))
                                   (_ (ignore-errors (ewm-headless-screenshot ppm)))
                                   (rgb (ecef-ewm-real--ppm-pixel-rgb ppm 0.25 0.25)))
                              (push rgb vsamples)
                              (when (or (not (= (length rgb) 3))
                                        ;; Purple container background (#701070) or blank CefWindow (#f6f5f4)
                                        (and (> (nth 0 rgb) 75) (< (nth 0 rgb) 155)
                                             (< (nth 1 rgb) 45)
                                             (> (nth 2 rgb) 75) (< (nth 2 rgb) 155))
                                        (and (> (nth 0 rgb) 235) (> (nth 1 rgb) 235) (> (nth 2 rgb) 235)))
                                (cl-incf vflashes)))
                            (ecef-ewm-real--pump 0.25)
                            (tab-bar-select-tab 2)
                            (when (fboundp 'ewm-layout--refresh)
                              (funcall #'ewm-layout--refresh))
                            (ecef-ewm-real--pump 0.85)))
                      (when (> (length (funcall #'tab-bar-tabs)) 1)
                        (ignore-errors (tab-bar-select-tab 1))
                        (ignore-errors (tab-bar-close-other-tabs)))
                      (unless orig-tb
                        (tab-bar-mode -1))
                      (when (buffer-live-p vbuf)
                        (switch-to-buffer vbuf))
                      (ecef-ewm-real--pump 0.2))
                    (ecef-ewm-real--report
                     "ewm-tab-bar-video-switch-no-flash"
                     (= vflashes 0)
                     (format "ws=%s flashes=%d/5 rgbs=%S"
                             ws vflashes (nreverse vsamples))))
                  ;; 7d3. EWM workspace switch (ewm-frame-select / focus-nth-frame)
                  ;; back to a playing video after >500ms hidden must not flash blank,
                  ;; and hidden workspace must reach visibilityState="hidden".
                  (when (fboundp 'ewm-action-module)
                    (let ((f1 (selected-frame))
                          (f2 nil)
                          (orig-anim (and (boundp 'ewm-animations-enabled)
                                          ewm-animations-enabled))
                          (ws-hid-vis nil)
                          (wflashes 0)
                          (wsamples nil))
                      (unwind-protect
                          (progn
                            (when (boundp 'ewm-animations-enabled)
                              (setq ewm-animations-enabled nil)
                              (when (fboundp 'ewm--send-config)
                                (funcall #'ewm--send-config)))
                            (setq f2 (make-frame))
                            (select-frame f2)
                            (switch-to-buffer "*scratch*")
                            (when (fboundp 'ewm-layout--refresh)
                              (funcall #'ewm-layout--refresh))
                            (ecef-ewm-real--pump 0.3)
                            (funcall #'ewm-action-module '(focus-nth-frame :n 2))
                            (ecef-ewm-real--pump 0.85)
                            (setq ws-hid-vis
                                  (ecef-ewm-real--eval-js vbuf "document.visibilityState"))
                            (dotimes (iter 5)
                              (funcall #'ewm-action-module '(focus-nth-frame :n 1))
                              (ecef-ewm-real--pump 0.03)
                              (redisplay t)
                              (let* ((ppm (expand-file-name
                                           (format "ws-video-immediate-%d.ppm" iter) out-dir))
                                     (_ (ignore-errors (ewm-headless-screenshot ppm)))
                                     (rgb (ecef-ewm-real--ppm-pixel-rgb ppm 0.25 0.25)))
                                (push rgb wsamples)
                                (when (or (not (= (length rgb) 3))
                                          (and (> (nth 0 rgb) 75) (< (nth 0 rgb) 155)
                                               (< (nth 1 rgb) 45)
                                               (> (nth 2 rgb) 75) (< (nth 2 rgb) 155))
                                          (and (> (nth 0 rgb) 235) (> (nth 1 rgb) 235) (> (nth 2 rgb) 235)))
                                  (cl-incf wflashes)))
                              (ecef-ewm-real--pump 0.25)
                              (funcall #'ewm-action-module '(focus-nth-frame :n 2))
                              (ecef-ewm-real--pump 0.85)))
                        (when (boundp 'ewm-animations-enabled)
                          (setq ewm-animations-enabled orig-anim)
                          (when (fboundp 'ewm--send-config)
                            (funcall #'ewm--send-config)))
                        (when (frame-live-p f1)
                          (ignore-errors (funcall #'ewm-action-module '(focus-nth-frame :n 1)))
                          (select-frame f1))
                        (when (frame-live-p f2)
                          (ignore-errors (delete-frame f2)))
                        (when (buffer-live-p vbuf)
                          (switch-to-buffer vbuf))
                        (ecef-ewm-real--pump 0.2))
                      (ecef-ewm-real--report
                       "ewm-workspace-switch-no-flash"
                       (and (= wflashes 0) (equal ws-hid-vis "hidden"))
                       (format "ws=%s hid_vis=%S flashes=%d/5 rgbs=%S"
                               ws ws-hid-vis wflashes (nreverse wsamples)))))))
              (with-current-buffer vbuf
                (ecef-close)))
            (let ((not-black-white
                   (and (= (length vrgb) 3)
                        (not (equal vrgb '(0 0 0)))
                        (not (equal vrgb '(255 255 255))))))
              (ecef-ewm-real--report
               "ewm-video-playback"
               (and playing
                    (numberp t1) (numberp t2) (> t2 t1)
                    (if (fboundp 'ewm-headless-screenshot) not-black-white t))
               (format "ws=%s play=%S t1=%S t2=%S rgb=%S"
                       ws playing t1 t2 vrgb)))))

        ;; 7e. Side-by-side split windows (C-x 3 & C-x 2) with two live views
        (let ((target-url (ecef-ewm-real--url-sibling url "target.html"))
              (parity-url (ecef-ewm-real--url-sibling url "parity.html"))
              (red-p (lambda (rgb)
                       (and (= (length rgb) 3)
                            (> (nth 0 rgb) 150) (< (nth 1 rgb) 80) (< (nth 2 rgb) 80))))
              (green-p (lambda (rgb)
                         (and (= (length rgb) 3)
                              (< (nth 0 rgb) 80) (> (nth 1 rgb) 150) (< (nth 2 rgb) 80)))))
          (with-current-buffer buf
            (ecef-open target-url))
          (ecef-ewm-real--wait
           (lambda () (equal (buffer-local-value 'ecef--title buf) "Ecef EWM Target"))
           15.0)
          (let* ((st2 (ecef-new parity-url))
                 (vid2 (buffer-local-value 'ecef--id st2))
                 (buf2 (ecef-ewm-real--wait
                        (lambda () (ecef-ewm-real--find-surface-buf vid2))
                        25.0)))
            (when (buffer-live-p buf2)
              (ecef-ewm-real--wait
               (lambda () (equal (buffer-local-value 'ecef--title buf2) "Ecef EWM Parity"))
               15.0)
              (delete-other-windows)
              (let* ((w-left (selected-window))
                     (w-right (split-window-right))
                     (lr-ppm (expand-file-name "split-lr.ppm" out-dir))
                     (tb-ppm (expand-file-name "split-tb.ppm" out-dir))
                     (after-ppm (expand-file-name "split-after.ppm" out-dir))
                     (lr-l nil) (lr-r nil)
                     (tb-t nil) (tb-b nil)
                     (typed-right nil) (left-foc-id nil) (after-rgb nil) (alive-ok nil))
                (set-window-buffer w-left buf)
                (set-window-buffer w-right buf2)
                (select-window w-left)
                (if (fboundp 'ewm-headless-screenshot)
                    (ecef-ewm-real--wait
                     (lambda ()
                       (ignore-errors (ewm-headless-screenshot lr-ppm))
                       (setq lr-l (ecef-ewm-real--ppm-pixel-rgb lr-ppm 0.25 0.5)
                             lr-r (ecef-ewm-real--ppm-pixel-rgb lr-ppm 0.75 0.5))
                       (and (funcall red-p lr-l) (funcall green-p lr-r)))
                     3.0)
                  (ecef-ewm-real--pump 0.6))

                ;; Vertical split (C-x 2)
                (delete-other-windows w-left)
                (let ((w-bot (split-window-below)))
                  (set-window-buffer w-left buf)
                  (set-window-buffer w-bot buf2)
                  (if (fboundp 'ewm-headless-screenshot)
                      (ecef-ewm-real--wait
                       (lambda ()
                         (ignore-errors (ewm-headless-screenshot tb-ppm))
                         (setq tb-t (ecef-ewm-real--ppm-pixel-rgb tb-ppm 0.5 0.25)
                               tb-b (ecef-ewm-real--ppm-pixel-rgb tb-ppm 0.5 0.75))
                         (and (funcall red-p tb-t) (funcall green-p tb-b)))
                       3.0)
                    (ecef-ewm-real--pump 0.6)))

                ;; Back to C-x 3, focus/type in right split, click/select left split, then close right
                (delete-other-windows w-left)
                (setq w-right (split-window-right))
                (set-window-buffer w-left buf)
                (set-window-buffer w-right buf2)
                (select-window w-right)
                (ecef-ewm-real--pump 0.3)
                (when (fboundp 'ewm-headless-key)
                  (ecef-ewm-real--eval-js buf2 "var q=document.getElementById('q'); q.value=''; q.focus(); 1")
                  (ecef-ewm-real--run-in-cmdloop
                   (list
                    (cons 0.05 (lambda () (ecef-ewm-real--tap-key 23))) ; i
                    (list 'wait (lambda () (buffer-local-value 'ecef--insert buf2)) 2.0
                          (lambda ()
                            (dolist (kc '(19 23 34 35 20)) ; right
                              (ecef-ewm-real--tap-key kc))))
                    (cons 0.15 (lambda () (ecef-ewm-real--tap-chord 29 34))) ; C-g
                    (list 'wait (lambda () (not (buffer-local-value 'ecef--insert buf2))) 2.0
                          (lambda ()
                            (setq typed-right (ecef-ewm-real--eval-js buf2 "document.getElementById('q').value")))))))
                (select-window w-left)
                (ecef-ewm-real--pump 0.2)
                (ecef--send vid ecef--cmd-click (list :x 40.0 :y 40.0))
                (ecef-ewm-real--pump 0.2)
                (setq left-foc-id (and (fboundp 'ewm-get-focused-id) (ewm-get-focused-id)))
                (delete-window w-right)
                (with-current-buffer buf2
                  (ecef-close))
                (ecef-ewm-real--wait (lambda () (not (buffer-live-p buf2))) 6.0)
                (ecef-ewm-real--pump 0.5)
                (when (fboundp 'ewm-headless-screenshot)
                  (ignore-errors (ewm-headless-screenshot after-ppm))
                  (setq after-rgb (ecef-ewm-real--ppm-center-rgb after-ppm)))
                (setq alive-ok (eql (ecef-ewm-real--eval-js buf "1+1") 2))
                (ecef-ewm-real--report
                 "ewm-split-two-views"
                 (and (if (fboundp 'ewm-headless-screenshot)
                          (and (funcall red-p lr-l) (funcall green-p lr-r)
                               (funcall red-p tb-t) (funcall green-p tb-b)
                               (funcall red-p after-rgb))
                        t)
                      (if (fboundp 'ewm-headless-key)
                          (equal typed-right "right")
                        t)
                      (eql left-foc-id (buffer-local-value 'ewm-surface-id buf))
                      alive-ok)
                 (format "ws=%s lr=%S/%S tb=%S/%S typed=%S foc=%S/%S after=%S alive=%S"
                         ws lr-l lr-r tb-t tb-b typed-right
                         left-foc-id (buffer-local-value 'ewm-surface-id buf)
                         after-rgb alive-ok))))))

        ;; 7f. M-x ecef-bug-report under EWM Wayland (async, non-blocking, valid archive + PNG)
        (with-current-buffer buf
          (ecef-open url))
        (ecef-ewm-real--wait
         (lambda () (equal (buffer-local-value 'ecef--title buf) "Ecef EWM Home"))
         15.0)
        (ecef-ewm-real--pump 0.4)
        (let* ((br-dir (expand-file-name "bug-report" out-dir))
               (ecef-bug-report-directory br-dir)
               (t0 (float-time))
               (archive (with-current-buffer buf
                          (ecef-bug-report "ewm wayland diagnostic check")))
               (call-ms (round (* 1000 (- (float-time) t0))))
               (ready (and archive
                           (ecef-ewm-real--wait (lambda () (file-exists-p archive)) 15.0)))
               (diag-txt (and ready (ecef-ewm-real--archive-member archive "diag.json")))
               (stats-txt (and ready (ecef-ewm-real--archive-member archive "stats.json")))
               (host-log (and ready (ecef-ewm-real--archive-member archive "host-log.txt")))
               (events-log (and ready (ecef-ewm-real--archive-member archive "events.log")))
               (page-txt (and ready (ecef-ewm-real--archive-member archive "page-state.json")))
               (shot-bytes (and ready (ecef-ewm-real--archive-member archive "screenshot.png")))
               (shot-file (and archive
                               (expand-file-name
                                "screenshot.png"
                                (file-name-sans-extension
                                 (file-name-sans-extension archive)))))
               (diag-obj (and (stringp diag-txt)
                              (ignore-errors
                                (json-parse-string diag-txt :object-type 'plist
                                                   :null-object nil :false-object :false))))
               (stats-obj (and (stringp stats-txt)
                               (ignore-errors
                                 (json-parse-string stats-txt :object-type 'plist
                                                    :null-object nil :false-object :false))))
               (shot-ok (and shot-file (file-exists-p shot-file)
                             (equal
                              (string-trim
                               (with-output-to-string
                                 (with-current-buffer standard-output
                                   (call-process
                                    "python3" nil t nil "-c"
                                    "import sys; from PIL import Image
im = Image.open(sys.argv[1]).convert('RGB')
w, h = im.size
px = im.getpixel((w // 2, h // 2))
print('OK' if w > 100 and h > 100 and px[1] > 150 and px[0] < 80 else f'BAD:{w}x{h}:{px}')"
                                    shot-file))))
                              "OK"))))
          (ecef-ewm-real--report
           "ewm-bug-report"
           (and ready (< call-ms 200)
                diag-obj stats-obj
                (equal (plist-get stats-obj :backend) "cef")
                (string-prefix-p "wayland" (or (plist-get (plist-get diag-obj :host) :platform) ""))
                (stringp (plist-get (plist-get diag-obj :gl) :renderer))
                (not (string-empty-p (plist-get (plist-get diag-obj :gl) :renderer)))
                (stringp host-log) (> (length host-log) 0)
                (stringp events-log) (> (length events-log) 0)
                (stringp page-txt) (> (length page-txt) 0)
                (stringp shot-bytes) (> (length shot-bytes) 100)
                shot-ok)
           (format "ws=%s ready=%S call=%dms diag=%S host-log=%d shot-bytes=%d shot=%S"
                   ws (and ready t) call-ms
                   (and diag-obj (plist-get (plist-get diag-obj :host) :platform))
                   (length (or host-log ""))
                   (length (or shot-bytes ""))
                   shot-ok)))

        ;; 7g. JS dialogs (alert/confirm/prompt) + zoom (+/-/0) + wheel scrolling under EWM
        (let ((parity-url (ecef-ewm-real--url-sibling url "parity.html")))
          (with-current-buffer buf
            (ecef-open parity-url))
          (ecef-ewm-real--wait
           (lambda () (equal (buffer-local-value 'ecef--title buf) "Ecef EWM Parity"))
           15.0)
          (ecef-ewm-real--pump 0.3)

          ;; Zoom (+, -, z 0) via evdev keys
          (when (fboundp 'ewm-headless-key)
            (with-current-buffer buf
              (ecef-zoom-reset))
            (ecef-ewm-real--pump 0.2)
            (let ((iw0 (ecef-ewm-real--eval-js buf "window.innerWidth"))
                  (z-in nil) (iw-in nil) (z-out nil) (iw-out nil) (z-rst nil))
              (ecef-ewm-real--run-in-cmdloop
               (list
                (cons 0.05 (lambda () (ecef-ewm-real--tap-chord 42 13))) ; +
                (list 'wait (lambda () (> (or (buffer-local-value 'ecef--zoom buf) 1.0) 1.05)) 3.0
                      (lambda ()
                        (setq z-in (buffer-local-value 'ecef--zoom buf)
                              iw-in (ecef-ewm-real--eval-js buf "window.innerWidth"))
                        (ecef-ewm-real--tap-key 12))) ; -
                (list 'wait (lambda () (< (abs (- (or (buffer-local-value 'ecef--zoom buf) 0.0) 1.0)) 0.05)) 3.0
                      (lambda ()
                        (setq z-out (buffer-local-value 'ecef--zoom buf)
                              iw-out (ecef-ewm-real--eval-js buf "window.innerWidth"))
                        (ecef-ewm-real--tap-chord 42 13))) ; +
                (list 'wait (lambda () (> (or (buffer-local-value 'ecef--zoom buf) 1.0) 1.05)) 3.0
                      (lambda () (ecef-ewm-real--tap-key 44))) ; z
                (cons 0.12 (lambda () (ecef-ewm-real--tap-key 11))) ; 0
                (list 'wait (lambda () (< (abs (- (or (buffer-local-value 'ecef--zoom buf) 0.0) 1.0)) 0.05)) 3.0
                      (lambda () (setq z-rst (buffer-local-value 'ecef--zoom buf))))))
              (ecef-ewm-real--report
               "ewm-zoom-plus-minus-zero"
               (and (numberp iw0) (numberp iw-in) (< iw-in iw0)
                    (numberp z-in) (> z-in 1.05)
                    (numberp z-out) (< (abs (- z-out 1.0)) 0.05)
                    (eql iw-out iw0)
                    (numberp z-rst) (< (abs (- z-rst 1.0)) 0.05))
               (format "ws=%s iw=%S->%S->%S z=%S/%S/%S"
                       ws iw0 iw-in iw-out z-in z-out z-rst))))

          ;; Mouse wheel scrolling (down + up without focusing insert mode)
          (ecef-ewm-real--eval-js buf "window.scrollTo(0, 0); 1")
          (ecef-ewm-real--pump 0.2)
          (dotimes (_ 4)
            (ecef--send vid ecef--cmd-wheel (list :x 200.0 :y 200.0 :dx 0.0 :dy -120.0)))
          (let ((wy1 (ecef-ewm-real--wait
                      (lambda ()
                        (let ((y (ecef-ewm-real--eval-js buf "window.scrollY")))
                          (and (numberp y) (> y 0) y)))
                      5.0))
                (wy2 nil)
                (ins-after nil))
            (dotimes (_ 4)
              (ecef--send vid ecef--cmd-wheel (list :x 200.0 :y 200.0 :dx 0.0 :dy 120.0)))
            (setq wy2 (ecef-ewm-real--wait
                       (lambda ()
                         (let ((y (ecef-ewm-real--eval-js buf "window.scrollY")))
                           (and (numberp y) (numberp wy1) (< y wy1) y)))
                       5.0)
                  ins-after (buffer-local-value 'ecef--insert buf))
            (ecef-ewm-real--report
             "ewm-wheel-scroll"
             (and (numberp wy1) (> wy1 0)
                  (numberp wy2) (< wy2 wy1)
                  (not ins-after))
             (format "ws=%s y1=%S y2=%S ins=%S" ws wy1 wy2 ins-after)))

          ;; JS dialogs: alert, confirm (y + C-g), prompt
          (when (fboundp 'ewm-headless-key)
            (let ((alert-ok nil)
                  (conf-y nil) (conf-cap nil)
                  (prompt-res nil) (prompt-cap nil)
                  (conf-cg nil))
              (ecef-ewm-real--eval-js
               buf "window.__alertDone=0; setTimeout(function(){ alert('EWM Alert'); window.__alertDone=1; }, 20); 1")
              (setq alert-ok
                    (ecef-ewm-real--wait
                     (lambda () (eql (ecef-ewm-real--eval-js buf "window.__alertDone") 1))
                     5.0))
              (ecef-ewm-real--run-in-cmdloop
               (list
                ;; confirm -> 'y'
                (cons 0.05 (lambda ()
                             (setq this-command nil)
                             (with-current-buffer buf
                               (ecef--eval-js ecef--id
                                             "window.__confRes=null; setTimeout(function(){ window.__confRes=confirm('EWM Confirm?'); }, 20); 1"
                                             nil 0))))
                (list 'wait (lambda () (active-minibuffer-window)) 4.0
                      (lambda ()
                        (setq conf-cap (and (fboundp 'ewm-keyboard-capture-active-module)
                                            (ewm-keyboard-capture-active-module)))
                        (ecef-ewm-real--tap-key 21))) ; y
                (list 'wait (lambda () (eq (ecef-ewm-real--eval-js buf "window.__confRes") t)) 4.0
                      (lambda () (setq conf-y (ecef-ewm-real--eval-js buf "window.__confRes"))))
                ;; prompt -> "ok" RET
                (cons 0.05 (lambda ()
                             (setq this-command nil)
                             (with-current-buffer buf
                               (ecef--eval-js ecef--id
                                             "window.__promptRes=null; setTimeout(function(){ window.__promptRes=prompt('EWM Prompt?', ''); }, 20); 1"
                                             nil 0))))
                (list 'wait (lambda () (active-minibuffer-window)) 4.0
                      (lambda ()
                        (setq prompt-cap (and (fboundp 'ewm-keyboard-capture-active-module)
                                              (ewm-keyboard-capture-active-module)))
                        (ecef-ewm-real--tap-key 24) ; o
                        (ecef-ewm-real--tap-key 37) ; k
                        (ecef-ewm-real--tap-key 28))) ; RET
                (list 'wait (lambda () (equal (ecef-ewm-real--eval-js buf "window.__promptRes") "ok")) 4.0
                      (lambda () (setq prompt-res (ecef-ewm-real--eval-js buf "window.__promptRes"))))
                ;; confirm -> C-g cancel
                (cons 0.05 (lambda ()
                             (setq this-command nil)
                             (with-current-buffer buf
                               (ecef--eval-js ecef--id
                                             "window.__confCg=null; setTimeout(function(){ window.__confCg=confirm('Cancel?'); }, 20); 1"
                                             nil 0))))
                (list 'wait (lambda () (active-minibuffer-window)) 4.0
                      (lambda () (ecef-ewm-real--tap-chord 29 34))) ; C-g
                (list 'wait (lambda () (eq (ecef-ewm-real--eval-js buf "window.__confCg === false") t))
                      4.0
                      (lambda () (setq conf-cg (ecef-ewm-real--eval-js buf "window.__confCg === false"))))))
              (ecef-ewm-real--report
               "ewm-js-dialogs"
               (and alert-ok
                    (eq conf-y t) conf-cap
                    (equal prompt-res "ok") prompt-cap
                    (eq conf-cg t)
                    (not (and (fboundp 'ewm-keyboard-capture-active-module)
                              (ewm-keyboard-capture-active-module))))
               (format "ws=%s alert=%S conf=%S(cap=%S) prompt=%S(cap=%S) cg=%S"
                       ws alert-ok conf-y conf-cap prompt-res prompt-cap conf-cg)))))

        ;; 7h. <input type="date"> picker & <input type="file"> chooser under EWM
        (when (fboundp 'ewm-headless-key)
          (let ((dt-pt (ecef-ewm-real--elem-center buf "#dt"))
                (file-pt (ecef-ewm-real--elem-center buf "#fileinp"))
                (upload-path (expand-file-name "www/upload.txt" out-dir))
                (dt-cap nil) (dt-val nil) (dt-chg nil)
                (f-cap nil) (f-content nil))
            (when (and dt-pt file-pt)
              (ecef-ewm-real--run-in-cmdloop
               (list
                (cons 0.05 (lambda ()
                             (setq this-command nil)
                             (ecef--send vid ecef--cmd-click
                                        (list :x (car dt-pt) :y (cdr dt-pt)))))
                (list 'wait (lambda () (active-minibuffer-window)) 4.0
                      (lambda ()
                        (setq dt-cap (and (fboundp 'ewm-keyboard-capture-active-module)
                                          (ewm-keyboard-capture-active-module)))
                        (ecef-ewm-real--tap-chord 29 30) ; C-a
                        (ecef-ewm-real--tap-chord 29 37) ; C-k
                        (ecef-ewm-real--tap-text "2026-12-25")
                        (ecef-ewm-real--tap-key 28))) ; RET
                (list 'wait (lambda () (equal (ecef-ewm-real--eval-js buf "document.getElementById('dt').value") "2026-12-25"))
                      4.0
                      (lambda ()
                        (setq dt-val (ecef-ewm-real--eval-js buf "document.getElementById('dt').value")
                              dt-chg (ecef-ewm-real--eval-js buf "window.__dtChanged"))))
                ;; File chooser
                (cons 0.05 (lambda ()
                             (setq this-command nil)
                             (ecef--send vid ecef--cmd-click
                                        (list :x (car file-pt) :y (cdr file-pt)))))
                (list 'wait (lambda () (active-minibuffer-window)) 4.0
                      (lambda ()
                        (setq f-cap (and (fboundp 'ewm-keyboard-capture-active-module)
                                         (ewm-keyboard-capture-active-module)))
                        (ecef-ewm-real--tap-chord 29 30) ; C-a
                        (ecef-ewm-real--tap-chord 29 37) ; C-k
                        (ecef-ewm-real--tap-text upload-path)
                        (ecef-ewm-real--tap-key 28))) ; RET
                (list 'wait (lambda () (equal (ecef-ewm-real--eval-js buf "window.__fileContent") "ECEF_EWM_UPLOAD_OK"))
                      5.0
                      (lambda ()
                        (setq f-content (ecef-ewm-real--eval-js buf "window.__fileContent")))))))
            (let ((cap-clear (ecef-ewm-real--wait
                              (lambda ()
                                (not (and (fboundp 'ewm-keyboard-capture-active-module)
                                          (ewm-keyboard-capture-active-module))))
                              2.0)))
              (ecef-ewm-real--report
               "ewm-pickers-date-and-file"
               (and dt-cap (equal dt-val "2026-12-25") (eq dt-chg t)
                    f-cap (equal f-content "ECEF_EWM_UPLOAD_OK")
                    cap-clear)
               (format "ws=%s dt=%S(cap=%S chg=%S) file=%S(cap=%S) cap_clear=%S"
                       ws dt-val dt-cap dt-chg f-content f-cap cap-clear)))))

        ;; 7i. HTTP Basic Auth & TLS certificate error ([insecure] mode-line) under EWM
        (when (fboundp 'ewm-headless-key)
          (let ((auth-url (ecef-ewm-real--url-sibling url "auth"))
                (parity-url (ecef-ewm-real--url-sibling url "parity.html"))
                (auth-ok nil) (auth-who nil)
                (tls-rej-ok nil) (tls-acc-ok nil) (tls-ml-insec nil) (tls-ml-clean nil))
            (ecef-ewm-real--run-in-cmdloop
             (list
              (cons 0.05 (lambda ()
                           (with-current-buffer buf (ecef-open auth-url))))
              (list 'wait (lambda () (active-minibuffer-window)) 8.0
                    (lambda ()
                      (ecef-ewm-real--tap-text "alice")
                      (ecef-ewm-real--tap-key 28))) ; RET -> password prompt
              (list 'wait (lambda ()
                            (and (active-minibuffer-window)
                                 (string-match-p
                                  "Password"
                                  (with-current-buffer (window-buffer (active-minibuffer-window))
                                    (minibuffer-prompt)))))
                    4.0
                    (lambda ()
                      (ecef-ewm-real--tap-text "s3cr3t")
                      (ecef-ewm-real--tap-key 28)))
              (list 'wait (lambda () (equal (buffer-local-value 'ecef--title buf) "Auth OK")) 8.0
                    (lambda ()
                      (setq auth-ok (equal (buffer-local-value 'ecef--title buf) "Auth OK")
                            auth-who (ecef-ewm-real--eval-js buf "document.getElementById('who') && document.getElementById('who').textContent"))))))
            (when (and (stringp tls-url) (not (string-empty-p tls-url)))
              ;; Reject cert first -> fails cleanly without [insecure]
              (let ((rej-mb nil) (acc-mb nil))
                (ecef-ewm-real--run-in-cmdloop
                 (list
                  (cons 0.05 (lambda ()
                               (with-current-buffer buf (ecef-open tls-url))))
                  (list 'wait (lambda () (active-minibuffer-window)) 8.0
                        (lambda ()
                          (setq rej-mb (and (active-minibuffer-window) t))
                          (ecef-ewm-real--tap-text "no")
                          (ecef-ewm-real--tap-key 28)))
                  (list 'wait (lambda () (not (active-minibuffer-window))) 4.0
                        (lambda ()
                          (ecef-ewm-real--pump 0.3)
                          (setq tls-rej-ok (and rej-mb
                                                (not (buffer-local-value 'ecef--cert-overridden buf))))))))
                ;; Accept cert -> loads TLS OK and shows [insecure] in mode-line
                (ecef-ewm-real--run-in-cmdloop
                 (list
                  (cons 0.05 (lambda ()
                               (with-current-buffer buf (ecef-open tls-url))))
                  (list 'wait (lambda () (active-minibuffer-window)) 8.0
                        (lambda ()
                          (setq acc-mb (and (active-minibuffer-window) t))
                          (ecef-ewm-real--tap-text "yes")
                          (ecef-ewm-real--tap-key 28)))
                  (list 'wait (lambda () (equal (buffer-local-value 'ecef--title buf) "TLS OK")) 8.0
                        (lambda ()
                          (let ((ml (with-current-buffer buf (ecef--mode-line))))
                            (setq tls-acc-ok (and acc-mb
                                                  (buffer-local-value 'ecef--cert-overridden buf)
                                                  t)
                                  tls-ml-insec (and (string-match-p (regexp-quote "[insecure]") ml) t))))))))
              ;; Navigate back to clean localhost URL -> clears [insecure]
              (with-current-buffer buf (ecef-open parity-url))
              (ecef-ewm-real--wait
               (lambda ()
                 (and (equal (buffer-local-value 'ecef--title buf) "Ecef EWM Parity")
                      (equal (buffer-local-value 'ecef--url buf) parity-url)
                      (eql (buffer-local-value 'ecef--progress buf) 100)
                      (not (buffer-local-value 'ecef--cert-overridden buf))))
               15.0)
              (let ((ml2 (with-current-buffer buf (ecef--mode-line))))
                (setq tls-ml-clean (and (not (buffer-local-value 'ecef--cert-overridden buf))
                                        (not (string-match-p (regexp-quote "[insecure]") ml2))))))
            (ecef-ewm-real--report
             "ewm-auth-and-tls"
             (and auth-ok (equal auth-who "alice")
                  (if (and (stringp tls-url) (not (string-empty-p tls-url)))
                      (and tls-rej-ok tls-acc-ok tls-ml-insec tls-ml-clean)
                    t))
             (format "ws=%s auth=%S/%S tls=%S/%S/%S/%S%s"
                     ws auth-ok auth-who tls-rej-ok tls-acc-ok tls-ml-insec tls-ml-clean
                     (if tls-ml-clean ""
                       (format " ov=%S url=%S title=%S prog=%S ml=%S"
                               (buffer-local-value 'ecef--cert-overridden buf)
                               (buffer-local-value 'ecef--url buf)
                               (buffer-local-value 'ecef--title buf)
                               (buffer-local-value 'ecef--progress buf)
                               (with-current-buffer buf (ecef--mode-line))))))))

        ;; 7j. Multi-frame (C-x 5 2 / C-x 5 0) view survival & keyboard focus under EWM
        (when (fboundp 'ewm-headless-key)
          (let ((f1 (selected-frame))
                (f2 nil)
                (f2-typed nil)
                (f1-typed nil)
                (f2-deleted nil))
            (ecef-ewm-real--eval-js buf "var q=document.getElementById('q'); q.value=''; 1")
            (ecef-ewm-real--run-in-cmdloop
             (list
              ;; C-x 5 2 creates a second managed EWM frame
              (cons 0.05 (lambda () (ecef-ewm-real--tap-chord 29 45))) ; C-x
              (cons 0.12 (lambda () (ecef-ewm-real--tap-key 6)))       ; 5
              (cons 0.12 (lambda () (ecef-ewm-real--tap-key 3)))       ; 2
              (list 'wait
                    (lambda ()
                      (seq-find (lambda (f)
                                  (and (not (eq f f1))
                                       (memq (frame-live-p f) '(pgtk pwayl))
                                       (frame-parameter f 'ewm-surface-id)))
                                (frame-list)))
                    8.0
                    (lambda ()
                      (setq f2 (seq-find (lambda (f)
                                           (and (not (eq f f1))
                                                (memq (frame-live-p f) '(pgtk pwayl))
                                                (frame-parameter f 'ewm-surface-id)))
                                         (frame-list)))))))
            (when (frame-live-p f2)
              (select-frame-set-input-focus f2)
              (switch-to-buffer buf)
              (ecef-ewm-real--pump 0.3)
              (ecef-ewm-real--eval-js buf "var q=document.getElementById('q'); q.value=''; q.focus(); 1")
              (ecef-ewm-real--run-in-cmdloop
               (list
                (cons 0.05 (lambda () (ecef-ewm-real--tap-key 23))) ; i
                (list 'wait (lambda () (buffer-local-value 'ecef--insert buf)) 2.0
                      (lambda () (ecef-ewm-real--tap-text "mf")))
                (cons 0.15 (lambda () (ecef-ewm-real--tap-chord 29 34))) ; C-g
                (list 'wait (lambda () (not (buffer-local-value 'ecef--insert buf))) 2.0
                      (lambda ()
                        (setq f2-typed (ecef-ewm-real--eval-js buf "document.getElementById('q').value"))
                        (ecef-ewm-real--tap-chord 29 45))) ; C-x
                (cons 0.12 (lambda () (ecef-ewm-real--tap-key 6)))  ; 5
                (cons 0.12 (lambda () (ecef-ewm-real--tap-key 11))) ; 0 (delete-frame)
                (list 'wait (lambda () (not (frame-live-p f2))) 6.0
                      (lambda () (setq f2-deleted (not (frame-live-p f2)))))))
              (when (frame-live-p f1)
                (select-frame-set-input-focus f1)
                (switch-to-buffer buf)
                (ecef-ewm-real--pump 0.3)
                (ecef-ewm-real--eval-js buf "var q=document.getElementById('q'); q.value=''; q.focus(); 1")
                (ecef-ewm-real--run-in-cmdloop
                 (list
                  (cons 0.05 (lambda () (ecef-ewm-real--tap-key 23))) ; i
                  (list 'wait (lambda () (buffer-local-value 'ecef--insert buf)) 2.0
                        (lambda () (ecef-ewm-real--tap-text "ok")))
                  (cons 0.15 (lambda () (ecef-ewm-real--tap-chord 29 34))) ; C-g
                  (list 'wait (lambda () (not (buffer-local-value 'ecef--insert buf))) 2.0
                        (lambda ()
                          (setq f1-typed (ecef-ewm-real--eval-js buf "document.getElementById('q').value"))))))))
            (ecef-ewm-real--report
             "ewm-multi-frame"
             (and f2 f2-deleted
                  (equal f2-typed "mf")
                  (equal f1-typed "ok")
                  (eql (ecef-ewm-real--eval-js buf "1+1") 2))
             (format "ws=%s f2=%S del=%S f2-val=%S f1-val=%S"
                     ws (and f2 t) f2-deleted f2-typed f1-typed))))

        ;; 7. Popup menu policy (pwayl opt-in 'always vs PGTK always minibuffer)
        (with-current-buffer buf
          (let* ((p-def (let ((ecef-popup-menus t)) (ecef--use-popup-p)))
                 (p-all (let ((ecef-popup-menus 'always)) (ecef--use-popup-p)))
                 (ok (if (eq ws 'pwayl)
                         (and (not p-def) (if (display-popup-menus-p) p-all t))
                       (and (not p-def) (not p-all)))))
            (ecef-ewm-real--report
             "ewm-popup-policy"
             ok
             (format "ws=%s default=%s always=%s" ws p-def p-all))))

        ;; 8. Cleanup via `ecef-close'
        (with-current-buffer buf
          (ecef-close))
        (ecef-stop t)
        (ecef-ewm-real--report "ewm-cleanup"
                              (and (not (buffer-live-p buf))
                                   (null (gethash vid ecef--views)))))))
  (= ecef-ewm-real--fails 0))

(declare-function ecef-module-stats "ecef-module" ())

(defun ecef-ewm-real-soak (_out result-file url &optional secs)
  "Run an EWM soak inside headless EWM (PGTK or pwayl) for SECS seconds."
  (setq ecef-ewm-real--result result-file
        ecef-ewm-real--fails 0)
  (let* ((frame (seq-find (lambda (f) (memq (frame-live-p f) '(pgtk pwayl)))
                          (frame-list)))
         (ws (and frame (frame-live-p frame)))
         (dur (float (or secs 15)))
         (t0 (float-time))
         (deadline (+ t0 dur))
         (target-views (if (>= dur 60.0) 3 2))
         (bufs nil)
         (ops 0)
         (pid0 nil))
    (when frame
      (select-frame frame))
    (dotimes (_ target-views)
      (let* ((st (ecef-new url))
             (vid (buffer-local-value 'ecef--id st))
             (b (ecef-ewm-real--wait
                 (lambda () (ecef-ewm-real--find-surface-buf vid))
                 25.0)))
        (when (buffer-live-p b)
          (push b bufs))))
    (setq bufs (nreverse bufs))
    (setq pid0 (plist-get (ecef-module-stats) :host-pid))
    (ecef-ewm-real--report
     "ewm-soak-init"
     (and (= (length bufs) target-views) (integerp pid0) (> pid0 0))
     (format "ws=%s views=%d pid0=%S" ws (length bufs) pid0))
    (while (and (< (float-time) deadline) bufs)
      (let* ((b (nth (mod ops (length bufs)) bufs))
             (step (mod ops 8)))
        (when (buffer-live-p b)
          (switch-to-buffer b)
          (with-current-buffer b
            (pcase step
              (0 (ecef-scroll-down))
              (1 (ecef-scroll-up))
              (2 (ecef-insert-mode))
              (3 (ecef--ewm-exit-insert))
              (4 (ecef-hints)
                 (sleep-for 0.15)
                 (when ecef-hints--state
                   (ecef-hints-cancel)))
              (5 (ecef-reload))
              (6 (sleep-for 0.5)) ; brief idle period
              (7 (when (> (length bufs) 1)
                   (ecef-close)
                   (setq bufs (delq b bufs))
                   (let* ((st (ecef-new url))
                          (vid (buffer-local-value 'ecef--id st))
                          (nb (ecef-ewm-real--wait
                               (lambda () (ecef-ewm-real--find-surface-buf vid))
                               20.0)))
                     (when (buffer-live-p nb)
                       (setq bufs (append bufs (list nb)))))))))))
      (cl-incf ops)
      (accept-process-output nil 0.05)
      (redisplay)
      (sleep-for 0.2))
    (let* ((stats (ecef-module-stats))
           (pid1 (plist-get stats :host-pid))
           (restarts (or (plist-get stats :restarts) 0))
           (js-ok 0))
      (dolist (b bufs)
        (when (buffer-live-p b)
          (let ((vid (buffer-local-value 'ecef--id b))
                (ans nil))
            (when vid
              (ecef--eval-js vid "1+1" (lambda (v _e) (setq ans v)))
              (when (ecef-ewm-real--wait (lambda () (eql ans 2)) 5.0)
                (cl-incf js-ok))))))
      (ecef-ewm-real--report
       "ewm-soak-stability"
       (and (eql pid0 pid1) (= restarts 0) (eq (plist-get stats :state) 'running)
            (= js-ok (length bufs)))
       (format "ws=%s ops=%d pid0=%S pid1=%S restarts=%d js=%d/%d"
               ws ops pid0 pid1 restarts js-ok (length bufs))))
    (dolist (b (copy-sequence bufs))
      (when (buffer-live-p b)
        (with-current-buffer b
          (ecef-close))))
    (maphash (lambda (_id b)
               (when (buffer-live-p b)
                 (ignore-errors (with-current-buffer b (ecef-close)))))
             (copy-hash-table ecef--views))
    (ecef-stop t)
    (ecef-ewm-real--report
     "ewm-soak-cleanup"
     (= (hash-table-count ecef--views) 0)
     (format "ws=%s remaining=%d" ws (hash-table-count ecef--views))))
  (= ecef-ewm-real--fails 0))

(provide 'ewm-real)
;;; ewm-real.el ends here
