;;; focus-race.el --- R-F1/R-F2 focus race regression tests for ecef -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ecef contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Focus-race regression tests:
;; - R-F1 (stale focus-out): SIGSTOP ecef-host, move X focus to Emacs
;;   frame, call `ecef-insert-mode', hold XGrabServer for 0.5s, SIGCONT
;;   ecef-host; after the grab, X focus and Lisp `ecef--insert' must agree.
;; - R-F2 (forward-key order under flood): while the page floods the IPC
;;   pipe with title/progress updates, send `C-x b' with 0ms delay from
;;   insert mode; every round must invoke `switch-to-buffer', never
;;   `ecef-back' (`b') first.

;;; Code:

(require 'ecef-test-lib)
(declare-function ecef-module-stats "ecef-module" ())

(defvar ecef-fr-rounds (string-to-number (or (getenv "ECEF_TEST_FOCUS_RACE_ROUNDS") "4")))
(defvar ecef-fr-key-delay (or (getenv "ECEF_TEST_FOCUS_RACE_DELAY") "0"))
(defvar ecef-fr-dir
  (file-name-as-directory (expand-file-name "focus-race" ecef-test-out-dir)))
(make-directory ecef-fr-dir t)

(with-temp-file (expand-file-name "index.html" ecef-fr-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>FR</title></head>
<body style='margin:0;background:#cfe'><input id='i' style='font-size:24px'>
<script>
window.flood = function(on) {
  clearInterval(window._fid);
  if (!on) return;
  var n = 0;
  window._fid = setInterval(function() {
    for (var k = 0; k < 20; k++) {
      document.title = 'FR-' + (++n) + '-' + 'x'.repeat(120);
    }
  }, 5);
};
</script></body></html>"))

(defconst ecef-fr-grab-py
  "import ctypes, sys, time
x = ctypes.CDLL('libX11.so.6')
x.XOpenDisplay.restype = ctypes.c_void_p
x.XOpenDisplay.argtypes = [ctypes.c_char_p]
for f in ('XGrabServer', 'XUngrabServer'):
    getattr(x, f).argtypes = [ctypes.c_char_p if False else ctypes.c_void_p]
x.XSync.argtypes = [ctypes.c_void_p, ctypes.c_int]
d = x.XOpenDisplay(None)
x.XGrabServer(d); x.XSync(d, 0)
print('grabbed', flush=True)
time.sleep(float(sys.argv[1]))
x.XUngrabServer(d); x.XSync(d, 0)
"
  "Grab the X server for argv[1] seconds; print \"grabbed\" once held.")

(defun ecef-fr--state (buf vxid)
  "Return (X-FOCUS-IN-VIEW LISP-INSERT) for view VXID in BUF."
  (let ((xf (ecef-test-x-focus)))
    (list (and (integerp xf) (integerp vxid) (> xf 0)
               (or (= xf vxid)
                   (and (string-match-p
                         (format "\\b0x%x\\b" xf)
                         (ecef-test-call "xwininfo" "-tree" "-id" (format "0x%x" vxid)))
                        t)))
          (and (buffer-local-value 'ecef--insert buf) t))))

(defvar ecef-fr--commands nil
  "Commands recorded by `pre-command-hook', newest first.")

(defun ecef-fr--record-command ()
  "Record `this-command' and its key description into `ecef-fr--commands'."
  (push (cons this-command (key-description (this-command-keys-vector)))
        ecef-fr--commands))

(ecef-test-deftest
  (let* ((srv (ecef-test-http-start ecef-fr-dir))
         (url (format "http://127.0.0.1:%d/index.html" (cdr srv)))
         (buf (ecef-test-open url 20))
         (vid (buffer-local-value 'ecef--id buf))
         (vxid (buffer-local-value 'ecef--xid buf))
         (outer (ecef-test-frame-outer-xid)))
    (ecef-test-await-geom vxid (selected-window) 8)
    (ecef-test-report "focus-race-loaded"
                     (and (buffer-live-p buf) (integerp vxid) (> vxid 0))
                     (format "xid=%S outer=%S" vxid outer))

    ;; --- R-F1: stale FocusOut via SIGSTOP + XGrabServer ---
    ;; Keep pointer outside view so FocusOut(ANCESTOR) is not suppressed as a click.
    (let ((bad 0)
          (first-bad nil))
      (dotimes (round ecef-fr-rounds)
        (with-current-buffer buf (ecef-insert-mode))
        (ecef-test-await (equal (ecef-fr--state buf vxid) '(t t)) 5)
        (ecef-test-sleep 0.25)
        (let ((host (plist-get (ecef-module-stats) :host-pid))
              (grab nil))
          (when (and (integerp host) (> host 0))
            (signal-process host 'SIGSTOP)
            (ecef-test-xdotool "windowfocus" "--sync" (number-to-string outer))
            (with-current-buffer buf (ecef-insert-mode))
            (setq grab (start-process "fr-grab" nil "python3" "-c" ecef-fr-grab-py "0.4"))
            (with-temp-buffer
              (set-process-buffer grab (current-buffer))
              (let ((t0 (float-time)))
                (while (and (not (string-match-p "grabbed" (buffer-string)))
                            (< (- (float-time) t0) 3))
                  (accept-process-output grab 0.05 nil t)))
              (set-process-buffer grab nil))
            (signal-process host 'SIGCONT)
            (ecef-test-sleep 0.9)
            (let ((st (ecef-fr--state buf vxid)))
              ;; X focus and Lisp insert state must agree (both t or both nil,
              ;; ideally (t t) since Lisp requested insert mode last).
              (unless (equal st '(t t))
                (cl-incf bad)
                (unless first-bad
                  (setq first-bad (format "round %d: %S" round st))))))))
      (ecef-test-report "focus-race-r-f1-stale-focus-out" (= bad 0)
                       (format "%d/%d rounds != (t t)%s"
                               bad ecef-fr-rounds
                               (if first-bad (concat "; first " first-bad) ""))))

    ;; --- R-F2: fast C-x b rollover during pipe flood ---
    (ecef-test-js vid "window.flood(true); 1" 0)
    (add-hook 'pre-command-hook #'ecef-fr--record-command)
    (let ((bad 0)
          (first-bad nil))
      (dotimes (round ecef-fr-rounds)
        (with-current-buffer buf (ecef-insert-mode))
        (ecef-test-await (equal (ecef-fr--state buf vxid) '(t t)) 5)
        (ecef-test-sleep 0.25)
        (setq ecef-fr--commands nil)
        (ecef-test-xdotool "key" "--delay" ecef-fr-key-delay "ctrl+x" "b")
        (ecef-test-sleep 0.6)
        (let* ((cmds (reverse ecef-fr--commands))
               (ok (and (assq 'switch-to-buffer cmds)
                        (not (assq 'ecef-back cmds)))))
          (unless ok
            (cl-incf bad)
            (unless first-bad
              (setq first-bad (format "round %d: %S" round cmds)))))
        (ecef-test-xdotool "key" "--delay" "40" "ctrl+g" "ctrl+g")
        (ecef-test-sleep 0.25)
        (when (active-minibuffer-window)
          (run-at-time 0 nil #'abort-recursive-edit)
          (ecef-test-sleep 0.25)))
      (remove-hook 'pre-command-hook #'ecef-fr--record-command)
      (ecef-test-js vid "window.flood(false); 1" 0)
      (ecef-test-report "focus-race-r-f2-forward-key-order" (= bad 0)
                       (format "%d/%d rounds failed%s"
                               bad ecef-fr-rounds
                               (if first-bad (concat "; first " first-bad) ""))))

    (kill-buffer buf)))

(provide 'focus-race)
;;; focus-race.el ends here
