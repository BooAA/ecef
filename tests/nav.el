;;; nav.el --- Navigation, history, title, URL, progress, and load failure tests -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ecef-test-lib)

(defvar ecef-test-nav-dir
  (file-name-as-directory (expand-file-name "nav" ecef-test-out-dir)))
(make-directory ecef-test-nav-dir t)

(with-temp-file (expand-file-name "p1.html" ecef-test-nav-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>Page One</title></head>"
          "<body><h1>One</h1><a id='next' href='/p2.html'>Next</a></body></html>"))

(with-temp-file (expand-file-name "p2.html" ecef-test-nav-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>Page Two</title></head>"
          "<body><h1>Two</h1></body></html>"))

(ecef-test-deftest
  ;; Pure URL expansion checks
  (ecef-test-report "expand-url-scheme"
                   (equal (ecef--expand-url "https://example.com/a") "https://example.com/a"))
  (ecef-test-report "expand-url-host"
                   (equal (ecef--expand-url "example.com/x") "https://example.com/x"))
  (ecef-test-report "expand-url-search"
                   (string-match-p "emacs\\+browser" (ecef--expand-url "emacs browser")))

  (let* ((srv (ecef-test-http-start ecef-test-nav-dir))
         (u1 (format "http://127.0.0.1:%d/p1.html" (cdr srv)))
         (u2 (format "http://127.0.0.1:%d/p2.html" (cdr srv)))
         (buf (ecef-test-open u1 25))
         (vid (buffer-local-value 'ecef--id buf)))

    ;; 1. Initial load: title, URL, buffer name, progress=100
    (let ((ok-title (ecef-test-await (equal (buffer-local-value 'ecef--title buf) "Page One") 6)))
      (ecef-test-report "nav-initial-title" ok-title
                       (format "title=%S buf=%S" (buffer-local-value 'ecef--title buf) (buffer-name buf)))
      (ecef-test-report "nav-buffer-renamed"
                       (string-match-p "Page One" (buffer-name buf))
                       (format "buf=%S" (buffer-name buf)))
      (ecef-test-report "nav-initial-url"
                       (equal (buffer-local-value 'ecef--url buf) u1)
                       (format "url=%S" (buffer-local-value 'ecef--url buf)))
      (ecef-test-report "nav-progress-100"
                       (eql (buffer-local-value 'ecef--progress buf) 100)
                       (format "progress=%S" (buffer-local-value 'ecef--progress buf))))

    ;; 2. Navigate to page 2 via ecef-open
    (let ((t0 (float-time)))
      (with-current-buffer buf (ecef-open u2))
      (let ((loaded (ecef-test-await
                     (and (equal (buffer-local-value 'ecef--title buf) "Page Two")
                          (equal (buffer-local-value 'ecef--url buf) u2)
                          (ecef-test-find-event ecef--evt-load-state t0 vid
                                               (lambda (d) (equal (plist-get d :state) "succeeded"))))
                     10)))
        (ecef-test-report "nav-open-page2" (not (null loaded))
                         (format "title=%S url=%S"
                                 (buffer-local-value 'ecef--title buf)
                                 (buffer-local-value 'ecef--url buf)))))

    ;; 3. History back -> Page One (wait for BOTH title and load_state=succeeded)
    (let ((t0 (float-time)))
      (with-current-buffer buf (ecef-back))
      (let ((back-ok (ecef-test-await
                      (and (equal (buffer-local-value 'ecef--title buf) "Page One")
                           (ecef-test-find-event ecef--evt-load-state t0 vid
                                                (lambda (d) (equal (plist-get d :state) "succeeded"))))
                      10)))
        (ecef-test-report "nav-back" (not (null back-ok))
                         (format "title=%S url=%S"
                                 (buffer-local-value 'ecef--title buf)
                                 (buffer-local-value 'ecef--url buf)))))

    ;; 4. History forward -> Page Two (wait for BOTH title and load_state=succeeded
    ;;    so its succeeded event cannot race with step 5's reload)
    (let ((t0 (float-time)))
      (with-current-buffer buf (ecef-forward))
      (let ((fwd-ok (ecef-test-await
                     (and (equal (buffer-local-value 'ecef--title buf) "Page Two")
                          (ecef-test-find-event ecef--evt-load-state t0 vid
                                               (lambda (d) (equal (plist-get d :state) "succeeded"))))
                     10)))
        (ecef-test-report "nav-forward" (not (null fwd-ok))
                         (format "title=%S url=%S"
                                 (buffer-local-value 'ecef--title buf)
                                 (buffer-local-value 'ecef--url buf)))))

    ;; 5. Reload (mark old document and verify new document committed so a stale
    ;;    succeeded event cannot race with step 6's document.title mutation)
    (ecef-test-js vid "window.__preReload = 1; 1" 0)
    (let ((t0 (float-time)))
      (with-current-buffer buf (ecef-reload))
      (let* ((rel (ecef-test-await
                   (ecef-test-find-event ecef--evt-load-state t0 vid
                                        (lambda (d) (equal (plist-get d :state) "succeeded")))
                   12))
             (cleared (and rel
                           (ecef-test-await
                            (null (ecef-test-js vid "window.__preReload" 0))
                            6))))
        (ecef-test-report "nav-reload" (and (not (null rel)) cleared)
                         (format "rel=%S cleared=%S" (not (null rel)) cleared))))

    ;; 6. Dynamic document.title change propagates to Lisp
    (ecef-test-js vid "document.title = 'Dynamic Title 42'; 1")
    (let ((dyn (ecef-test-await (equal (buffer-local-value 'ecef--title buf) "Dynamic Title 42") 6)))
      (ecef-test-report "nav-dynamic-title" dyn
                       (format "title=%S" (buffer-local-value 'ecef--title buf))))

    ;; 7. Load failure (connection refused) reports failed state and settles progress
    (let ((t0 (float-time)))
      (with-current-buffer buf (ecef-open "http://127.0.0.1:1/unreachable"))
      (let ((failed (ecef-test-await
                     (ecef-test-find-event ecef--evt-load-state t0 vid
                                          (lambda (d) (equal (plist-get d :state) "failed")))
                     10)))
        (ecef-test-report "nav-load-failure"
                         (and (not (null failed))
                              (eql (buffer-local-value 'ecef--progress buf) 100))
                         (format "event=%S progress=%S"
                                 (nth 4 failed) (buffer-local-value 'ecef--progress buf)))))))
