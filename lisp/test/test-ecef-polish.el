;;; test-ecef-polish.el --- ERT tests for ecef polish items -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ecef contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Hermetic ERT tests covering:
;; - `ecef-insert-mode-lighter' customization in `ecef--mode-line'
;; - `ecef-context-menu-extra-items' appending, deduplication, and invocation
;; - `ecef-set-scripts' and `ecef-set-styles' batch setters
;; - `eww-search-prefix' fallback when `ecef-search-url' is nil

;;; Code:

(require 'ert)
(require 'cl-lib)

(defconst ecef-polish-test--dir
  (file-name-directory (or load-file-name buffer-file-name default-directory)))

(add-to-list 'load-path (expand-file-name ".." ecef-polish-test--dir))
(require 'ecef)

(defvar eww-search-prefix)

(ert-deftest ecef-test-polish-insert-mode-lighter ()
  "Test `ecef-insert-mode-lighter' default, custom string, and nil/empty hiding."
  (should (equal (default-value 'ecef-insert-mode-lighter) "[INS]"))
  (with-temp-buffer
    (ecef-mode)
    (setq ecef--url "https://example.com/")
    ;; Not in insert mode: lighter is omitted.
    (setq ecef--insert nil)
    (should-not (string-match-p "INS" (ecef--mode-line)))
    ;; Default lighter in insert mode.
    (setq ecef--insert t)
    (should (equal (ecef--mode-line) " [INS] example.com/"))
    ;; Custom lighter with surrounding whitespace is trimmed cleanly.
    (let ((ecef-insert-mode-lighter " [insert] "))
      (should (equal (ecef--mode-line) " [insert] example.com/")))
    ;; Empty or nil hides the lighter without leaving extra spaces.
    (let ((ecef-insert-mode-lighter nil))
      (should (equal (ecef--mode-line) " example.com/")))
    (let ((ecef-insert-mode-lighter ""))
      (should (equal (ecef--mode-line) " example.com/")))
    (let ((ecef-insert-mode-lighter "   "))
      (should (equal (ecef--mode-line) " example.com/")))))

(ert-deftest ecef-test-polish-context-menu-extra-items ()
  "Test `ecef-context-menu-extra-items' appending, dedup, and action dispatch."
  (should (null (default-value 'ecef-context-menu-extra-items)))
  (let* ((captured-choices nil)
         (replies nil)
         (scheduled nil)
         (invoked nil)
         (cmd-fn (lambda () (interactive) (push (list 'cmd (current-buffer)) invoked)))
         (plain-fn (lambda () (push (list 'fn (current-buffer)) invoked))))
    (with-temp-buffer
      (ecef-mode)
      (let ((ecef-buf (current-buffer)))
        (cl-letf (((symbol-function 'ecef--ui-ask)
                   (lambda (vid ser _b fn)
                     (let ((res (funcall fn)))
                       (push (list vid ser res) replies))))
                  ((symbol-function 'run-at-time)
                   (lambda (_time _rep fn &rest args)
                     (push (cons fn args) scheduled)))
                  ((symbol-function 'ecef--ui-choose)
                   (lambda (_prompt choices &rest _)
                     (setq captured-choices choices)
                     (assoc "Custom Command" choices))))
          (let ((ecef-context-menu-extra-items
                 (list (cons "Reload" plain-fn)
                       (cons "Custom Command" cmd-fn)
                       (cons "Custom Lambda" plain-fn)
                       (cons "Custom Command" plain-fn))))
            (ecef--handle-context-menu 11 42 ecef-buf '(:x 10 :y 20))
            ;; Duplicate "Reload" and second "Custom Command" are not repeated.
            (let ((titles (mapcar #'car captured-choices)))
              (should (= (cl-count "Reload" titles :test #'equal) 1))
              (should (= (cl-count "Custom Command" titles :test #'equal) 1))
              (should (equal (last titles 2) '("Custom Command" "Custom Lambda"))))
            ;; Command item replied (nil . nil) and scheduled invocation in ecef-buf.
            (should (equal (car replies) '(11 42 (nil . nil))))
            (should (= (length scheduled) 1))
            (with-temp-buffer
              (apply (caar scheduled) (cdar scheduled)))
            (should (equal invoked (list (list 'cmd ecef-buf))))))

        ;; Now test choosing the plain 0-arg lambda item.
        (setq scheduled nil invoked nil replies nil)
        (cl-letf (((symbol-function 'ecef--ui-ask)
                   (lambda (vid ser _b fn)
                     (push (list vid ser (funcall fn)) replies)))
                  ((symbol-function 'run-at-time)
                   (lambda (_time _rep fn &rest args)
                     (push (cons fn args) scheduled)))
                  ((symbol-function 'ecef--ui-choose)
                   (lambda (_prompt choices &rest _)
                     (assoc "Custom Lambda" choices))))
          (let ((ecef-context-menu-extra-items (list (cons "Custom Lambda" plain-fn))))
            (ecef--handle-context-menu 11 43 ecef-buf '(:x 10 :y 20))
            (should (= (length scheduled) 1))
            (with-temp-buffer
              (apply (caar scheduled) (cdar scheduled)))
            (should (equal invoked (list (list 'fn ecef-buf))))))))))

(ert-deftest ecef-test-polish-set-scripts-and-styles ()
  "Test `ecef-set-scripts' and `ecef-set-styles' batch replacement and ordering."
  (let ((ecef--views (make-hash-table :test 'eql))
        (sent nil))
    (cl-letf (((symbol-function 'ecef--send)
               (lambda (vid type &optional plist _ser _flags)
                 (push (list vid type plist) sent))))
      ;; Signals user-error when no view ID is available.
      (with-temp-buffer
        (should-error (ecef-set-scripts '("1")) :type 'user-error)
        (should-error (ecef-set-styles '("a{}")) :type 'user-error))

      (with-temp-buffer
        (ecef-mode)
        (setq ecef--id 55)
        (puthash 55 (current-buffer) ecef--views)

        ;; Seed initial style, then batch-set scripts: scripts applied in order,
        ;; existing style preserved.
        (ecef-add-style "body{color:red;}")
        (setq sent nil)
        (ecef-set-scripts '("console.log(1);" "console.log(2);"))
        (let ((msgs (nreverse sent)))
          (should (equal (plist-get (nth 2 (nth 0 msgs)) :op) "clear"))
          (should (equal (plist-get (nth 2 (nth 1 msgs)) :source) "console.log(1);"))
          (should (= (plist-get (nth 2 (nth 1 msgs)) :world) 0))
          (should (equal (plist-get (nth 2 (nth 2 msgs)) :source) "console.log(2);"))
          (should (= (plist-get (nth 2 (nth 2 msgs)) :world) 0))
          (should (string-match-p "body\{color:red;\}"
                                  (plist-get (nth 2 (nth 3 msgs)) :source)))
          (should (= (plist-get (nth 2 (nth 3 msgs)) :world) ecef--internal-world)))

        ;; Batch-set styles from another buffer with explicit view-id: styles
        ;; replaced in order, existing scripts preserved.
        (setq sent nil)
        (with-temp-buffer
          (ecef-set-styles '("h1{margin:0;}" "p{margin:0;}") 55))
        (let ((msgs (nreverse sent)))
          (should (= (length msgs) 5))
          (should (equal (plist-get (nth 2 (nth 0 msgs)) :op) "clear"))
          (should (equal (plist-get (nth 2 (nth 1 msgs)) :source) "console.log(1);"))
          (should (equal (plist-get (nth 2 (nth 2 msgs)) :source) "console.log(2);"))
          (should (string-match-p "h1\{margin:0;\}"
                                  (plist-get (nth 2 (nth 3 msgs)) :source)))
          (should (string-match-p "p\{margin:0;\}"
                                  (plist-get (nth 2 (nth 4 msgs)) :source))))

        ;; Clearing scripts with nil preserves styles.
        (setq sent nil)
        (ecef-set-scripts nil)
        (let ((msgs (nreverse sent)))
          (should (= (length msgs) 3))
          (should (equal (plist-get (nth 2 (nth 0 msgs)) :op) "clear"))
          (should (string-match-p "h1\{margin:0;\}"
                                  (plist-get (nth 2 (nth 1 msgs)) :source)))
          (should (string-match-p "p\{margin:0;\}"
                                  (plist-get (nth 2 (nth 2 msgs)) :source))))

        ;; Clearing styles with nil leaves only clear.
        (setq sent nil)
        (ecef-set-styles nil)
        (should (= (length sent) 1))
        (should (equal (plist-get (nth 2 (car sent)) :op) "clear"))))))

(ert-deftest ecef-test-polish-search-prefix-fallback ()
  "Test `ecef--expand-url' fallback to `eww-search-prefix' when `ecef-search-url' is nil."
  ;; Default `ecef-search-url' with %s template.
  (let ((ecef-search-url "https://duckduckgo.com/?q=%s")
        (eww-search-prefix "https://unused.example/?q="))
    (should (equal (ecef--expand-url "emacs browser")
                   "https://duckduckgo.com/?q=emacs+browser")))
  ;; When `ecef-search-url' is nil, fall back to `eww-search-prefix' (prefix form).
  (let ((ecef-search-url nil)
        (eww-search-prefix "https://duckduckgo.com/html/?q="))
    (should (equal (ecef--expand-url "emacs browser")
                   "https://duckduckgo.com/html/?q=emacs+browser")))
  ;; `eww-search-prefix' containing %s is also substituted.
  (let ((ecef-search-url nil)
        (eww-search-prefix "https://search.example/?q=%s&hl=en"))
    (should (equal (ecef--expand-url "emacs browser")
                   "https://search.example/?q=emacs+browser&hl=en")))
  ;; When both are nil, falls back safely to DuckDuckGo.
  (let ((ecef-search-url nil)
        (eww-search-prefix nil))
    (should (equal (ecef--expand-url "emacs browser")
                   "https://duckduckgo.com/?q=emacs+browser")))
  ;; Prefix-style `ecef-search-url' without %s also works.
  (let ((ecef-search-url "https://kagi.com/search?q="))
    (should (equal (ecef--expand-url "emacs browser")
                   "https://kagi.com/search?q=emacs+browser"))))

(provide 'test-ecef-polish)
;;; test-ecef-polish.el ends here
