;;; exwm-full.el --- Comprehensive EXWM regression suite -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; EXWM field-hit regression tests:
;; - click/drag non-editable text keeps EXWM line-mode so M-w copies selection (v03-exwm-click-focus)
;; - click <input> enters char-mode, typing inserts text, C-g returns to line-mode (dfg-c2-6)
;; - <select> menu via minibuffer works without freeze (dfg-c2-8)
;; - EXWM `exwm-layout-toggle-fullscreen' (s-F) keeps line-mode (v11-exwm-fullscreen-line-mode)
;; - HTML5 fullscreen exits cleanly on C-g and on `switch-to-buffer' (C-x b) (dfg-c4-1)

;;; Code:

(require 'ecef-test-lib)

(defvar exwm--id)
(defvar exwm--input-mode)
(declare-function exwm-wm-mode "exwm" (&optional arg))
(declare-function exwm-layout--fullscreen-p "exwm-layout" ())
(declare-function exwm-layout-toggle-fullscreen "exwm-layout" (&optional id))

(defvar ecef-test-exf-dir
  (file-name-as-directory (expand-file-name "exwm-full" ecef-test-out-dir)))
(make-directory ecef-test-exf-dir t)

(with-temp-file (expand-file-name "exwm.html" ecef-test-exf-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>EXWM Full</title>
<style>
  html,body{margin:0;padding:16px;font-family:monospace;font-size:16px;}
  #para{user-select:text;-webkit-user-select:text;margin:8px 0;line-height:24px;}
  #q{display:block;width:240px;height:36px;margin:10px 0;}
  #sel{display:block;width:240px;height:36px;margin:10px 0;}
  #fsbtn{display:block;width:200px;height:44px;margin:10px 0;}
  #spacer{height:2400px;}
</style></head><body>
<p id='para'>exwm selectable line alpha bravo charlie</p>
<input id='q' type='text' value=''/>
<select id='sel' onchange='window.__selVal=this.value'>
  <option value='a'>One</option>
  <option value='b'>Two</option>
  <option value='c'>Three</option>
</select>
<button id='fsbtn' onclick='document.documentElement.requestFullscreen()'>Fullscreen</button>
<div id='spacer'></div>
<script>window.__selVal='a';</script>
</body></html>"))

(defun ecef-test-exf--load-exwm ()
  "Load EXWM from cached ELPA directory; return non-nil on success."
  (dolist (elpa (delq nil (list (getenv "ECEF_TEST_ELPA")
                                (expand-file-name "~/.cache/ecef-test-elpa"))))
    (when (file-directory-p elpa)
      (dolist (d (directory-files elpa t "\\`\\(xelb\\|exwm\\)-"))
        (when (file-directory-p d)
          (add-to-list 'load-path d)))))
  (require 'exwm nil t))

(defun ecef-test-exf--paired-buf (vid)
  "Return the paired `exwm-mode' buffer for view VID, or nil."
  (let ((b (gethash vid ecef--views)))
    (and (buffer-live-p b)
         (with-current-buffer b
           (and (derived-mode-p 'exwm-mode)
                (bound-and-true-p ecef-page-mode)
                (integerp (bound-and-true-p exwm--id))))
         b)))

(defun ecef-test-exf--xid-origin (xid)
  "Return (X . Y) root coordinates of X11 window XID."
  (let* ((geom (ecef-test-call "xdotool" "getwindowgeometry" "--shell" (number-to-string xid)))
         (fx (if (string-match "^X=\\(-?[0-9]+\\)" geom) (string-to-number (match-string 1 geom)) 0))
         (fy (if (string-match "^Y=\\(-?[0-9]+\\)" geom) (string-to-number (match-string 1 geom)) 0)))
    (cons fx fy)))

(ecef-test-deftest
  (if (not (ecef-test-exf--load-exwm))
      (ecef-test-skip "exwm-full" "EXWM not installed")
    (when (fboundp 'exwm-wm-mode)
      (exwm-wm-mode 1))
    (setq ecef-embed-mode 'toplevel)
    (let* ((srv (ecef-test-http-start ecef-test-exf-dir))
           (url (format "http://127.0.0.1:%d/exwm.html" (cdr srv)))
           (st (ecef-new url))
           (vid (buffer-local-value 'ecef--id st))
           (buf (ecef-test-await (ecef-test-exf--paired-buf vid) 20)))
      (if (not (buffer-live-p buf))
          (ecef-test-report "exwm-full-pair" nil "EXWM buffer did not pair")
        (ecef-test-await (equal (buffer-local-value 'ecef--title buf) "EXWM Full") 15)
        (switch-to-buffer buf)
        (ecef-test-sleep 0.3)
        (let* ((xid (buffer-local-value 'exwm--id buf))
               (orig (ecef-test-exf--xid-origin xid)))

          ;; 1. Click/drag non-editable text keeps line-mode so M-w and j/k work (v03-exwm-click-focus)
          (let* ((r (ecef-test-js vid "(function(){var b=document.getElementById('para').getBoundingClientRect();return [b.left+4, b.top+b.height/2, b.left+180];})()" 0))
                 (x0 (+ (car orig) (round (nth 0 r))))
                 (y0 (+ (cdr orig) (round (nth 1 r))))
                 (x1 (+ (car orig) (round (nth 2 r)))))
            (ecef-test-xdotool "mousemove" "--sync" (number-to-string x0) (number-to-string y0)
                              "mousedown" "1"
                              "mousemove" "--sync" (number-to-string (/ (+ x0 x1) 2)) (number-to-string y0)
                              "mousemove" "--sync" (number-to-string x1) (number-to-string y0)
                              "mouseup" "1")
            (ecef-test-sleep 0.3)
            (let ((im (buffer-local-value 'exwm--input-mode buf))
                  (sel (ecef-test-js vid "window.getSelection().toString()" 0)))
              (ecef-test-report "exwm-drag-noneditable-keeps-line-mode"
                               (and (eq im 'line-mode) (stringp sel) (> (length sel) 3))
                               (format "mode=%S sel=%S" im sel))
              (setq kill-ring nil)
              (ecef-test-xdotool "key" "alt+w")
              (let ((copied (ecef-test-await (car kill-ring) 4)))
                (ecef-test-report "exwm-drag-copy-selection"
                                 (and (stringp copied) (> (length copied) 3))
                                 (format "copied=%S" copied))))
            (ecef-test-xdotool "key" "j")
            (let ((sy (ecef-test-await
                       (let ((y (ecef-test-js vid "window.scrollY" 0)))
                         (and (numberp y) (> y 0) y))
                       3)))
              (ecef-test-report "exwm-drag-jk-scroll" (and (numberp sy) (> sy 0))
                               (format "scrollY=%S" sy))
              (ecef-test-js vid "window.scrollTo(0,0); 1" 0)))

          ;; 2. Click <input> enters char-mode, typing inserts text, C-g returns to line-mode (dfg-c2-6)
          (let* ((r (ecef-test-js vid "(function(){var b=document.getElementById('q').getBoundingClientRect();return [b.left+40,b.top+18];})()" 0))
                 (cx (+ (car orig) (round (nth 0 r))))
                 (cy (+ (cdr orig) (round (nth 1 r)))))
            (ecef-test-xdotool "mousemove" "--sync" (number-to-string cx) (number-to-string cy) "click" "1")
            (let ((in-char (ecef-test-await (eq (buffer-local-value 'exwm--input-mode buf) 'char-mode) 4)))
              (ecef-test-report "exwm-click-input-enters-char-mode" in-char
                               (format "mode=%S" (buffer-local-value 'exwm--input-mode buf)))
              (when in-char
                (ecef-test-xdotool "type" "--delay" "30" "hi")
                (let ((typed (ecef-test-await
                              (let ((v (ecef-test-js vid "document.getElementById('q').value" 0)))
                                (and (equal v "hi") v))
                              4)))
                  (ecef-test-report "exwm-char-mode-typing" (equal typed "hi")
                                   (format "val=%S" typed)))
                (ecef-test-xdotool "key" "ctrl+g")
                (let ((back-line (ecef-test-await (eq (buffer-local-value 'exwm--input-mode buf) 'line-mode) 4)))
                  (ecef-test-report "exwm-cg-returns-line-mode" back-line
                                   (format "mode=%S" (buffer-local-value 'exwm--input-mode buf)))
                  ;; Re-clicking already-focused <input> re-enters char-mode
                  (ecef-test-xdotool "mousemove" "--sync" (number-to-string cx) (number-to-string cy) "click" "1")
                  (let ((re-char (ecef-test-await (eq (buffer-local-value 'exwm--input-mode buf) 'char-mode) 4)))
                    (ecef-test-report "exwm-reclick-input-enters-char-mode" re-char
                                     (format "mode=%S" (buffer-local-value 'exwm--input-mode buf)))
                    (when re-char
                      (ecef-test-xdotool "key" "ctrl+g")
                      (ecef-test-await (eq (buffer-local-value 'exwm--input-mode buf) 'line-mode) 4)))))))

          ;; 3. <select> keyboard menu via real minibuffer works without freeze (dfg-c2-8)
          (ecef-test-js vid "document.getElementById('sel').focus(); 1" 0)
          (with-current-buffer buf (ecef-insert-mode))
          (ecef-test-await (eq (buffer-local-value 'exwm--input-mode buf) 'char-mode) 3)
          (let ((t0 (float-time)))
            (ecef-test-xdotool "key" "space")
            (let ((ev (ecef-test-await
                       (ecef-test-find-event ecef--evt-ui-request t0 vid
                                            (lambda (d) (equal (plist-get d :kind) "select")))
                       5))
                  (mb (ecef-test-await (active-minibuffer-window) 5)))
              (when mb
                (ecef-test-xdotool "type" "--delay" "20" "Three")
                (ecef-test-xdotool "key" "Tab" "Return")
                (ecef-test-await (not (active-minibuffer-window)) 5))
              (let ((val (ecef-test-await
                          (let ((v (ecef-test-js vid "window.__selVal" 0)))
                            (and (equal v "c") v))
                          5)))
                (ecef-test-report "exwm-select-menu-no-freeze"
                                 (and ev mb (equal val "c"))
                                 (format "ev=%s mb=%S val=%S" (and ev t) (and mb t) val)))))

          ;; 4. s-F (exwm-layout-toggle-fullscreen) keeps line-mode (v11-exwm-fullscreen-line-mode)
          (with-current-buffer buf
            (when (eq exwm--input-mode 'char-mode)
              (ecef--set-buffer-focus buf nil)))
          (ecef-test-await (eq (buffer-local-value 'exwm--input-mode buf) 'line-mode) 3)
          (with-current-buffer buf
            (exwm-layout-toggle-fullscreen exwm--id))
          (ecef-test-sleep 0.3)
          (let ((fs-on (with-current-buffer buf (and (exwm-layout--fullscreen-p) t)))
                (im (buffer-local-value 'exwm--input-mode buf)))
            (ecef-test-report "exwm-s-F-fullscreen-keeps-line-mode"
                             (and fs-on (eq im 'line-mode))
                             (format "fs=%S mode=%S" fs-on im)))
          (with-current-buffer buf
            (when (exwm-layout--fullscreen-p)
              (exwm-layout-toggle-fullscreen exwm--id)))
          (ecef-test-sleep 0.3)

          ;; 5. HTML5 fullscreen exit on real C-g and on real C-x b (dfg-c4-1)
          (let* ((r (ecef-test-js vid "(function(){var b=document.getElementById('fsbtn').getBoundingClientRect();return [b.left+40,b.top+20];})()" 0)))
            (ecef--send vid ecef--cmd-click (list :x (float (nth 0 r)) :y (float (nth 1 r))))
            (let ((entered (ecef-test-await
                            (and (eq (buffer-local-value 'ecef--fullscreen-state buf) 'toplevel)
                                 (with-current-buffer buf (exwm-layout--fullscreen-p)))
                            6)))
              (ecef-test-xdotool "key" "ctrl+g")
              (let ((exited-cg (ecef-test-await
                                (and (null (buffer-local-value 'ecef--fullscreen-state buf))
                                     (not (with-current-buffer buf (exwm-layout--fullscreen-p)))
                                     (not (window-dedicated-p (get-buffer-window buf))))
                                5)))
                (ecef-test-report "exwm-html5-fullscreen-exit-cg"
                                 (and entered exited-cg)
                                 (format "entered=%s exited=%s" entered exited-cg))))
            ;; Re-enter HTML5 fullscreen, exit via Escape, then click #fsbtn (must not hit stuck ESC prefix)
            (ecef--send vid ecef--cmd-click (list :x (float (nth 0 r)) :y (float (nth 1 r))))
            (let ((entered-esc (ecef-test-await
                                (and (eq (buffer-local-value 'ecef--fullscreen-state buf) 'toplevel)
                                     (with-current-buffer buf (exwm-layout--fullscreen-p)))
                                6)))
              (ecef-test-xdotool "key" "Escape")
              (let ((exited-esc (ecef-test-await
                                 (and (null (buffer-local-value 'ecef--fullscreen-state buf))
                                      (not (with-current-buffer buf (exwm-layout--fullscreen-p)))
                                      (not (window-dedicated-p (get-buffer-window buf))))
                                 5)))
                (ecef-test-report "exwm-html5-fullscreen-exit-esc"
                                 (and entered-esc exited-esc)
                                 (format "entered=%s exited=%s" entered-esc exited-esc))
                (ecef-test-sleep 0.2)
                (let* ((orig2 (ecef-test-exf--xid-origin xid))
                       (r2 (ecef-test-js vid "(function(){var b=document.getElementById('fsbtn').getBoundingClientRect();return [b.left+40,b.top+20];})()" 0))
                       (cx (+ (car orig2) (round (nth 0 r2))))
                       (cy (+ (cdr orig2) (round (nth 1 r2)))))
                  (ecef-test-xdotool "mousemove" "--sync" (number-to-string cx) (number-to-string cy) "click" "1")
                  (let ((reentered (ecef-test-await
                                    (and (eq (buffer-local-value 'ecef--fullscreen-state buf) 'toplevel)
                                         (with-current-buffer buf (exwm-layout--fullscreen-p)))
                                    6)))
                    (ecef-test-report "exwm-post-esc-click-reaches-page"
                                     reentered
                                     (format "reentered=%s fs=%S" reentered
                                             (buffer-local-value 'ecef--fullscreen-state buf)))))))
            ;; C-x b *scratch* RET from HTML5 fullscreen -> exits fullscreen cleanly!
            (let ((entered2 (and (eq (buffer-local-value 'ecef--fullscreen-state buf) 'toplevel)
                                 (with-current-buffer buf (exwm-layout--fullscreen-p)))))
              (ecef-test-xdotool "key" "ctrl+x" "b")
              (when (ecef-test-await (active-minibuffer-window) 4)
                (ecef-test-xdotool "type" "--delay" "20" "*scratch*")
                (ecef-test-xdotool "key" "Return"))
              (let ((exited-sw (ecef-test-await
                                (and (equal (buffer-name (window-buffer (selected-window))) "*scratch*")
                                     (null (buffer-local-value 'ecef--fullscreen-state buf))
                                     (not (with-current-buffer buf (exwm-layout--fullscreen-p)))
                                     (not (window-dedicated-p (selected-window)))
                                     (not (buffer-local-value 'ecef--shown buf))
                                     (= (count-windows) 1))
                                5)))
                (ecef-test-report "exwm-html5-fullscreen-exit-switch-buffer"
                                 (and entered2 exited-sw)
                                 (format "entered=%s exited=%s nw=%d shown=%S winbuf=%S"
                                         entered2 exited-sw (count-windows)
                                         (buffer-local-value 'ecef--shown buf)
                                         (buffer-name (window-buffer (selected-window)))))
                ;; Switch back to buf -> ecef--shown becomes non-nil again
                (switch-to-buffer buf)
                (let ((shown-back (ecef-test-await
                                   (and (eq (window-buffer (selected-window)) buf)
                                        (buffer-local-value 'ecef--shown buf))
                                   5)))
                  (ecef-test-report "exwm-shown-resyncs-on-switch-back"
                                   (and exited-sw shown-back)
                                   (format "hidden=%S shown-back=%S"
                                           exited-sw (buffer-local-value 'ecef--shown buf)))

                  ;; readOnly <textarea> click/drag stays in EXWM line-mode
                  (with-temp-file (expand-file-name "ro.html" ecef-test-exf-dir)
                    (insert "<!doctype html><html><head><meta charset='utf-8'><title>RO</title></head>"
                            "<body style='margin:0;padding:16px'>"
                            "<textarea id='ro' readonly style='display:block;width:240px;height:48px'>readonly text</textarea>"
                            "<textarea id='rw' style='display:block;width:240px;height:48px'></textarea>"
                            "</body></html>"))
                  (let ((ro-url (format "http://127.0.0.1:%d/ro.html" (cdr srv))))
                    (with-current-buffer buf (ecef-open ro-url))
                    (ecef-test-await (equal (buffer-local-value 'ecef--title buf) "RO") 10)
                    (with-current-buffer buf
                      (when ecef--insert (ecef--set-buffer-focus buf nil)))
                    (ecef-test-sleep 0.2)
                    (let* ((orig3 (ecef-test-exf--xid-origin xid))
                           (pt-ro (ecef-test-js vid "(function(){var b=document.getElementById('ro').getBoundingClientRect();return [b.left+40,b.top+20];})()" 0))
                           (pt-rw (ecef-test-js vid "(function(){var b=document.getElementById('rw').getBoundingClientRect();return [b.left+40,b.top+20];})()" 0)))
                      (ecef-test-xdotool "mousemove" "--sync"
                                        (number-to-string (+ (car orig3) (round (nth 0 pt-ro))))
                                        (number-to-string (+ (cdr orig3) (round (nth 1 pt-ro))))
                                        "click" "1")
                      (ecef-test-sleep 0.3)
                      (let ((ro-ins (buffer-local-value 'ecef--insert buf))
                            (ro-mode (buffer-local-value 'exwm--input-mode buf)))
                        (ecef-test-xdotool "mousemove" "--sync"
                                          (number-to-string (+ (car orig3) (round (nth 0 pt-rw))))
                                          (number-to-string (+ (cdr orig3) (round (nth 1 pt-rw))))
                                          "click" "1")
                        (let ((rw-ins (ecef-test-await (buffer-local-value 'ecef--insert buf) 5)))
                          (ecef-test-report "exwm-readonly-textarea-stays-line-mode"
                                           (and (not ro-ins) (eq ro-mode 'line-mode) rw-ins)
                                           (format "ro-ins=%S ro-mode=%S rw-ins=%S"
                                                   ro-ins ro-mode rw-ins))
                          ;; Clicking non-editable content while in char-mode returns to line-mode.
                          (ecef-test-xdotool "mousemove" "--sync"
                                            (number-to-string (+ (car orig3) (round (nth 0 pt-ro))))
                                            (number-to-string (+ (cdr orig3) (round (nth 1 pt-ro))))
                                            "click" "1")
                          (let ((exited-ins (ecef-test-await
                                             (and (not (buffer-local-value 'ecef--insert buf))
                                                  (eq (buffer-local-value 'exwm--input-mode buf) 'line-mode))
                                             5)))
                            (ecef-test-report "exwm-click-non-editable-exits-char-mode"
                                             (and rw-ins exited-ins)
                                             (format "rw-ins=%S ins=%S mode=%S"
                                                     rw-ins
                                                     (buffer-local-value 'ecef--insert buf)
                                                     (buffer-local-value 'exwm--input-mode buf))))
                          ;; Plain kill-buffer destroys the view cleanly without leaving *ecef-pending*.
                          (let* ((views-before (hash-table-count ecef--views))
                                 (buf2 (with-current-buffer "*scratch*" (ecef-open ro-url))))
                            (ecef-test-await (and (buffer-live-p buf2)
                                                  (> (hash-table-count ecef--views) views-before)
                                                  (buffer-local-value 'ecef--id buf2))
                                             8)
                            (let ((paired2 (ecef-test-await
                                            (let ((found nil))
                                              (dolist (b (buffer-list))
                                                (when (and (not (eq b buf))
                                                           (buffer-local-value 'ecef--id b)
                                                           (with-current-buffer b (derived-mode-p 'exwm-mode)))
                                                  (setq found b)))
                                              found)
                                            8)))
                              (when (buffer-live-p paired2)
                                (kill-buffer paired2))
                              (let* ((settled (ecef-test-await
                                               (= (hash-table-count ecef--views) views-before)
                                               5))
                                     (pending-bufs (seq-filter
                                                    (lambda (b)
                                                      (string-prefix-p " *ecef-pending*" (buffer-name b)))
                                                    (buffer-list))))
                                (ecef-test-report "exwm-kill-buffer-no-pending-staging"
                                                 (and paired2 settled (null pending-bufs))
                                                 (format "paired2=%S views=%d->%d pending=%S"
                                                         (and paired2 t) views-before
                                                         (hash-table-count ecef--views)
                                                         (mapcar #'buffer-name pending-bufs)))))))))))))))))))

;;; exwm-full.el ends here
