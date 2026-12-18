;;; office.el --- Hermetic productivity suite (Docs, Sheets, Slides, Calendar, Drive)  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Hermetic end-to-end gating suite covering office/productivity workflows
;; against local HTTP + dual-origin HTTPS fixtures (`tests/office/server.py`):
;; - Docs (Quill 2.x contenteditable): typing, formatting shortcuts, undo/redo,
;;   C-x forwarding vs passthrough, custom context menu, rich HTML & PNG
;;   clipboard roundtrips, window.print() & ecef-print-to-pdf, 100-page
;;   document scroll/typing latency & post-close PSS.
;; - Canvas Docs (hidden-textarea + <canvas>): typing & Emacs ecef-yank via
;;   ClipboardEvent('paste').
;; - Sheets (SheetJS + 100x100 virtualized grid): formulas, keyboard nav,
;;   HTML table range copy/paste, .xlsx binary export + OOXML XML verification,
;;   10k-cell scroll/edit latency & PSS.
;; - Slides: HTML5 fullscreen enter + real X11/display geometry check, arrow nav,
;;   Escape exit + restore, PNG export pixel check, multi-page PDF print check.
;; - Calendar (FullCalendar 6.x): view switch, slot click create, pointer drag
;;   reschedule, pointer edge resize, Web Notification event.
;; - Drive: <input type=file> & DataTransfer DND uploads with SHA-256 verification,
;;   PDF/XLSX/DOCX/PNG downloads, OAuth popup + postMessage + close, dual-origin
;;   HTTPS SameSite=None; Secure; Partitioned iframe cookies.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'ecef-test-lib)
(require 'ecef-scroll)

(declare-function ecef-module-stats "ecef-module" ())
(declare-function ecef-print-to-pdf "ecef" (&optional path))
(declare-function ecef--send-keys "ecef" ())
(defvar ecef-forward-keys)
(defvar ecef-host-extra-env)
(defvar ecef-download-directory)
(defvar ecef-download-action-alist)
(defvar ecef-permission-memory)
(defvar exwm--id)

(defvar ecef-test-office-dir
  (expand-file-name "office" (file-name-directory (or load-file-name buffer-file-name)))
  "Directory containing `server.py' and office HTML fixtures.")

(defvar ecef-test-office-out
  (file-name-as-directory (expand-file-name "office" ecef-test-out-dir)))
(make-directory ecef-test-office-out t)

;;;; Helpers

(defun ecef-test-office--start-server ()
  "Start `tests/office/server.py' and return its port/SPKI plist."
  (let* ((script (expand-file-name "server.py" ecef-test-office-dir))
         (proc (ecef-test-start-proc "python3" "-u" script))
         (deadline (+ (float-time) 15))
         (http-port nil)
         (https1 nil)
         (https2 nil)
         (spki nil)
         (ready nil))
    (push (lambda () (when (process-live-p proc) (delete-process proc)))
          ecef-test--cleanup-fns)
    (while (and (not ready) (< (float-time) deadline))
      (accept-process-output proc 0.05)
      (with-current-buffer (process-buffer proc)
        (goto-char (point-min))
        (when (re-search-forward "^PORTS \\([0-9]+\\) \\([0-9]+\\) \\([0-9]+\\)$" nil t)
          (setq http-port (string-to-number (match-string 1))
                https1 (string-to-number (match-string 2))
                https2 (string-to-number (match-string 3))))
        (goto-char (point-min))
        (when (re-search-forward "^SPKI \\([A-Za-z0-9+/=]+\\)$" nil t)
          (setq spki (match-string 1)))
        (goto-char (point-min))
        (when (re-search-forward "^READY$" nil t)
          (setq ready t))))
    (when ready
      (list :proc proc :http http-port :https1 https1 :https2 https2 :spki spki))))

(defun ecef-test-office--prepend-spki-flag (spki)
  "Add `--ignore-certificate-errors-spki-list=SPKI' to host Chromium flags."
  (when (and (stringp spki) (not (string-empty-p spki)))
    (let* ((cur (or (getenv "ECEF_CHROMIUM_FLAGS") ""))
           (flag (concat "--ignore-certificate-errors-spki-list=" spki))
           (new-flags (if (string-match-p (regexp-quote flag) cur)
                          cur
                        (string-trim (concat cur " " flag)))))
      (setenv "ECEF_CHROMIUM_FLAGS" new-flags)
      ;; `ecef-module-start' spawns `ecef-host' via C `environ', so pass the
      ;; updated env var explicitly through `ecef-host-extra-env' (`--env=').
      (setq ecef-host-extra-env
            (cons (concat "ECEF_CHROMIUM_FLAGS=" new-flags)
                  (cl-remove-if (lambda (e)
                                  (and (stringp e)
                                       (string-prefix-p "ECEF_CHROMIUM_FLAGS=" e)))
                                ecef-host-extra-env))))))

(defun ecef-test-office--view-xid (buf)
  "Return the X11 window ID for BUF (EXWM or reparented)."
  (with-current-buffer buf
    (or (and (bound-and-true-p ecef--toplevel) (bound-and-true-p exwm--id))
        ecef--xid)))

(defun ecef-test-office--tree-pss-kb ()
  "Return total PSS in KiB for `ecef-host' and its renderer descendants, or nil."
  (let ((host-pid (plist-get (ignore-errors (ecef-module-stats)) :host-pid)))
    (when (and (integerp host-pid) (> host-pid 0))
      (let ((out (string-trim
                  (ecef-test-call
                   "python3" "-c"
                   "import os, sys
root = int(sys.argv[1])
seen, st = set(), [root]
while st:
    p = st.pop()
    if p in seen or not os.path.exists(f'/proc/{p}/stat'): continue
    seen.add(p)
    try:
        for tid in os.listdir(f'/proc/{p}/task'):
            try:
                for tok in open(f'/proc/{p}/task/{tid}/children').read().split():
                    st.append(int(tok))
            except OSError: pass
    except OSError: pass
tot = 0
for p in seen:
    try:
        sr = open(f'/proc/{p}/smaps_rollup').read()
        for line in sr.splitlines():
            if line.startswith('Pss:'):
                tot += int(line.split()[1])
                break
    except OSError: pass
print(tot)"
                   (number-to-string host-pid)))))
        (when (string-match-p "\\`[0-9]+\\'" out)
          (string-to-number out))))))

(defun ecef-test-office--display-size ()
  "Return (WIDTH . HEIGHT) of the current X display root window."
  (let ((txt (ecef-test-call "xwininfo" "-root")))
    (when (string-match "Width: \\([0-9]+\\)" txt)
      (let ((w (string-to-number (match-string 1 txt))))
        (when (string-match "Height: \\([0-9]+\\)" txt)
          (cons w (string-to-number (match-string 1 txt))))))))

(defun ecef-test-office--file-sha256 (path)
  "Return lowercase hex SHA-256 of PATH."
  (string-trim
   (ecef-test-call
    "python3" "-c"
    "import hashlib, sys; print(hashlib.sha256(open(sys.argv[1],'rb').read()).hexdigest())"
    path)))

(defun ecef-test-office--verify-pdf (path expected-substr &optional min-pages)
  "Return non-nil if PATH is a valid PDF containing EXPECTED-SUBSTR.
If MIN-PAGES is non-nil, also require `pdfinfo' Pages >= MIN-PAGES."
  (when (and (stringp path) (file-exists-p path) (> (file-attribute-size (file-attributes path)) 0))
    (let* ((magic (with-temp-buffer
                    (set-buffer-multibyte nil)
                    (insert-file-contents-literally path nil 0 5)
                    (buffer-string)))
           (txt (ecef-test-call "pdftotext" path "-"))
           (pages-ok (if (null min-pages)
                         t
                       (let ((info (ecef-test-call "pdfinfo" path)))
                         (and (string-match "Pages:[ \t]+\\([0-9]+\\)" info)
                              (>= (string-to-number (match-string 1 info)) min-pages))))))
      (and (equal magic "%PDF-")
           (string-match-p (regexp-quote expected-substr) txt)
           pages-ok))))

(defun ecef-test-office--verify-xlsx (path expected-formula expected-val)
  "Verify PATH is an .xlsx containing EXPECTED-FORMULA and EXPECTED-VAL."
  (when (and (stringp path) (file-exists-p path))
    (eq 0 (call-process
           "python3" nil nil nil "-c"
           "import sys, zipfile, xml.etree.ElementTree as ET
path, exp_f, exp_v = sys.argv[1], sys.argv[2], sys.argv[3]
assert open(path, 'rb').read(4) == b'PK\\x03\\x04'
with zipfile.ZipFile(path, 'r') as zf:
    assert zf.testzip() is None
    xml_data = zf.read('xl/worksheets/sheet1.xml')
root = ET.fromstring(xml_data)
texts = [el.text or '' for el in root.iter()]
assert exp_f in texts, f'missing formula {exp_f} in {texts}'
assert exp_v in texts, f'missing value {exp_v} in {texts}'
"
           path expected-formula expected-val))))

(defun ecef-test-office--verify-docx (path expected-text)
  "Verify PATH is a valid .docx archive containing EXPECTED-TEXT."
  (when (and (stringp path) (file-exists-p path))
    (eq 0 (call-process
           "python3" nil nil nil "-c"
           "import sys, zipfile
path, exp = sys.argv[1], sys.argv[2]
assert open(path, 'rb').read(4) == b'PK\\x03\\x04'
with zipfile.ZipFile(path, 'r') as zf:
    assert zf.testzip() is None
    doc = zf.read('word/document.xml').decode('utf-8')
assert exp in doc
"
           path expected-text))))

(defun ecef-test-office--verify-png-nonblank (path &optional min-w min-h)
  "Verify PATH is a valid PNG >= MIN-W x MIN-H with > 2 colors."
  (when (and (stringp path) (file-exists-p path))
    (eq 0 (call-process
           "python3" nil nil nil "-c"
           "import sys
from PIL import Image
path, mw, mh = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
assert open(path, 'rb').read(8) == b'\\x89PNG\\r\\n\\x1a\\n'
im = Image.open(path).convert('RGB')
assert im.width >= mw and im.height >= mh, im.size
colors = im.getcolors(maxcolors=4096)
assert colors is None or len(colors) >= 2
"
           path (number-to-string (or min-w 16)) (number-to-string (or min-h 16))))))

(iter-defun ecef-test-office--focus-view (buf)
  "Switch to BUF and ensure it is visible and ready."
  (switch-to-buffer buf)
  (delete-other-windows)
  (redisplay t)
  (let ((xid (ecef-test-office--view-xid buf)))
    (when xid
      (ecef-test-await-geom xid (selected-window) 8)))
  (iter-yield-from (ecef-test-wait-idle buf 10 50)))

(iter-defun ecef-test-office--enter-insert-on-selector (buf selector)
  "Click SELECTOR in BUF and await `ecef--insert'."
  (iter-yield-from (ecef-test-click-selector buf selector 10))
  (ecef-test-await (buffer-local-value 'ecef--insert buf) 5))

(iter-defun ecef-test-office--exit-insert (buf)
  "Leave insert mode in BUF cleanly via C-g."
  (when (buffer-local-value 'ecef--insert buf)
    (ecef-test-xdotool "key" "ctrl+g")
    (ecef-test-await (not (buffer-local-value 'ecef--insert buf)) 5)))

(iter-defun ecef-test-office--nav-and-wait (buf url)
  "Navigate BUF to URL and wait for load succeeded + idle."
  (let ((vid (buffer-local-value 'ecef--id buf))
        (t0 (float-time)))
    (with-current-buffer buf (ecef-open url))
    (ecef-test-await
     (ecef-test-find-event ecef--evt-load-state t0 vid
                          (lambda (d) (equal (plist-get d :state) "succeeded")))
     15)
    (iter-yield-from (ecef-test-wait-idle buf 10 50))))

;;;; Main suite

(ecef-test-deftest
  (ecef-test-frame-setup)
  (let* ((srv (ecef-test-office--start-server))
         (http-port (plist-get srv :http))
         (https1 (plist-get srv :https1))
         (https2 (plist-get srv :https2))
         (spki (plist-get srv :spki))
         (base (format "http://127.0.0.1:%d" http-port))
         (dl-dir (file-name-as-directory (expand-file-name "downloads" ecef-test-office-out)))
         (orig-dl-dir ecef-download-directory)
         (orig-dl-alist ecef-download-action-alist)
         (orig-fwd-keys ecef-forward-keys)
         (orig-extra-env ecef-host-extra-env)
         (orig-perm-mem ecef-permission-memory)
         (perm-ans t)
         (rf-override nil))
    (make-directory dl-dir t)
    (ecef-test-office--prepend-spki-flag spki)
    (advice-add 'y-or-n-p :override (lambda (_p) perm-ans))
    (advice-add 'read-file-name :override
                (lambda (_p &optional dir _def _must init _pred)
                  (if rf-override
                      (funcall rf-override dir init)
                    (expand-file-name (or init "out.bin") (or dir dl-dir)))))
    (push (lambda ()
            (setq ecef-download-directory orig-dl-dir
                  ecef-download-action-alist orig-dl-alist
                  ecef-forward-keys orig-fwd-keys
                  ecef-host-extra-env orig-extra-env
                  ecef-permission-memory orig-perm-mem))
          ecef-test--cleanup-fns)

    (ecef-test-report "office-server-started"
                     (and (integerp http-port) (integerp https1) (integerp https2) (stringp spki))
                     (format "http=%S https1=%S https2=%S" http-port https1 https2))

    (when (integerp http-port)
      (setq ecef-download-directory dl-dir
            ecef-download-action-alist '((".*" . ecef-download-save))
            ecef-permission-memory nil)

      ;;;; 1. Docs (Quill 2.x)
      (let* ((buf (ecef-test-open (concat base "/docs-app.html") 25))
             (vid (buffer-local-value 'ecef--id buf))
             (baseline-pss (ecef-test-office--tree-pss-kb)))
        (iter-yield-from (ecef-test-office--focus-view buf))

        ;; 1a. Plain ASCII typing
        (iter-yield-from (ecef-test-office--enter-insert-on-selector buf ".ql-editor"))
        (ecef-test-xdotool "type" "--delay" "25" "Hello Office")
        (let ((txt (ecef-test-await
                    (let ((v (ecef-test-js vid "window.__quillText().trim()" 0)))
                      (and (equal v "Hello Office") v))
                    5)))
          (ecef-test-report "docs-quill-type" (equal txt "Hello Office")
                           (format "text=%S" txt)))

        ;; 1b. Formatting shortcuts: Ctrl+B / Ctrl+I / Ctrl+U
        (ecef-test-xdotool "key" "ctrl+a")
        (ecef-test-sleep 0.1)
        (ecef-test-xdotool "key" "ctrl+b" "ctrl+i" "ctrl+u")
        (ecef-test-sleep 0.2)
        (let* ((delta (ecef-test-js vid "window.__quillDelta()" 0))
               (ops (plist-get delta :ops))
               (first-op (car-safe ops))
               (attrs (and first-op (plist-get first-op :attributes))))
          (ecef-test-report "docs-shortcuts-format"
                           (and (equal (plist-get first-op :insert) "Hello Office")
                                (eq (plist-get attrs :bold) t)
                                (eq (plist-get attrs :italic) t)
                                (eq (plist-get attrs :underline) t))
                           (format "op=%S" first-op)))

        ;; 1c. Undo / Redo (Ctrl+Z / Ctrl+Shift+Z in Quill 2.x on Linux)
        (ecef-test-xdotool "key" "Right")
        (ecef-test-sleep 0.5)
        (ecef-test-xdotool "type" "--delay" "25" " Extra")
        (ecef-test-await (equal (ecef-test-js vid "window.__quillText().trim()" 0) "Hello Office Extra") 5)
        (ecef-test-sleep 0.2)
        (ecef-test-xdotool "key" "ctrl+z")
        (let ((undone (ecef-test-await
                       (let ((v (ecef-test-js vid "window.__quillText().trim()" 0)))
                         (and (equal v "Hello Office") v))
                       5)))
          (ecef-test-xdotool "key" "ctrl+shift+z")
          (let ((redone (ecef-test-await
                         (let ((v (ecef-test-js vid "window.__quillText().trim()" 0)))
                           (and (equal v "Hello Office Extra") v))
                         5)))
            (ecef-test-report "docs-shortcuts-undo-redo"
                             (and undone redone)
                             (format "undone=%S redone=%S" undone redone))))

        ;; 1d. Ctrl+X policy: default forwards to Emacs; removing C-x cuts in editor
        (let ((default-unfocused nil)
              (cut-ok nil))
          (ecef-test-xdotool "key" "ctrl+a")
          (ecef-test-sleep 0.05)
          (ecef-test-xdotool "key" "ctrl+x")
          (setq default-unfocused (ecef-test-await (not (buffer-local-value 'ecef--insert buf)) 4))
          ;; Drain the C-x prefix from Emacs unread-command-events / key loop
          (ecef-test-xdotool "key" "ctrl+g")
          (ecef-test-sleep 0.1)
          (setq ecef-forward-keys '("M-x"))
          (ecef--send-keys)
          (ecef-test-sleep 0.1)
          (unwind-protect
              (progn
                (iter-yield-from (ecef-test-office--enter-insert-on-selector buf ".ql-editor"))
                (ecef-test-xdotool "key" "ctrl+a")
                (ecef-test-sleep 0.1)
                (ecef-test-xdotool "key" "ctrl+x")
                (let ((after-cut (ecef-test-await
                                  (let ((v (ecef-test-js vid "window.__quillText().trim()" 0)))
                                    (and (string-empty-p v) v))
                                  5)))
                  (setq cut-ok (equal after-cut ""))))
            (setq ecef-forward-keys orig-fwd-keys)
            (ecef--send-keys))
          (ecef-test-report "docs-shortcuts-cx-policy"
                           (and default-unfocused cut-ok)
                           (format "default-unfocused=%S custom-cut=%S" default-unfocused cut-ok)))

        ;; 1e. Custom right-click context menu (preventDefault)
        (ecef-test-js vid "window.__quill.setText('MenuBoldTarget\\n'); window.__quill.setSelection(0, 14); 1" 0)
        (iter-yield-from (ecef-test-office--exit-insert buf))
        (iter-yield-from (ecef-test-click-selector buf ".ql-editor" 5 nil 0 "3"))
        (let ((menu-open (ecef-test-await
                          (let ((n (ecef-test-js vid "window.__ctxMenuOpened" 0)))
                            (and (integerp n) (> n 0) n))
                          5)))
          (when menu-open
            (iter-yield-from (ecef-test-click-selector buf "#ctx-bold" 5)))
          (let* ((delta (ecef-test-js vid "window.__quillDelta()" 0))
                 (op (car-safe (plist-get delta :ops)))
                 (bold (plist-get (plist-get op :attributes) :bold)))
            (ecef-test-report "docs-custom-context-menu"
                             (and menu-open (eq bold t))
                             (format "opened=%S op=%S" menu-open op))))

        ;; 1f. Rich HTML clipboard roundtrip & [INS] entry preservation (Gap 2)
        (setq perm-ans t)
        (iter-yield-from (ecef-test-click-selector buf "#copy-rich-btn" 8))
        (ecef-test-await (equal (ecef-test-js vid "document.getElementById('status-msg').textContent" 0) "rich-copied") 5)
        ;; Leave and re-enter insert mode; Emacs must NOT clobber Chromium's text/html clipboard
        (iter-yield-from (ecef-test-office--exit-insert buf))
        (ecef-test-sleep 0.15)
        (ecef-test-js vid "window.__quill.setText(''); 1" 0)
        (iter-yield-from (ecef-test-office--enter-insert-on-selector buf ".ql-editor"))
        (ecef-test-xdotool "key" "ctrl+v")
        (let* ((pasted (ecef-test-await (ecef-test-js vid "window.__lastPaste" 0) 5))
               (html (and pasted (plist-get pasted :html)))
               (ops (plist-get (ecef-test-js vid "window.__quillDelta()" 0) :ops))
               (styled-op (seq-find (lambda (o)
                                      (and (stringp (plist-get o :insert))
                                           (string-match-p "styled" (plist-get o :insert))))
                                    ops))
               (attrs (plist-get styled-op :attributes)))
          (ecef-test-report "clip-rich-html-roundtrip"
                           (and (stringp html) (string-match-p "styled" html)
                                (eq (plist-get attrs :bold) t)
                                (eq (plist-get attrs :italic) t))
                           (format "html=%S op=%S" html styled-op)))

        ;; 1g. PNG image clipboard copy & paste
        (iter-yield-from (ecef-test-office--exit-insert buf))
        (iter-yield-from (ecef-test-click-selector buf "#copy-png-btn" 8))
        (ecef-test-await (equal (ecef-test-js vid "document.getElementById('status-msg').textContent" 0) "png-copied") 5)
        (iter-yield-from (ecef-test-office--exit-insert buf))
        (ecef-test-sleep 0.15)
        (iter-yield-from (ecef-test-office--enter-insert-on-selector buf ".ql-editor"))
        (ecef-test-xdotool "key" "ctrl+v")
        (let* ((png (ecef-test-await (ecef-test-js vid "window.__lastPastedPng" 0) 5))
               (w (and png (plist-get png :width)))
               (h (and png (plist-get png :height)))
               (l (and png (plist-get png :leftRgb)))
               (r (and png (plist-get png :rightRgb))))
          (ecef-test-report "clip-png-image-roundtrip"
                           (and (eql w 32) (eql h 32)
                                (equal l '(255 0 0))
                                (equal r '(0 0 255)))
                           (format "png=%S" png)))
        (iter-yield-from (ecef-test-office--exit-insert buf))

        ;; 1h. Print to PDF (`ecef-print-to-pdf' and `window.print()')
        (let ((cmd-pdf (expand-file-name "docs-cmd.pdf" ecef-test-office-out))
              (win-pdf (expand-file-name "docs-win.pdf" ecef-test-office-out)))
          (when (file-exists-p cmd-pdf) (delete-file cmd-pdf))
          (when (file-exists-p win-pdf) (delete-file win-pdf))
          (if (not (fboundp 'ecef-print-to-pdf))
              (progn
                (ecef-test-report "docs-cmd-print-pdf" nil "ecef-print-to-pdf not implemented")
                (ecef-test-report "docs-window-print-pdf" nil "window.print/PrintToPDF not implemented"))
            (with-current-buffer buf (ecef-print-to-pdf cmd-pdf))
            (let ((ok-cmd (ecef-test-await
                           (ecef-test-office--verify-pdf cmd-pdf "ECEF Office Rich Document")
                           12)))
              (ecef-test-report "docs-cmd-print-pdf" ok-cmd (format "path=%s" cmd-pdf)))
            (setq rf-override (lambda (_dir _init) win-pdf))
            (unwind-protect
                (progn
                  (iter-yield-from (ecef-test-click-selector buf "#print-btn" 5))
                  (let ((ok-win (ecef-test-await
                                 (ecef-test-office--verify-pdf win-pdf "ECEF Office Rich Document")
                                 12)))
                    (ecef-test-report "docs-window-print-pdf" ok-win (format "path=%s" win-pdf))))
              (setq rf-override nil))))

        ;; 1i. Large 100-page document (scroll rAF p95 <= 20ms, typing rAF p95 <= 20ms [1 vsync @ 60Hz = 16.7ms], post-close PSS <= +15MB)
        (iter-yield-from (ecef-test-office--nav-and-wait buf (concat base "/docs-app.html?mode=large")))
        (ecef-test-js vid "window.__startScrollMeasure()" 0)
        (dotimes (i 24)
          (ecef-test-js vid (format "window.scrollTo(0, %d); 1" (* (1+ i) 750)) 0)
          (ecef-test-sleep 0.03))
        (let* ((sres (ecef-test-js vid "window.__stopScrollMeasure()" 0))
               (p95 (plist-get sres :p95))
               (mx (plist-get sres :max)))
          (ecef-test-report "docs-large-100p-scroll"
                           (and (numberp p95) (<= p95 20.0) (numberp mx) (<= mx 100.0))
                           (format "scroll=%S" sres)))
        (ecef-test-js vid "document.getElementById('p50-edit').scrollIntoView({block:'center'}); 1" 0)
        (ecef-test-sleep 0.15)
        (iter-yield-from (ecef-test-office--enter-insert-on-selector buf "#p50-edit"))
        (let ((typed40 "ABCDEFGHIJKLMNOPQRSTUVWXYZ1234567890abcd"))
          (ecef-test-xdotool "type" "--delay" "18" typed40)
          (let* ((dom-txt (ecef-test-await
                           (let ((s (ecef-test-js vid "document.getElementById('p50-edit').textContent" 0)))
                             (and (stringp s) (string-match-p (regexp-quote typed40) s) s))
                           6))
                 (tstats (ecef-test-js vid "window.__typeLatencyStats()" 0))
                 (tp95 (plist-get tstats :p95)))
            (ecef-test-report "docs-large-100p-type"
                             (and dom-txt (numberp tp95) (<= tp95 20.0))
                             (format "matched=%S latency=%S" (not (null dom-txt)) tstats))))
        (iter-yield-from (ecef-test-office--exit-insert buf))
        (kill-buffer buf)
        (ecef-test-sleep 3.0)
        (let* ((post-pss (ecef-test-office--tree-pss-kb))
               (delta-kb (and baseline-pss post-pss (- post-pss baseline-pss))))
          (ecef-test-report "docs-large-100p-pss"
                           (and (integerp delta-kb) (<= delta-kb 15360))
                           (format "baseline=%SKB post=%SKB delta=%SKB" baseline-pss post-pss delta-kb))))

      ;;;; 2. Canvas Docs (Google Docs hidden-textarea + <canvas> pattern)
      (let* ((buf (ecef-test-open (concat base "/canvas-docs.html") 25))
             (vid (buffer-local-value 'ecef--id buf)))
        (iter-yield-from (ecef-test-office--focus-view buf))
        (iter-yield-from (ecef-test-office--enter-insert-on-selector buf "#doc-canvas"))
        (ecef-test-xdotool "type" "--delay" "25" "Canvas Hello")
        (let ((txt (ecef-test-await
                    (let ((s (ecef-test-js vid "window.__canvasDoc.text" 0)))
                      (and (equal s "Canvas Hello") s))
                    5)))
          (ecef-test-report "docs-canvas-type" (equal txt "Canvas Hello")
                           (format "text=%S" txt)))
        ;; ecef-yank must paste via real ClipboardEvent('paste') into hidden textarea
        (kill-new " EMACS_YANK")
        (with-current-buffer buf (ecef-yank vid))
        (let* ((txt2 (ecef-test-await
                      (let ((s (ecef-test-js vid "window.__canvasDoc.text" 0)))
                        (and (stringp s) (string-match-p "EMACS_YANK" s) s))
                      5))
               (pevs (ecef-test-js vid "window.__canvasPasteEvents" 0)))
          (ecef-test-report "clip-emacs-yank-canvas"
                           (and txt2 (listp pevs) (> (length pevs) 0))
                           (format "text=%S paste-events=%S" txt2 pevs)))
        (iter-yield-from (ecef-test-office--exit-insert buf))
        (kill-buffer buf))

      ;;;; 3. Sheets (SheetJS + virtualized 100x100 formula grid)
      (let* ((buf (ecef-test-open (concat base "/sheets-app.html?rows=20&cols=8") 25))
             (vid (buffer-local-value 'ecef--id buf))
             (baseline-pss (ecef-test-office--tree-pss-kb)))
        (iter-yield-from (ecef-test-office--focus-view buf))

        ;; 3a. Cell editing & formula calculation (=SUM)
        (iter-yield-from (ecef-test-office--enter-insert-on-selector buf ".cell[data-r='0'][data-c='0']"))
        (ecef-test-xdotool "type" "--delay" "25" "10")
        (ecef-test-xdotool "key" "Tab")
        (ecef-test-sleep 0.1)
        (ecef-test-xdotool "type" "--delay" "25" "20")
        (ecef-test-xdotool "key" "Tab")
        (ecef-test-sleep 0.1)
        (ecef-test-xdotool "type" "--delay" "25" "=SUM(A1:B1)")
        (ecef-test-xdotool "key" "Return")
        (let ((c1 (ecef-test-await
                   (let ((res (ecef-test-js vid "window.__sheetGet(0, 2)" 0)))
                     (and (eql (plist-get res :val) 30) res))
                   5)))
          (ecef-test-report "sheets-formula-eval" (not (null c1)) (format "C1=%S" c1)))

        ;; 3b. Keyboard navigation (Tab, Shift+Tab, Down)
        (ecef-test-js vid "window.__selectRange(0, 0, 0, 0); document.getElementById('grid-viewport').focus(); 1" 0)
        (ecef-test-sleep 0.1)
        (ecef-test-xdotool "key" "Tab")
        (let ((p1 (ecef-test-await
                   (let ((a (ecef-test-js vid "window.__activeCell()" 0)))
                     (and (equal (plist-get a :addr) "B1") a))
                   4)))
          (ecef-test-xdotool "key" "shift+Tab")
          (let ((p2 (ecef-test-await
                     (let ((a (ecef-test-js vid "window.__activeCell()" 0)))
                       (and (equal (plist-get a :addr) "A1") a))
                     4)))
            (ecef-test-xdotool "key" "Down")
            (let ((p3 (ecef-test-await
                       (let ((a (ecef-test-js vid "window.__activeCell()" 0)))
                         (and (equal (plist-get a :addr) "A2") a))
                       4)))
              (ecef-test-report "sheets-kbd-nav" (and p1 p2 p3)
                               (format "p1=%S p2=%S p3=%S" p1 p2 p3)))))

        ;; 3c. Copy/paste HTML table range
        (ecef-test-js vid "window.__sheetSet(0,0,11);window.__sheetSet(0,1,12);window.__sheetSet(1,0,21);window.__sheetSet(1,1,22);window.__selectRange(0,0,1,1);document.getElementById('grid-viewport').focus();1" 0)
        (ecef-test-sleep 0.1)
        (ecef-test-xdotool "key" "ctrl+c")
        (ecef-test-await (equal (ecef-test-js vid "document.getElementById('sheet-status').textContent" 0) "range-copied") 4)
        (ecef-test-js vid "window.__selectRange(3,0,3,0);document.getElementById('grid-viewport').focus();1" 0)
        (ecef-test-sleep 0.1)
        (ecef-test-xdotool "key" "ctrl+v")
        (ecef-test-await (equal (ecef-test-js vid "document.getElementById('sheet-status').textContent" 0) "range-pasted") 4)
        (let ((v00 (plist-get (ecef-test-js vid "window.__sheetGet(3,0)" 0) :val))
              (v01 (plist-get (ecef-test-js vid "window.__sheetGet(3,1)" 0) :val))
              (v10 (plist-get (ecef-test-js vid "window.__sheetGet(4,0)" 0) :val))
              (v11 (plist-get (ecef-test-js vid "window.__sheetGet(4,1)" 0) :val)))
          (ecef-test-report "sheets-range-copy-paste"
                           (and (eql v00 11) (eql v01 12) (eql v10 21) (eql v11 22))
                           (format "target=%S" (list v00 v01 v10 v11))))

        ;; 3d. Export real .xlsx via SheetJS & parse OOXML XML
        (ecef-test-js vid "window.__sheetSet(0,0,10);window.__sheetSet(0,1,20);window.__sheetSet(0,2,'=SUM(A1:B1)');1" 0)
        (let ((xlsx-path (expand-file-name "sheet-export.xlsx" dl-dir))
              (t-dl (float-time)))
          (when (file-exists-p xlsx-path) (delete-file xlsx-path))
          (iter-yield-from (ecef-test-office--exit-insert buf))
          (iter-yield-from (ecef-test-click-selector buf "#export-xlsx-btn" 6))
          (let* ((ev (ecef-test-await
                      (ecef-test-find-event ecef--evt-download t-dl nil
                                           (lambda (d) (equal (plist-get d :state) "completed")))
                      10))
                 (got (and ev (plist-get (nth 4 ev) :path)))
                 (ok (ecef-test-office--verify-xlsx got "SUM(A1:B1)" "30")))
            (ecef-test-report "sheets-export-xlsx" ok (format "path=%S" got))))

        ;; 3e. 10,000-cell (100x100) scroll, formula recalc latency, and PSS
        (iter-yield-from (ecef-test-office--nav-and-wait buf (concat base "/sheets-app.html?rows=100&cols=100")))
        (ecef-test-js vid "window.__startScrollMeasure()" 0)
        (dotimes (i 20)
          (ecef-test-js vid (format "document.getElementById('grid-viewport').scrollTop = %d; 1" (* (1+ i) 120)) 0)
          (ecef-test-sleep 0.03))
        (let* ((sres (ecef-test-js vid "window.__stopScrollMeasure()" 0))
               (p95 (plist-get sres :p95)))
          (ecef-test-report "sheets-10k-scroll"
                           (and (numberp p95) (<= p95 20.0))
                           (format "scroll=%S" sres)))
        (ecef-test-js vid "window.__sheetSet(0, 0, 50)" 0)
        (let ((j100 (plist-get (ecef-test-js vid "window.__sheetGet(99, 9)" 0) :val))
              (recalc-ms (ecef-test-js vid "window.__lastRecalcMs" 0)))
          (ecef-test-report "sheets-10k-edit"
                           (and (eql j100 120) (numberp recalc-ms) (<= recalc-ms 25.0))
                           (format "J100=%S recalc=%Sms" j100 recalc-ms)))
        (kill-buffer buf)
        (ecef-test-sleep 3.0)
        (let* ((post-pss (ecef-test-office--tree-pss-kb))
               (delta-kb (and baseline-pss post-pss (- post-pss baseline-pss))))
          (ecef-test-report "sheets-10k-pss"
                           (and (integerp delta-kb) (<= delta-kb 15360))
                           (format "baseline=%SKB post=%SKB delta=%SKB" baseline-pss post-pss delta-kb))))

      ;;;; 4. Slides (Presentation fullscreen, nav, Esc exit, PNG export, multi-page PDF print)
      (let* ((buf (ecef-test-open (concat base "/slides-app.html") 25))
             (vid (buffer-local-value 'ecef--id buf))
             (xid (ecef-test-office--view-xid buf))
             (disp-sz (ecef-test-office--display-size))
             (pre-info (ecef-test-x-info xid)))
        (iter-yield-from (ecef-test-office--focus-view buf))
        (let ((t-fs (float-time)))
          (iter-yield-from (ecef-test-click-selector buf "#present-btn" 6))
          (let* ((ev (ecef-test-await
                      (and (ecef-test-find-event ecef--evt-fullscreen t-fs vid
                                                (lambda (d) (eq (plist-get d :enter) t)))
                           (eq (plist-get (ecef-test-js vid "window.__slideState()" 0) :fullscreen) t))
                      8))
                 (has-wm (string-match-p "window id #" (ecef-test-call "xprop" "-root" "_NET_SUPPORTING_WM_CHECK")))
                 (fs-info (and ev (ecef-test-await
                                   (let ((g (ecef-test-x-info xid)))
                                     (if has-wm
                                         (and disp-sz
                                              (eql (plist-get g :w) (car disp-sz))
                                              (eql (plist-get g :h) (cdr disp-sz))
                                              g)
                                       ;; Without a WM, `_NET_WM_STATE_FULLSCREEN' leaves the 1px Emacs frame border;
                                       ;; verify fullscreen state and full-display geometry within border tolerance.
                                       (and disp-sz
                                            (buffer-local-value 'ecef--fullscreen-state buf)
                                            (eq (frame-parameter nil 'fullscreen) 'fullboth)
                                            (integerp (plist-get g :w))
                                            (integerp (plist-get g :h))
                                            (>= (plist-get g :w) (- (car disp-sz) 8))
                                            (>= (plist-get g :h) (- (cdr disp-sz) 8))
                                            g)))
                                   6))))
            (ecef-test-report "slides-fullscreen-enter"
                             (and ev fs-info)
                             (format "disp=%S geom=%S" disp-sz fs-info))

            ;; 4b. Arrow navigation in fullscreen
            (ecef-test-xdotool "key" "Right")
            (let ((s2 (ecef-test-await
                       (let ((st (ecef-test-js vid "window.__slideState()" 0)))
                         (and (eql (plist-get st :index) 2) st))
                       5)))
              (ecef-test-xdotool "key" "Left")
              (let ((s1 (ecef-test-await
                         (let ((st (ecef-test-js vid "window.__slideState()" 0)))
                           (and (eql (plist-get st :index) 1) st))
                         5)))
                (ecef-test-report "slides-fullscreen-nav" (and s2 s1)
                                 (format "s2=%S s1=%S" s2 s1))))

            ;; 4c. Escape exits fullscreen and restores geometry
            (let ((t-ex (float-time)))
              (ecef-test-xdotool "key" "Escape")
              (let* ((ex-ev (ecef-test-await
                             (and (ecef-test-find-event ecef--evt-fullscreen t-ex vid
                                                       (lambda (d) (null (plist-get d :enter))))
                                  (null (plist-get (ecef-test-js vid "window.__slideState()" 0) :fullscreen)))
                             6))
                     (restored (ecef-test-await
                                (let ((g (ecef-test-x-info xid)))
                                  (and (eql (plist-get g :w) (plist-get pre-info :w))
                                       (eql (plist-get g :h) (plist-get pre-info :h))
                                       g))
                                6)))
                (ecef-test-report "slides-fullscreen-esc"
                                 (and ex-ev restored)
                                 (format "pre=%S post=%S" pre-info restored))))))

        ;; 4d. PNG export
        (let ((t-png (float-time))
              (png-target (expand-file-name "slide-1.png" dl-dir)))
          (when (file-exists-p png-target) (delete-file png-target))
          (iter-yield-from (ecef-test-click-selector buf "#export-png-btn" 6))
          (let* ((ev (ecef-test-await
                      (ecef-test-find-event ecef--evt-download t-png nil
                                           (lambda (d) (equal (plist-get d :state) "completed")))
                      10))
                 (got (and ev (plist-get (nth 4 ev) :path)))
                 (ok (ecef-test-office--verify-png-nonblank got 320 180)))
            (ecef-test-report "slides-export-png" ok (format "path=%S" got))))

        ;; 4e. Multi-page PDF print
        (let ((slides-pdf (expand-file-name "slides-print.pdf" ecef-test-office-out)))
          (when (file-exists-p slides-pdf) (delete-file slides-pdf))
          (if (not (fboundp 'ecef-print-to-pdf))
              (ecef-test-report "slides-print-pdf" nil "ecef-print-to-pdf not implemented")
            (with-current-buffer buf (ecef-print-to-pdf slides-pdf))
            (let ((ok (ecef-test-await
                       (and (ecef-test-office--verify-pdf slides-pdf "Slide 1" 3)
                            (ecef-test-office--verify-pdf slides-pdf "Slide 2" 3)
                            (ecef-test-office--verify-pdf slides-pdf "Slide 3" 3))
                       12)))
              (ecef-test-report "slides-print-pdf" ok (format "path=%s" slides-pdf)))))
        (kill-buffer buf))

      ;;;; 5. Calendar (FullCalendar 6.x)
      (let* ((buf (ecef-test-open (concat base "/calendar-app.html") 25))
             (vid (buffer-local-value 'ecef--id buf))
             (win (get-buffer-window buf)))
        (iter-yield-from (ecef-test-office--focus-view buf))
        (setq win (get-buffer-window buf))

        ;; 5a. View switch: Month -> Week
        (iter-yield-from (ecef-test-click-selector buf "#view-month-btn" 6))
        (let ((m (ecef-test-await (equal (ecef-test-js vid "window.__calViewType()" 0) "dayGridMonth") 5)))
          (iter-yield-from (ecef-test-click-selector buf "#view-week-btn" 6))
          (let ((w (ecef-test-await (equal (ecef-test-js vid "window.__calViewType()" 0) "timeGridWeek") 5)))
            (ecef-test-report "cal-view-switch" (and m w) (format "month=%S week=%S" m w))))

        ;; 5b. Create event via slot click + modal input
        (let* ((slot-r (ecef-test-js vid "(function(){
          var lane=document.querySelector('td.fc-timegrid-slot-lane[data-time=\"09:00:00\"]');
          var col=document.querySelectorAll('td.fc-timegrid-col')[1];
          if(!lane||!col)return null;
          var lr=lane.getBoundingClientRect(), cr=col.getBoundingClientRect();
          return [cr.left+10, lr.top+8, cr.width-20, lr.height-16];
        })()" 0))
               (pt (and (consp slot-r) (ecef-test-rect-abs win slot-r))))
          (when pt
            (ecef-test-xdotool "mousemove" "--sync" (number-to-string (car pt)) (number-to-string (cdr pt)) "click" "1"))
          (let ((modal-open (ecef-test-await
                             (equal (ecef-test-js vid "getComputedStyle(document.getElementById('event-modal')).display" 0) "block")
                             5)))
            (when modal-open
              (iter-yield-from (ecef-test-office--enter-insert-on-selector buf "#ev-title"))
              (ecef-test-xdotool "type" "--delay" "25" "Design Review")
              (iter-yield-from (ecef-test-office--exit-insert buf))
              (iter-yield-from (ecef-test-click-selector buf "#ev-save" 5)))
            (let ((evs (ecef-test-await
                        (let ((lst (ecef-test-js vid "window.__calEvents()" 0)))
                          (and (listp lst) (= (length lst) 1) lst))
                        5)))
              (ecef-test-report "cal-create-event"
                               (and evs (equal (plist-get (car evs) :title) "Design Review"))
                               (format "events=%S" evs)))))

        ;; 5c. Drag-and-drop reschedule event via real pointer drag
        (let* ((before (car-safe (ecef-test-js vid "window.__calEvents()" 0)))
               (drag-pts (ecef-test-js vid "(function(){
                 var ev=document.querySelector('.fc-event');
                 var cols=document.querySelectorAll('td.fc-timegrid-col');
                 if(!ev||cols.length<3)return null;
                 var er=ev.getBoundingClientRect(), c2=cols[2].getBoundingClientRect();
                 return [[er.left+er.width/2, er.top+er.height/2, 2, 2],
                         [c2.left+c2.width/2, er.top+er.height/2, 2, 2]];
               })()" 0)))
          (when (and (consp drag-pts) (= (length drag-pts) 2))
            (let ((p0 (ecef-test-rect-abs win (nth 0 drag-pts)))
                  (p1 (ecef-test-rect-abs win (nth 1 drag-pts))))
              (ecef-test-xdotool "mousemove" "--sync" (number-to-string (car p0)) (number-to-string (cdr p0))
                                "mousedown" "1"
                                "mousemove" "--sync" (number-to-string (/ (+ (car p0) (car p1)) 2)) (number-to-string (cdr p0))
                                "mousemove" "--sync" (number-to-string (car p1)) (number-to-string (cdr p1))
                                "mouseup" "1")))
          (let ((after (ecef-test-await
                        (let ((ev (car-safe (ecef-test-js vid "window.__calEvents()" 0))))
                          (and ev before (not (equal (plist-get ev :start) (plist-get before :start))) ev))
                        5)))
            (ecef-test-report "cal-drag-reschedule" (not (null after))
                             (format "before=%S after=%S" (plist-get before :start) (plist-get after :start)))))

        ;; 5d. Resize event duration by dragging bottom resizer handle
        (let* ((before (car-safe (ecef-test-js vid "window.__calEvents()" 0)))
               (res-pts (ecef-test-js vid "(function(){
                 var rz=document.querySelector('.fc-event-resizer-end');
                 var lane=document.querySelector('td.fc-timegrid-slot-lane[data-time=\"09:00:00\"]');
                 if(!rz||!lane)return null;
                 var rr=rz.getBoundingClientRect(), lr=lane.getBoundingClientRect();
                 return [[rr.left+rr.width/2, rr.top+rr.height/2, 2, 2],
                         [rr.left+rr.width/2, rr.top+rr.height/2+lr.height, 2, 2]];
               })()" 0)))
          (when (and (consp res-pts) (= (length res-pts) 2))
            (let ((p0 (ecef-test-rect-abs win (nth 0 res-pts)))
                  (p1 (ecef-test-rect-abs win (nth 1 res-pts))))
              (ecef-test-xdotool "mousemove" "--sync" (number-to-string (car p0)) (number-to-string (cdr p0))
                                "mousedown" "1"
                                "mousemove" "--sync" (number-to-string (car p1)) (number-to-string (cdr p1))
                                "mouseup" "1")))
          (let ((after (ecef-test-await
                        (let ((ev (car-safe (ecef-test-js vid "window.__calEvents()" 0))))
                          (and ev before (not (equal (plist-get ev :end) (plist-get before :end))) ev))
                        5)))
            (ecef-test-report "cal-resize-event" (not (null after))
                             (format "before-end=%S after-end=%S" (plist-get before :end) (plist-get after :end)))))

        ;; 5e. Web Notification
        (setq perm-ans t)
        (let ((t-not (float-time)))
          (iter-yield-from (ecef-test-click-selector buf "#remind-btn" 6))
          (let ((ev (ecef-test-await
                     (ecef-test-find-event ecef--evt-notification t-not vid
                                          (lambda (d) (equal (plist-get d :tag) "cal-remind")))
                     8)))
            (ecef-test-report "cal-web-notification"
                             (and ev
                                  (equal (plist-get (nth 4 ev) :title) "Meeting in 5m")
                                  (equal (plist-get (nth 4 ev) :body) "Design Review starts soon"))
                             (format "ev=%S" (and ev (nth 4 ev))))))
        (kill-buffer buf))

      ;;;; 6. Drive (Uploads, Downloads, OAuth Popup, Cross-Origin Partitioned Cookies)
      (let* ((buf (ecef-test-open (concat base "/drive-app.html") 25))
             (vid (buffer-local-value 'ecef--id buf)))
        (iter-yield-from (ecef-test-office--focus-view buf))

        ;; 6a. Upload via <input type="file"> chooser + SHA-256 verification
        (let* ((up-file (expand-file-name "upload-chooser.bin" ecef-test-office-out))
               (payload "ECEF-OFFICE-UPLOAD-PAYLOAD-2026\n"))
          (with-temp-file up-file (insert payload))
          (let ((want-sha (ecef-test-office--file-sha256 up-file)))
            (setq rf-override (lambda (_dir _init) up-file))
            (unwind-protect
                (progn
                  (iter-yield-from (ecef-test-click-selector buf "#file-input" 6))
                  (let ((res (ecef-test-await (ecef-test-js vid "window.__uploadResult" 0) 10)))
                    (ecef-test-report "drive-upload-chooser"
                                     (and res
                                          (equal (plist-get res :sha256) want-sha)
                                          (eql (plist-get res :size) (length payload)))
                                     (format "want=%s got=%S" want-sha res))))
              (setq rf-override nil))))

        ;; 6b. Upload via DataTransfer drop + SHA-256 verification
        (let* ((dnd-bytes "ECEF-DND-PAYLOAD-9876543210")
               (dnd-file (expand-file-name "upload-dnd.bin" ecef-test-office-out)))
          (with-temp-file dnd-file (insert dnd-bytes))
          (let ((want-sha (ecef-test-office--file-sha256 dnd-file))
                (b64 (base64-encode-string dnd-bytes t)))
            (ecef-test-js vid (format "window.__simulateDropFile('dnd.bin', %s)" (json-encode b64)) 0)
            (let ((res (ecef-test-await (ecef-test-js vid "window.__dndResult" 0) 10)))
              (ecef-test-report "drive-upload-dnd"
                               (and res (equal (plist-get res :sha256) want-sha))
                               (format "want=%s got=%S" want-sha res)))))

        ;; 6c. Download PDF, XLSX, DOCX, PNG and verify magic bytes, SHA-256 & parsed contents
        (let* ((meta-raw (ecef-test-call "python3" "-c"
                                         "import sys, urllib.request; print(urllib.request.urlopen(sys.argv[1]).read().decode())"
                                         (concat base "/fixtures/meta.json")))
               (meta (ecef-test-parse-json meta-raw))
               (formats '((:pdf "#dl-pdf" "sample.pdf")
                          (:xlsx "#dl-xlsx" "sample.xlsx")
                          (:docx "#dl-docx" "sample.docx")
                          (:png "#dl-png" "sample.png")))
               (all-ok t)
               (details nil))
          (dolist (spec formats)
            (let* ((k (nth 0 spec))
                   (sel (nth 1 spec))
                   (fname (nth 2 spec))
                   (dest (expand-file-name fname dl-dir))
                   (exp-sha (plist-get (plist-get meta k) :sha256))
                   (t-dl (float-time)))
              (when (file-exists-p dest) (delete-file dest))
              (iter-yield-from (ecef-test-click-selector buf sel 6))
              (let* ((ev (ecef-test-await
                          (ecef-test-find-event ecef--evt-download t-dl nil
                                               (lambda (d) (equal (plist-get d :state) "completed")))
                          12))
                     (got (and ev (plist-get (nth 4 ev) :path)))
                     (got-sha (and got (file-exists-p got) (ecef-test-office--file-sha256 got)))
                     (parsed-ok
                      (pcase k
                        (:pdf (ecef-test-office--verify-pdf got "ECEF Drive Sample PDF 2026"))
                        (:xlsx (ecef-test-office--verify-xlsx got "SUM(A1:B1)" "30"))
                        (:docx (ecef-test-office--verify-docx got "ECEF Drive Sample DOCX Document"))
                        (:png (ecef-test-office--verify-png-nonblank got 32 32)))))
                (unless (and (equal got-sha exp-sha) parsed-ok)
                  (setq all-ok nil))
                (push (format "%s:%S" fname (and (equal got-sha exp-sha) parsed-ok)) details))))
          (ecef-test-report "drive-download-formats" all-ok
                           (mapconcat #'identity (nreverse details) " ")))

        ;; 6d. OAuth popup (window.open -> Approve -> postMessage -> window.close)
        (let ((t-pop (float-time)))
          (iter-yield-from (ecef-test-click-selector buf "#oauth-btn" 6))
          (let* ((ev (ecef-test-await (ecef-test-find-event ecef--evt-new-view t-pop) 10))
                 (cid (and ev (nth 2 ev)))
                 (cbuf (and cid (ecef-test-await
                                 (let ((b (gethash cid ecef--views)))
                                   (and (buffer-live-p b)
                                        (equal (buffer-local-value 'ecef--title b) "OAuth Approve")
                                        b))
                                 10))))
            (when (buffer-live-p cbuf)
              (switch-to-buffer cbuf)
              (delete-other-windows)
              (redisplay t)
              (let ((cxid (ecef-test-office--view-xid cbuf)))
                (when cxid (ecef-test-await-geom cxid (selected-window) 6)))
              (iter-yield-from (ecef-test-click-selector cbuf "#approve-btn" 6)))
            (let* ((closed (and cid (ecef-test-await (null (gethash cid ecef--views)) 8)))
                   (tok (progn
                          (switch-to-buffer buf)
                          (ecef-test-await
                           (let ((s (ecef-test-js vid "document.getElementById('auth-status').textContent" 0)))
                             (and (equal s "tok-123") s))
                           6))))
              (ecef-test-report "drive-oauth-popup"
                               (and ev closed (equal tok "tok-123"))
                               (format "cid=%S closed=%S auth=%S" cid closed tok)))))

        ;; 6e. Dual-origin HTTPS SameSite=None; Secure; Partitioned iframe cookie
        (let* ((parent-url (format "https://127.0.0.1:%d/embed-parent.html?child=https://localhost:%d"
                                   https1 https2)))
          (iter-yield-from (ecef-test-office--nav-and-wait buf parent-url))
          (let ((m1 (ecef-test-await
                     (let ((msgs (ecef-test-js vid "window.__tpMessages" 0)))
                       (and (listp msgs) (>= (length msgs) 1) msgs))
                     10)))
            (when m1
              (ecef-test-js vid "window.__reloadChild()" 0))
            (let* ((m2 (and m1 (ecef-test-await
                                (let ((msgs (ecef-test-js vid "window.__tpMessages" 0)))
                                  (and (listp msgs) (>= (length msgs) 2) (nth 1 msgs)))
                                10)))
                   (srv-cookie (and m2 (plist-get m2 :serverCookie)))
                   (doc-cookie (and m2 (plist-get m2 :documentCookie))))
              (ecef-test-report "drive-xorigin-cookie-iframe"
                               (and (equal srv-cookie "chips_ok_42")
                                    (stringp doc-cookie)
                                    (string-match-p "ecef_tp_cookie=chips_ok_42" doc-cookie))
                               (format "m2=%S" m2)))))
        (kill-buffer buf)))))

(provide 'office)
;;; office.el ends here
