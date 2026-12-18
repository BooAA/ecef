;;; stress.el --- Tier-2 multi-tab & resize storm stability suite -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ecef-test-lib)
(declare-function ecef-module-stats "ecef-module" ())

(defvar ecef-test-stress-dir
  (file-name-as-directory (expand-file-name "stress" ecef-test-out-dir)))
(make-directory ecef-test-stress-dir t)

(with-temp-file (expand-file-name "index.html" ecef-test-stress-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>Stress</title></head>"
          "<body style='margin:0;background:#335'><h1 id='h'>Stress</h1></body></html>"))

(ecef-test-deftest
  (let* ((srv (ecef-test-http-start ecef-test-stress-dir))
         (url (format "http://127.0.0.1:%d/index.html" (cdr srv)))
         (b1 (ecef-test-open url 25))
         (b2 (ecef-test-open url 25))
         (b3 (ecef-test-open url 25))
         (pid0 (plist-get (ecef-module-stats) :host-pid)))

    ;; Rapidly switch between 3 views
    (dotimes (_ 10)
      (dolist (b (list b1 b2 b3))
        (switch-to-buffer b)
        (ecef-test-sleep 0.05)))
    (ecef-test-report "stress-multi-tab-switch"
                     (eql (plist-get (ecef-module-stats) :host-pid) pid0)
                     (format "pid=%S" (plist-get (ecef-module-stats) :host-pid)))

    ;; Resize storm: 20 rapid frame resizes
    (switch-to-buffer b1)
    (dotimes (i 20)
      (set-frame-size (selected-frame) (+ 70 (* (mod i 5) 8)) (+ 24 (* (mod i 4) 3)))
      (ecef-test-sleep 0.03))
    (set-frame-size (selected-frame) 100 35)
    (ecef-test-sleep 0.3)
    (let* ((xid1 (buffer-local-value 'ecef--xid b1))
           (geom-ok (ecef-test-await-geom xid1 (selected-window) 6))
           (js-ok (equal (ecef-test-js (buffer-local-value 'ecef--id b1) "document.title") "Stress")))
      (ecef-test-report "stress-resize-storm" (and geom-ok js-ok)
                       (format "geom=%S js=%S" geom-ok js-ok)))

    ;; Close 2 views, verify remaining view still works and host didn't restart
    (kill-buffer b2)
    (kill-buffer b3)
    (ecef-test-sleep 0.2)
    (let ((js2 (equal (ecef-test-js (buffer-local-value 'ecef--id b1) "document.getElementById('h').textContent") "Stress"))
          (pid1 (plist-get (ecef-module-stats) :host-pid)))
      (ecef-test-report "stress-after-close" (and js2 (eql pid0 pid1))
                       (format "js=%S pid0=%S pid1=%S" js2 pid0 pid1)))))
