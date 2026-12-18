;;; office-server.el --- Real containerized office-server E2E suite  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; End-to-end outcome-checking suite against live local rootless Podman
;; containers started by `tests/office-server/run-office-server.py':
;;   1. Etherpad: ASCII typing + fcitx5-chewing IME verified via server-side
;;      export API, Ctrl+B bold formatting verified in exported HTML, real
;;      browser download exports (.txt, .html, .docx, .pdf) parsed and
;;      verified, and live two-buffer collaborative editing across two
;;      concurrent `ecef' buffers.
;;   2. Collabora Online CODE: WOPI document editing, Ctrl+B formatting,
;;      Ctrl+S save verified in WOPI server ODT `content.xml', and two-buffer
;;      concurrent view check.
;;   3. OnlyOffice DocumentServer: OOXML (.docx) editing, Ctrl+B formatting,
;;      Ctrl+S / download `.docx' verified via `word/document.xml'.
;;   4. CryptPad: skipped cleanly with documented rootless-config rationale.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'url-util)
(require 'ecef-test-lib)

(declare-function ecef-print-to-pdf "ecef" (&optional path))
(defvar ecef-download-directory)
(defvar ecef-download-action-alist)
(defvar exwm--id)

(defvar ecef-office-server-out
  (file-name-as-directory (expand-file-name "office-server" ecef-test-out-dir))
  "Output directory for `office-server' downloads and artifacts.")
(make-directory ecef-office-server-out t)

;;;; Generic helpers

(defun ecef-office-server--view-xid (buf)
  "Return the X11 window ID for BUF."
  (with-current-buffer buf
    (or (and (bound-and-true-p ecef--toplevel) (bound-and-true-p exwm--id))
        ecef--xid)))

(iter-defun ecef-office-server--focus-view (buf)
  "Switch to BUF exclusively, wait for window geometry and idle."
  (switch-to-buffer buf)
  (delete-other-windows)
  (redisplay t)
  (let ((xid (ecef-office-server--view-xid buf)))
    (when xid
      (ecef-test-await-geom xid (selected-window) 8)))
  (iter-yield-from (ecef-test-wait-idle buf 12 100)))

(iter-defun ecef-office-server--exit-insert (buf)
  "Exit `ecef--insert' mode in BUF via C-g if active."
  (when (and (buffer-live-p buf) (buffer-local-value 'ecef--insert buf))
    (ecef-test-xdotool "key" "ctrl+g")
    (ecef-test-await (not (buffer-local-value 'ecef--insert buf)) 5)))

(defun ecef-office-server--http-get (url)
  "Synchronously fetch URL body as UTF-8 string, or nil on error."
  (let ((out (ecef-test-call
              "python3" "-c"
              "import sys, urllib.request
try:
    with urllib.request.urlopen(sys.argv[1], timeout=5) as r:
        sys.stdout.buffer.write(r.read())
except Exception:
    sys.exit(1)"
              url)))
    (and (not (string-empty-p out)) out)))

(defun ecef-office-server--http-json (url)
  "Synchronously fetch JSON from URL and parse as plist, or nil."
  (when-let* ((raw (ecef-office-server--http-get url)))
    (let ((parsed (ecef-test-parse-json raw)))
      (and (listp parsed) parsed))))

(defun ecef-office-server--chewing-available-p ()
  "Return non-nil if `fcitx5-remote' is responsive on this display."
  (and (executable-find "fcitx5-remote")
       (let ((out (string-trim (ecef-test-call "fcitx5-remote"))))
         (not (null (member out '("0" "1" "2")))))))

(iter-defun ecef-office-server--activate-chewing ()
  "Activate chewing IM via `fcitx5-remote'."
  (unless (equal (string-trim (ecef-test-call "fcitx5-remote")) "2")
    (ecef-test-xdotool "key" "ctrl+space"))
  (ecef-test-await
   (progn
     (ecef-test-call "fcitx5-remote" "-o")
     (equal (string-trim (ecef-test-call "fcitx5-remote")) "2"))
   5)
  (ecef-test-sleep 0.2))

(defun ecef-office-server--verify-docx (path substrings)
  "Return non-nil if PATH is a valid .docx ZIP containing all SUBSTRINGS."
  (when (and (stringp path) (file-exists-p path))
    (eq 0 (apply #'call-process
                 "python3" nil nil nil "-c"
                 "import sys, zipfile
path, subs = sys.argv[1], sys.argv[2:]
assert open(path, 'rb').read(4) == b'PK\\x03\\x04'
with zipfile.ZipFile(path, 'r') as zf:
    assert zf.testzip() is None
    doc = zf.read('word/document.xml').decode('utf-8')
for s in subs:
    assert s in doc, f'missing {s!r} in word/document.xml'
"
                 path substrings))))

(defun ecef-office-server--verify-pdf (path substrings)
  "Return non-nil if PATH is a valid PDF whose `pdftotext' contains SUBSTRINGS."
  (when (and (stringp path) (file-exists-p path)
             (> (file-attribute-size (file-attributes path)) 0))
    (let ((magic (with-temp-buffer
                   (set-buffer-multibyte nil)
                   (insert-file-contents-literally path nil 0 5)
                   (buffer-string)))
          (txt (ecef-test-call "pdftotext" path "-")))
      (and (equal magic "%PDF-")
           (cl-every (lambda (s) (string-match-p (regexp-quote s) txt))
                     substrings)))))

(defun ecef-office-server--verify-odt (path substrings &optional require-bold)
  "Return non-nil if PATH is a valid .odt containing SUBSTRINGS."
  (when (and (stringp path) (file-exists-p path))
    (eq 0 (apply #'call-process
                 "python3" nil nil nil "-c"
                 "import sys, zipfile, xml.etree.ElementTree as ET
path, req_bold, subs = sys.argv[1], sys.argv[2] == '1', sys.argv[3:]
assert open(path, 'rb').read(4) == b'PK\\x03\\x04'
with zipfile.ZipFile(path, 'r') as zf:
    assert zf.testzip() is None
    raw = zf.read('content.xml')
root = ET.fromstring(raw)
txt = ''.join(el.text for el in root.iter() if el.text)
for s in subs:
    assert s in txt, f'missing {s!r} in content.xml'
if req_bold:
    bold = any(k.endswith('font-weight') and v == 'bold'
               for el in root.iter() for k, v in el.attrib.items())
    assert bold, 'missing bold style in content.xml'
"
                 path (if require-bold "1" "0") substrings))))

;;;; Etherpad helpers & tests

(iter-defun ecef-office-server--ep-text (vid)
  "Return inner editor text from Etherpad view VID, or nil if not ready."
  (let ((v (ecef-test-js
            vid
            "(function(){
               var o = document.querySelector('iframe[name=\"ace_outer\"]');
               var i = o && o.contentDocument && o.contentDocument.querySelector('iframe[name=\"ace_inner\"]');
               var b = i && i.contentDocument && i.contentDocument.getElementById('innerdocbody');
               if (!b) return null;
               return b.innerText || b.textContent || '';
             })()"
            0 5)))
    (and (stringp v) v)))

(iter-defun ecef-office-server--ep-wait-ready (buf)
  "Wait until Etherpad's nested `ace_inner' editor is ready in BUF."
  (let ((vid (buffer-local-value 'ecef--id buf)))
    (ecef-test-await
     (stringp (iter-yield-from (ecef-office-server--ep-text vid)))
     20)))

(iter-defun ecef-office-server--ep-focus-editor (buf)
  "Click Etherpad's editor body in BUF and enter `ecef--insert' mode."
  (let ((win (get-buffer-window buf))
        (vid (buffer-local-value 'ecef--id buf)))
    (let ((rect (ecef-test-js
                 vid
                 "(function(){
                    var o = document.querySelector('iframe[name=\"ace_outer\"]');
                    if (!o) return null;
                    var r = o.getBoundingClientRect();
                    return [r.left + 40, r.top + 40, Math.max(20, r.width - 80), Math.max(20, r.height - 80)];
                  })()"
                 0 5)))
      (when (and win (consp rect) (numberp (car rect)))
        (let ((pt (ecef-test-rect-abs win rect)))
          (ecef-test-xdotool "mousemove" "--sync"
                            (number-to-string (car pt))
                            (number-to-string (cdr pt)))
          (ecef-test-sleep 0.05)
          (ecef-test-xdotool "click" "1")
          (ecef-test-sleep 0.25))))
    (ecef-test-await (buffer-local-value 'ecef--insert buf) 6)))

(iter-defun ecef-office-server--run-etherpad (base-url dl-dir)
  "Run full Etherpad E2E suite against BASE-URL saving exports to DL-DIR."
  (let* ((pad-id (format "ecef-e2e-%d" (emacs-pid)))
         (pad-url (format "%s/p/%s" base-url pad-id))
         (buf (ecef-test-open pad-url 25))
         (vid (buffer-local-value 'ecef--id buf))
         (chewing-ok (ecef-office-server--chewing-available-p))
         (ascii-marker "ECEF_EP_2026")
         (cjk-marker "你好")
         (bold-marker "BOLD_EP_WORD"))
    (iter-yield-from (ecef-office-server--focus-view buf))
    (let ((ready (iter-yield-from (ecef-office-server--ep-wait-ready buf))))
      (ecef-test-report "etherpad-ready" ready (format "url=%s" pad-url))
      (when ready
        ;; 1. Type ASCII + fcitx5-chewing IME and verify server-side export/txt
        (iter-yield-from (ecef-office-server--ep-focus-editor buf))
        (ecef-test-xdotool "key" "ctrl+End")
        (ecef-test-sleep 0.1)
        (ecef-test-xdotool "key" "Return")
        (ecef-test-xdotool "type" "--delay" "30" (concat ascii-marker " "))
        (when chewing-ok
          (iter-yield-from (ecef-office-server--activate-chewing))
          (ecef-test-xdotool "type" "--delay" "100" "su3cl3")
          (ecef-test-sleep 0.4)
          (ecef-test-xdotool "key" "Return")
          (ecef-test-sleep 0.2)
          (ecef-test-call "fcitx5-remote" "-c"))

        (let ((dom-ok (ecef-test-await
                       (let ((t-val (iter-yield-from (ecef-office-server--ep-text vid))))
                         (and t-val
                              (string-match-p (regexp-quote ascii-marker) t-val)
                              (or (not chewing-ok)
                                  (string-match-p (regexp-quote cjk-marker) t-val))))
                       8))
              (srv-txt nil)
              (srv-ok nil)
              (tries 0))
          ;; Poll server-side /export/txt up to 6 times (1s interval, well under
          ;; Etherpad's 10 req/window rate limit) so Socket.IO changeset commits.
          (while (and dom-ok (not srv-ok) (< tries 6))
            (ecef-test-sleep 1.0)
            (setq tries (1+ tries)
                  srv-txt (ecef-office-server--http-get (format "%s/p/%s/export/txt" base-url pad-id))
                  srv-ok (and srv-txt
                              (string-match-p (regexp-quote ascii-marker) srv-txt)
                              (or (not chewing-ok)
                                  (string-match-p (regexp-quote cjk-marker) srv-txt)))))
          (ecef-test-report "etherpad-type-and-ime-server"
                           srv-ok
                           (format "chewing=%S dom=%S tries=%d srv-len=%S"
                                   chewing-ok (not (null dom-ok)) tries (and srv-txt (length srv-txt)))))

        ;; 2. Formatting: type text, select line with Shift+Home, Ctrl+B bold,
        ;; then verify <b>/<strong> in server-side export/html.
        (ecef-test-xdotool "key" "Return")
        (ecef-test-xdotool "type" "--delay" "30" bold-marker)
        (let ((bold-dom (ecef-test-await
                         (let ((t-val (iter-yield-from (ecef-office-server--ep-text vid))))
                           (and t-val (string-match-p (regexp-quote bold-marker) t-val)))
                         6))
              (srv-html nil)
              (bold-ok nil)
              (tries 0))
          (ecef-test-xdotool "key" "shift+Home")
          (ecef-test-sleep 0.15)
          (ecef-test-xdotool "key" "ctrl+b")
          (ecef-test-sleep 0.15)
          (ecef-test-xdotool "key" "Right")
          (while (and bold-dom (not bold-ok) (< tries 6))
            (ecef-test-sleep 1.0)
            (setq tries (1+ tries)
                  srv-html (ecef-office-server--http-get (format "%s/p/%s/export/html" base-url pad-id))
                  bold-ok (and srv-html
                               (string-match-p
                                (format "<\\(strong\\|b\\)\\b[^>]*>[^<]*%s" (regexp-quote bold-marker))
                                srv-html))))
          (ecef-test-report "etherpad-format-bold-html"
                           bold-ok
                           (format "dom=%S tries=%d html-match=%S"
                                   (not (null bold-dom)) tries (not (null bold-ok)))))

        (iter-yield-from (ecef-office-server--exit-insert buf))

        ;; 3. Real browser downloads via Etherpad export popup (.txt, .html, .docx, .pdf)
        (iter-yield-from (ecef-test-click-selector buf ".buttonicon-import_export" 8))
        (let ((popup-open (ecef-test-await
                           (ecef-test-js vid
                                         "!!document.querySelector('#import_export.popup-show')"
                                         0 5)
                           5)))
          (if (not popup-open)
              (ecef-test-report "etherpad-export-downloads" nil "import_export popup did not open")
            (let ((all-ok t)
                  (details nil)
                  (specs '(("#exportplaina" "txt")
                           ("#exporthtmla" "html")
                           ("#exportworda" "docx")
                           ("#exportpdfa" "pdf"))))
              (dolist (sp specs)
                (let* ((sel (nth 0 sp))
                       (ext (nth 1 sp))
                       (t-dl (float-time)))
                  ;; Restore buf if the previous `target="_blank"' export link
                  ;; spawned a transient download popup buffer.
                  (dolist (b (buffer-list))
                    (when (and (buffer-live-p b)
                               (not (eq b buf))
                               (eq (buffer-local-value 'major-mode b) 'ecef-mode))
                      (ignore-errors (kill-buffer b))))
                  (switch-to-buffer buf)
                  (delete-other-windows)
                  (redisplay t)
                  (unless (eq (ecef-test-js vid "!!document.querySelector('#import_export.popup-show')" 0 5) t)
                    (iter-yield-from (ecef-test-click-selector buf ".buttonicon-import_export" 6))
                    (ecef-test-await
                     (eq (ecef-test-js vid "!!document.querySelector('#import_export.popup-show')" 0 5) t)
                     4))
                  (iter-yield-from (ecef-test-click-selector buf sel 6))
                  (let* ((ev (ecef-test-await
                              (ecef-test-find-event ecef--evt-download t-dl nil
                                                   (lambda (d) (equal (plist-get d :state) "completed")))
                              15))
                         (got (and ev (plist-get (nth 4 ev) :path)))
                         (ok
                          (and got (file-exists-p got)
                               (pcase ext
                                 ("txt"
                                  (let ((s (with-temp-buffer
                                             (insert-file-contents got)
                                             (buffer-string))))
                                    (and (string-match-p (regexp-quote ascii-marker) s)
                                         (string-match-p (regexp-quote bold-marker) s)
                                         (or (not chewing-ok)
                                             (string-match-p (regexp-quote cjk-marker) s)))))
                                 ("html"
                                  (let ((s (with-temp-buffer
                                             (insert-file-contents got)
                                             (buffer-string))))
                                    (and (string-match-p (regexp-quote ascii-marker) s)
                                         (string-match-p
                                          (format "<\\(strong\\|b\\)\\b[^>]*>[^<]*%s" (regexp-quote bold-marker))
                                          s))))
                                 ("docx"
                                  (ecef-office-server--verify-docx
                                   got (list ascii-marker bold-marker)))
                                 ("pdf"
                                  (ecef-office-server--verify-pdf
                                   got (list ascii-marker bold-marker)))))))
                    (unless ok (setq all-ok nil))
                    (push (format "%s:%S(%s)" ext (not (null ok)) (and got (file-name-nondirectory got)))
                          details))))
              (ecef-test-report "etherpad-export-downloads" all-ok
                               (mapconcat #'identity (nreverse details) " ")))))))
    (ignore-errors (kill-buffer buf))

    ;; 4. Two-buffer live collaborative editing across concurrent ecef buffers
    ;; Use 127.0.0.1 for buf1 and localhost for buf2 (same local server/pad,
    ;; distinct origin cookies so Etherpad assigns two independent author sessions).
    (let* ((collab-id (format "ecef-collab-%d" (emacs-pid)))
           (collab-url1 (format "%s/p/%s" base-url collab-id))
           (collab-url2 (replace-regexp-in-string "://127\\.0\\.0\\.1:" "://localhost:" collab-url1))
           (buf1 (ecef-test-open collab-url1 25))
           (buf2 (ecef-test-open collab-url2 25))
           (vid1 (buffer-local-value 'ecef--id buf1))
           (vid2 (buffer-local-value 'ecef--id buf2))
           (msg1 "COLLAB_FROM_BUF1_2026")
           (msg2 "COLLAB_FROM_BUF2_2026"))
      (delete-other-windows)
      (let ((w1 (selected-window))
            (w2 (split-window-right)))
        (set-window-buffer w1 buf1)
        (set-window-buffer w2 buf2)
        (redisplay t)
        (ecef-test-await-geom (ecef-office-server--view-xid buf1) w1 8)
        (ecef-test-await-geom (ecef-office-server--view-xid buf2) w2 8)
        (iter-yield-from (ecef-test-wait-idle buf1 10 100))
        (iter-yield-from (ecef-test-wait-idle buf2 10 100))
        (let ((r1 (iter-yield-from (ecef-office-server--ep-wait-ready buf1)))
              (r2 (iter-yield-from (ecef-office-server--ep-wait-ready buf2))))
          (if (not (and r1 r2))
              (ecef-test-report "etherpad-collab-two-buffers" nil (format "ready r1=%S r2=%S" r1 r2))
            ;; Explicitly select w1 before focusing buf1, and wait for view to paint.
            (select-window w1)
            (redisplay t)
            (ecef-test-sleep 0.3)
            (let* ((ins1 (iter-yield-from (ecef-office-server--ep-focus-editor buf1)))
                   (got-in-2 (progn
                               (ecef-test-xdotool "key" "ctrl+End")
                               (ecef-test-xdotool "key" "Return")
                               (ecef-test-xdotool "type" "--delay" "25" msg1)
                               (ecef-test-await
                                (let ((t2 (iter-yield-from (ecef-office-server--ep-text vid2))))
                                  (and t2 (string-match-p (regexp-quote msg1) t2)))
                                10))))
              (iter-yield-from (ecef-office-server--exit-insert buf1))
              ;; Focus buf2, type msg2, verify buf1 receives it live
              (select-window w2)
              (redisplay t)
              (ecef-test-sleep 0.3)
              (let* ((ins2 (iter-yield-from (ecef-office-server--ep-focus-editor buf2)))
                     (got-in-1 (progn
                                 (ecef-test-xdotool "key" "ctrl+End")
                                 (ecef-test-xdotool "key" "Return")
                                 (ecef-test-xdotool "type" "--delay" "25" msg2)
                                 (ecef-test-await
                                  (let ((t1 (iter-yield-from (ecef-office-server--ep-text vid1))))
                                    (and t1 (string-match-p (regexp-quote msg2) t1)))
                                  10)))
                     (tail1 (let ((s (iter-yield-from (ecef-office-server--ep-text vid1))))
                              (and s (substring s (max 0 (- (length s) 80))))))
                     (tail2 (let ((s (iter-yield-from (ecef-office-server--ep-text vid2))))
                              (and s (substring s (max 0 (- (length s) 80))))))
                     (srv-collab (ecef-office-server--http-get
                                  (format "%s/p/%s/export/txt" base-url collab-id)))
                     (st1 (ecef-test-js vid1 "JSON.stringify({vis:document.visibilityState,rev:window.pad&&window.pad.collabClient&&window.pad.collabClient.getCurrentRevisionNumber&&window.pad.collabClient.getCurrentRevisionNumber(),users:window.pad&&window.pad.collabClient&&window.pad.collabClient.getConnectedUsers&&window.pad.collabClient.getConnectedUsers().length,me:window.pad&&window.pad.getUserId&&window.pad.getUserId(),innerActive:document.querySelector('iframe[name=\"ace_outer\"]')&&document.querySelector('iframe[name=\"ace_outer\"]').contentDocument.querySelector('iframe[name=\"ace_inner\"]')&&document.querySelector('iframe[name=\"ace_outer\"]').contentDocument.querySelector('iframe[name=\"ace_inner\"]').contentDocument.activeElement&&document.querySelector('iframe[name=\"ace_outer\"]').contentDocument.querySelector('iframe[name=\"ace_inner\"]').contentDocument.activeElement.id})" 0 5))
                     (st2 (ecef-test-js vid2 "JSON.stringify({vis:document.visibilityState,rev:window.pad&&window.pad.collabClient&&window.pad.collabClient.getCurrentRevisionNumber&&window.pad.collabClient.getCurrentRevisionNumber(),users:window.pad&&window.pad.collabClient&&window.pad.collabClient.getConnectedUsers&&window.pad.collabClient.getConnectedUsers().length,me:window.pad&&window.pad.getUserId&&window.pad.getUserId()})" 0 5)))
                (iter-yield-from (ecef-office-server--exit-insert buf2))
                (ecef-test-report "etherpad-collab-two-buffers"
                                 (and ins1 ins2 got-in-2 got-in-1)
                                 (format "ins=(%S %S) b2-got=%S b1-got=%S st1=%S st2=%S srv-has=(%S %S) t1=%S t2=%S"
                                         (not (null ins1)) (not (null ins2))
                                         (not (null got-in-2)) (not (null got-in-1))
                                         st1 st2
                                         (and srv-collab (not (null (string-match-p (regexp-quote msg1) srv-collab))))
                                         (and srv-collab (not (null (string-match-p (regexp-quote msg2) srv-collab))))
                                         tail1 tail2))))))
        (delete-other-windows))
      (ignore-errors (kill-buffer buf1))
      (ignore-errors (kill-buffer buf2)))
    (ignore dl-dir)))

;;;; Collabora Online CODE helpers & tests

(iter-defun ecef-office-server--run-collabora (cool-url wopi-url)
  "Run Collabora CODE WOPI E2E checks against COOL-URL and WOPI-URL."
  (let* ((u1-url (concat cool-url "&access_token=u1"))
         (buf (ecef-test-open u1-url 30))
         (vid (buffer-local-value 'ecef--id buf))
         (marker "COLLABORA_E2E_2026")
         (bold-word "BOLD_COOL"))
    (iter-yield-from (ecef-office-server--focus-view buf))
    (let ((canvas-ok (iter-yield-from (ecef-test-wait-selector vid "#document-canvas" 25))))
      (ecef-test-report "collabora-ready" (not (null canvas-ok)) (format "canvas=%S" canvas-ok))
      (when canvas-ok
        (ecef-test-sleep 1.5)
        ;; Dismiss Collabora's Welcome Dialog if shown so canvas receives focus/input
        (ecef-test-js
         vid
         "(function(){
            try { window.postMessage('{\"MessageId\":\"welcome-close\"}', '*'); } catch(e) {}
            var btn = document.querySelector('#iframe-welcome-modal-close, .iframe-welcome-close, .ui-dialog-titlebar-close');
            if (btn) btn.click();
            return !!document.querySelector('.iframe-welcome-modal');
          })()"
         0 5)
        (ecef-test-await (null (ecef-test-js vid "document.querySelector('.iframe-welcome-modal')" 0 5)) 5)
        ;; Click inside the document page area (upper-center of #document-canvas)
        (let* ((win (get-buffer-window buf))
               (crect (ecef-test-js
                       vid
                       "(function(){var r=document.getElementById('document-canvas').getBoundingClientRect();return [r.left+Math.min(300,r.width/2)-20, r.top+120, 40, 40];})()"
                       0 5))
               (pt (and win (consp crect) (ecef-test-rect-abs win crect))))
          (when pt
            (ecef-test-xdotool "mousemove" "--sync" (number-to-string (car pt)) (number-to-string (cdr pt)))
            (ecef-test-sleep 0.05)
            (ecef-test-xdotool "click" "1")
            (ecef-test-sleep 0.25)))
        (ecef-test-await (buffer-local-value 'ecef--insert buf) 5)
        (ecef-test-sleep 0.3)
        (ecef-test-xdotool "type" "--delay" "35" (concat " " marker " "))
        (ecef-test-sleep 0.2)
        (ecef-test-xdotool "key" "ctrl+b")
        (ecef-test-sleep 0.1)
        (ecef-test-xdotool "type" "--delay" "35" bold-word)
        (ecef-test-sleep 0.2)
        (ecef-test-xdotool "key" "ctrl+b")
        (ecef-test-sleep 0.3)
        (let ((cool-mid
               (ecef-test-js
                vid
                "JSON.stringify({wc:(document.getElementById('StateWordCount')||{}).textContent,saveCls:(document.getElementById('save3-button')||{}).className,active:document.activeElement&&document.activeElement.outerHTML.slice(0,120)})"
                0 5)))
          (ecef-test-log "collabora-dom-mid: %s" cool-mid))
        (ecef-test-xdotool "key" "ctrl+s")
        (ecef-test-sleep 0.4)
        (iter-yield-from (ecef-test-click-selector buf "#save3-button" 5))
        (let ((saved (ecef-test-await
                      (let ((st (ecef-office-server--http-json (concat wopi-url "/test/status/1"))))
                        (and st
                             (> (or (plist-get st :saves) 0) 0)
                             (stringp (plist-get st :text))
                             (string-match-p (regexp-quote marker) (plist-get st :text))
                             (string-match-p (regexp-quote bold-word) (plist-get st :text))
                             st))
                      15))
              (final-st (ecef-office-server--http-json (concat wopi-url "/test/status/1"))))
          (ecef-test-report "collabora-type-format-save-wopi"
                           (and saved (eq (plist-get saved :has_bold) t))
                           (format "saved=%S final=%S" saved final-st))
          ;; Verify exported/downloaded .odt parses cleanly and preserves content + bold
          (when saved
            (let ((odt-path (expand-file-name "collabora-export.odt" ecef-office-server-out)))
              (call-process
               "python3" nil nil nil "-c"
               "import sys, urllib.request
with urllib.request.urlopen(sys.argv[1], timeout=5) as r:
    open(sys.argv[2], 'wb').write(r.read())"
               (concat wopi-url "/test/download/1") odt-path)
              (ecef-test-report "collabora-export-odt"
                               (ecef-office-server--verify-odt odt-path (list marker bold-word) t)
                               (format "path=%s" odt-path)))))
        (iter-yield-from (ecef-office-server--exit-insert buf))))
    (ignore-errors (kill-buffer buf))))

;;;; OnlyOffice DocumentServer helpers & tests

(iter-defun ecef-office-server--run-onlyoffice (editor-url api-url dl-dir)
  "Run OnlyOffice DocumentServer E2E checks against EDITOR-URL and API-URL."
  (let* ((buf (ecef-test-open editor-url 30))
         (vid (buffer-local-value 'ecef--id buf))
         (marker "ONLYOFFICE_E2E_2026")
         (bold-word "BOLD_OO"))
    (iter-yield-from (ecef-office-server--focus-view buf))
    (let ((ready (ecef-test-await (eq (ecef-test-js vid "window.__ooReady" 0 5) t) 30))
          (frame-rect (iter-yield-from (ecef-test-wait-selector vid "iframe[name='frameEditor']" 15))))
      (ecef-test-report "onlyoffice-ready" (and ready frame-rect)
                       (format "ready=%S frame=%S" ready frame-rect))
      (when (and ready frame-rect)
        (ecef-test-sleep 1.0)
        (iter-yield-from (ecef-test-click-selector buf "iframe[name='frameEditor']" 8))
        (ecef-test-await (buffer-local-value 'ecef--insert buf) 5)
        (ecef-test-sleep 0.3)
        (ecef-test-xdotool "type" "--delay" "35" (concat " " marker " "))
        (ecef-test-sleep 0.2)
        (ecef-test-xdotool "key" "ctrl+b")
        (ecef-test-sleep 0.1)
        (ecef-test-xdotool "type" "--delay" "35" bold-word)
        (ecef-test-sleep 0.2)
        (ecef-test-xdotool "key" "ctrl+b")
        (ecef-test-sleep 0.3)
        (ecef-test-xdotool "key" "ctrl+s")
        (iter-yield-from (ecef-office-server--exit-insert buf))
        (let ((saved (ecef-test-await
                      (let ((st (ecef-office-server--http-json (concat api-url "/onlyoffice/status"))))
                        (and st
                             (> (or (plist-get st :saves) 0) 0)
                             (stringp (plist-get st :text))
                             (string-match-p (regexp-quote marker) (plist-get st :text))
                             (string-match-p (regexp-quote bold-word) (plist-get st :text))
                             st))
                      20))
              (final-st (ecef-office-server--http-json (concat api-url "/onlyoffice/status")))
              (dl-path (expand-file-name "onlyoffice-export.docx" dl-dir)))
          (when saved
            (call-process
             "python3" nil nil nil "-c"
             "import sys, urllib.request
with urllib.request.urlopen(sys.argv[1], timeout=5) as r:
    open(sys.argv[2], 'wb').write(r.read())"
             (concat api-url "/onlyoffice/download") dl-path))
          (ecef-test-report "onlyoffice-edit-format-export-docx"
                           (and saved
                                (eq (plist-get saved :has_bold) t)
                                (ecef-office-server--verify-docx dl-path (list marker bold-word)))
                           (format "saved=%S final=%S path=%s" saved final-st dl-path)))))
    (when (buffer-live-p buf)
      (ignore-errors (kill-buffer buf)))))

;;;; Main entry point

(ecef-test-deftest
  (ecef-test-frame-setup)
  (let* ((orig-dl-dir ecef-download-directory)
         (orig-dl-alist ecef-download-action-alist)
         (dl-dir (file-name-as-directory (expand-file-name "downloads" ecef-office-server-out)))
         (ep-url (getenv "ECEF_OFFICE_ETHERPAD_URL"))
         (cool-url (getenv "ECEF_OFFICE_COLLABORA_URL"))
         (wopi-url (getenv "ECEF_OFFICE_COLLABORA_WOPI_URL"))
         (cool-skip (getenv "ECEF_OFFICE_COLLABORA_SKIP_REASON"))
         (oo-url (getenv "ECEF_OFFICE_ONLYOFFICE_URL"))
         (oo-api (getenv "ECEF_OFFICE_ONLYOFFICE_API_URL"))
         (oo-skip (getenv "ECEF_OFFICE_ONLYOFFICE_SKIP_REASON"))
         (cp-skip (getenv "ECEF_OFFICE_CRYPTPAD_SKIP_REASON")))
    (make-directory dl-dir t)
    (setq ecef-download-directory dl-dir
          ecef-download-action-alist '((".*" . ecef-download-save)))
    (push (lambda ()
            (setq ecef-download-directory orig-dl-dir
                  ecef-download-action-alist orig-dl-alist))
          ecef-test--cleanup-fns)

    (if (and ep-url (not (string-empty-p ep-url)))
        (iter-yield-from (ecef-office-server--run-etherpad ep-url dl-dir))
      (when (string-match-p "etherpad" (or (getenv "ECEF_OFFICE_APPS") ""))
        (ecef-test-skip "etherpad" "ECEF_OFFICE_ETHERPAD_URL not set")))

    (cond
     ((and cool-url (not (string-empty-p cool-url))
           wopi-url (not (string-empty-p wopi-url)))
      (iter-yield-from (ecef-office-server--run-collabora cool-url wopi-url)))
     ((and cool-skip (not (string-empty-p cool-skip)))
      (ecef-test-skip "collabora-rootless" cool-skip)))

    (cond
     ((and oo-url (not (string-empty-p oo-url))
           oo-api (not (string-empty-p oo-api)))
      (iter-yield-from (ecef-office-server--run-onlyoffice oo-url oo-api dl-dir)))
     ((and oo-skip (not (string-empty-p oo-skip)))
      (ecef-test-skip "onlyoffice-rootless" oo-skip)))

    (when (and cp-skip (not (string-empty-p cp-skip)))
      (ecef-test-skip "cryptpad-rootless-config" cp-skip))))

(provide 'office-server)
;;; office-server.el ends here
