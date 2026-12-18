;;; test-ecef-scroll-e2e.el --- Live GUI e2e tests for ecef-scroll.el -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ecef contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Live GUI e2e test for `ecef-scroll.el' (inner-div scrolling, numeric
;; prefix counts, half-page, top/bottom, `ecef-scroll-cycle-target',
;; horizontal overflow scrolling, and live `ecef-yank' paste) against a
;; real `ecef-host' on a local HTTP test page.

;;; Code:

(require 'ecef-test-lib)
(require 'ecef-scroll)

(defvar ecef-scroll-e2e--dir
  (file-name-as-directory (expand-file-name "scroll-e2e" ecef-test-out-dir)))
(make-directory ecef-scroll-e2e--dir t)

(with-temp-file (expand-file-name "inner.html" ecef-scroll-e2e--dir)
  (insert
   "<!doctype html><html><head><meta charset='utf-8'><title>Inner Scroll</title>"
   "<style>"
   "html, body { margin:0; padding:0; height:100%; overflow:hidden; }"
   "#wrap { display:flex; height:100vh; width:100vw; }"
   "#sidebar { width:180px; height:100%; overflow-y:auto; background:#eef; }"
   "#main-pane { flex:1; height:100%; overflow-y:auto; background:#efe; }"
   ".tall { height:4000px; padding:12px; }"
   "</style></head><body><div id='wrap'>"
   "<div id='sidebar'><div class='tall'>Sidebar</div></div>"
   "<div id='main-pane'><div class='tall'>"
   "<input id='clip-in' type='text' value=''>"
   "</div></div></div></body></html>"))

(with-temp-file (expand-file-name "horiz.html" ecef-scroll-e2e--dir)
  (insert
   "<!doctype html><html><head><meta charset='utf-8'><title>Horiz Scroll</title>"
   "<style>"
   "html, body { margin:0; padding:0; }"
   "#wide { width:4000px; height:200px; background:linear-gradient(90deg,#fdd,#ddf); }"
   "</style></head><body><div id='wide'>Wide content</div></body></html>"))

(with-temp-file (expand-file-name "shadow-input.html" ecef-scroll-e2e--dir)
  (insert
   "<!doctype html><html><head><meta charset='utf-8'><title>Shadow Input</title></head>"
   "<body><div id='host'></div>"
   "<script>"
   "var r = document.getElementById('host').attachShadow({mode:'open'});"
   "var inner = document.createElement('div'); r.appendChild(inner);"
   "var r2 = inner.attachShadow({mode:'open'});"
   "var inp = document.createElement('input');"
   "inp.id = 'shadow-search'; inp.type = 'search'; inp.value = 'abc';"
   "inp.style.width = '200px'; inp.style.height = '28px';"
   "r2.appendChild(inp);"
   "window.__shadowFocused = function() {"
   "  var a = document.activeElement;"
   "  while (a && a.shadowRoot && a.shadowRoot.activeElement) a = a.shadowRoot.activeElement;"
   "  return a ? a.id : '';"
   "};"
   "</script></body></html>"))

(ecef-test-deftest
  (let* ((srv (ecef-test-http-start ecef-scroll-e2e--dir))
         (u-inner (format "http://127.0.0.1:%d/inner.html" (cdr srv)))
         (u-horiz (format "http://127.0.0.1:%d/horiz.html" (cdr srv)))
         (u-shadow (format "http://127.0.0.1:%d/shadow-input.html" (cdr srv)))
         (buf (ecef-test-open u-inner 25))
         (vid (buffer-local-value 'ecef--id buf)))

    (ecef-test-await (equal (buffer-local-value 'ecef--title buf) "Inner Scroll") 8)
    (with-current-buffer buf (ecef-scroll-init))
    (ecef-test-sleep 0.2)

    ;; 1. Inner-div auto-detection (body has overflow:hidden; #main-pane is largest)
    (with-current-buffer buf (ecef-scroll-down))
    (let ((st1 (ecef-test-await
                (let ((v (ecef-test-js vid "document.getElementById('main-pane').scrollTop" 0)))
                  (and (numberp v) (> v 0) v))
                5))
          (wy (ecef-test-js vid "window.scrollY" 0)))
      (ecef-test-report "scroll-inner-div-j"
                       (and (numberp st1) (> st1 0) (eql wy 0))
                       (format "main-pane.scrollTop=%S window.scrollY=%S" st1 wy))

      ;; 2. Numeric prefix count (5 j)
      (with-current-buffer buf (ecef-scroll-down 5))
      (ecef-test-sleep 0.45)
      (let ((st2 (ecef-test-await
                  (let ((v (ecef-test-js vid "document.getElementById('main-pane').scrollTop" 0)))
                    (and (numberp v) (numberp st1) (> v (+ st1 200)) v))
                  5)))
        (ecef-test-report "scroll-prefix-count-5j"
                         (and (numberp st2) (numberp st1) (> st2 (+ st1 200)))
                         (format "before=%S after-5j=%S" st1 st2))

        ;; 3. Half-page down (d) & up (u)
        (with-current-buffer buf (ecef-scroll-half-page-down))
        (ecef-test-sleep 0.45)
        (let ((st3 (ecef-test-await
                    (let ((v (ecef-test-js vid "document.getElementById('main-pane').scrollTop" 0)))
                      (and (numberp v) (numberp st2) (> v (+ st2 50)) v))
                    5)))
          (ecef-test-report "scroll-half-page-down"
                           (and (numberp st3) (numberp st2) (> st3 (+ st2 50)))
                           (format "before=%S after-d=%S" st2 st3))
          (with-current-buffer buf (ecef-scroll-half-page-up))
          (ecef-test-sleep 0.45)
          (let ((st4 (ecef-test-await
                      (let ((v (ecef-test-js vid "document.getElementById('main-pane').scrollTop" 0)))
                        (and (numberp v) (numberp st3) (< v (- st3 50)) v))
                      5)))
            (ecef-test-report "scroll-half-page-up"
                             (and (numberp st4) (numberp st3) (< st4 (- st3 50)))
                             (format "before=%S after-u=%S" st3 st4))))))

    ;; 4. Bottom (G) and Top (g g) on inner div
    (with-current-buffer buf (ecef-scroll-bottom))
    (let ((st-bot (ecef-test-await
                   (let ((v (ecef-test-js vid "document.getElementById('main-pane').scrollTop" 0)))
                     (and (numberp v) (> v 2000) v))
                   5)))
      (ecef-test-report "scroll-inner-bottom"
                       (and (numberp st-bot) (> st-bot 2000))
                       (format "scrollTop=%S" st-bot)))
    (with-current-buffer buf (ecef-scroll-top))
    (let ((st-top (ecef-test-await
                   (let ((v (ecef-test-js vid "document.getElementById('main-pane').scrollTop" 0)))
                     (and (numberp v) (= v 0) v))
                   5)))
      (ecef-test-report "scroll-inner-top"
                       (eql st-top 0)
                       (format "scrollTop=%S" st-top)))

    ;; 5. Cycle scroll target (g s) -> scrolls #sidebar instead of #main-pane
    (with-current-buffer buf (ecef-scroll-cycle-target))
    (ecef-test-sleep 0.15)
    (with-current-buffer buf (ecef-scroll-down 3))
    (let ((sb (ecef-test-await
               (let ((v (ecef-test-js vid "document.getElementById('sidebar').scrollTop" 0)))
                 (and (numberp v) (> v 0) v))
               5)))
      (ecef-test-report "scroll-cycle-target-gs"
                       (and (numberp sb) (> sb 0))
                       (format "sidebar.scrollTop=%S" sb)))

    ;; 6. Live two-way clipboard: ecef-yank into focused input in insert mode
    (ecef-test-js vid "(function(){ var i=document.getElementById('clip-in'); i.value=''; i.focus(); return document.activeElement===i; })()" 0)
    (with-current-buffer buf
      (ecef--set-buffer-focus buf t))
    (ecef-test-sleep 0.15)
    (with-current-buffer buf
      (let ((kill-ring nil)
            (interprogram-cut-function nil)
            (interprogram-paste-function nil))
        (kill-new "ECEF-YANK-LIVE-OK")
        (ecef-yank)))
    (let ((pasted (ecef-test-await
                   (let ((v (ecef-test-js vid "document.getElementById('clip-in').value" 0)))
                     (and (stringp v) (not (string-empty-p v)) v))
                   6)))
      (ecef-test-report "clipboard-ecef-yank-live"
                       (equal pasted "ECEF-YANK-LIVE-OK")
                       (format "pasted=%S" pasted)))
    (with-current-buffer buf
      (ecef--set-buffer-focus buf nil))

    ;; 7. Horizontal overflow page: l (right) and h (left)
    (let ((t0 (float-time)))
      (with-current-buffer buf (ecef-open u-horiz))
      (ecef-test-await
       (and (equal (buffer-local-value 'ecef--title buf) "Horiz Scroll")
            (ecef-test-find-event ecef--evt-load-state t0 vid
                                 (lambda (d) (equal (plist-get d :state) "succeeded"))))
       10))
    (ecef-test-sleep 0.2)
    (with-current-buffer buf (ecef-scroll-right 3))
    (let ((sx1 (ecef-test-await
                (let ((v (ecef-test-js vid "document.scrollingElement.scrollLeft" 0)))
                  (and (numberp v) (> v 100) v))
                5)))
      ;; Wait for the 3l smooth scroll (+180 px) to settle before sending 2h
      ;; (-120 px), otherwise reading sx1 mid-flight at ~102 px lets 2h land at
      ;; 180 - 120 = 60, which fails (< 60 (- 102 50)).
      (let ((prev sx1))
        (ecef-test-await
         (progn
           (ecef-test-sleep 0.08)
           (let ((cur (ecef-test-js vid "document.scrollingElement.scrollLeft" 0)))
             (prog1 (and (numberp cur) (eql cur prev) (> cur 100))
               (setq prev cur sx1 cur))))
         5))
      (ecef-test-report "scroll-horiz-right-3l"
                       (and (numberp sx1) (> sx1 100))
                       (format "scrollLeft=%S" sx1))
      (with-current-buffer buf (ecef-scroll-left 2))
      (let ((sx2 (ecef-test-await
                  (let ((v (ecef-test-js vid "document.scrollingElement.scrollLeft" 0)))
                    (and (numberp v) (numberp sx1) (< v (- sx1 50)) v))
                  5)))
        (ecef-test-report "scroll-horiz-left-2h"
                         (and (numberp sx2) (numberp sx1) (< sx2 (- sx1 50)))
                         (format "before=%S after-2h=%S" sx1 sx2))))

    ;; 8. Open Shadow DOM (nested) focus-input (g i) with 0 light-DOM inputs
    (let ((t0 (float-time)))
      (with-current-buffer buf (ecef-open u-shadow))
      (ecef-test-await
       (and (equal (buffer-local-value 'ecef--title buf) "Shadow Input")
            (ecef-test-find-event ecef--evt-load-state t0 vid
                                 (lambda (d) (equal (plist-get d :state) "succeeded"))))
       10))
    (ecef-test-sleep 0.15)
    (with-current-buffer buf
      (ecef-focus-input 1))
    (let ((fid (ecef-test-await
                (let ((v (ecef-test-js vid "window.__shadowFocused()" 0)))
                  (and (equal v "shadow-search") v))
                5))
          (ins (ecef-test-await (buffer-local-value 'ecef--insert buf) 3)))
      (ecef-test-report "focus-input-open-shadow-dom"
                       (and (equal fid "shadow-search") (not (null ins)))
                       (format "focused=%S insert=%S" fid ins)))
    (with-current-buffer buf
      (ecef--set-buffer-focus buf nil))

    (when (process-live-p (car srv))
      (delete-process (car srv)))))

;;; test-ecef-scroll-e2e.el ends here
