;;; embed.el --- X11 embedding, reparent, resize, hide/show, splits, frame evacuation -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ecef-test-lib)
(declare-function ecef-module-stats "ecef-module" ())

(defvar ecef-test-embed-dir
  (file-name-as-directory (expand-file-name "embed" ecef-test-out-dir)))
(make-directory ecef-test-embed-dir t)

(with-temp-file (expand-file-name "index.html" ecef-test-embed-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>Embed Test</title></head>"
          "<body style='margin:0;background:#224466;color:#fff'><h1>Embed</h1></body></html>"))

(ecef-test-deftest
  (let* ((srv (ecef-test-http-start ecef-test-embed-dir))
         (url (format "http://127.0.0.1:%d/index.html" (cdr srv)))
         (f1 (selected-frame))
         (buf (ecef-test-open url 25))
         (vid (buffer-local-value 'ecef--id buf))
         (xid (buffer-local-value 'ecef--xid buf))
         (host-pid (plist-get (ecef-module-stats) :host-pid)))

    ;; 1. Initial embedding & geometry match
    (let ((ok (ecef-test-await-geom xid (selected-window) 8)))
      (ecef-test-report "embed-initial-geom" ok
                       (format "xid=0x%x info=%S edges=%S"
                               (or xid 0) (ecef-test-x-info xid)
                               (window-inside-pixel-edges (selected-window)))))

    ;; 2. Split window right -> duplicate buffer evicted & view resized
    (let ((w1 (selected-window))
          (w2 (split-window-right)))
      (set-window-buffer w2 buf)
      (ecef-test-sleep 0.3)
      (let* ((w2-buf (window-buffer w2))
             (evicted (not (eq w2-buf buf)))
             (geom-ok (ecef-test-await-geom xid w1 6)))
        (ecef-test-report "split-evict-duplicate" evicted
                         (format "w1=%S w2=%S" (window-buffer w1) w2-buf))
        (ecef-test-report "split-right-resize" geom-ok
                         (format "info=%S edges=%S"
                                 (ecef-test-x-info xid)
                                 (window-inside-pixel-edges w1))))

      ;; 3. Split window below -> further resize
      (let ((w3 (split-window-below)))
        (set-window-buffer w3 (get-buffer-create "*scratch*"))
        (let ((geom-ok (ecef-test-await-geom xid w1 6)))
          (ecef-test-report "split-below-resize" geom-ok
                           (format "info=%S edges=%S"
                                   (ecef-test-x-info xid)
                                   (window-inside-pixel-edges w1)))))

      ;; 4. Delete other windows -> expands back
      (delete-other-windows w1)
      (let ((geom-ok (ecef-test-await-geom xid (selected-window) 6)))
        (ecef-test-report "unsplit-resize" geom-ok
                         (format "info=%S edges=%S"
                                 (ecef-test-x-info xid)
                                 (window-inside-pixel-edges (selected-window))))))

    ;; 5. Hide on buffer switch, show on switch back
    (switch-to-buffer "*scratch*")
    (let ((hidden (ecef-test-await-unmapped xid 6)))
      (ecef-test-report "hide-on-switch" hidden
                       (format "map-state=%S" (plist-get (ecef-test-x-info xid) :map-state))))
    (switch-to-buffer buf)
    (let ((shown (ecef-test-await-geom xid (selected-window) 6)))
      (ecef-test-report "show-on-switch-back" shown
                       (format "info=%S" (ecef-test-x-info xid))))

    ;; 6. Reparent to a second Emacs frame
    (let* ((f2 (make-frame '((width . 80) (height . 28))))
           (w1 (frame-selected-window f1))
           (w2 (frame-selected-window f2)))
      (select-frame f2)
      (set-window-buffer w1 (get-buffer-create "*scratch*"))
      (set-window-buffer w2 buf)
      (let ((ok-f2 (ecef-test-await-geom xid w2 8)))
        (ecef-test-report "reparent-to-frame2" ok-f2
                         (format "f2-xid=0x%x children=%S"
                                 (ecef-test-frame-xid f2)
                                 (ecef-test-x-children (ecef-test-frame-xid f2)))))

      ;; 7. Delete frame 2 while it holds the view -> evacuation & survival
      (delete-frame f2)
      (ecef-test-sleep 0.3)
      (let ((pid-after (plist-get (ecef-module-stats) :host-pid)))
        (ecef-test-report "frame-delete-host-survives"
                         (and (eql pid-after host-pid) ecef--host-ready)
                         (format "before=%S after=%S" host-pid pid-after)))

      ;; Show the evacuated view back in frame 1 and verify it renders + runs JS
      (select-frame f1)
      (switch-to-buffer buf)
      (let* ((xid-after (buffer-local-value 'ecef--xid buf))
             (ok-back (ecef-test-await-geom xid-after (selected-window) 8))
             (title (ecef-test-js vid "document.title")))
        (ecef-test-report "frame-delete-evacuated-works"
                         (and ok-back (equal title "Embed Test"))
                         (format "geom=%S title=%S xid=0x%x info=%S f1-children=%S"
                                 ok-back title (or xid-after 0)
                                 (ecef-test-x-info xid-after)
                                 (ecef-test-x-children (ecef-test-frame-xid f1))))))

    ;; 8. Repeated frame-delete + evacuation cycles (regression test for race)
    (let ((ok-cycles t)
          (fail-detail "6/6 cycles ok"))
      (dotimes (i 6)
        (when ok-cycles
          (let* ((fx (make-frame '((width . 80) (height . 28))))
                 (w1 (frame-selected-window f1))
                 (wx (frame-selected-window fx)))
            (select-frame fx)
            (set-window-buffer w1 (get-buffer-create "*scratch*"))
            (set-window-buffer wx buf)
            (let ((ok-fx (ecef-test-await-geom (buffer-local-value 'ecef--xid buf) wx 6)))
              (delete-frame fx)
              (when (= (% i 2) 1)
                (ecef-test-sleep 0.1))
              (select-frame f1)
              (switch-to-buffer buf)
              (let* ((ok-f1 (ecef-test-await-geom (buffer-local-value 'ecef--xid buf)
                                                 (selected-window) 6))
                     (pid-now (plist-get (ecef-module-stats) :host-pid))
                     (title (ecef-test-js vid "document.title")))
                (unless (and ok-fx ok-f1 (eql pid-now host-pid)
                             (equal title "Embed Test"))
                  (setq ok-cycles nil
                        fail-detail
                        (format "iter=%d fx=%S f1=%S pid=%S/%S title=%S xid=0x%x"
                                i ok-fx ok-f1 host-pid pid-now title
                                (or (buffer-local-value 'ecef--xid buf) 0)))))))))
      (ecef-test-report "frame-delete-repeated-evac" ok-cycles fail-detail))))
