;;; office-ime.el --- Productivity IME (fcitx5-chewing) suite  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Run via: tests/ime-run.sh office-ime
;;
;; Verifies `fcitx5-chewing' Zhuyin composition, candidate window spot-tracking
;; at 1x and 2x HiDPI, and committed CJK text end-to-end across:
;; 1. Quill 2.x DOM `contenteditable' rich-text editor (`docs-app.html`)
;; 2. Canvas-rendered editor with dynamically positioned hidden <textarea>
;;    (`canvas-docs.html`, Google Docs pattern)
;; 3. SheetJS spreadsheet cell editor (`sheets-app.html`)

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'ecef-test-lib)
(require 'ecef-scroll)

(defvar ecef-test-office-ime-dir
  (expand-file-name "office" (file-name-directory (or load-file-name buffer-file-name)))
  "Directory containing `server.py' and office HTML fixtures.")

(defun ecef-test-office-ime--start-server ()
  "Start `tests/office/server.py' and return HTTP port."
  (let* ((script (expand-file-name "server.py" ecef-test-office-ime-dir))
         (proc (ecef-test-start-proc "python3" "-u" script))
         (deadline (+ (float-time) 15))
         (http-port nil)
         (ready nil))
    (push (lambda () (when (process-live-p proc) (delete-process proc)))
          ecef-test--cleanup-fns)
    (while (and (not ready) (< (float-time) deadline))
      (accept-process-output proc 0.05)
      (with-current-buffer (process-buffer proc)
        (goto-char (point-min))
        (when (re-search-forward "^PORTS \\([0-9]+\\) " nil t)
          (setq http-port (string-to-number (match-string 1))))
        (goto-char (point-min))
        (when (re-search-forward "^READY$" nil t)
          (setq ready t))))
    (when ready http-port)))

(defun ecef-test-office-ime--remote (&rest args)
  "Invoke `fcitx5-remote' with ARGS and return trimmed stdout."
  (string-trim (apply #'ecef-test-call "fcitx5-remote" args)))

(defun ecef-test-office-ime--evlog-has (log prefix)
  "Return non-nil if any entry in LOG starts with PREFIX."
  (cl-some (lambda (e) (and (stringp e) (string-prefix-p prefix e))) log))

(defun ecef-test-office-ime--fcitx-window ()
  "Return (W H X Y) of visible `Fcitx5 Input Window', or nil."
  (let ((wins (ecef-test-call "sh" "-c" "xwininfo -root -tree | grep -i 'Fcitx5 Input Window'"))
        (pos 0)
        (found nil))
    (while (and (not found)
                (string-match
                 "\\(0x[0-9a-fA-F]+\\)[^\n]*?\\([0-9]+\\)x\\([0-9]+\\)\\+\\(-?[0-9]+\\)\\+\\(-?[0-9]+\\)"
                 wins pos))
      (let* ((end (match-end 0))
             (wid (match-string 1 wins))
             (geo (mapcar (lambda (i) (string-to-number (match-string i wins))) '(2 3 4 5))))
        (if (and (> (nth 0 geo) 1) (> (nth 1 geo) 1)
                 (string-match-p "Map State:[ \t]+IsViewable"
                                 (ecef-test-call "xwininfo" "-id" wid)))
            (setq found geo)
          (setq pos (or (string-match "\n" wins end) (length wins))))))
    found))

(defun ecef-test-office-ime--set-xft-dpi (dpi)
  "Merge `Xft.dpi: DPI' into Xrdb."
  (with-temp-buffer
    (insert (format "Xft.dpi: %d\n" dpi))
    (call-process-region (point-min) (point-max) "xrdb" nil nil nil "-merge")))

(iter-defun ecef-test-office-ime--activate-chewing ()
  "Ensure chewing IM is active via `fcitx5-remote'."
  (unless (equal (ecef-test-office-ime--remote) "2")
    (ecef-test-xdotool "key" "ctrl+space"))
  (ecef-test-await
   (progn
     (ecef-test-office-ime--remote "-o")
     (equal (ecef-test-office-ime--remote) "2"))
   5)
  (ecef-test-sleep 0.2))

(iter-defun ecef-test-office-ime--check-canvas-spot (url scale-val tag)
  "Check fcitx5 candidate popup tracks canvas caret at SCALE-VAL (labeled TAG)."
  (setq ecef-scale-factor scale-val)
  (ecef-test-office-ime--set-xft-dpi (round (* 96 scale-val)))
  (ecef-test-cleanup-views)
  (ecef-test-sleep 0.2)
  (let* ((buf (ecef-test-open url 25))
         (vid (buffer-local-value 'ecef--id buf))
         (vxid (buffer-local-value 'ecef--xid buf)))
    (switch-to-buffer buf)
    (delete-other-windows)
    (redisplay t)
    (ecef-test-await-geom vxid (selected-window) 8)
    (iter-yield-from (ecef-test-wait-idle buf 10 50))
    (iter-yield-from (ecef-test-click-selector buf "#doc-canvas" 8))
    (ecef-test-await (buffer-local-value 'ecef--insert buf) 5)
    (iter-yield-from (ecef-test-office-ime--activate-chewing))
    (ecef-test-await (not (ecef-test-office-ime--fcitx-window)) 3)
    (let* ((vinfo (ecef-test-x-info vxid))
           (vx (plist-get vinfo :abs-x))
           (vy (plist-get vinfo :abs-y))
           (c1 (ecef-test-js vid "window.__canvasDoc.caretRect" 0))
           (dpr (ecef-test-js vid "window.devicePixelRatio" 0))
           (wait-s (if (getenv "ECEF_TEST_SAN") 6 4)))
      (ecef-test-xdotool "type" "--delay" "100" "su3")
      (ecef-test-xdotool "key" "--delay" "50" "Down")
      (let* ((g1 (ecef-test-await (ecef-test-office-ime--fcitx-window) wait-s))
             (wx1 (and g1 (nth 2 g1)))
             (wy1 (and g1 (nth 3 g1)))
             (exp-x1 (and vx c1 dpr (+ vx (round (* dpr (plist-get c1 :absLeft))))))
             (exp-y1 (and vy c1 dpr (+ vy (round (* dpr (plist-get c1 :absTop))))))
             (ok1 (and g1 exp-x1 exp-y1
                       (<= (- exp-x1 80) wx1 (+ exp-x1 180))
                       (<= (- exp-y1 40) wy1 (+ exp-y1 120)))))
        (ecef-test-xdotool "key" "Escape")
        (ecef-test-await (not (ecef-test-office-ime--fcitx-window)) 3)
        (ecef-test-xdotool "key" "Return")
        (ecef-test-sleep 0.3)
        ;; Advance caret further right and to line 2, open candidate popup again
        (ecef-test-xdotool "key" "Return")
        (ecef-test-sleep 0.15)
        (let ((c2 (ecef-test-js vid "window.__canvasDoc.caretRect" 0)))
          (ecef-test-xdotool "type" "--delay" "100" "cl3")
          (ecef-test-xdotool "key" "--delay" "50" "Down")
          (let* ((g2 (ecef-test-await (ecef-test-office-ime--fcitx-window) wait-s))
                 (wy2 (and g2 (nth 3 g2)))
                 (ok2 (and g2 wy1 (> wy2 wy1))))
            (ecef-test-report (format "ime-docs-canvas-spot-%s" tag)
                             (and ok1 ok2)
                             (format "c1=%S g1=%S c2=%S g2=%S" c1 g1 c2 g2)))
          (ecef-test-xdotool "key" "Escape")
          (ecef-test-await (not (ecef-test-office-ime--fcitx-window)) 3))))
    (ecef-test-office-ime--remote "-c")
    (when (buffer-local-value 'ecef--insert buf)
      (ecef-test-xdotool "key" "ctrl+g")
      (ecef-test-await (not (buffer-local-value 'ecef--insert buf)) 5))
    (kill-buffer buf)))

(ecef-test-deftest
  (ecef-test-frame-setup)
  (let* ((port (ecef-test-office-ime--start-server))
         (base (and port (format "http://127.0.0.1:%d" port))))
    (ecef-test-report "office-ime-server-started" (integerp port) (format "port=%S" port))

    (when port
      ;; 1. Quill 2.x contenteditable with fcitx5-chewing
      (let* ((buf (ecef-test-open (concat base "/docs-app.html") 25))
             (vid (buffer-local-value 'ecef--id buf)))
        (switch-to-buffer buf)
        (delete-other-windows)
        (redisplay t)
        (iter-yield-from (ecef-test-wait-idle buf 10 50))
        (iter-yield-from (ecef-test-click-selector buf ".ql-editor" 8))
        (ecef-test-await (buffer-local-value 'ecef--insert buf) 5)
        (iter-yield-from (ecef-test-office-ime--activate-chewing))
        (ecef-test-js vid "window.evlog = []; 1" 0)
        (ecef-test-xdotool "type" "--delay" "100" "su3cl3")
        (ecef-test-sleep 0.4)
        (ecef-test-xdotool "key" "Return")
        (let ((txt (ecef-test-await
                    (let ((s (ecef-test-js vid "window.__quillText()" 0)))
                      (and (stringp s) (string-match-p "你好" s) s))
                    6))
              (log (ecef-test-js vid "window.evlog" 0)))
          (ecef-test-report "ime-docs-quill-chewing"
                           (and txt
                                (ecef-test-office-ime--evlog-has log "compositionstart:")
                                (ecef-test-office-ime--evlog-has log "compositionend:"))
                           (format "text=%S evlog=%S" txt log)))
        (ecef-test-office-ime--remote "-c")
        (ecef-test-xdotool "key" "ctrl+g")
        (ecef-test-await (not (buffer-local-value 'ecef--insert buf)) 5)
        (kill-buffer buf))

      ;; 2. Canvas-rendered editor (hidden <textarea>) with fcitx5-chewing
      (let* ((buf (ecef-test-open (concat base "/canvas-docs.html") 25))
             (vid (buffer-local-value 'ecef--id buf)))
        (switch-to-buffer buf)
        (delete-other-windows)
        (redisplay t)
        (iter-yield-from (ecef-test-wait-idle buf 10 50))
        (iter-yield-from (ecef-test-click-selector buf "#doc-canvas" 8))
        (ecef-test-await (buffer-local-value 'ecef--insert buf) 5)
        (iter-yield-from (ecef-test-office-ime--activate-chewing))
        (ecef-test-js vid "window.evlog = []; 1" 0)
        (ecef-test-xdotool "type" "--delay" "100" "su3cl3")
        (ecef-test-sleep 0.4)
        (ecef-test-xdotool "key" "Return")
        (let ((txt (ecef-test-await
                    (let ((s (ecef-test-js vid "window.__canvasDoc.text" 0)))
                      (and (stringp s) (string-match-p "你好" s) s))
                    6))
              (log (ecef-test-js vid "window.evlog" 0)))
          (ecef-test-report "ime-docs-canvas-chewing"
                           (and txt
                                (ecef-test-office-ime--evlog-has log "compositionstart:")
                                (ecef-test-office-ime--evlog-has log "compositionend:"))
                           (format "text=%S evlog=%S" txt log)))
        ;; 2b. ecef-yank during active fcitx5-chewing composition must commit
        ;; yanked text cleanly without losing prior text or duplicating it.
        (ecef-test-js vid "window.evlog = []; 1" 0)
        (ecef-test-xdotool "type" "--delay" "100" "su3")
        (let ((preedit (ecef-test-await
                        (let ((p (ecef-test-js vid "window.__canvasDoc.preedit" 0)))
                          (and (stringp p) (not (string-empty-p p)) p))
                        5)))
          (kill-new "YANK_MID_IME")
          (with-current-buffer buf (ecef-yank vid))
          (let* ((after (ecef-test-await
                         (let ((s (ecef-test-js vid "window.__canvasDoc.text" 0)))
                           (and (stringp s) (string-match-p "YANK_MID_IME" s) s))
                         5))
                 (pre-after (ecef-test-js vid "window.__canvasDoc.preedit" 0))
                 (count (if (stringp after)
                            (let ((n 0) (pos 0))
                              (while (string-match "YANK_MID_IME" after pos)
                                (setq n (1+ n) pos (match-end 0)))
                              n)
                          0)))
            (ecef-test-report "ime-docs-canvas-yank-mid-composition"
                             (and preedit
                                  (stringp after)
                                  (string-match-p "你好" after)
                                  (= count 1)
                                  (equal pre-after ""))
                             (format "preedit=%S after=%S count=%d pre-after=%S"
                                     preedit after count pre-after))))
        (ecef-test-xdotool "key" "Escape")
        (ecef-test-office-ime--remote "-c")
        (ecef-test-xdotool "key" "ctrl+g")
        (ecef-test-await (not (buffer-local-value 'ecef--insert buf)) 5)
        (kill-buffer buf))

      ;; 3. Canvas caret spot-tracking at 1x & 2x HiDPI
      (iter-yield-from
       (ecef-test-office-ime--check-canvas-spot (concat base "/canvas-docs.html") 1.0 "1x"))
      (iter-yield-from
       (ecef-test-office-ime--check-canvas-spot (concat base "/canvas-docs.html") 2.0 "2x"))
      (setq ecef-scale-factor 1.0)
      (ecef-test-office-ime--set-xft-dpi 96)

      ;; 4. Sheets cell editor with fcitx5-chewing
      (let* ((buf (ecef-test-open (concat base "/sheets-app.html?rows=12&cols=6") 25))
             (vid (buffer-local-value 'ecef--id buf)))
        (switch-to-buffer buf)
        (delete-other-windows)
        (redisplay t)
        (iter-yield-from (ecef-test-wait-idle buf 10 50))
        (iter-yield-from (ecef-test-click-selector buf ".cell[data-r='1'][data-c='1']" 8))
        (ecef-test-await (buffer-local-value 'ecef--insert buf) 5)
        (iter-yield-from (ecef-test-office-ime--activate-chewing))
        (ecef-test-xdotool "type" "--delay" "100" "su3cl3")
        (ecef-test-sleep 0.4)
        (ecef-test-xdotool "key" "Return")
        (ecef-test-sleep 0.2)
        (ecef-test-xdotool "key" "Return")
        (let ((cell (ecef-test-await
                     (let ((c (ecef-test-js vid "window.__sheetGet(1, 1)" 0)))
                       (and (stringp (plist-get c :val))
                            (string-match-p "你好" (plist-get c :val))
                            c))
                     6)))
          (ecef-test-report "ime-sheets-cell-chewing" (not (null cell))
                           (format "B2=%S" cell)))
        (ecef-test-office-ime--remote "-c")
        (ecef-test-xdotool "key" "ctrl+g")
        (ecef-test-await (not (buffer-local-value 'ecef--insert buf)) 5)
        (kill-buffer buf)))))

(provide 'office-ime)
;;; office-ime.el ends here
