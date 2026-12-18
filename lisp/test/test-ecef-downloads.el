;;; test-ecef-downloads.el --- ERT tests for download action alist and helpers -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ecef contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Hermetic Emacs --batch ERT tests for `ecef-download-action-alist',
;; `ecef-download-default', `ecef-download-save', `ecef-download-open',
;; unique filename collision avoidance, mode-line progress, and error/cancel
;; handling.

;;; Code:

(require 'ert)
(require 'cl-lib)

(defconst ecef-downloads-test--dir
  (file-name-directory (or load-file-name buffer-file-name default-directory)))

(add-to-list 'load-path (expand-file-name ".." ecef-downloads-test--dir))
(require 'ecef)

(defun ecef-downloads-test--drain-ui ()
  "Synchronously run all queued `ecef--ui-queue' thunks."
  (while ecef--ui-queue
    (ecef--ui-drain)))

(ert-deftest ecef-test-download-default-fallback-prompts ()
  "When `ecef-download-action-alist' is nil or does not match, prompt interactively."
  (let* ((tmp (make-temp-file "ecef-dl-test-" t))
         (ecef-download-directory tmp)
         (ecef-download-action-alist '(("\\.pdf\\'" . ecef-download-save)))
         (ecef--downloads nil)
         (ecef--ui-queue nil)
         (ecef--ui-asking nil)
         (actions nil)
         (prompted 0))
    (unwind-protect
        (with-temp-buffer
          (cl-letf (((symbol-function 'ecef--download-action)
                     (lambda (vid dl-id action &optional path)
                       (push (list vid dl-id action path) actions)))
                    ((symbol-function 'run-at-time)
                     (lambda (_time _rep _fn &rest _args) nil))
                    ((symbol-function 'read-file-name)
                     (lambda (_prompt dir &optional _def _must initial _pred)
                       (setq prompted (1+ prompted))
                       (expand-file-name initial dir))))
            (ecef--handle-download 10 '(:id 1 :state "requested"
                                       :url "https://example.com/notes.txt"
                                       :filename "notes.txt" :total 100))
            (ecef-downloads-test--drain-ui)
            (should (= prompted 1))
            (should (equal (car actions)
                           (list 10 1 "accept" (expand-file-name "notes.txt" tmp))))
            (should (eq (plist-get (alist-get 1 ecef--downloads) :state) 'downloading))))
      (delete-directory tmp t))))

(ert-deftest ecef-test-download-save-matches-filename-and-url-without-prompt ()
  "`ecef-download-save' auto-accepts matching filename or URL without `read-file-name'."
  (let* ((tmp (make-temp-file "ecef-dl-save-" t))
         (ecef-download-directory tmp)
         (ecef-download-action-alist '(("\\.pdf\\'" . ecef-download-save)
                                      ("^https://cdn\\.example\\.org/" . ecef-download-save)))
         (ecef--downloads nil)
         (ecef--ui-queue nil)
         (ecef--ui-asking nil)
         (actions nil))
    (unwind-protect
        (cl-letf (((symbol-function 'ecef--download-action)
                   (lambda (vid dl-id action &optional path)
                     (push (list vid dl-id action path) actions)))
                  ((symbol-function 'read-file-name)
                   (lambda (&rest _args)
                     (error "Should not prompt for matched download"))))
          ;; Match by filename regexp
          (ecef--handle-download 11 '(:id 1 :state "requested"
                                     :url "https://example.com/get?id=9"
                                     :filename "report.pdf" :total 200))
          (should (equal (car actions)
                         (list 11 1 "accept" (expand-file-name "report.pdf" tmp))))
          (should (eq (plist-get (alist-get 1 ecef--downloads) :state) 'downloading))
          ;; Progress and mode-line indicator still work
          (ecef--handle-download 11 '(:id 1 :state "progress" :received 100 :total 200))
          (should (equal (ecef--active-download-indicator) "[dl 50%]"))
          ;; Match by URL regexp
          (ecef--handle-download 11 '(:id 2 :state "requested"
                                     :url "https://cdn.example.org/assets/archive.tar.gz"
                                     :filename "archive.tar.gz" :total 500))
          (should (equal (car actions)
                         (list 11 2 "accept" (expand-file-name "archive.tar.gz" tmp))))
          ;; Cancel active download still works
          (ecef-download-cancel 2)
          (should (equal (car actions) (list 11 2 "cancel" nil)))
          (should (eq (plist-get (alist-get 2 ecef--downloads) :state) 'cancelled))
          ;; Completed clears mode-line indicator
          (ecef--handle-download 11 (list :id 1 :state "completed"
                                         :path (expand-file-name "report.pdf" tmp)))
          (should (eq (plist-get (alist-get 1 ecef--downloads) :state) 'completed))
          (should-not (ecef--active-download-indicator)))
      (delete-directory tmp t))))

(ert-deftest ecef-test-download-unique-path-collision-avoidance ()
  "`ecef--download-unique-path' avoids clobbering existing files and active downloads."
  (let* ((tmp (make-temp-file "ecef-dl-uniq-" t))
         (ecef-download-directory tmp)
         (ecef--downloads nil))
    (unwind-protect
        (progn
          ;; Existing files on disk
          (write-region "a" nil (expand-file-name "report.pdf" tmp) nil 'quiet)
          (write-region "b" nil (expand-file-name "report-1.pdf" tmp) nil 'quiet)
          (should (equal (ecef--download-unique-path "report.pdf")
                         (expand-file-name "report-2.pdf" tmp)))
          ;; Extensionless filename
          (write-region "x" nil (expand-file-name "README" tmp) nil 'quiet)
          (should (equal (ecef--download-unique-path "README")
                         (expand-file-name "README-1" tmp)))
          ;; Concurrent active download targeting same path before file exists on disk
          (push (cons 7 (list :id 7 :state 'downloading
                              :path (expand-file-name "fresh.txt" tmp)))
                ecef--downloads)
          (should (equal (ecef--download-unique-path "fresh.txt")
                         (expand-file-name "fresh-1.txt" tmp)))
          ;; Directory components are stripped
          (should (equal (ecef--download-unique-path "/etc/passwd")
                         (expand-file-name "passwd" tmp))))
      (delete-directory tmp t))))

(ert-deftest ecef-test-download-open-opens-on-complete-only ()
  "`ecef-download-open' saves immediately and opens only on completion."
  (let* ((tmp (make-temp-file "ecef-dl-open-" t))
         (ecef-download-directory tmp)
         (ecef-download-action-alist '(("\\.txt\\'" . ecef-download-open)
                                      ("\\.zip\\'" . ecef-download-open)))
         (ecef--downloads nil)
         (ecef--ui-queue nil)
         (ecef--ui-asking nil)
         (actions nil)
         (found-files nil)
         (xdg-files nil))
    (unwind-protect
        (cl-letf (((symbol-function 'ecef--download-action)
                   (lambda (vid dl-id action &optional path)
                     (push (list vid dl-id action path) actions)))
                  ((symbol-function 'run-at-time)
                   (lambda (_time _rep _fn &rest _args) nil))
                  ((symbol-function 'read-file-name)
                   (lambda (&rest _args)
                     (error "Should not prompt for ecef-download-open")))
                  ((symbol-function 'find-file)
                   (lambda (f &rest _args) (push f found-files)))
                  ((symbol-function 'browse-url-xdg-open)
                   (lambda (f &rest _args) (push f xdg-files))))
          ;; 1. Text file -> opens via find-file on completion
          (let ((txt-dest (expand-file-name "hello.txt" tmp)))
            (ecef--handle-download 20 '(:id 1 :state "requested"
                                       :url "https://example.com/hello.txt"
                                       :filename "hello.txt" :total 10))
            (should (equal (car actions) (list 20 1 "accept" txt-dest)))
            (should-not found-files)
            (ecef--handle-download 20 (list :id 1 :state "completed" :path txt-dest))
            (ecef-downloads-test--drain-ui)
            (should (equal found-files (list txt-dest)))
            ;; Duplicate completed event does not reopen
            (ecef--handle-download 20 (list :id 1 :state "completed" :path txt-dest))
            (ecef-downloads-test--drain-ui)
            (should (= (length found-files) 1)))
          ;; 2. Zip file -> opens via browse-url-xdg-open on completion
          (let ((zip-dest (expand-file-name "bundle.zip" tmp)))
            (ecef--handle-download 20 '(:id 2 :state "requested"
                                       :url "https://example.com/bundle.zip"
                                       :filename "bundle.zip" :total 50))
            (ecef--handle-download 20 (list :id 2 :state "completed" :path zip-dest))
            (ecef-downloads-test--drain-ui)
            (should (equal xdg-files (list zip-dest))))
          ;; 3. Cancelled / failed download does NOT open
          (ecef--handle-download 20 '(:id 3 :state "requested"
                                     :url "https://example.com/abort.txt"
                                     :filename "abort.txt" :total 50))
          (ecef--handle-download 20 '(:id 3 :state "failed"))
          (ecef-downloads-test--drain-ui)
          (should (= (length found-files) 1)))
      (delete-directory tmp t))))

(ert-deftest ecef-test-download-custom-handler-and-error-recovery ()
  "Custom action receives (url filename view-id dl-id); errors cancel cleanly."
  (let* ((seen nil)
        (actions nil)
        (ecef--downloads nil)
        (ecef-download-action-alist
         (list (cons "\\.csv\\'"
                     (lambda (url filename view-id dl-id)
                       (setq seen (list url filename view-id dl-id))
                       (ecef--download-action view-id dl-id "accept" "/tmp/custom.csv")))
               (cons "\\.boom\\'"
                     (lambda (_url _filename _view-id _dl-id)
                       (error "Handler exploded"))))))
    (cl-letf (((symbol-function 'ecef--download-action)
               (lambda (vid dl-id action &optional path)
                 (push (list vid dl-id action path) actions))))
      ;; Custom handler called with exact 4 args
      (ecef--handle-download 30 '(:id 1 :state "requested"
                                 :url "https://data.example/report.csv"
                                 :filename "report.csv" :total 42))
      (should (equal seen '("https://data.example/report.csv" "report.csv" 30 1)))
      (should (equal (car actions) '(30 1 "accept" "/tmp/custom.csv")))
      ;; Failing custom handler cancels download cleanly
      (ecef--handle-download 30 '(:id 2 :state "requested"
                                 :url "https://data.example/bad.boom"
                                 :filename "bad.boom" :total 10))
      (should (equal (car actions) '(30 2 "cancel" nil)))
      (should (eq (plist-get (alist-get 2 ecef--downloads) :state) 'cancelled)))))

(provide 'test-ecef-downloads)
;;; test-ecef-downloads.el ends here
