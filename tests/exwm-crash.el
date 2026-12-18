;;; exwm-crash.el --- EXWM host crash recovery and multi-frame/workspace tests -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Faithful port of the EXWM crash recovery and multi-frame/workspace sections
;; EXWM crash-recovery and workspace-isolation regression tests:
;; - Multi-frame EXWM workspaces (ws0/ws1): switching workspace hides view,
;;   `ecef-browse-url' opens on current workspace instead of reusing ws0's page,
;;   switching back restores view, hidden workspace page gets no keys,
;;   `exwm-workspace-move-window' + `switch-to-buffer' moves page across frames.
;; - Host crash recovery in EXWM top-level mode: SIGKILL `ecef-host' respawns
;;   host, recreates view, and re-pairs into a live `exwm-mode' + `ecef-page-mode'
;;   buffer with title/JS intact.
;; - Race test: new XID arrives before old EXWM buffer is killed, and staging
;;   buffer is not renamed by `ecef--rename-for-title'.

;;; Code:

(require 'ecef-test-lib)

(defvar exwm--id)
(defvar exwm--frame)
(defvar exwm--input-mode)
(defvar exwm-workspace--current)
(defvar exwm-workspace--list)
(defvar exwm-workspace-current-index)
(defvar exwm-workspace-number)
(defvar exwm-workspace-show-all-buffers)
(defvar exwm-layout-show-all-buffers)
(declare-function ecef-module-stats "ecef-module" ())
(declare-function exwm-wm-mode "exwm" (&optional arg))
(declare-function exwm-workspace-add "exwm-workspace" (&optional index))
(declare-function exwm-workspace-switch "exwm-workspace" (frame-or-index &optional force))
(declare-function exwm-workspace-move-window "exwm-workspace" (frame-or-index &optional id))

(defvar ecef-test-exc-dir
  (file-name-as-directory (expand-file-name "exwm-crash" ecef-test-out-dir)))
(make-directory ecef-test-exc-dir t)

(defun ecef-test-exc--write-color (file title rgb-hex)
  (with-temp-file (expand-file-name file ecef-test-exc-dir)
    (insert (format "<!doctype html><html><head><meta charset='utf-8'><title>%s</title>
<style>html,body{margin:0;width:100%%;height:100%%;background:%s;}</style></head>
<body><input id='q' autofocus style='margin:24px;width:160px;height:28px'></body></html>"
                    title rgb-hex))))

(ecef-test-exc--write-color "red.html" "RED" "#dc0000")
(ecef-test-exc--write-color "green.html" "GREEN" "#00c000")
(ecef-test-exc--write-color "blue.html" "BLUE" "#0000dc")

(defun ecef-test-exc--load-exwm ()
  (let ((elpa (or (getenv "ECEF_TEST_ELPA")
                  (expand-file-name "~/.cache/ecef-test-elpa"))))
    (dolist (dir (list elpa))
      (when (and dir (file-directory-p dir))
        (dolist (d (directory-files dir t "\\`\\(xelb\\|exwm\\)-"))
          (when (file-directory-p d)
            (add-to-list 'load-path d)))))
    (require 'exwm nil t)))

(defun ecef-test-exc--paired-buf (vid)
  (let ((b (gethash vid ecef--views)))
    (and (buffer-live-p b)
         (with-current-buffer b
           (and (derived-mode-p 'exwm-mode)
                (bound-and-true-p ecef-page-mode)
                (integerp (bound-and-true-p exwm--id))))
         b)))

(defun ecef-test-exc--win-rgb (win)
  "Capture the center pixel (R G B) of WIN via ImageMagick import."
  (when (window-live-p win)
    (let* ((f (window-frame win))
           (info (ecef-test-x-info (ecef-test-frame-xid f)))
           (e (window-inside-pixel-edges win))
           (cx (+ (or (plist-get info :abs-x) 0) (/ (+ (nth 0 e) (nth 2 e)) 2)))
           (cy (+ (or (plist-get info :abs-y) 0) (/ (+ (nth 1 e) (nth 3 e)) 2)))
           (png (expand-file-name "px.png" ecef-test-exc-dir)))
      (ignore-errors (delete-file png))
      (ecef-test-call "import" "-window" "root" "-crop" (format "1x1+%d+%d" cx cy) "+repage" png)
      (when (file-exists-p png)
        (let ((s (string-trim
                  (ecef-test-call
                   "python3" "-c"
                   "import sys; from PIL import Image; r,g,b=Image.open(sys.argv[1]).convert('RGB').getpixel((0,0)); print(f'{r} {g} {b}')"
                   png))))
          (when (string-match "^[0-9]+ [0-9]+ [0-9]+$" s)
            (mapcar #'string-to-number (split-string s))))))))

(defun ecef-test-exc--near (rgb want)
  (and (consp rgb) (= (length rgb) 3)
       (< (abs (- (nth 0 rgb) (nth 0 want))) 35)
       (< (abs (- (nth 1 rgb) (nth 1 want))) 35)
       (< (abs (- (nth 2 rgb) (nth 2 want))) 35)))

(ecef-test-deftest
  (if (not (ecef-test-exc--load-exwm))
      (ecef-test-skip "exwm-crash" "EXWM not installed")
    (setq exwm-workspace-number 2
          exwm-workspace-show-all-buffers nil
          exwm-layout-show-all-buffers nil
          ecef-embed-mode 'toplevel)
    (when (fboundp 'exwm-wm-mode)
      (exwm-wm-mode 1))
    (ecef-test-await (and (bound-and-true-p exwm--connection)
                         (bound-and-true-p exwm-workspace--current))
                    15)
    (while (< (length exwm-workspace--list) 2)
      (exwm-workspace-add))
    (exwm-workspace-switch 0)

    (let* ((srv (ecef-test-http-start ecef-test-exc-dir))
           (base (format "http://127.0.0.1:%d" (cdr srv)))
           (red-url (concat base "/red.html"))
           (green-url (concat base "/green.html"))
           (blue-url (concat base "/blue.html"))
           (ws0 exwm-workspace--current)
           (rst (ecef-new red-url))
           (rid (buffer-local-value 'ecef--id rst))
           (rbuf (ecef-test-await (ecef-test-exc--paired-buf rid) 20)))
      (if (not (buffer-live-p rbuf))
          (ecef-test-report "exwm-crash-pair" nil "EXWM buffer did not pair")
        (ecef-test-await (equal (buffer-local-value 'ecef--title rbuf) "RED") 15)
        (switch-to-buffer rbuf)
        (let ((rx (buffer-local-value 'exwm--id rbuf)))
          (ecef-test-await (equal (plist-get (ecef-test-x-info rx) :map-state) "IsViewable") 5)
          (ecef-test-await (ecef-test-exc--near (ecef-test-exc--win-rgb (get-buffer-window rbuf ws0)) '(220 0 0)) 6)

          ;; ---- 1. Multi-frame EXWM workspaces (ws0 <-> ws1)
          (exwm-workspace-switch 1)
          (let ((ws1 exwm-workspace--current))
            (ecef-test-await (not (ecef-test-exc--near (ecef-test-exc--win-rgb (frame-selected-window ws1)) '(220 0 0))) 5)
            (ecef-test-report "exwm-ws-switch-hides-view"
                             (and (not (eq ws1 ws0))
                                  (not (ecef-test-exc--near (ecef-test-exc--win-rgb (frame-selected-window ws1)) '(220 0 0))))
                             (format "ws1-px=%S" (ecef-test-exc--win-rgb (frame-selected-window ws1))))

            ;; ecef-browse-url from non-ecef buffer on ws1 opens on ws1 instead of reusing ws0's page
            (let* ((red-uri (buffer-local-value 'ecef--url rbuf))
                   (sbuf (with-current-buffer (get-buffer-create "*scratch*")
                           (ecef-browse-url blue-url)))
                   (bid (and (buffer-live-p sbuf) (buffer-local-value 'ecef--id sbuf)))
                   (bbuf (and bid (ecef-test-await (ecef-test-exc--paired-buf bid) 15))))
              (ecef-test-report "exwm-browse-url-current-workspace"
                               (and (buffer-live-p bbuf) (not (eq bbuf rbuf))
                                    (eq (buffer-local-value 'exwm--frame bbuf) ws1)
                                    (equal (buffer-local-value 'ecef--url rbuf) red-uri))
                               (format "bbuf=%S frame=%S ws1=%S" bbuf
                                       (and (buffer-live-p bbuf) (buffer-local-value 'exwm--frame bbuf))
                                       ws1))
              (when (buffer-live-p bbuf)
                (with-current-buffer bbuf (ecef-close))
                (ecef-test-await (not (buffer-live-p bbuf)) 5)))

            ;; Open GREEN on ws1, verify visible on ws1
            (let* ((gst (ecef-new green-url))
                   (gid (buffer-local-value 'ecef--id gst))
                   (gbuf (ecef-test-await (ecef-test-exc--paired-buf gid) 20)))
              (when (buffer-live-p gbuf)
                (ecef-test-await (equal (buffer-local-value 'ecef--title gbuf) "GREEN") 15)
                (switch-to-buffer gbuf)
                (ecef-test-await (ecef-test-exc--near (ecef-test-exc--win-rgb (get-buffer-window gbuf ws1)) '(0 192 0)) 6)
                (ecef-test-report "exwm-ws1-page-in-ws1"
                                 (and (eq (buffer-local-value 'exwm--frame gbuf) ws1)
                                      (ecef-test-exc--near (ecef-test-exc--win-rgb (get-buffer-window gbuf ws1)) '(0 192 0)))
                                 (format "frame=%S px=%S"
                                         (buffer-local-value 'exwm--frame gbuf)
                                         (ecef-test-exc--win-rgb (get-buffer-window gbuf ws1))))

                ;; Switch back to ws0 -> RED visible, hidden GREEN gets no keys
                (with-current-buffer gbuf (ecef-insert-mode))
                (ecef-test-await (eq (buffer-local-value 'exwm--input-mode gbuf) 'char-mode) 3)
                (exwm-workspace-switch 0)
                (ecef-test-await (and (eq exwm-workspace--current ws0)
                                     (ecef-test-exc--near (ecef-test-exc--win-rgb (get-buffer-window rbuf ws0)) '(220 0 0)))
                                5)
                (ecef-test-report "exwm-ws-back-shows-red"
                                 (and (eq exwm-workspace--current ws0)
                                      (ecef-test-exc--near (ecef-test-exc--win-rgb (get-buffer-window rbuf ws0)) '(220 0 0)))
                                 (format "ws=%S" exwm-workspace-current-index))
                (ecef-test-xdotool "type" "--delay" "20" "q")
                (ecef-test-sleep 0.2)
                (ecef-test-report "exwm-ws-hidden-page-gets-no-keys"
                                 (equal (ecef-test-js gid "document.getElementById('q').value" 0) "")
                                 (format "val=%S" (ecef-test-js gid "document.getElementById('q').value" 0)))

                ;; Move GREEN from ws1 to ws0 and display it
                (exwm-workspace-move-window 0 (buffer-local-value 'exwm--id gbuf))
                (switch-to-buffer gbuf)
                (ecef-test-await (and (eq (buffer-local-value 'exwm--frame gbuf) ws0)
                                     (ecef-test-exc--near (ecef-test-exc--win-rgb (selected-window)) '(0 192 0)))
                                6)
                (ecef-test-report "exwm-cxb-moves-page-across-workspaces"
                                 (and (eq (buffer-local-value 'exwm--frame gbuf) ws0)
                                      (ecef-test-exc--near (ecef-test-exc--win-rgb (selected-window)) '(0 192 0)))
                                 (format "frame=%S" (buffer-local-value 'exwm--frame gbuf)))
                (with-current-buffer gbuf (ecef-close))
                (ecef-test-await (not (buffer-live-p gbuf)) 5))))

          (switch-to-buffer rbuf)
          (ecef-test-await (ecef-test-exc--near (ecef-test-exc--win-rgb (selected-window)) '(220 0 0)) 5)

          ;; Populate per-view state (history via real navigation, user script/style, find query) before crash.
          (ecef-test-js rid (format "location.href = %S" green-url) 0)
          (ecef-test-await (equal (buffer-local-value 'ecef--title rbuf) "GREEN") 15)
          (ecef-test-js rid (format "location.href = %S" red-url) 0)
          (ecef-test-await (equal (buffer-local-value 'ecef--title rbuf) "RED") 15)
          (ecef-test-await (assoc green-url (buffer-local-value 'ecef--history-back rbuf)) 5)
          (with-current-buffer rbuf
            (ecef-add-script "window.__ecefCrashKeep = 1;" rid)
            (ecef-add-style "body { cursor: default; }" rid)
            (setq ecef--find-query "crash-needle"
                  ecef--find-case t))

          ;; ---- 2. Host crash recovery in EXWM top-level mode
          (let ((pid1 (plist-get (ecef-module-stats) :host-pid))
                pid2 rbuf2 rx2)
            (signal-process pid1 9)
            (ecef-test-await
             (and (setq pid2 (plist-get (ecef-module-stats) :host-pid))
                  (integerp pid2) (/= pid2 pid1)
                  (setq rbuf2 (ecef-test-exc--paired-buf rid))
                  (not (eq rbuf2 rbuf)))
             20)
            (ecef-test-await (equal (ecef-test-js rid "document.title" 0) "RED") 15)
            (setq rx2 (and (buffer-live-p rbuf2) (buffer-local-value 'exwm--id rbuf2)))
            (ecef-test-report "exwm-crash-recovery"
                             (and (integerp pid2) (/= pid2 pid1)
                                  (buffer-live-p rbuf2)
                                  (eq (buffer-local-value 'major-mode rbuf2) 'exwm-mode)
                                  (buffer-local-value 'ecef-page-mode rbuf2)
                                  (not (eq rbuf2 rbuf))
                                  (integerp rx2) (> rx2 0)
                                  (string-match-p "RED" (buffer-name rbuf2))
                                  (equal (ecef-test-js rid "document.title" 0) "RED"))
                             (format "pid=%S->%S xid=%S->%S buf=%S name=%S"
                                     pid1 pid2 rx rx2 rbuf2 (and (buffer-live-p rbuf2) (buffer-name rbuf2))))
            (ecef-test-report "exwm-crash-recovery-preserves-view-state"
                             (and (buffer-live-p rbuf2)
                                  (assoc green-url (buffer-local-value 'ecef--history-back rbuf2))
                                  (member "window.__ecefCrashKeep = 1;"
                                          (buffer-local-value 'ecef--user-scripts rbuf2))
                                  (member "body { cursor: default; }"
                                          (buffer-local-value 'ecef--user-styles rbuf2))
                                  (equal (buffer-local-value 'ecef--find-query rbuf2) "crash-needle")
                                  (eq (buffer-local-value 'ecef--find-case rbuf2) t)
                                  (eql (ecef-test-js rid "window.__ecefCrashKeep" 0) 1))
                             (format "hist=%S scripts=%S styles=%S find=%S/%S js=%S"
                                     (and (buffer-live-p rbuf2) (buffer-local-value 'ecef--history-back rbuf2))
                                     (and (buffer-live-p rbuf2) (buffer-local-value 'ecef--user-scripts rbuf2))
                                     (and (buffer-live-p rbuf2) (buffer-local-value 'ecef--user-styles rbuf2))
                                     (and (buffer-live-p rbuf2) (buffer-local-value 'ecef--find-query rbuf2))
                                     (and (buffer-live-p rbuf2) (buffer-local-value 'ecef--find-case rbuf2))
                                     (ecef-test-js rid "window.__ecefCrashKeep" 0)))
            (when (buffer-live-p rbuf2)
              (setq rbuf rbuf2)
              (switch-to-buffer rbuf)))

          ;; ---- 3. Race: new XID arrives before old EXWM buffer is killed,
          ;;         and staging buffer must not be renamed by ecef--rename-for-title.
          (let* ((old (generate-new-buffer " *ecef-race-old*"))
                 (old-xid 99999901)
                 (new-xid 99999902)
                 (mock-id 999999)
                 staging name-before name-after)
            (unwind-protect
                (progn
                  (with-current-buffer old
                    (setq ecef--toplevel t
                          ecef--id mock-id
                          ecef--pair-key old-xid
                          ecef--closing nil
                          ecef--javascript-enabled nil
                          ecef--history-back '(("https://race.test/1" . "One"))
                          ecef--find-query "race-q")
                    (add-hook 'kill-buffer-hook #'ecef--kill-buffer nil t))
                  (puthash mock-id old ecef--views)
                  (push old ecef--buffers)
                  ;; New XID from restarted host arrives while old EXWM buffer is still alive.
                  (ecef--dispatch ecef--evt-xwindow mock-id 0 (list :xid new-xid))
                  ;; Old EXWM buffer is then killed by DestroyNotify.
                  (kill-buffer old)
                  (setq staging (gethash new-xid ecef--pending-views))
                  (setq name-before (and (buffer-live-p staging) (buffer-name staging)))
                  (when (buffer-live-p staging)
                    (with-current-buffer staging
                      (ecef--rename-for-title "RACE-TITLE")))
                  (setq name-after (and (buffer-live-p staging) (buffer-name staging)))
                  (ecef-test-report "exwm-crash-xid-before-kill-migration"
                                   (and (buffer-live-p staging)
                                        (not (eq staging old))
                                        (eq (buffer-local-value 'ecef--id staging) mock-id)
                                        (eql (buffer-local-value 'ecef--pair-key staging) new-xid)
                                        (buffer-local-value 'ecef--recovering staging)
                                        (eq (buffer-local-value 'ecef--javascript-enabled staging) nil)
                                        (equal (buffer-local-value 'ecef--history-back staging)
                                               '(("https://race.test/1" . "One")))
                                        (equal (buffer-local-value 'ecef--find-query staging) "race-q")
                                        (string-prefix-p " *ecef-pending*" name-before))
                                   (format "staging=%S id=%S xid=%S name=%S"
                                           staging
                                           (and (buffer-live-p staging) (buffer-local-value 'ecef--id staging))
                                           (and (buffer-live-p staging) (buffer-local-value 'ecef--pair-key staging))
                                           name-before))
                  (ecef-test-report "exwm-staging-not-renamed"
                                   (and (stringp name-after)
                                        (string-prefix-p " *ecef-pending*" name-after))
                                   (format "before=%S after=%S" name-before name-after)))
              (remhash old-xid ecef--pending-views)
              (remhash new-xid ecef--pending-views)
              (remhash mock-id ecef--views)
              (dolist (b (list old staging))
                (when (buffer-live-p b)
                  (with-current-buffer b
                    (setq ecef--id nil ecef--closing t))
                  (setq ecef--buffers (delq b ecef--buffers))
                  (let ((kill-buffer-query-functions nil))
                    (kill-buffer b))))))

          (when (buffer-live-p rbuf)
            (with-current-buffer rbuf (ecef-close))))))))

;;; exwm-crash.el ends here
