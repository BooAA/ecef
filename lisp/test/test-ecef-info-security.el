;;; test-ecef-info-security.el --- ERT tests for ecef-info pipeline status and mode-line TLS indicator -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ecef contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Hermetic Emacs --batch ERT tests for:
;; 1. `ecef-info' and `ecef-bug-report' surfacing real HELLO_REPLY pipeline
;;    capabilities (platform, hw_accel, vaapi_requested, pipewire).
;; 2. `ecef--mode-line' displaying `[insecure]' on non-localhost http://
;;    URLs and cert-overridden pages, and clearing override state on
;;    subsequent navigation.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'json)

(defconst ecef-info-security-test--dir
  (file-name-directory (or load-file-name buffer-file-name default-directory)))

(add-to-list 'load-path (expand-file-name ".." ecef-info-security-test--dir))
(require 'ecef)
(require 'ecef-report)

(defun ecef-info-security-test--drain-ui ()
  "Synchronously run all queued `ecef--ui-queue' thunks."
  (while ecef--ui-queue
    (ecef--ui-drain)))

(ert-deftest ecef-test-info-surfaces-pipeline-fields ()
  "Test `ecef-info' formats platform, hw_accel, vaapi_requested, and pipewire from HELLO_REPLY."
  (let ((ecef--hello-info nil)
        (ecef-hardware-video-decode 'auto)
        (ecef--views (make-hash-table :test 'eql)))
    (ecef--dispatch ecef--msg-hello-reply 0 1
                   '(:version 1 :ok t :backend "cef"
                              :platform "wayland" :hw_accel t
                              :vaapi_requested t :pipewire t :error ""))
    (let ((info (ecef-info)))
      (should (string-match-p "backend=cef" info))
      (should (string-match-p "platform=wayland" info))
      (should (string-match-p "hw_accel=yes" info))
      (should (string-match-p "hw_video_decode=auto(yes)" info))
      (should (string-match-p "pipewire=yes" info)))
    (ecef--dispatch ecef--msg-hello-reply 0 2
                   '(:version 1 :ok t :backend "cef"
                              :platform "xcb" :hw_accel nil
                              :vaapi_requested nil :pipewire nil :error ""))
    (let ((info (ecef-info)))
      (should (string-match-p "platform=xcb" info))
      (should (string-match-p "hw_accel=no" info))
      (should (string-match-p "hw_video_decode=auto(no)" info))
      (should (string-match-p "pipewire=no" info)))))

(ert-deftest ecef-test-bug-report-surfaces-pipeline-fields ()
  "Test `ecef--report-finalize' writes pipeline fields into report.txt and stats.json."
  (let* ((tmp-root (make-temp-file "ecef-report-pipeline-" t))
         (name "20261215-000000")
         (dir (expand-file-name name tmp-root))
         (archive (concat dir ".tar.gz"))
         (ecef--hello-info '(:backend "cef" :platform "xcb"
                                     :hw_accel t :vaapi_requested nil :pipewire t
                                     :nofile_soft 65536 :nofile_hard 65536))
         (ecef--host-ready t)
         (ecef-hardware-video-decode 'auto)
         (ecef-host-log-file nil)
         (ecef--views (make-hash-table :test 'eql))
         (ecef--event-log nil))
    (unwind-protect
        (progn
          (make-directory dir t)
          (cl-letf (((symbol-function 'make-process) (lambda (&rest _args) nil)))
            (ecef--report-finalize
             (list :name name :root tmp-root :dir dir :archive archive
                   :description "pipeline check" :keep-query nil
                   :git-rev "test-rev" :crashes nil :stats nil :page nil)))
          (let ((report (with-temp-buffer
                          (insert-file-contents (expand-file-name "report.txt" dir))
                          (buffer-string)))
                (stats (with-temp-buffer
                         (insert-file-contents (expand-file-name "stats.json" dir))
                         (json-parse-buffer :object-type 'plist
                                            :null-object :null
                                            :false-object :false))))
            (should (string-match-p
                     "Host pipeline: backend=cef platform=xcb hw_accel=yes vaapi_requested=no pipewire=yes"
                     report))
            (should (equal (plist-get stats :backend) "cef"))
            (should (equal (plist-get stats :platform) "xcb"))
            (should (eq (plist-get stats :hw_accel) t))
            (should (eq (plist-get stats :vaapi_requested) :false))
            (should (equal (plist-get stats :hardware_video_decode) "auto"))
            (should (string-match-p "Hardware video decode option: auto" report))
            (should (string-match-p "Diagnostics: not available" report))
            (should (eq (plist-get stats :pipewire) t))))
      (delete-directory tmp-root t))))

(ert-deftest ecef-test-mode-line-insecure-http-vs-secure-and-localhost ()
  "Test `ecef--mode-line' shows [insecure] only on non-localhost http:// URLs."
  (with-temp-buffer
    (ecef-mode)
    (dolist (url '("http://example.com/page"
                   "HTTP://EXAMPLE.ORG:8080/login"
                   "http://192.168.1.10/status"))
      (setq ecef--url url
            ecef--cert-overridden nil)
      (should (string-match-p (regexp-quote "[insecure]") (ecef--mode-line))))
    (dolist (url '("https://example.com/page"
                   "http://127.0.0.1/"
                   "http://127.0.0.1:8080/page"
                   "http://127.0.0.2/page"
                   "http://localhost:3000/app"
                   "http://sub.localhost/app"
                   "http://[::1]:8080/app"
                   "about:blank"
                   ""))
      (setq ecef--url url
            ecef--cert-overridden nil)
      (should-not (string-match-p (regexp-quote "[insecure]") (ecef--mode-line))))))

(ert-deftest ecef-test-mode-line-cert-override-lifecycle ()
  "Test cert UI_REQUEST override sets [insecure] and clears on next navigation."
  (let ((ecef--views (make-hash-table :test 'eql))
        (ecef--ui-queue nil)
        (ecef--ui-asking nil)
        (replies nil))
    (with-temp-buffer
      (ecef-mode)
      (setq ecef--id 7
            ecef--url "https://good.example/")
      (puthash 7 (current-buffer) ecef--views)
      (cl-letf (((symbol-function 'ecef--ui-reply)
                 (lambda (vid serial accepted &optional _val)
                   (push (list vid serial accepted) replies)))
                ((symbol-function 'run-at-time)
                 (lambda (_time _rep _fn &rest _args) nil)))
        ;; 1. Rejecting a cert error does not mark the buffer insecure.
        (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_p) nil)))
          (ecef--handle-ui-request 7 10 '(:kind "cert"
                                               :url "https://self-signed.example/"
                                               :description "self-signed"))
          (ecef-info-security-test--drain-ui))
        (should (equal (car replies) '(7 10 nil)))
        (should-not ecef--cert-overridden)
        (should-not (string-match-p (regexp-quote "[insecure]") (ecef--mode-line)))

        ;; 2. Accepting a cert error marks the buffer insecure.
        (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_p) t)))
          (ecef--handle-ui-request 7 11 '(:kind "cert"
                                               :url "https://self-signed.example/"
                                               :description "self-signed"))
          (ecef-info-security-test--drain-ui))
        (should (equal (car replies) '(7 11 t)))
        (should ecef--cert-overridden)
        (should (string-match-p (regexp-quote "[insecure]") (ecef--mode-line)))

        ;; 3. Committing the same overridden URL and finishing load preserves [insecure].
        (ecef--dispatch ecef--evt-url 7 0 '(:url "https://self-signed.example/"))
        (ecef--dispatch ecef--evt-load-state 7 0 '(:state "succeeded"))
        (should ecef--cert-overridden)
        (should (string-match-p (regexp-quote "[insecure]") (ecef--mode-line)))

        ;; 4. Starting the next navigation clears [insecure].
        (ecef--dispatch ecef--evt-load-state 7 0 '(:state "started"))
        (ecef--dispatch ecef--evt-url 7 0 '(:url "https://secure.example/"))
        (should-not ecef--cert-overridden)
        (should-not (string-match-p (regexp-quote "[insecure]") (ecef--mode-line)))

        ;; 5. Direct URL change without LOAD_STATE started also clears override.
        (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_p) t)))
          (ecef--handle-ui-request 7 12 '(:kind "cert"
                                               :url "https://self-signed-2.example/"
                                               :description "expired"))
          (ecef-info-security-test--drain-ui))
        (should (string-match-p (regexp-quote "[insecure]") (ecef--mode-line)))
        (ecef--dispatch ecef--evt-url 7 0 '(:url "https://clean.example/"))
        (should-not ecef--cert-overridden)
        (should-not (string-match-p (regexp-quote "[insecure]") (ecef--mode-line)))))))

(ert-deftest ecef-test-cert-subresource-auto-reject ()
  "Test subresource TLS cert errors (:is_main_frame false/nil) auto-reject without prompting."
  (let ((ecef--views (make-hash-table :test 'eql))
        (ecef--ui-queue nil)
        (ecef--ui-asking nil)
        (replies nil)
        (prompted 0))
    (with-temp-buffer
      (ecef-mode)
      (setq ecef--id 8
            ecef--url "https://news.example/")
      (puthash 8 (current-buffer) ecef--views)
      (cl-letf (((symbol-function 'ecef--ui-reply)
                 (lambda (vid serial accepted &optional _val)
                   (push (list vid serial accepted) replies)))
                ((symbol-function 'run-at-time)
                 (lambda (_time _rep _fn &rest _args) nil))
                ((symbol-function 'yes-or-no-p)
                 (lambda (_p) (cl-incf prompted) t)))
        ;; 1. Explicit :false (e.g. direct Lisp call)
        (ecef--handle-ui-request 8 21 '(:kind "cert"
                                             :url "https://sync.colossusssp.com/pbs.gif"
                                             :description "Server certificate expired"
                                             :is_main_frame :false))
        (ecef-info-security-test--drain-ui)
        (should (= prompted 0))
        (should (equal (car replies) '(8 21 nil)))
        (should-not ecef--cert-overridden)

        ;; 2. JSON-parsed false (nil via :false-object nil in `ecef--filter')
        (ecef--handle-ui-request 8 22 '(:kind "cert"
                                             :url "https://tracker.example/pixel.gif"
                                             :description "Server certificate expired"
                                             :is_main_frame nil))
        (ecef-info-security-test--drain-ui)
        (should (= prompted 0))
        (should (equal (car replies) '(8 22 nil)))
        (should-not ecef--cert-overridden)))))

(ert-deftest ecef-test-cert-background-tab-prompt ()
  "Test main-frame cert prompts prefix [Background tab <buf>] when buffer is not active."
  (let ((ecef--views (make-hash-table :test 'eql))
        (ecef--ui-queue nil)
        (ecef--ui-asking nil)
        (replies nil)
        (prompts nil)
        (bg-buf (generate-new-buffer "*ecef: Background News*"))
        (fg-buf (generate-new-buffer "*ecef: Active Tab*")))
    (unwind-protect
        (progn
          (with-current-buffer bg-buf
            (ecef-mode)
            (setq ecef--id 9
                  ecef--url "https://bg.example/")
            (puthash 9 bg-buf ecef--views))
          (with-current-buffer fg-buf
            (ecef-mode)
            (setq ecef--id 10
                  ecef--url "https://fg.example/")
            (puthash 10 fg-buf ecef--views))
          (set-window-buffer (selected-window) fg-buf)
          (cl-letf (((symbol-function 'ecef--ui-reply)
                     (lambda (vid serial accepted &optional _val)
                       (push (list vid serial accepted) replies)))
                    ((symbol-function 'run-at-time)
                     (lambda (_time _rep _fn &rest _args) nil))
                    ((symbol-function 'yes-or-no-p)
                     (lambda (p) (push p prompts) nil)))
            ;; Background tab main-frame cert prompt includes [Background tab ...]
            (ecef--handle-ui-request 9 31 '(:kind "cert"
                                                 :url "https://expired-bg.example/"
                                                 :description "Server certificate expired"
                                                 :is_main_frame t))
            (ecef-info-security-test--drain-ui)
            (should (equal (car replies) '(9 31 nil)))
            (should (string-prefix-p "[Background tab *ecef: Background News*] " (car prompts)))

            ;; Active tab main-frame cert prompt does NOT include [Background tab ...]
            (ecef--handle-ui-request 10 32 '(:kind "cert"
                                                  :url "https://expired-fg.example/"
                                                  :description "Server certificate expired"
                                                  :is_main_frame t))
            (ecef-info-security-test--drain-ui)
            (should (equal (car replies) '(10 32 nil)))
            (should-not (string-prefix-p "[Background tab " (car prompts)))
            (should (string-prefix-p "TLS certificate error on https://expired-fg.example/" (car prompts)))))
      (when (buffer-live-p bg-buf) (kill-buffer bg-buf))
      (when (buffer-live-p fg-buf) (kill-buffer fg-buf)))))

(provide 'test-ecef-info-security)
;;; test-ecef-info-security.el ends here
