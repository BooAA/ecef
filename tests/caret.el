;;; caret.el --- Caret-mode async race and iframe tests -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Caret and visual-selection mode tests:
;; - T21: rapid `v -> v' toggling does not race with async `__ecefCaret.start()'.
;; - T22: `v' falls back to accessible same-origin <iframe> when the top
;;   document has no visible text nodes, and selects/yanks text inside it.

;;; Code:

(require 'ecef-test-lib)
(require 'ecef-caret)

(defvar ecef-test-c-dir
  (file-name-as-directory (expand-file-name "caret" ecef-test-out-dir)))
(make-directory ecef-test-c-dir t)

(with-temp-file (expand-file-name "basic.html" ecef-test-c-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>CARET basic</title></head>
<body style='margin:16px;font:20px/1.6 monospace;background:#fff'>
<p id='p1'>alpha beta gamma delta</p>
<p id='p2'>first second third fourth</p>
</body></html>"))

(with-temp-file (expand-file-name "iframe.html" ecef-test-c-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>CARET iframe</title></head>
<body style='margin:16px;background:#fff'>
<iframe id='fr' srcdoc=\"<!doctype html><html><body style='margin:12px;font:20px/1.6 monospace'><p id='fp'>iframe-alpha iframe-beta iframe-gamma</p></body></html>\"
 style='width:520px;height:180px;border:1px solid #000'></iframe>
</body></html>"))

(ecef-test-deftest
  (let* ((srv (ecef-test-http-start ecef-test-c-dir))
         (base-url (format "http://127.0.0.1:%d" (cdr srv)))
         (basic-url (concat base-url "/basic.html"))
         (iframe-url (concat base-url "/iframe.html"))
         (buf (ecef-test-open basic-url 25))
         (vid (buffer-local-value 'ecef--id buf))
         (xid (buffer-local-value 'ecef--xid buf))
         (sel-js "window.getSelection().toString()")
         (bg-js "(function(){var e=document.querySelector('[data-ecef-caret]');return e?getComputedStyle(e).backgroundColor:''})()"))
    (ecef-test-await-geom xid (selected-window) 8)
    (ecef-test-xdotool "windowfocus" "--sync" (number-to-string (ecef-test-frame-outer-xid)))
    (ecef-test-await (ecef-test-js vid "Boolean(document.getElementById('p1'))" 0) 5)

    ;; 1a. Deterministic in-flight race: toggle visual before start callback arrives.
    (ecef-test-js vid "getSelection().removeAllRanges(); 1" 0)
    (with-current-buffer buf
      (ecef-caret-mode)
      (ecef-caret-toggle-visual))
    (ecef-test-report
     "caret-inflight-vv-visual"
     (ecef-test-await
      (and ecef-caret--state
           (not (plist-get ecef-caret--state :starting))
           (eq (plist-get ecef-caret--state :mode) 'visual)
           (equal (buffer-local-value 'ecef--caret-lighter buf) " [visual]")
           (equal (ecef-test-js vid bg-js 1) "rgb(30, 136, 229)"))
      4)
     (format "state=%S lighter=%S bg=%S"
             (and ecef-caret--state (list (plist-get ecef-caret--state :mode)
                                          (plist-get ecef-caret--state :starting)))
             (buffer-local-value 'ecef--caret-lighter buf)
             (ecef-test-js vid bg-js 1)))

    ;; Moving by word extends the selection and yanks cleanly.
    (setq kill-ring nil)
    (ecef-test-xdotool "key" "--delay" "15" "w" "y")
    (ecef-test-report
     "caret-inflight-vv-yank"
     (ecef-test-await (and (stringp (car kill-ring))
                          (> (length (car kill-ring)) 0)
                          (null ecef-caret--state))
                     4)
     (format "kill=%S" (car kill-ring)))

    ;; 1b. In-flight toggle when page ALREADY has a selection: starts visual -> toggles to caret.
    (ecef-test-js vid "var p=document.getElementById('p1').firstChild;var r=document.createRange();r.setStart(p,0);r.setEnd(p,5);var s=getSelection();s.removeAllRanges();s.addRange(r);s.toString()" 0)
    (with-current-buffer buf
      (ecef-caret-mode)
      (ecef-caret-toggle-visual))
    (ecef-test-report
     "caret-inflight-vv-existing-sel-to-caret"
     (ecef-test-await
      (and ecef-caret--state
           (not (plist-get ecef-caret--state :starting))
           (eq (plist-get ecef-caret--state :mode) 'caret)
           (equal (buffer-local-value 'ecef--caret-lighter buf) " [caret]"))
      4)
     (format "mode=%S lighter=%S"
             (and ecef-caret--state (plist-get ecef-caret--state :mode))
             (buffer-local-value 'ecef--caret-lighter buf)))
    (with-current-buffer buf (ecef-caret-exit))
    (ecef-test-await (null ecef-caret--state) 3)

    ;; 1c. Real X11 rapid `v v' keystrokes (5 iterations).
    (let ((ok t) (fail-info ""))
      (dotimes (i 5)
        (when ok
          (ecef-test-js vid "getSelection().removeAllRanges(); 1" 0)
          (ecef-test-xdotool "key" "--delay" "1" "v" "v")
          (unless (ecef-test-await
                   (and ecef-caret--state
                        (not (plist-get ecef-caret--state :starting))
                        (eq (plist-get ecef-caret--state :mode) 'visual)
                        (equal (buffer-local-value 'ecef--caret-lighter buf) " [visual]"))
                   4)
            (setq ok nil
                  fail-info (format "iter=%d mode=%S lighter=%S" i
                                    (and ecef-caret--state (plist-get ecef-caret--state :mode))
                                    (buffer-local-value 'ecef--caret-lighter buf))))
          (when ok
            (ecef-test-xdotool "key" "--delay" "15" "w")
            (unless (ecef-test-await (> (length (or (ecef-test-js vid sel-js 0) "")) 0) 4)
              (setq ok nil fail-info (format "iter=%d empty-sel" i)))
            (ecef-test-xdotool "key" "--delay" "15" "Escape")
            (ecef-test-await (null ecef-caret--state) 3))))
      (ecef-test-report "caret-rapid-x11-vv-5x" ok fail-info))

    ;; 2. Same-origin iframe fallback when top document has no visible text nodes.
    (let ((t0 (float-time))
          (caret-el-js "document.querySelectorAll('[data-ecef-caret]').length")
          (fr-sel-js "document.getElementById('fr').contentWindow.getSelection().toString()"))
      (with-current-buffer buf (ecef-open iframe-url))
      (ecef-test-await
       (ecef-test-find-event ecef--evt-load-state t0 vid
                            (lambda (d) (equal (plist-get d :state) "succeeded")))
       10)
      (ecef-test-await
       (ecef-test-js vid "Boolean(document.getElementById('fr') && document.getElementById('fr').contentDocument && document.getElementById('fr').contentDocument.getElementById('fp'))" 0)
       5)

      ;; 2a. `v' enters caret mode inside same-origin iframe.
      (ecef-test-xdotool "key" "--delay" "15" "v")
      (ecef-test-report
       "caret-iframe-enter"
       (ecef-test-await
        (and ecef-caret--state
             (not (plist-get ecef-caret--state :starting))
             (equal (buffer-local-value 'ecef--caret-lighter buf) " [caret]")
             (equal (ecef-test-js vid caret-el-js 1) 1))
        4)
       (format "state=%S lighter=%S el=%S"
               (and ecef-caret--state t)
               (buffer-local-value 'ecef--caret-lighter buf)
               (ecef-test-js vid caret-el-js 1)))

      ;; 2b. Toggle visual, extend by word inside iframe, yank to kill-ring.
      (ecef-test-js vid "var f=document.getElementById('fr');var p=f.contentDocument.getElementById('fp').firstChild;f.contentWindow.getSelection().collapse(p,0);1" 0)
      (setq kill-ring nil)
      (ecef-test-xdotool "key" "--delay" "15" "v" "w")
      (ecef-test-report
       "caret-iframe-visual-extend"
       (ecef-test-await (equal (ecef-test-js vid fr-sel-js 0) "iframe") 4)
       (format "sel=%S" (ecef-test-js vid fr-sel-js 0)))
      (ecef-test-xdotool "key" "--delay" "15" "y")
      (ecef-test-report
       "caret-iframe-yank"
       (ecef-test-await (and (equal (car kill-ring) "iframe")
                            (null ecef-caret--state)
                            (equal (ecef-test-js vid caret-el-js 1) 0))
                       4)
       (format "kill=%S state=%S" (car kill-ring) ecef-caret--state))

      ;; 3. Readonly <textarea> caret & visual-line yank.
      (let* ((ro-file (expand-file-name "ro-textarea.html" ecef-test-out-dir))
             (ro-url (concat "file://" ro-file)))
        (with-temp-file ro-file
          (insert "<!doctype html><html><body style='margin:24px'>"
                  "<textarea id='ro' readonly style='width:480px;height:140px;font:18px/1.5 monospace'>"
                  "alpha beta gamma\nsecond line here</textarea>"
                  "</body></html>"))
        (let ((t1 (float-time)))
          (with-current-buffer buf (ecef-open ro-url))
          (ecef-test-await
           (ecef-test-find-event ecef--evt-load-state t1 vid
                                (lambda (d) (equal (plist-get d :state) "succeeded")))
           10)
          (ecef-test-await (ecef-test-js vid "Boolean(document.getElementById('ro'))" 0) 5)
          ;; 3a. Enter caret mode, visual-word yank "alpha"
          (setq kill-ring nil)
          (ecef-test-xdotool "key" "--delay" "15" "v")
          (let ((entered (ecef-test-await
                          (and ecef-caret--state
                               (not (plist-get ecef-caret--state :starting))
                               (equal (buffer-local-value 'ecef--caret-lighter buf) " [caret]")
                               (equal (ecef-test-js vid caret-el-js 1) 1))
                          4)))
            (ecef-test-report "caret-readonly-textarea-enter" (not (null entered))
                             (format "entered=%S lighter=%S" entered
                                     (buffer-local-value 'ecef--caret-lighter buf)))
            (when entered
              (ecef-test-xdotool "key" "--delay" "15" "v" "w" "y")
              (ecef-test-report
               "caret-readonly-textarea-word-yank"
               (ecef-test-await (and (equal (car kill-ring) "alpha")
                                    (null ecef-caret--state))
                               4)
               (format "kill=%S" (car kill-ring)))
              ;; 3b. Visual-line yank full first line
              (setq kill-ring nil)
              (ecef-test-xdotool "key" "--delay" "15" "v" "V" "y")
              (ecef-test-report
               "caret-readonly-textarea-line-yank"
               (ecef-test-await (and (equal (car kill-ring) "alpha beta gamma")
                                    (null ecef-caret--state))
                               4)
               (format "kill=%S" (car kill-ring))))))))))

;;; caret.el ends here
