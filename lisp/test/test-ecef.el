;;; test-ecef.el --- ERT tests for ecef Lisp layer -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ecef contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Hermetic Emacs --batch ERT tests for `ecef.el', `ecef-hints.el',
;; `ecef-caret.el', and `ecef-report.el'.

;;; Code:

(require 'ert)
(require 'cl-lib)

;; When Emacs was started with LD_PRELOAD (ASan/TSan for ecef-module.so),
;; avoid propagating LD_PRELOAD to subprocesses such as tar or dummy-host.
(when (getenv "ECEF_TEST_SAN")
  (setenv "LD_PRELOAD" nil))

(defconst ecef-test--dir
  (file-name-directory (or load-file-name buffer-file-name default-directory)))

(add-to-list 'load-path (expand-file-name ".." ecef-test--dir))
(require 'ecef)
(require 'ecef-hints)
(require 'ecef-caret)
(require 'ecef-report)

(defconst ecef-test--module-path
  (ecef--find-binary
   (list (expand-file-name "../../build/module/ecef-module.so" ecef-test--dir)
         (expand-file-name "../../module/build/ecef-module.so" ecef-test--dir))))

(defconst ecef-test--dummy-host
  (ecef--find-binary
   (list (expand-file-name "../../build/module/dummy-host" ecef-test--dir)
         (expand-file-name "../../module/build/dummy-host" ecef-test--dir))))

(defun ecef-test--wait-until (pred &optional timeout)
  "Pump process output and timers until PRED returns non-nil or TIMEOUT elapses."
  (let ((deadline (+ (float-time) (or timeout 3.0)))
        (res nil))
    (while (and (not (setq res (funcall pred)))
                (< (float-time) deadline))
      (accept-process-output (and (process-live-p ecef--pipe-process) ecef--pipe-process) 0.02)
      (sleep-for 0.01))
    res))

;;;; 1. Pure Lisp Unit Tests (no module needed)

(ert-deftest ecef-test-pipe-record-splitter ()
  "Test NUL-delimited 4-field pipe record splitting across arbitrary chunk boundaries."
  (let ((ecef--pipe-buf ""))
    (should (equal (ecef--parse-pipe-records (concat "500\0" "1\0" "0\0" "{\"title\":\"Hi\"}\0"))
                   '((500 1 0 "{\"title\":\"Hi\"}"))))
    (should (equal ecef--pipe-buf ""))

    (should (equal (ecef--parse-pipe-records
                    (concat "506\0" "2\0" "0\0" "\0"
                            "502\0" "2\0" "0\0" "{\"progress\":50}\0"))
                   '((506 2 0 "")
                     (502 2 0 "{\"progress\":50}"))))
    (should (equal ecef--pipe-buf ""))

    (should (equal (ecef--parse-pipe-records "50") nil))
    (should (equal (ecef--parse-pipe-records (concat "0\0" "3\0" "4")) nil))
    (should (equal (ecef--parse-pipe-records (concat "2\0" "{\"t\":\"café")) nil))
    (should (equal (ecef--parse-pipe-records (concat "\"}\0" "501\0" "3"))
                   '((500 3 42 "{\"t\":\"café\"}"))))
    (should (equal (ecef--parse-pipe-records (concat "\0" "0\0" "{\"url\":\"https://x\"}\0"))
                   '((501 3 0 "{\"url\":\"https://x\"}"))))
    (should (equal ecef--pipe-buf ""))))

(ert-deftest ecef-test-local-host-p ()
  "Test `ecef--local-host-p' classification for loopback, `.local', and RFC1918 hosts."
  (dolist (h '("localhost" "LOCALHOST" "app.localhost" "dev.sub.localhost"
               "127.0.0.1" "127.0.1.1" "127.255.255.254"
               "::1" "[::1]"
               "printer.local" "nas.local"
               "10.0.0.1" "10.255.255.254"
               "192.168.0.1" "192.168.1.42"
               "172.16.0.1" "172.24.10.5" "172.31.255.254"))
    (should (ecef--local-host-p h)))
  (dolist (h '("example.com" "localhost.example.com" "local"
               "172.15.0.1" "172.32.0.1" "192.169.1.1" "11.0.0.1"
               "8.8.8.8" "127.999.0.1" "" nil))
    (should-not (ecef--local-host-p h))))

(ert-deftest ecef-test-expand-url ()
  "Test URL expansion vs search query fallback."
  (let ((ecef-search-url "https://duckduckgo.com/?q=%s"))
    (should (equal (ecef--expand-url "") "about:blank"))
    (should (equal (ecef--expand-url "https://example.com/a?b=1") "https://example.com/a?b=1"))
    (should (equal (ecef--expand-url "https://localhost:3000/api") "https://localhost:3000/api"))
    (should (equal (ecef--expand-url "file:///tmp/test.html") "file:///tmp/test.html"))
    (should (equal (ecef--expand-url "about:blank") "about:blank"))
    (should (equal (ecef--expand-url "example.com") "https://example.com"))
    (should (equal (ecef--expand-url "sub.example.org/foo") "https://sub.example.org/foo"))
    (should (equal (ecef--expand-url "8.8.8.8:8443") "https://8.8.8.8:8443"))
    (should (equal (ecef--expand-url "172.15.0.1") "https://172.15.0.1"))
    (should (equal (ecef--expand-url "172.32.0.1:8080") "https://172.32.0.1:8080"))
    ;; Localhost and LAN hosts expand to http://
    (should (equal (ecef--expand-url "localhost") "http://localhost"))
    (should (equal (ecef--expand-url "localhost:3000") "http://localhost:3000"))
    (should (equal (ecef--expand-url "localhost:8080/test") "http://localhost:8080/test"))
    (should (equal (ecef--expand-url "app.localhost:5173/dev") "http://app.localhost:5173/dev"))
    (should (equal (ecef--expand-url "127.0.0.1:8080") "http://127.0.0.1:8080"))
    (should (equal (ecef--expand-url "127.0.0.1:9000") "http://127.0.0.1:9000"))
    (should (equal (ecef--expand-url "127.1.2.3:8000") "http://127.1.2.3:8000"))
    (should (equal (ecef--expand-url "[::1]:8080") "http://[::1]:8080"))
    (should (equal (ecef--expand-url "printer.local") "http://printer.local"))
    (should (equal (ecef--expand-url "192.168.1.1") "http://192.168.1.1"))
    (should (equal (ecef--expand-url "10.0.0.5:3000/status") "http://10.0.0.5:3000/status"))
    (should (equal (ecef--expand-url "172.16.0.1:9090") "http://172.16.0.1:9090"))
    (should (equal (ecef--expand-url "172.31.255.1") "http://172.31.255.1"))
    (should (equal (ecef--expand-url "emacs browser")
                   "https://duckduckgo.com/?q=emacs+browser"))
    (should (equal (ecef--expand-url "emacs")
                   "https://duckduckgo.com/?q=emacs"))
    (should (equal (ecef--expand-url "g emacs browser")
                   "https://www.google.com/search?q=emacs+browser"))
    (should (equal (ecef--expand-url "ddg emacs")
                   "https://duckduckgo.com/?q=emacs"))
    (should (equal (ecef--expand-url "w GNU Emacs")
                   "https://en.wikipedia.org/w/index.php?search=GNU+Emacs"))
    (should (equal (ecef--expand-url "gh emacs")
                   "https://github.com/search?q=emacs"))))

(ert-deftest ecef-test-mode-line-and-keymap ()
  "Test `ecef-mode' keymap bindings and mode-line formatting."
  (should (eq (lookup-key ecef-mode-map (kbd "j")) #'ecef-scroll-down))
  (should (eq (lookup-key ecef-mode-map (kbd "k")) #'ecef-scroll-up))
  (should (eq (lookup-key ecef-mode-map (kbd "SPC")) #'ecef-scroll-page-down))
  (should (eq (lookup-key ecef-mode-map (kbd "S-SPC")) #'ecef-scroll-page-up))
  (should (eq (lookup-key ecef-mode-map (kbd "DEL")) #'ecef-scroll-page-up))
  (should (eq (lookup-key ecef-mode-map (kbd "g g")) #'ecef-scroll-top))
  (should (eq (lookup-key ecef-mode-map (kbd "G")) #'ecef-scroll-bottom))
  (should (eq (lookup-key ecef-mode-map (kbd "H")) #'ecef-back))
  (should (eq (lookup-key ecef-mode-map (kbd "L")) #'ecef-forward))
  (should (eq (lookup-key ecef-mode-map (kbd "r")) #'ecef-reload))
  (should (eq (lookup-key ecef-mode-map (kbd "o")) #'ecef-open))
  (should (eq (lookup-key ecef-mode-map (kbd "O")) #'ecef-open-new-buffer))
  (should (eq (lookup-key ecef-mode-map (kbd "i")) #'ecef-insert-mode))
  (should (eq (lookup-key ecef-mode-map (kbd "f")) #'ecef-hints))
  (should (eq (lookup-key ecef-mode-map (kbd "v")) #'ecef-caret-mode))
  (should (eq (lookup-key ecef-mode-map (kbd "/")) #'ecef-isearch))
  (should (eq (lookup-key ecef-mode-map (kbd "C-s")) #'ecef-isearch))
  (should (eq (lookup-key ecef-mode-map (kbd "n")) #'ecef-search-next))
  (should (eq (lookup-key ecef-mode-map (kbd "N")) #'ecef-search-previous))
  (should (eq (lookup-key ecef-mode-map (kbd "+")) #'ecef-zoom-in))
  (should (eq (lookup-key ecef-mode-map (kbd "-")) #'ecef-zoom-out))
  (should (eq (lookup-key ecef-mode-map (kbd "=")) #'ecef-zoom-reset))
  (should (eq (lookup-key ecef-mode-map (kbd "0")) #'digit-argument))
  (should (eq (lookup-key ecef-mode-map (kbd "y y")) #'ecef-copy-url))
  (should (eq (lookup-key ecef-mode-map (kbd "y f")) #'ecef-hints-copy-link))
  (should (eq (lookup-key ecef-mode-map (kbd "F")) #'ecef-hints-new-buffer))
  (should (eq (lookup-key ecef-mode-map (kbd "?")) #'describe-mode))
  (should (eq (lookup-key ecef-mode-map (kbd "C-g")) #'ecef-keyboard-quit))

  (with-temp-buffer
    (ecef-mode)
    (let ((ecef--downloads '((1 . (:state downloading :received 50 :total 100)))))
      (setq ecef--url "https://example.com/page"
            ecef--title "Example Title"
            ecef--progress 42
            ecef--insert t
            ecef--caret-lighter " [visual]")
      (let ((ml (ecef--mode-line)))
        (should (string-match-p "\\[42%%\\]" ml))
        (should (string-match-p "\\[dl 50%%\\]" ml))
        (should-not (string-match-p "%" (string-replace "%%" "" ml)))
        (should (string-match-p "\\[INS\\]" ml))
        (should (string-match-p "\\[visual\\]" ml))
        (should (string-match-p "example\\.com/page" ml)))
      (let ((kill-ring nil))
        (ecef-copy-url)
        (should (equal (car kill-ring) "https://example.com/page"))
        (ecef-copy-title)
        (should (equal (car kill-ring) "Example Title"))))))

(ert-deftest ecef-test-exwm-and-ewm-toplevel ()
  "Test EXWM and EWM top-level pairing, focus sync, and intercept specs."
  ;; 1. EXWM pairing & focus sync
  (let ((ecef--views (make-hash-table :test 'eql))
        (ecef--pending-views (make-hash-table :test 'equal))
        (ecef--pending-wm-buffers (make-hash-table :test 'equal))
        (focus-calls nil)
        (sent nil))
    (let ((staging (ecef--create-buffer 42 "https://exwm.test" t))
          (wm-buf (generate-new-buffer "*exwm-ecef-test*")))
      (unwind-protect
          (cl-letf (((symbol-function 'exwm-input-release-keyboard)
                     (lambda (id) (push (cons 'release id) focus-calls)))
                    ((symbol-function 'exwm-input-grab-keyboard)
                     (lambda (id) (push (cons 'grab id) focus-calls)))
                    ((symbol-function 'ecef--send)
                     (lambda (vid type &optional plist _ser _flags)
                       (push (list vid type plist) sent))))
            ;; View reports XWINDOW first
            (with-current-buffer staging
              (ecef--dispatch ecef--evt-xwindow 42 0 '(:xid 99901)))
            (should (eq (gethash 99901 ecef--pending-views) staging))
            ;; EXWM finishes managing window 99901
            (with-current-buffer wm-buf
              (setq-local major-mode 'exwm-mode)
              (setq-local exwm--id 99901)
              (setq-local exwm-class-name "Ecef")
              (setq-local exwm--input-mode 'line-mode)
              (setq-local exwm-input-prefix-keys nil)
              (ecef--exwm-manage-finish)
              (should-not (buffer-live-p staging))
              (should (eq (gethash 42 ecef--views) wm-buf))
              (should (bound-and-true-p ecef-page-mode))
              (should (memq ?j exwm-input-prefix-keys))
              (should-not ecef--insert)
              ;; Toggle focus -> release / grab keyboard + SET_FOCUS + ecef--insert
              (ecef--set-buffer-focus wm-buf t)
              (should ecef--insert)
              (ecef--set-buffer-focus wm-buf nil)
              (should-not ecef--insert)
              (should (equal (nreverse focus-calls)
                             '((release . 99901) (grab . 99901))))
              (should (equal (nreverse sent)
                             (list (list 42 ecef--cmd-set-focus '(:focused t))
                                   (list 42 ecef--cmd-set-focus '(:focused :false)))))
              ;; EXWM input mode hook syncs ecef--insert
              (setq exwm--input-mode 'char-mode)
              (ecef--exwm-input-mode-change)
              (should ecef--insert)))
        (when (buffer-live-p staging)
          (with-current-buffer staging (setq ecef--id nil))
          (kill-buffer staging))
        (when (buffer-live-p wm-buf)
          (with-current-buffer wm-buf (setq ecef--id nil))
          (kill-buffer wm-buf)))))

  ;; 2. EWM pairing & intercept key specs
  (let ((ecef--views (make-hash-table :test 'eql))
        (ecef--pending-views (make-hash-table :test 'equal))
        (ecef--pending-wm-buffers (make-hash-table :test 'equal)))
    (let ((staging (ecef--create-buffer 43 "https://ewm.test" t))
          (wm-buf (generate-new-buffer "*ewm-ecef-test*")))
      (unwind-protect
          (cl-letf (((symbol-function 'ewm--intercept-spec)
                     (lambda (ev &rest props) (cons ev props))))
            (with-current-buffer staging
              (ecef--dispatch ecef--evt-xwindow 43 0 '(:token "ecef-43")))
            (with-current-buffer wm-buf
              (setq-local major-mode 'ewm-surface-mode)
              (setq-local ewm-surface-id 7)
              (setq-local ewm-surface-app ecef-wayland-app-id)
              (setq-local ewm-surface-title "ecef-43")
              (ecef--ewm-surface-pair)
              (should-not (buffer-live-p staging))
              (should (eq (gethash 43 ecef--views) wm-buf))
              (should (bound-and-true-p ecef-page-mode))
              ;; Normal mode intercepts page keys (e.g. ?j)
              (let ((specs (ecef--ewm-buffer-specs)))
                (should (assq ?j specs))
                (should (assq ?f specs)))
              ;; Insert mode intercepts only unfocus/forward keys (C-g, M-x, C-x)
              (setq ecef--insert t)
              (let ((specs (ecef--ewm-buffer-specs)))
                (should-not (assq ?j specs))
                (should (assq ?\C-g specs))
                (should (assq ?\C-x specs)))))
        (when (buffer-live-p staging)
          (with-current-buffer staging (setq ecef--id nil))
          (kill-buffer staging))
        (when (buffer-live-p wm-buf)
          (with-current-buffer wm-buf (setq ecef--id nil))
          (kill-buffer wm-buf))))))

(ert-deftest ecef-test-ewm-concurrent-token-pairing ()
  "Test deterministic EWM pairing of concurrent views via :token."
  ;; Case 1: ECEF_EVT_XWINDOW with :token arrives before EWM surfaces,
  ;; and EWM surfaces appear in reverse order (2 then 1).
  (let ((ecef--views (make-hash-table :test 'eql))
        (ecef--pending-views (make-hash-table :test 'equal))
        (ecef--pending-wm-buffers (make-hash-table :test 'equal)))
    (let ((s1 (ecef--create-buffer 51 "https://one.test" t))
          (s2 (ecef--create-buffer 52 "https://two.test" t))
          (w1 (generate-new-buffer "*ewm-concurrent-1*"))
          (w2 (generate-new-buffer "*ewm-concurrent-2*")))
      (unwind-protect
          (progn
            (ecef--dispatch ecef--evt-xwindow 51 0 '(:xid 0 :token "ecef-51"))
            (ecef--dispatch ecef--evt-xwindow 52 0 '(:xid 0 :token "ecef-52"))
            (should (eq (gethash "ecef-51" ecef--pending-views) s1))
            (should (eq (gethash "ecef-52" ecef--pending-views) s2))
            ;; Reverse arrival: surface 2 appears first.
            (with-current-buffer w2
              (setq-local major-mode 'ewm-surface-mode)
              (setq-local ewm-surface-id 102)
              (setq-local ewm-surface-app ecef-wayland-app-id)
              (setq-local ewm-surface-title "ecef-52")
              (ecef--ewm-surface-pair))
            (with-current-buffer w1
              (setq-local major-mode 'ewm-surface-mode)
              (setq-local ewm-surface-id 101)
              (setq-local ewm-surface-app ecef-wayland-app-id)
              (setq-local ewm-surface-title "ecef-51")
              (ecef--ewm-surface-pair))
            (should-not (buffer-live-p s1))
            (should-not (buffer-live-p s2))
            (should (eq (gethash 51 ecef--views) w1))
            (should (eq (gethash 52 ecef--views) w2))
            (should (equal (buffer-local-value 'ecef--url w1) "https://one.test"))
            (should (equal (buffer-local-value 'ecef--url w2) "https://two.test"))
            ;; Duplicate XWINDOW after pairing must not re-insert into pending-views.
            (ecef--dispatch ecef--evt-xwindow 51 0 '(:xid 0 :token "ecef-51"))
            (should-not (gethash "ecef-51" ecef--pending-views))
            ;; Page title update after pairing renames the EWM buffer.
            (with-current-buffer w1
              (setq ewm-surface-title "Page One")
              (ecef--ewm-surface-pair)
              (should (string-prefix-p "*ecef: Page One*" (buffer-name w1)))))
        (dolist (b (list s1 s2 w1 w2))
          (when (buffer-live-p b)
            (with-current-buffer b (setq ecef--id nil))
            (kill-buffer b))))))

  ;; Case 2: EWM surfaces appear with token titles BEFORE ECEF_EVT_XWINDOW,
  ;; and surface 2's title updates to the real page title before XWINDOW arrives.
  (let ((ecef--views (make-hash-table :test 'eql))
        (ecef--pending-views (make-hash-table :test 'equal))
        (ecef--pending-wm-buffers (make-hash-table :test 'equal)))
    (let ((s1 (ecef--create-buffer 61 "https://alpha.test" t))
          (s2 (ecef--create-buffer 62 "https://beta.test" t))
          (w1 (generate-new-buffer "*ewm-early-1*"))
          (w2 (generate-new-buffer "*ewm-early-2*")))
      (unwind-protect
          (progn
            (with-current-buffer w1
              (setq-local major-mode 'ewm-surface-mode)
              (setq-local ewm-surface-id 201)
              (setq-local ewm-surface-app ecef-wayland-app-id)
              (setq-local ewm-surface-title "ecef-61")
              (ecef--ewm-surface-pair))
            (with-current-buffer w2
              (setq-local major-mode 'ewm-surface-mode)
              (setq-local ewm-surface-id 202)
              (setq-local ewm-surface-app ecef-wayland-app-id)
              (setq-local ewm-surface-title "ecef-62")
              (ecef--ewm-surface-pair)
              ;; Real title arrives before XWINDOW: must not fall back to oldest-pending!
              (setq ewm-surface-title "Beta Page")
              (ecef--ewm-surface-pair))
            (should (eq (gethash "ecef-61" ecef--pending-wm-buffers) w1))
            (should (eq (gethash "ecef-62" ecef--pending-wm-buffers) w2))
            ;; XWINDOW arrives in reverse order (62 then 61) with non-zero synthetic xid.
            (ecef--dispatch ecef--evt-xwindow 62 0 '(:xid 77702 :token "ecef-62"))
            (ecef--dispatch ecef--evt-xwindow 61 0 '(:xid 77701 :token "ecef-61"))
            (should-not (buffer-live-p s1))
            (should-not (buffer-live-p s2))
            (should (eq (gethash 61 ecef--views) w1))
            (should (eq (gethash 62 ecef--views) w2))
            (should (equal (buffer-local-value 'ecef--url w1) "https://alpha.test"))
            (should (equal (buffer-local-value 'ecef--url w2) "https://beta.test")))
        (dolist (b (list s1 s2 w1 w2))
          (when (buffer-live-p b)
            (with-current-buffer b (setq ecef--id nil))
            (kill-buffer b)))))))

(ert-deftest ecef-test-toplevel-popup-pairing ()
  "Test host-created top-level popup pairing in both EXWM and EWM modes."
  (cl-letf (((symbol-function 'ecef--send) #'ignore))
    ;; 1. X11/EXWM top-level popup pairing
    (let ((ecef--views (make-hash-table :test 'eql))
          (ecef--pending-views (make-hash-table :test 'equal))
          (ecef--pending-wm-buffers (make-hash-table :test 'equal))
          (ecef-embed-mode 'reparent))
      (let ((opener (ecef--create-buffer 70 "https://opener.test" t))
            (wm-buf (generate-new-buffer "*exwm-popup-test*"))
            (pop-id #x80000001)
            (staging nil))
        (unwind-protect
            (progn
              (ecef--dispatch ecef--evt-new-view pop-id 0
                             '(:opener 70 :url "https://oauth.test/login" :disposition "new_window"))
              (setq staging (gethash pop-id ecef--views))
              (should (buffer-live-p staging))
              (should (string-prefix-p " *ecef-pending*" (buffer-name staging)))
              (should (buffer-local-value 'ecef--toplevel staging))
              (ecef--dispatch ecef--evt-xwindow pop-id 0 '(:xid 88801))
              (should (eq (gethash 88801 ecef--pending-views) staging))
              (with-current-buffer wm-buf
                (setq-local major-mode 'exwm-mode)
                (setq-local exwm--id 88801)
                (setq-local exwm-class-name "Ecef")
                (setq-local exwm--input-mode 'line-mode)
                (setq-local exwm-input-prefix-keys nil)
                (ecef--exwm-manage-finish)
                (should-not (buffer-live-p staging))
                (should (eq (gethash pop-id ecef--views) wm-buf))
                (should (bound-and-true-p ecef-page-mode))
                (should ecef--toplevel)
                (should (equal ecef--url "https://oauth.test/login"))))
          (dolist (b (list opener staging wm-buf))
            (when (buffer-live-p b)
              (with-current-buffer b (setq ecef--id nil))
              (kill-buffer b))))))

    ;; 2. Wayland/EWM top-level popup pairing via ecef-<host-id> token
    (let ((ecef--views (make-hash-table :test 'eql))
          (ecef--pending-views (make-hash-table :test 'equal))
          (ecef--pending-wm-buffers (make-hash-table :test 'equal))
          (ecef-embed-mode 'reparent))
      (let* ((opener (ecef--create-buffer 71 "https://opener-ewm.test" t))
             (wm-buf (generate-new-buffer "*ewm-popup-test*"))
             (pop-id #x80000002)
             (tok (format "ecef-%d" pop-id))
             (staging nil))
        (unwind-protect
            (progn
              (ecef--dispatch ecef--evt-new-view pop-id 0
                             '(:opener 71 :url "https://blank.test/doc" :disposition "new_tab"))
              (setq staging (gethash pop-id ecef--views))
              (should (buffer-live-p staging))
              (should (string-prefix-p " *ecef-pending*" (buffer-name staging)))
              (should (buffer-local-value 'ecef--toplevel staging))
              (ecef--dispatch ecef--evt-xwindow pop-id 0 (list :xid 0 :token tok))
              (should (eq (gethash tok ecef--pending-views) staging))
              (with-current-buffer wm-buf
                (setq-local major-mode 'ewm-surface-mode)
                (setq-local ewm-surface-id 301)
                (setq-local ewm-surface-app ecef-wayland-app-id)
                (setq-local ewm-surface-title tok)
                (ecef--ewm-surface-pair)
                (should-not (buffer-live-p staging))
                (should (eq (gethash pop-id ecef--views) wm-buf))
                (should (bound-and-true-p ecef-page-mode))
                (should ecef--toplevel)
                (should (equal ecef--url "https://blank.test/doc"))))
          (dolist (b (list opener staging wm-buf))
            (when (buffer-live-p b)
              (with-current-buffer b (setq ecef--id nil))
              (kill-buffer b))))))))

(ert-deftest ecef-test-focus-invariants ()
  "Test reparent focus transitions, single-focus invariant, and focus-out."
  (let ((ecef--views (make-hash-table :test 'eql))
        (ecef--focused-buffer nil)
        (sent nil))
    (let ((b1 (ecef--create-buffer 101 "https://a.test" nil))
          (b2 (ecef--create-buffer 102 "https://b.test" nil)))
      (unwind-protect
          (cl-letf (((symbol-function 'ecef--send)
                     (lambda (vid type &optional plist _ser _flags)
                       (push (list vid type plist) sent))))
            ;; Focusing b1 then b2 unfocuses b1 with :return_focus :false
            (with-current-buffer b1 (setq ecef--frame (selected-frame)))
            (with-current-buffer b2 (setq ecef--frame (selected-frame)))
            (ecef--set-buffer-focus b1 t)
            (should (buffer-local-value 'ecef--insert b1))
            (should (eq ecef--focused-buffer b1))
            (setq sent nil)
            (ecef--set-buffer-focus b2 t)
            (should-not (buffer-local-value 'ecef--insert b1))
            (should (buffer-local-value 'ecef--insert b2))
            (should (eq ecef--focused-buffer b2))
            (should (equal (nreverse sent)
                           (list (list 101 ecef--cmd-set-focus
                                       '(:focused :false :return_focus :false))
                                 (list 102 ecef--cmd-set-focus
                                       '(:focused t)))))
            ;; Switching to another frame unfocuses with :return_focus :false
            (setq sent nil)
            (with-current-buffer b2 (setq ecef--frame nil))
            (ecef--focus-change)
            (should-not (buffer-local-value 'ecef--insert b2))
            (should (null ecef--focused-buffer))
            (should (equal sent
                           (list (list 102 ecef--cmd-set-focus
                                       '(:focused :false :return_focus :false)))))
            ;; Clicked FOCUS_CHANGED for a hidden buffer is ignored
            (switch-to-buffer (get-buffer-create "*scratch*"))
            (ecef--dispatch ecef--evt-focus-changed 101 0 '(:focused t :clicked t))
            (should-not (buffer-local-value 'ecef--insert b1))
            (should (null ecef--focused-buffer))
            ;; Dead focused buffer is cleared cleanly without error
            (setq ecef--focused-buffer b1)
            (with-current-buffer b1 (setq ecef--id nil))
            (kill-buffer b1)
            (ecef--window-state-change)
            (should (null ecef--focused-buffer)))
        (dolist (b (list b1 b2))
          (when (buffer-live-p b)
            (with-current-buffer b (setq ecef--id nil))
            (kill-buffer b)))))))

;;;; 2. Protocol-Level Integration Tests with dummy-host

(ert-deftest ecef-test-protocol-with-dummy-host ()
  "Test full Lisp <-> ecef-module <-> dummy-host protocol lifecycle and features."
  (skip-unless (and (file-exists-p ecef-test--module-path)
                    (file-exists-p ecef-test--dummy-host)))
  (let ((ecef-module-file ecef-test--module-path)
        (ecef-host-program ecef-test--dummy-host)
        (ecef-host-args nil)
        (ecef-embed-mode 'reparent)
        (ecef-permission-memory nil)
        (ecef-permission-file nil)
        (ecef--permissions-loaded t)
        (ecef--downloads nil)
        (seen-echoes nil)
        (orig-dispatch (symbol-function 'ecef--dispatch)))
    (unwind-protect
        (cl-letf (((symbol-function 'ecef--dispatch)
                   (lambda (type view-id serial data)
                     (push (list type view-id serial data) seen-echoes)
                     (funcall orig-dispatch type view-id serial data))))
          ;; 1. Start module + dummy-host
          (ecef--ensure)
          (ecef-module-configure '(:ping-interval-ms 80
                                  :ping-miss-max 3
                                  :restart-backoff-ms 50
                                  :restart-max 4))
          (should (ecef-test--wait-until (lambda () ecef--host-ready) 3.0))
          (should (ecef-test--wait-until
                   (lambda ()
                     (cl-some (lambda (ev) (= (nth 0 ev) ecef--cmd-set-keys))
                              seen-echoes))
                   2.0))

          ;; 2. Create a view buffer
          (let* ((buf (ecef-new "https://example.test/start?secret=1"))
                 (vid (buffer-local-value 'ecef--id buf)))
            (should (buffer-live-p buf))
            (should (eq (buffer-local-value 'major-mode buf) 'ecef-mode))
            (should (eq (gethash vid ecef--views) buf))
            (should (ecef-test--wait-until
                     (lambda ()
                       (cl-some (lambda (ev)
                                  (and (= (nth 0 ev) ecef--cmd-create-view)
                                       (= (nth 1 ev) vid)))
                                seen-echoes))
                     2.0))
            ;; hints.js must not be eagerly injected on view creation
            (should-not (cl-some (lambda (ev)
                                   (and (= (nth 0 ev) ecef--cmd-user-script)
                                        (= (nth 1 ev) vid)))
                                 seen-echoes))

            ;; 3. Page events (TITLE, URL, LOAD_PROGRESS, XWINDOW, FOCUS_CHANGED, KEY)
            (ecef--dispatch ecef--evt-title vid 0 '(:title "Test Page"))
            (should (string-prefix-p "*ecef: Test Page*" (buffer-name buf)))
            (ecef--dispatch ecef--evt-url vid 0 '(:url "https://example.test/loaded"))
            (should (equal (buffer-local-value 'ecef--url buf) "https://example.test/loaded"))
            (ecef--dispatch ecef--evt-load-progress vid 0 '(:progress 65))
            (should (eql (buffer-local-value 'ecef--progress buf) 65))
            (ecef--dispatch ecef--evt-xwindow vid 0 '(:xid 123456))
            (should (eql (buffer-local-value 'ecef--xid buf) 123456))
            ;; Re-emitted XWINDOW (e.g. after evacuation/re-create) updates ecef--xid
            (ecef--dispatch ecef--evt-xwindow vid 0 '(:xid 654321))
            (should (eql (buffer-local-value 'ecef--xid buf) 654321))
            (ecef--dispatch ecef--evt-xwindow vid 0 '(:xid 123456))

            (ecef--dispatch ecef--evt-focus-changed vid 0 '(:focused t :clicked t))
            (should (buffer-local-value 'ecef--insert buf))
            (let ((unread-command-events nil))
              (ecef--dispatch ecef--evt-key vid 0 '(:unfocus nil :spec "M-x"))
              (should-not (buffer-local-value 'ecef--insert buf))
              (should (equal unread-command-events (listify-key-sequence (kbd "M-x")))))

            ;; 4. EXEC_JS + JS_RESULT serial correlation
            (let* ((js-res nil)
                   (ser (ecef--eval-js vid "1 + 1" (lambda (v err) (setq js-res (list v err))))))
              (should (> ser 0))
              (should (gethash ser ecef--js-callbacks))
              (ecef--dispatch ecef--evt-js-result vid ser '(:value 2 :error nil))
              (should (equal js-res '(2 nil)))
              (should-not (gethash ser ecef--js-callbacks)))

            ;; 5. Zoom (+/-/0)
            (setq seen-echoes nil)
            (with-current-buffer buf
              (ecef-zoom-in)
              (should (> ecef--zoom 1.0))
              (ecef-zoom-out)
              (ecef-zoom-reset)
              (should (= ecef--zoom 1.0)))
            (should (ecef-test--wait-until
                     (lambda ()
                       (cl-some (lambda (ev)
                                  (and (= (nth 0 ev) ecef--cmd-set-zoom)
                                       (= (nth 1 ev) vid)))
                                seen-echoes))
                     2.0))

            ;; 6. Find in page (FIND_TEXT + FIND_RESULT)
            (setq seen-echoes nil)
            (with-current-buffer buf
              (ecef--find-send vid "Hello" nil)
              (should (equal ecef--find-query "Hello"))
              (should ecef--find-case)
              (ecef-search-next)
              (ecef-search-previous))
            (should (ecef-test--wait-until
                     (lambda ()
                       (cl-some (lambda (ev)
                                  (and (= (nth 0 ev) ecef--cmd-find-text)
                                       (= (nth 1 ev) vid)
                                       (equal (plist-get (nth 3 ev) :query) "Hello")
                                       (eq (plist-get (nth 3 ev) :case_sensitive) t)))
                                seen-echoes))
                     2.0))
            (ecef--dispatch ecef--evt-find-result vid 0 '(:matches 5 :active 2))

            ;; 7. Link hints flow
            (with-current-buffer buf
              (ecef-hints vid)
              (should ecef-hints--state)
              (let ((sess (plist-get ecef-hints--state :session)))
                (ecef-hints--callback (list :n 3 :s sess) nil)
                (should ecef-hints--state)
                (ecef-hints--callback (list :n 0 :done "click" :s sess) nil)
                (should-not ecef-hints--state)))

            ;; 8. Caret & visual mode flow (start -> toggle -> yank)
            (with-current-buffer buf
              (ecef-caret-mode vid)
              (should ecef-caret--state)
              (let ((sess (plist-get ecef-caret--state :session)))
                (ecef-caret--start-callback (list :ok t :mode "caret" :s sess) nil)
                (should (equal ecef--caret-lighter " [caret]"))
                (ecef-caret-toggle-visual)
                (should (equal ecef--caret-lighter " [visual]"))
                (ecef-caret-toggle-line)
                (should (equal ecef--caret-lighter " [visual-line]"))
                (let ((kill-ring nil))
                  (ecef-caret-yank)
                  (should-not ecef-caret--state)
                  (ecef-caret--yank-callback "selected text" nil)
                  (should (equal (car kill-ring) "selected text")))))

            ;; 9. Downloads (requested -> accept, progress, completed, and cancel on quit)
            (let ((dl-path (expand-file-name "ecef-dl-test.bin" temporary-file-directory)))
              (cl-letf (((symbol-function 'read-file-name)
                         (lambda (&rest _) dl-path)))
                (setq seen-echoes nil)
                (ecef--dispatch ecef--evt-download vid 0
                               '(:id 71 :state "requested" :filename "test.bin" :total 1000))
                (should (ecef-test--wait-until
                         (lambda ()
                           (cl-some (lambda (ev)
                                      (and (= (nth 0 ev) ecef--cmd-download-action)
                                           (eql (plist-get (nth 3 ev) :id) 71)
                                           (equal (plist-get (nth 3 ev) :action) "accept")
                                           (equal (plist-get (nth 3 ev) :path) dl-path)))
                                    seen-echoes))
                         3.0))
                (ecef--dispatch ecef--evt-download vid 0
                               '(:id 71 :state "progress" :received 500 :total 1000))
                (should (equal (ecef--active-download-indicator) "[dl 50%]"))
                (ecef--dispatch ecef--evt-download vid 0
                               (list :id 71 :state "completed" :path dl-path))
                (should-not (ecef--active-download-indicator))))
            (cl-letf (((symbol-function 'read-file-name)
                       (lambda (&rest _) (signal 'quit nil))))
              (setq seen-echoes nil)
              (ecef--dispatch ecef--evt-download vid 0
                             '(:id 72 :state "requested" :filename "cancel.bin" :total 10))
              (should (ecef-test--wait-until
                       (lambda ()
                         (cl-some (lambda (ev)
                                    (and (= (nth 0 ev) ecef--cmd-download-action)
                                         (eql (plist-get (nth 3 ev) :id) 72)
                                         (equal (plist-get (nth 3 ev) :action) "cancel")))
                                  seen-echoes))
                       3.0)))

            ;; 10. UI_REQUEST: permission (with session memory & quit guard),
            ;;     js_dialog, file_dialog, auth, cert, desktop_media
            (let ((prompted 0))
              (cl-letf (((symbol-function 'y-or-n-p)
                         (lambda (_prompt) (setq prompted (1+ prompted)) t)))
                (setq seen-echoes nil)
                (ecef--send vid 1000 "{\"cmd\":\"ui_request\"}")
                (should (ecef-test--wait-until
                         (lambda ()
                           (cl-some (lambda (ev)
                                      (and (= (nth 0 ev) 1010)
                                           (= (nth 1 ev) vid)
                                           (eq (plist-get (nth 3 ev) :accepted) t)))
                                    seen-echoes))
                         3.0))
                (should (= prompted 1))
                (setq seen-echoes nil)
                (ecef--send vid 1000 "{\"cmd\":\"ui_request\"}")
                (should (ecef-test--wait-until
                         (lambda ()
                           (cl-some (lambda (ev)
                                      (and (= (nth 0 ev) 1010)
                                           (= (nth 1 ev) vid)
                                           (eq (plist-get (nth 3 ev) :accepted) t)))
                                    seen-echoes))
                         3.0))
                (should (= prompted 1))))

            ;; Always-reply guard on quit
            (setq ecef-permission-memory nil)
            (cl-letf (((symbol-function 'y-or-n-p) (lambda (_p) (signal 'quit nil))))
              (setq seen-echoes nil)
              (ecef--send vid 1000 "{\"cmd\":\"ui_request\"}")
              (should (ecef-test--wait-until
                       (lambda ()
                         (cl-some (lambda (ev)
                                    (and (= (nth 0 ev) 1010)
                                         (= (nth 1 ev) vid)
                                         (eq (plist-get (nth 3 ev) :accepted) nil)))
                                  seen-echoes))
                       3.0)))

            ;; file_dialog, auth, cert, desktop_media, js_dialog
            (cl-letf (((symbol-function 'read-file-name) (lambda (&rest _) "/tmp/chosen.txt"))
                      ((symbol-function 'read-string) (lambda (_p &optional _d) "alice"))
                      ((symbol-function 'read-passwd) (lambda (_p) "s3cr3t"))
                      ((symbol-function 'yes-or-no-p) (lambda (_p) t))
                      ((symbol-function 'y-or-n-p) (lambda (_p) t))
                      ((symbol-function 'completing-read)
                       (lambda (_p choices &rest _) (caar choices))))
              (setq seen-echoes nil)
              (ecef--dispatch ecef--evt-ui-request vid 910
                             '(:kind "file_dialog" :mode "open" :default_file "a.txt"))
              (ecef--dispatch ecef--evt-ui-request vid 911
                             '(:kind "auth" :host "example.test" :realm "Admin"))
              (ecef--dispatch ecef--evt-ui-request vid 912
                             '(:kind "cert" :url "https://self.test" :description "self-signed"))
              (ecef--dispatch ecef--evt-ui-request vid 913
                             '(:kind "desktop_media"
                               :screens ((:index 0 :name "Display 1"))
                               :windows ((:index 1 :name "Emacs"))))
              (ecef--dispatch ecef--evt-ui-request vid 914
                             '(:kind "js_dialog" :dialog_type "prompt" :message "Name"))
              (ecef--dispatch ecef--evt-ui-request vid 915
                             '(:kind "select"
                               :items ((:label "Alpha" :value "a")
                                       (:label "Beta" :value "b" :selected t))))
              (ecef--dispatch ecef--evt-ui-request vid 916
                             '(:kind "js_dialog" :dialog_type "beforeunload" :message "Leave?"))
              (ecef--dispatch ecef--evt-ui-request vid 917
                             '(:kind "js_dialog" :dialog_type "before_unload" :message "Leave?"))
              (should (ecef-test--wait-until
                       (lambda ()
                         (and (cl-some (lambda (ev)
                                         (and (= (nth 0 ev) 1010) (= (nth 2 ev) 910)
                                              (equal (plist-get (nth 3 ev) :value) "/tmp/chosen.txt")))
                                       seen-echoes)
                              (cl-some (lambda (ev)
                                         (and (= (nth 0 ev) 1010) (= (nth 2 ev) 911)
                                              (equal (plist-get (plist-get (nth 3 ev) :value) :user) "alice")))
                                       seen-echoes)
                              (cl-some (lambda (ev)
                                         (and (= (nth 0 ev) 1010) (= (nth 2 ev) 912)
                                              (eq (plist-get (nth 3 ev) :accepted) t)))
                                       seen-echoes)
                              (cl-some (lambda (ev)
                                         (and (= (nth 0 ev) 1010) (= (nth 2 ev) 913)
                                              (equal (plist-get (plist-get (nth 3 ev) :value) :type) "screen")))
                                       seen-echoes)
                              (cl-some (lambda (ev)
                                         (and (= (nth 0 ev) 1010) (= (nth 2 ev) 914)
                                              (equal (plist-get (nth 3 ev) :value) "alice")))
                                       seen-echoes)
                              (cl-some (lambda (ev)
                                         (and (= (nth 0 ev) 1010) (= (nth 2 ev) 915)
                                              (equal (plist-get (nth 3 ev) :value) "a")))
                                       seen-echoes)
                              (cl-some (lambda (ev)
                                         (and (= (nth 0 ev) 1010) (= (nth 2 ev) 916)
                                              (eq (plist-get (nth 3 ev) :accepted) t)))
                                       seen-echoes)
                              (cl-some (lambda (ev)
                                         (and (= (nth 0 ev) 1010) (= (nth 2 ev) 917)
                                              (eq (plist-get (nth 3 ev) :accepted) t)))
                                       seen-echoes)))
                       4.0)))

            ;; 10b. Notification + SET_USER_AGENT + per-site UA alist
            (let ((ecef-desktop-notifications nil)
                  (ecef-user-agent-alist '(("custom\\.test" . "CustomUA/1.0"))))
              (ecef--dispatch ecef--evt-notification vid 0
                             '(:origin "https://example.test" :title "Ping" :body "Hello"))
              (setq seen-echoes nil)
              (ecef--apply-site-user-agent vid "https://custom.test/page")
              (should (ecef-test--wait-until
                       (lambda ()
                         (cl-some (lambda (ev)
                                    (and (= (nth 0 ev) ecef--cmd-set-user-agent)
                                         (= (nth 1 ev) 0)
                                         (equal (plist-get (nth 3 ev) :host) "custom.test")
                                         (equal (plist-get (nth 3 ev) :user_agent) "CustomUA/1.0")
                                         (null (plist-get (nth 3 ev) :scope))))
                                  seen-echoes))
                       2.0)))

            ;; 10c. User script/style API, history-back/forward, browse-url, C-u ecef, ecef-info
            (with-current-buffer buf
              (setq seen-echoes nil)
              (ecef-add-script "window.__u = 1;" vid)
              (ecef-add-style "body { color: red; }" vid)
              (should (member "window.__u = 1;" ecef--user-scripts))
              (should (member "body { color: red; }" ecef--user-styles))
              (ecef-remove-script "window.__u = 1;" vid)
              (ecef-remove-style "body { color: red; }" vid)
              (should-not ecef--user-scripts)
              (should-not ecef--user-styles))
            (should (ecef-test--wait-until
                     (lambda ()
                       (cl-some (lambda (ev)
                                  (and (= (nth 0 ev) ecef--cmd-user-script)
                                       (equal (plist-get (nth 3 ev) :op) "clear")))
                                seen-echoes))
                     2.0))

            ;; History tracking + history-back/forward completion
            (ecef--dispatch ecef--evt-url vid 0 '(:url "https://example.test/page2"))
            (with-current-buffer buf
              (should (assoc "https://example.test/loaded" ecef--history-back))
              (cl-letf (((symbol-function 'completing-read)
                         (lambda (_p choices &rest _) (caar choices))))
                (ecef-history-back)
                (should (equal ecef--url "https://example.test/loaded"))
                (should (assoc "https://example.test/page2" ecef--history-forward))
                (ecef-history-forward)
                (should (equal ecef--url "https://example.test/page2"))))

            ;; ecef-browse-url reuse vs new-session & C-u M-x ecef
            (let ((reused (ecef-browse-url "https://example.test/reused")))
              (should (eq reused buf))
              (should (equal (buffer-local-value 'ecef--url buf) "https://example.test/reused")))
            (let ((b2 (ecef-browse-url "https://example.test/newtab" t)))
              (should-not (eq b2 buf))
              (should (buffer-live-p b2))
              (kill-buffer b2))
            (with-current-buffer buf
              (should (eq (ecef "https://example.test/same") buf))
              (let ((b3 (ecef "https://example.test/prefix-new" '(4))))
                (should-not (eq b3 buf))
                (should (buffer-live-p b3))
                (kill-buffer b3))
              ;; Restore URL for crash/restart check below
              (setq ecef--url "https://example.test/loaded")
              ;; ecef-info shows backend, hw_accel, module stats, view info
              (let ((info (ecef-info)))
                (should (string-match-p "backend=dummy" info))
                (should (string-match-p "hw_accel=no" info))
                (should (string-match-p (format "view=%d" vid) info))))

            ;; 11. Fullscreen enter/exit (toplevel state)
            (with-current-buffer buf
              (let ((ecef--toplevel t))
                (ecef--dispatch ecef--evt-fullscreen vid 0 '(:enter t))
                (should (eq ecef--fullscreen-state 'toplevel))
                (ecef--dispatch ecef--evt-fullscreen vid 0 '(:enter nil))
                (should-not ecef--fullscreen-state)))

            ;; 12. ecef-bug-report generates report.txt, stats.json, events.log, tar.gz
            (let* ((tmp-root (make-temp-file "ecef-report-test-" t))
                   (ecef-bug-report-directory tmp-root))
              (unwind-protect
                  (let* ((archive (with-current-buffer buf
                                    (ecef-bug-report "unit test report")))
                         (dir (string-remove-suffix ".tar.gz" archive)))
                    (should (ecef-test--wait-until (lambda () (file-exists-p archive)) 6.0))
                    (should (file-exists-p (expand-file-name "report.txt" dir)))
                    (should (file-exists-p (expand-file-name "stats.json" dir)))
                    (should (file-exists-p (expand-file-name "events.log" dir)))
                    ;; Query string stripped by default
                    (should-not (string-match-p "secret=1"
                                                (ecef--file-to-string
                                                 (expand-file-name "events.log" dir)))))
                (delete-directory tmp-root t)))

            ;; 13. RENDER_CRASH, NEW_VIEW, delete-frame evacuation, host crash/restart, kill-buffer
            (setq seen-echoes nil)
            (ecef--dispatch ecef--evt-render-crash vid 0 '(:status "crashed" :exit_code 11))
            (should (ecef-test--wait-until
                     (lambda ()
                       (cl-some (lambda (ev)
                                  (and (= (nth 0 ev) ecef--cmd-navigate)
                                       (= (nth 1 ev) vid)
                                       (equal (plist-get (nth 3 ev) :action) "reload")))
                                seen-echoes))
                     2.0))
            (should (buffer-local-value 'ecef--crashed-once buf))
            (ecef--dispatch ecef--evt-render-crash vid 0 '(:status "crashed" :exit_code 11))
            (with-current-buffer buf
              (should (string-match-p "Renderer crashed" (buffer-string))))

            (let ((host-vid #x80000001))
              (ecef--dispatch ecef--evt-new-view host-vid 0
                             '(:opener 1 :url "https://popup.test" :disposition "new_tab"))
              (let ((pbuf (gethash host-vid ecef--views)))
                (should (buffer-live-p pbuf))
                (kill-buffer pbuf)
                (should-not (gethash host-vid ecef--views))))

            (with-current-buffer buf
              (setq ecef--frame (selected-frame)
                    ecef--shown t))
            (setq seen-echoes nil)
            (ecef--delete-frame (selected-frame))
            (should (ecef-test--wait-until
                     (lambda ()
                       (cl-some (lambda (ev)
                                  (and (= (nth 0 ev) ecef--cmd-reparent)
                                       (= (nth 1 ev) vid)
                                       (eql (plist-get (nth 3 ev) :parent) 0)))
                                seen-echoes))
                     2.0))

            (setq seen-echoes nil)
            (ecef--send 0 1000 "{\"cmd\":\"crash\"}")
            (should (ecef-test--wait-until
                     (lambda ()
                       (and (cl-some (lambda (ev) (= (nth 0 ev) ecef--evt-host-died))
                                     seen-echoes)
                            (cl-some (lambda (ev) (= (nth 0 ev) ecef--evt-host-restarted))
                                     seen-echoes)
                            (cl-some (lambda (ev)
                                       (and (= (nth 0 ev) ecef--cmd-create-view)
                                            (= (nth 1 ev) vid)
                                            (equal (plist-get (nth 3 ev) :url)
                                                   "https://example.test/loaded")))
                                     seen-echoes)))
                     5.0))

            (setq seen-echoes nil)
            (kill-buffer buf)
            (should-not (gethash vid ecef--views))
            (should (ecef-test--wait-until
                     (lambda ()
                       (cl-some (lambda (ev)
                                  (and (= (nth 0 ev) ecef--cmd-destroy-view)
                                       (= (nth 1 ev) vid)))
                                seen-echoes))
                     2.0))))
      (ecef-stop t)
      (maphash (lambda (_id b) (when (buffer-live-p b) (kill-buffer b))) ecef--views)
      (clrhash ecef--views))))

(ert-deftest ecef-test-host-crash-recovery-hardening ()
  "Verify host-down cleanup, pending JS callback failure, and view recreation."
  (let* ((ecef--views (make-hash-table :test 'eql))
         (ecef--js-callbacks (make-hash-table :test 'eql))
         (ecef--ui-queue nil)
         (ecef--pending-evac-serials nil)
         (ecef--focused-buffer nil)
         (ecef--host-ready t)
         (sent nil)
         (buf1 (generate-new-buffer "*ecef-test-rec-1*"))
         (buf2 (generate-new-buffer "*ecef-test-rec-2*"))
         (dead-buf (generate-new-buffer "*ecef-test-rec-dead*")))
    (unwind-protect
        (cl-letf (((symbol-function 'ecef--send)
                   (lambda (vid type &optional plist serial flags)
                     (push (list vid type plist serial flags) sent)
                     t))
                  ((symbol-function 'ecef--schedule-place) #'ignore)
                  ((symbol-function 'ecef-hints-init-view) #'ignore))
          (kill-buffer dead-buf)
          (puthash 101 buf1 ecef--views)
          (puthash 102 buf2 ecef--views)
          (with-current-buffer buf1
            (ecef-mode)
            (setq ecef--id 101
                  ecef--url "https://example.test/zoomed"
                  ecef--zoom 1.5
                  ecef--xid 12345
                  ecef--frame (selected-frame)
                  ecef--geometry '(0 0 800 600)
                  ecef--shown t
                  ecef--insert t
                  ecef--window (selected-window)))
          (with-current-buffer buf2
            (ecef-mode)
            (setq ecef--id 102
                  ecef--url "https://example.test/default"
                  ecef--zoom 1.0
                  ecef--xid 67890
                  ecef--frame (selected-frame)
                  ecef--geometry '(0 0 400 300)
                  ecef--shown t
                  ecef--insert nil))
          (setq ecef--focused-buffer buf1
                ecef--pending-evac-serials '(11 12)
                ecef--ui-queue (list (lambda () (error "stale UI thunk should not run"))))

          ;; Pending JS callbacks: live buf, erroring callback, dead buf
          (let ((cb1-res nil)
                (cb3-res nil))
            (puthash 1 (cons buf1 (lambda (v err) (setq cb1-res (list (current-buffer) v err))))
                     ecef--js-callbacks)
            (puthash 2 (cons buf1 (lambda (_v _err) (error "boom in callback")))
                     ecef--js-callbacks)
            (puthash 3 (cons dead-buf (lambda (v err) (setq cb3-res (list v err))))
                     ecef--js-callbacks)

            ;; HOST_DIED must fail & clear all callbacks, clear UI queue, and reset view state
            (ecef--dispatch ecef--evt-host-died 0 0 '(:pid 999 :reason "signal 9" :restarting t))
            (should-not ecef--host-ready)
            (should (= (hash-table-count ecef--js-callbacks) 0))
            (should (eq (nth 0 cb1-res) buf1))
            (should (null (nth 1 cb1-res)))
            (should (and (stringp (nth 2 cb1-res))
                         (string-match-p "host died" (nth 2 cb1-res))))
            (should (null (nth 0 cb3-res)))
            (should (and (stringp (nth 1 cb3-res))
                         (string-match-p "host died" (nth 1 cb3-res))))
            (should (null ecef--ui-queue))
            (should (null ecef--pending-evac-serials))
            (should (null ecef--focused-buffer))
            (dolist (b (list buf1 buf2))
              (with-current-buffer b
                (should (null ecef--xid))
                (should (null ecef--frame))
                (should (null ecef--geometry))
                (should (null ecef--shown))
                (should (null ecef--insert)))))

          ;; HOST_FAILED and HOST_STOPPED also fail pending callbacks & clear stale state
          (dolist (evt (list (cons ecef--evt-host-failed '(:reason "restart limit exceeded"))
                             (cons ecef--evt-host-stopped '(:pid 1000))))
            (let ((got nil))
              (setq ecef--host-ready t
                    ecef--ui-queue (list #'ignore)
                    ecef--pending-evac-serials '(99))
              (puthash 50 (cons buf1 (lambda (v err) (setq got (list v err))))
                       ecef--js-callbacks)
              (ecef--dispatch (car evt) 0 0 (cdr evt))
              (should-not ecef--host-ready)
              (should (= (hash-table-count ecef--js-callbacks) 0))
              (should (null (car got)))
              (should (stringp (cadr got)))
              (should (null ecef--ui-queue))
              (should (null ecef--pending-evac-serials))))

          ;; ecef--recreate-views uses the view's frame scale and restores non-1.0 zoom only
          (let ((scale-frames nil))
            (setq sent nil)
            (cl-letf (((symbol-function 'window-buffer)
                       (lambda (w) (if (eq w (selected-window)) buf1 buf2)))
                      ((symbol-function 'ecef--frame-scale)
                       (lambda (&optional f)
                         (push f scale-frames)
                         (if f 2.0 1.0))))
              (ecef--recreate-views))
            (should (memq (selected-frame) scale-frames))
            (let ((c1 (cl-find-if (lambda (s)
                                    (and (= (nth 0 s) 101)
                                         (= (nth 1 s) ecef--cmd-create-view)))
                                  sent))
                  (z1 (cl-find-if (lambda (s)
                                    (and (= (nth 0 s) 101)
                                         (= (nth 1 s) ecef--cmd-set-zoom)))
                                  sent))
                  (z2 (cl-find-if (lambda (s)
                                    (and (= (nth 0 s) 102)
                                         (= (nth 1 s) ecef--cmd-set-zoom)))
                                  sent)))
              (should c1)
              (should (= (plist-get (nth 2 c1) :scale) 2.0))
              (should z1)
              (should (= (plist-get (nth 2 z1) :zoom) 1.5))
              (should-not z2))))
      (when (buffer-live-p buf1) (kill-buffer buf1))
      (when (buffer-live-p buf2) (kill-buffer buf2))
      (when (buffer-live-p dead-buf) (kill-buffer dead-buf)))))

(ert-deftest ecef-test-desktop-media-labels ()
  "Test desktop_media empty/whitespace normalization, deduplication, and empty cancel."
  (let ((replies nil)
        (seen-choices nil)
        (buf (generate-new-buffer "*ecef-dm-test*")))
    (unwind-protect
        (cl-letf (((symbol-function 'ecef--ui-reply)
                   (lambda (vid ser accepted &optional val)
                     (push (list vid ser accepted val) replies)))
                  ((symbol-function 'ecef--ui-ask)
                   (lambda (vid ser _b fn)
                     (let ((res (funcall fn)))
                       (ecef--ui-reply vid ser (car res) (cdr res))))))
          ;; Empty lists cancel immediately without prompting.
          (let ((prompted nil))
            (cl-letf (((symbol-function 'completing-read)
                       (lambda (&rest _) (setq prompted t) "")))
              (ecef--handle-desktop-media 7 101 buf '(:screens nil :windows nil))
              (should-not prompted)
              (should (equal (car replies) '(7 101 nil nil)))))

          ;; Empty/whitespace labels normalized and duplicate names disambiguated.
          (setq replies nil)
          (cl-letf (((symbol-function 'completing-read)
                     (lambda (_prompt choices &rest _)
                       (setq seen-choices choices)
                       ;; Pick the second duplicate window
                       "Window: Emacs (2)")))
            (ecef--handle-desktop-media
             7 102 buf
             '(:screens ((:index 0 :name "   ")
                         (:index 1 :name "Display")
                         (:index 2 :name "Display"))
               :windows ((:index 0 :name "Emacs")
                         (:index 1 :name "Emacs")
                         (:index 2 :name ""))))
            (should (equal (mapcar #'car seen-choices)
                           '("Screen: Screen 0"
                             "Screen: Display"
                             "Screen: Display (2)"
                             "Window: Emacs"
                             "Window: Emacs (2)"
                             "Window: Window 2")))
            (should (equal (car replies)
                           '(7 102 t (:type "window" :index 1))))))
      (when (buffer-live-p buf)
        (kill-buffer buf)))))


(ert-deftest ecef-test-download-prompt-focus-and-ewm ()
  "Test that download prompt unfocuses insert mode, acquires EWM capture, and restores on accept only."
  (let ((ecef--views (make-hash-table :test 'eql))
        (ecef--downloads nil)
        (ecef--ui-queue nil)
        (ecef--ui-asking nil)
        (ecef--focused-buffer nil)
        (sent nil)
        (ewm-events nil)
        (insert-during-prompt :unset))
    (let ((buf (ecef--create-buffer 201 "https://dl.test" nil)))
      (unwind-protect
          (save-window-excursion
            (switch-to-buffer buf)
            (with-current-buffer buf
              (setq ecef--frame (selected-frame)
                    ecef--window (selected-window)))
            (cl-letf (((symbol-function 'ecef--send)
                       (lambda (vid type &optional plist _ser _flags)
                         (push (list vid type plist) sent)
                         t))
                      ((symbol-function 'ecef--ewm-p) (lambda () t))
                      ((symbol-function 'ewm-keyboard-capture-begin-module)
                       (lambda (tag) (push (list 'begin tag) ewm-events) 'tok-1))
                      ((symbol-function 'ewm-keyboard-capture-end-module)
                       (lambda (tok) (push (list 'end tok) ewm-events)))
                      ((symbol-function 'run-at-time) #'ignore))
              ;; Case 1: accept while in insert mode -> unfocuses before prompt, restores focus before reply
              (ecef--set-buffer-focus buf t)
              (setq sent nil ewm-events nil insert-during-prompt :unset)
              (cl-letf (((symbol-function 'read-file-name)
                         (lambda (&rest _)
                           (setq insert-during-prompt (buffer-local-value 'ecef--insert buf))
                           "/tmp/saved.bin")))
                (ecef--handle-download 201 '(:id 1 :state "requested" :filename "saved.bin" :total 10))
                (ecef--ui-drain))
              (should (null insert-during-prompt))
              (should (buffer-local-value 'ecef--insert buf))
              (should (equal (nreverse ewm-events) '((begin "ecef-ui") (end tok-1))))
              (let ((cmds (nreverse sent)))
                (should (equal (nth 0 cmds)
                               (list 201 ecef--cmd-set-focus '(:focused :false :return_focus t))))
                (should (equal (nth 1 cmds)
                               (list 201 ecef--cmd-set-focus '(:focused t))))
                (should (equal (nth 2 cmds)
                               (list 201 ecef--cmd-download-action '(:id 1 :action "accept" :path "/tmp/saved.bin")))))

              ;; Case 2: quit while in insert mode -> unfocuses before prompt, does NOT restore
              (setq sent nil ewm-events nil insert-during-prompt :unset)
              (cl-letf (((symbol-function 'read-file-name)
                         (lambda (&rest _)
                           (setq insert-during-prompt (buffer-local-value 'ecef--insert buf))
                           (signal 'quit nil))))
                (ecef--handle-download 201 '(:id 2 :state "requested" :filename "nope.bin" :total 10))
                (ecef--ui-drain))
              (should (null insert-during-prompt))
              (should-not (buffer-local-value 'ecef--insert buf))
              (should (equal (nreverse ewm-events) '((begin "ecef-ui") (end tok-1))))
              (let ((cmds (nreverse sent)))
                (should (equal (nth 0 cmds)
                               (list 201 ecef--cmd-set-focus '(:focused :false :return_focus t))))
                (should (equal (nth 1 cmds)
                               (list 201 ecef--cmd-download-action '(:id 2 :action "cancel"))))
                (should (= (length cmds) 2)))))
        (when (buffer-live-p buf)
          (with-current-buffer buf (setq ecef--id nil))
          (kill-buffer buf))))))

(ert-deftest ecef-test-kill-buffer-unfocuses-before-destroy ()
  "Test that killing a focused reparented buffer sends SET_FOCUS false before DESTROY_VIEW."
  (let ((ecef--views (make-hash-table :test 'eql))
        (ecef--focused-buffer nil)
        (sent nil))
    (let ((buf (ecef--create-buffer 202 "https://kill.test" nil)))
      (unwind-protect
          (cl-letf (((symbol-function 'ecef--send)
                     (lambda (vid type &optional plist _ser _flags)
                       (push (list vid type plist) sent)
                       t)))
            (with-current-buffer buf
              (setq ecef--frame (selected-frame)
                    ecef--shown t))
            (ecef--set-buffer-focus buf t)
            (setq sent nil)
            (kill-buffer buf)
            (let* ((cmds (nreverse sent))
                   (focus-pos (cl-position-if
                               (lambda (c)
                                 (and (= (nth 0 c) 202)
                                      (= (nth 1 c) ecef--cmd-set-focus)
                                      (eq (plist-get (nth 2 c) :focused) :false)
                                      (eq (plist-get (nth 2 c) :return_focus) t)))
                               cmds))
                   (destroy-pos (cl-position-if
                                 (lambda (c)
                                   (and (= (nth 0 c) 202)
                                        (= (nth 1 c) ecef--cmd-destroy-view)))
                                 cmds)))
              (should focus-pos)
              (should destroy-pos)
              (should (< focus-pos destroy-pos))
              (should (null ecef--focused-buffer))))
        (when (buffer-live-p buf)
          (with-current-buffer buf (setq ecef--id nil))
          (kill-buffer buf))))))

(ert-deftest ecef-test-datetime-and-select-duplicate-values ()
  "Test datetime UI request routing and select option :index for duplicate values."
  (let ((ecef--views (make-hash-table :test 'eql))
        (replies nil)
        (buf (generate-new-buffer "*ecef-picker-test*")))
    (unwind-protect
        (progn
          (puthash 203 buf ecef--views)
          (cl-letf (((symbol-function 'ecef--ui-reply)
                     (lambda (vid ser accepted &optional val)
                       (push (list vid ser accepted val) replies)))
                    ((symbol-function 'ecef--ui-ask)
                     (lambda (vid ser _b fn)
                       (let ((res (funcall fn)))
                         (ecef--ui-reply vid ser (car res) (cdr res))))))
            ;; datetime request routes to read-string and replies with entered value
            (cl-letf (((symbol-function 'read-string)
                       (lambda (_prompt &optional _init &rest _) "2026-12-15")))
              (ecef--handle-ui-request 203 301
                                      '(:kind "datetime" :input_type "date" :value "2026-01-01"))
              (should (equal (car replies) '(203 301 t "2026-12-15"))))

            ;; select with duplicate option values returns the chosen :index
            (setq replies nil)
            (cl-letf (((symbol-function 'completing-read)
                       (lambda (_prompt _choices &rest _) "Second Same")))
              (ecef--handle-ui-request
               203 302
               '(:kind "select"
                 :options ((:index 0 :label "First Same" :value "dup" :selected t)
                           (:index 1 :label "Second Same" :value "dup"))))
              (should (equal (car replies) '(203 302 t 1))))))
      (when (buffer-live-p buf)
        (kill-buffer buf)))))

(ert-deftest ecef-test-caret-no-user-script-accumulation ()
  "Test repeated `ecef-caret-mode' never calls `ecef--add-user-script' and always lazily injects."
  (let ((ecef--views (make-hash-table :test 'eql))
        (ecef-caret--state nil)
        (user-script-calls 0)
        (eval-codes nil)
        (buf (ecef--create-buffer 204 "https://caret.test" nil)))
    (unwind-protect
        (cl-letf (((symbol-function 'ecef--add-user-script)
                   (lambda (&rest _) (setq user-script-calls (1+ user-script-calls))))
                  ((symbol-function 'ecef--eval-js)
                   (lambda (_id code &optional _cb _world)
                     (push code eval-codes)))
                  ((symbol-function 'ecef--ewm-sync-intercept-keys) #'ignore))
          (with-current-buffer buf
            (dotimes (_ 3)
              (ecef-caret-mode)
              (ecef-caret--finish)))
          (should (= user-script-calls 0))
          (should (= (length eval-codes) 3))
          (dolist (code eval-codes)
            (should (string-match-p "if (typeof __ecefCaret === 'undefined')" code))))
      (when (buffer-live-p buf)
        (with-current-buffer buf (setq ecef--id nil))
        (kill-buffer buf)))))

(ert-deftest ecef-test-render-crash-cleanup ()
  "Test that `ECEF_EVT_RENDER_CRASH' fails only that view's JS callbacks and resets focus."
  (let ((ecef--views (make-hash-table :test 'eql))
        (ecef--js-callbacks (make-hash-table :test 'eql))
        (ecef--focused-buffer nil)
        (sent nil)
        (err1 nil)
        (err2 nil))
    (let ((b1 (ecef--create-buffer 201 "https://a.test" nil))
          (b2 (ecef--create-buffer 202 "https://b.test" nil)))
      (unwind-protect
          (cl-letf (((symbol-function 'ecef--send)
                     (lambda (vid type &optional plist _ser _flags)
                       (push (list vid type plist) sent))))
            (ecef--set-buffer-focus b1 t)
            (should (buffer-local-value 'ecef--insert b1))
            (should (eq ecef--focused-buffer b1))
            (ecef--eval-js 201 "while(true){}" (lambda (_v e) (setq err1 e)))
            (ecef--eval-js 202 "1+1" (lambda (_v e) (setq err2 e)))
            (should (= (hash-table-count ecef--js-callbacks) 2))

            ;; Crash view 201: fails only b1's callback, clears b1 focus, reloads b1.
            (setq sent nil)
            (ecef--dispatch ecef--evt-render-crash 201 0 '(:status "unresponsive" :exit_code 9))
            (should (equal err1 "renderer unresponsive"))
            (should-not err2)
            (should (= (hash-table-count ecef--js-callbacks) 1))
            (should-not (buffer-local-value 'ecef--insert b1))
            (should-not ecef--focused-buffer)
            (should (cl-some (lambda (m)
                               (and (= (nth 0 m) 201)
                                    (= (nth 1 m) ecef--cmd-navigate)
                                    (equal (plist-get (nth 2 m) :action) "reload")))
                             sent))

            ;; Repeated crash before load succeeds must not loop-reload.
            (setq sent nil)
            (ecef--dispatch ecef--evt-render-crash 201 0 '(:status "crashed" :exit_code 11))
            (should-not (cl-some (lambda (m) (= (nth 1 m) ecef--cmd-navigate)) sent))

            ;; Killing b2 fails its remaining callback.
            (kill-buffer b2)
            (should (equal err2 "view closed"))
            (should (= (hash-table-count ecef--js-callbacks) 0)))
        (dolist (b (list b1 b2))
          (when (buffer-live-p b)
            (with-current-buffer b (setq ecef--id nil))
            (kill-buffer b)))))))

(ert-deftest ecef-test-exwm-focus-and-key-escape ()
  "Test EXWM top-level insert focus and C-g/C-x char-mode exit."
  (let ((ecef--views (make-hash-table :test 'eql))
        (ecef--focused-buffer nil)
        (unread-command-events nil)
        (events nil)
        (buf (generate-new-buffer "*exwm-ecef-test*")))
    (unwind-protect
        (cl-letf (((symbol-function 'exwm-input-release-keyboard)
                   (lambda (id) (push (list 'release id) events)))
                  ((symbol-function 'exwm-input-grab-keyboard)
                   (lambda (id) (push (list 'grab id) events)))
                  ((symbol-function 'ecef--send)
                   (lambda (vid type &optional plist _ser _flags)
                     (push (list 'send vid type plist) events))))
          (with-current-buffer buf
            (setq-local ecef--id 301)
            (setq-local ecef--toplevel t)
            (setq-local exwm--id 99901)
            (puthash 301 buf ecef--views)

            ;; Enter insert mode: releases EXWM keyboard, sends SET_FOCUS, sets ecef--insert.
            (ecef--set-buffer-focus buf t)
            (should ecef--insert)
            (should (eq ecef--focused-buffer buf))
            (should (equal (nreverse events)
                           (list (list 'release 99901)
                                 (list 'send 301 ecef--cmd-set-focus '(:focused t)))))

            ;; Leave insert mode: grabs EXWM keyboard, sends SET_FOCUS :false, clears ecef--insert.
            (setq events nil)
            (ecef--set-buffer-focus buf nil)
            (should-not ecef--insert)
            (should-not ecef--focused-buffer)
            (should (equal (nreverse events)
                           (list (list 'grab 99901)
                                 (list 'send 301 ecef--cmd-set-focus '(:focused :false)))))

            ;; C-g via ECEF_EVT_KEY exits EXWM char-mode cleanly.
            (ecef--set-buffer-focus buf t)
            (setq events nil
                  unread-command-events nil)
            (ecef--dispatch ecef--evt-key 301 0 '(:unfocus t))
            (should-not ecef--insert)
            (should-not unread-command-events)
            (should (equal (nreverse events)
                           (list (list 'grab 99901)
                                 (list 'send 301 ecef--cmd-set-focus '(:focused :false)))))

            ;; C-x via ECEF_EVT_KEY grabs EXWM keyboard before queuing C-x.
            (ecef--set-buffer-focus buf t)
            (setq events nil
                  unread-command-events nil)
            (ecef--dispatch ecef--evt-key 301 0 '(:unfocus t :spec "C-x"))
            (should-not ecef--insert)
            (should (equal unread-command-events (listify-key-sequence (kbd "C-x"))))
            (should (equal (nreverse events)
                           (list (list 'grab 99901)
                                 (list 'send 301 ecef--cmd-set-focus '(:focused :false)))))))
      (when (buffer-live-p buf)
        (with-current-buffer buf (setq ecef--id nil))
        (kill-buffer buf)))))

(ert-deftest ecef-test-fullscreen-exwm-and-reparent ()
  "Test EXWM fullscreen toggle, reparent frame size restore, and Escape binding."
  ;; 1. EXWM mode calls exwm-layout-set-fullscreen on enter and unset on exit.
  (let ((ecef--views (make-hash-table :test 'eql))
        (exwm-fs nil)
        (calls nil)
        (buf (generate-new-buffer "*exwm-fs-test*")))
    (unwind-protect
        (cl-letf (((symbol-function 'exwm-layout--fullscreen-p)
                   (lambda () exwm-fs))
                  ((symbol-function 'exwm-layout-set-fullscreen)
                   (lambda (&optional id)
                     (setq exwm-fs t)
                     (push (cons 'set id) calls)))
                  ((symbol-function 'exwm-layout-unset-fullscreen)
                   (lambda (&optional id)
                     (setq exwm-fs nil)
                     (push (cons 'unset id) calls))))
          (with-current-buffer buf
            (setq-local major-mode 'exwm-mode)
            (setq-local exwm--id 55501)
            (setq-local ecef--id 301)
            (setq-local ecef--toplevel t)
            (puthash 301 buf ecef--views)
            (ecef--dispatch ecef--evt-fullscreen 301 0 '(:enter t))
            (should (eq ecef--fullscreen-state 'toplevel))
            (should exwm-fs)
            ;; Duplicate enter is a no-op.
            (ecef--dispatch ecef--evt-fullscreen 301 0 '(:enter t))
            ;; Exit via host event unsets EXWM fullscreen.
            (ecef--dispatch ecef--evt-fullscreen 301 0 '(:enter nil))
            (should-not ecef--fullscreen-state)
            (should-not exwm-fs)
            (should (equal (nreverse calls)
                           '((set . 55501) (unset . 55501))))))
      (when (buffer-live-p buf)
        (with-current-buffer buf (setq ecef--id nil))
        (kill-buffer buf))))

  ;; 2. Reparent mode saves and restores frame width/height alongside fullscreen/bars,
  ;;    and [escape] in ecef-mode-map only activates while fullscreen.
  (let ((ecef--views (make-hash-table :test 'eql))
        (mod-calls nil)
        (buf (ecef--create-buffer 302 "https://fs.test" nil)))
    (unwind-protect
        (with-current-buffer buf
          (should-not (key-binding [escape]))
          (cl-letf (((symbol-function 'get-buffer-window)
                     (lambda (&rest _) (selected-window)))
                    ((symbol-function 'frame-parameter)
                     (lambda (_f k)
                       (alist-get k '((fullscreen . nil)
                                      (width . 100)
                                      (height . 35)
                                      (menu-bar-lines . 1)
                                      (tool-bar-lines . 0)
                                      (left-fringe . 8)
                                      (right-fringe . 8)
                                      (internal-border-width . 1)
                                      (vertical-scroll-bars . right)
                                      (horizontal-scroll-bars . nil)))))
                    ((symbol-function 'modify-frame-parameters)
                     (lambda (_f params) (push params mod-calls)))
                    ((symbol-function 'delete-other-windows) #'ignore)
                    ((symbol-function 'set-window-configuration) #'ignore)
                    ((symbol-function 'ecef--schedule-place) #'ignore))
            (ecef--handle-fullscreen t)
            (should (consp ecef--fullscreen-state))
            (should (eq (key-binding [escape]) #'ecef-exit-fullscreen))
            (should (eql (alist-get 'internal-border-width (car mod-calls)) 0))
            (ecef--handle-fullscreen nil)
            (should-not ecef--fullscreen-state)
            (should-not (key-binding [escape]))
            (let ((restored (car mod-calls)))
              (should (assq 'fullscreen restored))
              (should (equal (alist-get 'width restored) 100))
              (should (equal (alist-get 'height restored) 35))
              (should (equal (alist-get 'menu-bar-lines restored) 1))
              (should (equal (alist-get 'internal-border-width restored) 1)))))
      (when (buffer-live-p buf)
        (with-current-buffer buf (setq ecef--id nil))
        (kill-buffer buf)))))

(ert-deftest ecef-test-frame-scale ()
  "Test `ecef--frame-scale' returns 0.0 on X11 1.0 and preserves overrides/Wayland >1.0."
  ;; X11: frame-scale-factor returns 1.0, ecef-scale-factor nil -> 0.0 (auto)
  (let ((ecef-scale-factor nil))
    (cl-letf (((symbol-function 'frame-scale-factor) (lambda (&optional _) 1.0)))
      (should (= (ecef--frame-scale) 0.0))))
  ;; Wayland/PGTK: frame-scale-factor > 1.0, ecef-scale-factor nil -> frame scale
  (let ((ecef-scale-factor nil))
    (cl-letf (((symbol-function 'frame-scale-factor) (lambda (&optional _) 1.5)))
      (should (= (ecef--frame-scale) 1.5)))
    (cl-letf (((symbol-function 'frame-scale-factor) (lambda (&optional _) 2.0)))
      (should (= (ecef--frame-scale) 2.0))))
  ;; Explicit ecef-scale-factor overrides even when set to 1.0 or when frame scale differs
  (let ((ecef-scale-factor 1.0))
    (cl-letf (((symbol-function 'frame-scale-factor) (lambda (&optional _) 2.0)))
      (should (= (ecef--frame-scale) 1.0))))
  (let ((ecef-scale-factor 1.75))
    (cl-letf (((symbol-function 'frame-scale-factor) (lambda (&optional _) 1.0)))
      (should (= (ecef--frame-scale) 1.75)))))

(ert-deftest ecef-test-read-url-keymap ()
  "Test `ecef--read-url' allows literal SPC and `?' while keeping TAB completion."
  (should (eq (keymap-parent ecef--url-minibuffer-map)
              minibuffer-local-completion-map))
  (should (eq (lookup-key ecef--url-minibuffer-map (kbd "SPC"))
              #'self-insert-command))
  (should (eq (lookup-key ecef--url-minibuffer-map (kbd "?"))
              #'self-insert-command))
  (should (eq (lookup-key ecef--url-minibuffer-map (kbd "TAB"))
              (lookup-key minibuffer-local-completion-map (kbd "TAB"))))
  (let ((captured-map nil)
        (ecef-url-history '("https://youtube.com/watch?v=abc")))
    (cl-letf (((symbol-function 'completing-read)
               (lambda (_prompt _coll &rest _)
                 (setq captured-map minibuffer-local-completion-map)
                 "https://youtube.com/watch?v=abc def")))
      (should (equal (ecef--read-url "URL: ")
                     "https://youtube.com/watch?v=abc def"))
      (should (eq captured-map ecef--url-minibuffer-map)))))

(ert-deftest ecef-test-bug-report-directory-default ()
  "The default report directory follows XDG_STATE_HOME, never bare ~."
  (let ((std (car (get 'ecef-bug-report-directory 'standard-value))))
    (let ((process-environment (cons "XDG_STATE_HOME=/tmp/xdg-state"
                                     process-environment)))
      (should (equal (eval std t) "/tmp/xdg-state/ecef/bug-reports/")))
    (let ((process-environment (cons "XDG_STATE_HOME" process-environment)))
      (should (equal (eval std t)
                     (expand-file-name "~/.local/state/ecef/bug-reports/"))))))

(ert-deftest ecef-test-autoloads-caret-and-bug-report ()
  "Test `ecef-caret-mode' and `ecef-bug-report' are autoloaded by `ecef'."
  (let* ((emacs (expand-file-name invocation-name invocation-directory))
         (lisp-dir (expand-file-name ".." ecef-test--dir))
         (out (with-temp-buffer
                (should (= 0 (call-process
                              emacs nil t nil "-Q" "--batch"
                              "-L" lisp-dir "--eval"
                              (concat
                               "(progn (require 'ecef) "
                               "(prin1 (list "
                               "(autoloadp (symbol-function 'ecef-caret-mode)) "
                               "(commandp 'ecef-caret-mode) "
                               "(autoloadp (symbol-function 'ecef-bug-report)) "
                               "(commandp 'ecef-bug-report))))"))))
                (read (buffer-string)))))
    (should (equal out '(t t t t)))))

(ert-deftest ecef-test-mode-line-percent-escape ()
  "Test `ecef--mode-line' escapes `%' so URLs and progress render literally."
  (with-temp-buffer
    (ecef-mode)
    (let ((ecef--downloads '((1 . (:state downloading :received 50 :total 100)))))
      (setq ecef--url "https://example.com/a%2Fb%20c"
            ecef--progress 70)
      (let ((raw (ecef--mode-line)))
        (should (string-match-p "\\[70%%\\]" raw))
        (should (string-match-p "\\[dl 50%%\\]" raw))
        (should (string-match-p "example\\.com/a%%2Fb%%20c" raw))
        ;; No unescaped single `%' remains for mode-line interpretation.
        (should-not (string-match-p "%" (string-replace "%%" "" raw)))))))

(ert-deftest ecef-test-load-failed-sanitizes-html ()
  "Test `ECEF_EVT_LOAD_STATE' failed strips HTML tags and `$1' placeholders."
  (let* ((ecef--views (make-hash-table :test 'eql))
         (messages nil)
         (buf (ecef--create-buffer 250 "https://bad.test" nil)))
    (unwind-protect
        (cl-letf (((symbol-function 'message)
                   (lambda (fmt &rest args)
                     (push (apply #'format fmt args) messages))))
          (ecef--dispatch ecef--evt-load-state 250 0
                         '(:state "failed"
                           :error "<strong>$1</strong> refused to connect."
                           :url "https://bad.test"))
          (let ((msg (car messages)))
            (should (string-match-p "refused to connect\\." msg))
            (should-not (string-match-p "<[^>]+>" msg))
            (should-not (string-match-p "\\$[0-9]+" msg)))
          ;; Only tags + placeholder falls back to URL
          (ecef--dispatch ecef--evt-load-state 250 0
                         '(:state "failed"
                           :error "<strong>$1</strong>"
                           :url "https://fallback.test"))
          (should (string-match-p "https://fallback\\.test" (car messages)))
          ;; Nil error and nil URL falls back to unknown error
          (ecef--dispatch ecef--evt-load-state 250 0 '(:state "failed"))
          (should (string-match-p "unknown error" (car messages))))
      (when (buffer-live-p buf)
        (with-current-buffer buf (setq ecef--id nil))
        (kill-buffer buf)))))

(ert-deftest ecef-test-hints-abort-on-empty-or-unready ()
  "Test `ecef-hints' aborts cleanly on 0 hints or unready `__ecefHints'."
  (let ((ecef--views (make-hash-table :test 'eql))
        (ecef-hints--state nil)
        (buf (ecef--create-buffer 251 "https://empty.test" nil)))
    (unwind-protect
        (with-current-buffer buf
          ;; 1. 0 hints: aborts without installing transient map
          (let ((msgs nil)
                (transient-calls 0))
            (cl-letf (((symbol-function 'ecef--eval-js)
                       (lambda (_id _code &optional cb _world)
                         (funcall cb (list :n 0 :s ecef-hints--session) nil)))
                      ((symbol-function 'set-transient-map)
                       (lambda (&rest _)
                         (setq transient-calls (1+ transient-calls))
                         #'ignore))
                      ((symbol-function 'message)
                       (lambda (fmt &rest args)
                         (when fmt (push (apply #'format fmt args) msgs)))))
              (ecef-hints)
              (should-not ecef-hints--state)
              (should (= transient-calls 0))
              (should (equal (car msgs) "No hints"))))
          ;; 2. __ecefHints not ready (nil result) or JS error: aborts cleanly
          (dolist (case '((nil . nil) (nil . "ReferenceError")))
            (let ((msgs nil)
                  (transient-calls 0))
              (cl-letf (((symbol-function 'ecef--eval-js)
                         (lambda (_id _code &optional cb _world)
                           (funcall cb (car case) (cdr case))))
                        ((symbol-function 'set-transient-map)
                         (lambda (&rest _)
                           (setq transient-calls (1+ transient-calls))
                           #'ignore))
                        ((symbol-function 'message)
                         (lambda (fmt &rest args)
                           (when fmt (push (apply #'format fmt args) msgs)))))
                (ecef-hints)
                (should-not ecef-hints--state)
                (should (= transient-calls 0))
                (should (string-match-p "hints unavailable" (car msgs))))))
          ;; 3. Positive hint count installs transient map
          (let ((transient-calls 0))
            (cl-letf (((symbol-function 'ecef--eval-js)
                       (lambda (_id _code &optional cb _world)
                         (funcall cb (list :n 2 :s ecef-hints--session) nil)))
                      ((symbol-function 'set-transient-map)
                       (lambda (&rest _)
                         (setq transient-calls (1+ transient-calls))
                         #'ignore))
                      ((symbol-function 'ecef--ewm-sync-intercept-keys) #'ignore))
              (ecef-hints)
              (should ecef-hints--state)
              (should (= transient-calls 1))
              (should (functionp (plist-get ecef-hints--state :exit)))
              (ecef-hints--finish))))
      (when (buffer-live-p buf)
        (with-current-buffer buf (setq ecef--id nil))
        (kill-buffer buf)))))

(ert-deftest ecef-test-ecef-mode-truncate-lines ()
  "Test `ecef-mode' sets `truncate-lines' to t."
  (with-temp-buffer
    (ecef-mode)
    (should (eq truncate-lines t))))

(ert-deftest ecef-test-site-user-agent-alist ()
  "Test `ecef-user-agent-alist' uses :host interceptor and re-syncs on restart."
  (should (equal (ecef--url-host "https://Meet.Google.COM/abc-def") "meet.google.com"))
  (should (equal (ecef--url-host "http://127.0.0.1:8080/p1.html") "127.0.0.1"))
  (should-not (ecef--url-host "about:blank"))
  (should-not (ecef--url-host "file:///tmp/test.html"))
  (should-not (ecef--url-host ""))

  (let ((ecef-user-agent-alist '(("meet\\.google\\.com" . "MeetUA/1.0")))
        (ecef--site-user-agents (make-hash-table :test 'equal))
        (ecef--views (make-hash-table :test 'eql))
        (ecef-user-agent nil)
        (sent nil))
    (cl-letf (((symbol-function 'ecef-module-send)
               (lambda (vid type json &optional _ser _flags)
                 (push (list vid type (json-parse-string json :object-type 'plist)) sent)
                 t)))
      ;; Matching URL sends :host on view 0 (never :scope "view").
      (ecef--apply-site-user-agent 42 "https://Meet.Google.COM/room")
      (should (equal (gethash "meet.google.com" ecef--site-user-agents) "MeetUA/1.0"))
      (should (equal sent
                     (list (list 0 ecef--cmd-set-user-agent
                                 '(:host "meet.google.com" :user_agent "MeetUA/1.0")))))

      ;; HOST_READY and HOST_RESTARTED re-sync stored per-site rules.
      (setq sent nil)
      (ecef--dispatch ecef--evt-host-ready 0 0 '(:pid 101))
      (should (member (list 0 ecef--cmd-set-user-agent
                            '(:host "meet.google.com" :user_agent "MeetUA/1.0"))
                      sent))

      (setq sent nil)
      (ecef--dispatch ecef--evt-host-restarted 0 0 '(:pid 102))
      (should (member (list 0 ecef--cmd-set-user-agent
                            '(:host "meet.google.com" :user_agent "MeetUA/1.0"))
                      sent))

      ;; Removing the rule from `ecef-user-agent-alist' clears the host override.
      (setq ecef-user-agent-alist nil
            sent nil)
      (ecef--apply-site-user-agent 42 "https://meet.google.com/room")
      (should-not (gethash "meet.google.com" ecef--site-user-agents))
      (should (equal sent
                     (list (list 0 ecef--cmd-set-user-agent
                                 '(:host "meet.google.com" :user_agent ""))))))))

(ert-deftest ecef-test-hints-user-script-caching ()
  "Test `ecef-hints' caches `hints.js' via `ecef--add-user-script' and re-syncs."
  (let ((ecef--views (make-hash-table :test 'eql))
        (ecef-hints--state nil)
        (added nil)
        (eval-codes nil))
    (let ((buf (ecef--create-buffer 252 "https://hints-cache.test" nil)))
      (unwind-protect
        (cl-letf (((symbol-function 'ecef-module-send) (lambda (&rest _) t))
                  ((symbol-function 'ecef--add-user-script)
                   (lambda (vid src &optional world point subframes)
                     (push (list vid (length src) world point subframes) added)))
                  ((symbol-function 'ecef--eval-js)
                   (lambda (_id code &optional _cb _world)
                     (push code eval-codes)))
                  ((symbol-function 'ecef--ewm-sync-intercept-keys) #'ignore))
          (with-current-buffer buf
            (dotimes (_ 3)
              (ecef-hints)
              (ecef-hints-cancel))
            (should (= (length added) 1))
            (should (equal (nth 0 (car added)) 252))
            (should (equal (nth 2 (car added)) ecef--internal-world))
            (should (equal (nth 3 (car added)) "document_ready"))
            (let ((init-codes (nreverse
                               (seq-filter (lambda (c) (string-search "__ecefHints.init" c))
                                           eval-codes))))
              (should (= (length init-codes) 3))
              (should (string-match-p "if (typeof __ecefHints === 'undefined')" (nth 0 init-codes)))
              (should-not (string-match-p "if (typeof __ecefHints === 'undefined')" (nth 1 init-codes)))
              (should-not (string-match-p "if (typeof __ecefHints === 'undefined')" (nth 2 init-codes))))
            (setq added nil)
            (ecef--sync-user-scripts 252)
            (should (= (length added) 1))))
      (when (buffer-live-p buf)
        (with-current-buffer buf (setq ecef--id nil))
        (kill-buffer buf))))))

(ert-deftest ecef-test-file-chooser-absolute-default-no-double-slash ()
  "Test `ecef--handle-file-chooser' splits absolute default paths into DIR and INITIAL."
  (let ((got-dir nil)
        (got-init nil)
        (replied nil))
    (cl-letf (((symbol-function 'ecef--ui-ask)
               (lambda (_vid _ser _buf fn) (setq replied (funcall fn))))
              ((symbol-function 'read-file-name)
               (lambda (_prompt &optional dir _def _must initial)
                 (setq got-dir dir got-init initial)
                 (expand-file-name (or initial "out.png") (or dir "/tmp/")))))
      (ecef--handle-file-dialog 1 7 (current-buffer)
                                '(:mode "save" :default_file "/tmp/exports/diagram.png"))
      (should (equal got-dir "/tmp/exports/"))
      (should (equal got-init "diagram.png"))
      (should (equal replied '(t . "/tmp/exports/diagram.png"))))))

(ert-deftest ecef-test-eval-js-invalid-view-id ()
  "Test `ecef--eval-js' invokes CALLBACK immediately with an error on nil/invalid VIEW-ID."
  (let ((got-val 'unset)
        (got-err nil)
        (sent nil))
    (cl-letf (((symbol-function 'ecef--send) (lambda (&rest _) (setq sent t))))
      (should (eql (ecef--eval-js nil "1+1"
                                  (lambda (v e) (setq got-val v got-err e)))
                   0))
      (should (null got-val))
      (should (stringp got-err))
      (should-not sent))))

(ert-deftest ecef-test-version ()
  "Test `ecef-version' formatting from `HELLO_REPLY' and fallback."
  (let ((ecef--hello-info '(:ecef_version "1.0.0"
                            :cef "158.0.7+g8900448+chromium-158.0.8127.108"
                            :chromium "158.0.8127.108"
                            :patch_set "7c7146e301234567"
                            :cef_build_id "20261217-abcd1234-p7c7146e3")))
    (should (equal (ecef-version)
                   "ecef 1.0.0 (CEF 158.0.7+g8900448+chromium-158.0.8127.108, Chromium 158.0.8127.108, patch_set=7c7146e301234567, build_id=20261217-abcd1234-p7c7146e3)"))
    (with-temp-buffer
      (ecef-version t)
      (should (string-match-p "patch_set=7c7146e301234567" (buffer-string)))
      (should (string-match-p "build_id=20261217-abcd1234-p7c7146e3" (buffer-string)))))
  (let ((ecef--hello-info nil)
        (ecef-host-program "/nonexistent/ecef-host"))
    (should (equal (ecef-version)
                   (format "ecef %s (host not started)" ecef-version)))))

(ert-deftest ecef-test-lazy-event-log-formatting ()
  "Test `ecef--log-event' stores raw tuples and `ecef--format-event-log-entry' formats lazily."
  (let ((ecef--event-log nil)
        (ecef--event-log-len 0))
    (ecef--log-event "tx" 10 2 3 (make-string 200 ?x))
    (ecef--log-event "rx" 11 2 0)
    (should (= (length ecef--event-log) 2))
    (should (vectorp (car ecef--event-log)))
    (let ((rx-line (ecef--format-event-log-entry (nth 0 ecef--event-log)))
          (tx-line (ecef--format-event-log-entry (nth 1 ecef--event-log))))
      (should (string-match-p
               "^[0-9][0-9]:[0-9][0-9]:[0-9][0-9]\\.[0-9][0-9][0-9] rx type=11 view=2 serial=0$"
               rx-line))
      (should (string-match-p
               (format "^[0-9][0-9]:[0-9][0-9]:[0-9][0-9]\\.[0-9][0-9][0-9] tx type=10 view=2 serial=3 %s$"
                       (make-string 160 ?x))
               tx-line)))
    (should (equal (ecef--format-event-log-entry "legacy-line") "legacy-line"))))

(ert-deftest ecef-test-default-pdf-name ()
  "Test `ecef--default-pdf-name' sanitizes titles and preserves .pdf suffix."
  (should (equal (ecef--default-pdf-name "Report: Q4/2026") "Report_ Q4_2026.pdf"))
  (should (equal (ecef--default-pdf-name "  ...hidden  ") "hidden.pdf"))
  (should (equal (ecef--default-pdf-name "") "page.pdf"))
  (should (equal (ecef--default-pdf-name "Slides.PDF") "Slides.PDF")))

(ert-deftest ecef-test-print-to-pdf ()
  "Test `ecef-print-to-pdf' sends `ECEF_CMD_PRINT_TO_PDF' and dispatches result."
  (let ((sent nil)
        (cb-res nil)
        (hook-res nil))
    (cl-letf (((symbol-function 'ecef--send)
               (lambda (vid type payload &optional serial flags)
                 (push (list vid type payload serial flags) sent))))
      (with-temp-buffer
        (ecef-mode)
        (let ((ecef--id 17)
              (ecef--views (make-hash-table :test 'eql))
              (ecef--print-callbacks (make-hash-table :test 'eql))
              (ecef-print-background t)
              (ecef-print-finished-hook
               (list (lambda (p ok) (setq hook-res (list p ok))))))
          (puthash 17 (current-buffer) ecef--views)
          (let ((ser (ecef-print-to-pdf "/tmp/ecef-test-out.pdf"
                                        (lambda (p ok) (setq cb-res (list p ok))))))
            (should (integerp ser))
            (should (= (length sent) 1))
            (let ((msg (car sent)))
              (should (eql (nth 0 msg) 17))
              (should (eql (nth 1 msg) ecef--cmd-print-to-pdf))
              (should (equal (plist-get (nth 2 msg) :path) "/tmp/ecef-test-out.pdf"))
              (should (eq (plist-get (nth 2 msg) :print_background) t))
              (should (eq (plist-get (nth 2 msg) :prefer_css_page_size) t))
              (should (eql (nth 3 msg) ser))
              (should (eql (nth 4 msg) ecef--flag-essential)))
            (ecef--dispatch ecef--evt-print-result 17 ser
                            '(:path "/tmp/ecef-test-out.pdf" :ok t))
            (should (equal cb-res '("/tmp/ecef-test-out.pdf" t)))
            (should (equal hook-res '("/tmp/ecef-test-out.pdf" t)))
            (should (= (hash-table-count ecef--print-callbacks) 0))))))))

(ert-deftest ecef-test-print-callbacks-cleanup-on-host-down ()
  "B4: `ecef--handle-host-down' fails and clears all pending `ecef--print-callbacks'."
  (let ((ecef--print-callbacks (make-hash-table :test 'eql))
        (ecef--js-callbacks (make-hash-table :test 'eql))
        (ecef--diag-callbacks (make-hash-table :test 'eql))
        (ecef--views (make-hash-table :test 'eql))
        (ecef--ui-drain-timer nil)
        (results nil))
    (with-temp-buffer
      (let ((buf1 (current-buffer)))
        (with-temp-buffer
          (let ((buf2 (current-buffer)))
            (puthash 101 (cons buf1 (lambda (p ok) (push (list 101 p ok) results)))
                     ecef--print-callbacks)
            (puthash 102 (cons buf2 (lambda (p ok) (push (list 102 p ok) results)))
                     ecef--print-callbacks)
            (ecef--handle-host-down "host died")
            (should (= (hash-table-count ecef--print-callbacks) 0))
            (should (= (length results) 2))
            (should (member '(101 "" nil) results))
            (should (member '(102 "" nil) results))))))))

(ert-deftest ecef-test-print-callbacks-cleanup-on-kill-buffer ()
  "B4: `ecef--kill-buffer' fails and removes only that buffer's pending print callbacks."
  (let ((ecef--print-callbacks (make-hash-table :test 'eql))
        (ecef--js-callbacks (make-hash-table :test 'eql))
        (ecef--views (make-hash-table :test 'eql))
        (ecef--buffers nil)
        (results nil))
    (with-temp-buffer
      (let ((buf1 (current-buffer)))
        (with-temp-buffer
          (let ((buf2 (current-buffer)))
            (puthash 201 (cons buf1 (lambda (p ok) (push (list 201 p ok) results)))
                     ecef--print-callbacks)
            (puthash 202 (cons buf2 (lambda (p ok) (push (list 202 p ok) results)))
                     ecef--print-callbacks)
            (cl-letf (((symbol-function 'ecef--send) #'ignore)
                      ((symbol-function 'ecef--remove-hooks) #'ignore))
              (with-current-buffer buf1
                (ecef--kill-buffer)))
            (should (equal results '((201 "" nil))))
            (should (= (hash-table-count ecef--print-callbacks) 1))
            (should-not (gethash 201 ecef--print-callbacks))
            (should (gethash 202 ecef--print-callbacks))))))))

(ert-deftest ecef-test-print-ui-request ()
  "Test `UI_REQUEST' kind=\"print\" prompts and replies cleanly."
  (let ((got-dir nil)
        (got-init nil)
        (reply nil))
    (cl-letf (((symbol-function 'ecef--ui-ask)
               (lambda (_vid _ser _buf fn) (setq reply (funcall fn))))
              ((symbol-function 'read-file-name)
               (lambda (_prompt &optional dir _def _must initial)
                 (setq got-dir dir got-init initial)
                 (expand-file-name (or initial "out.pdf") (or dir "/tmp/")))))
      (let ((ecef-download-directory "/tmp/ecef-dl/")
            (ecef-print-background t)
            (ecef--views (make-hash-table :test 'eql)))
        (puthash 5 (current-buffer) ecef--views)
        (ecef--handle-ui-request 5 99 '(:kind "print" :suggested_filename "Doc.pdf"))
        (should (equal got-dir "/tmp/ecef-dl/"))
        (should (equal got-init "Doc.pdf"))
        (should (eq (car reply) t))
        (should (equal (plist-get (cdr reply) :path) "/tmp/ecef-dl/Doc.pdf"))
        (should (eq (plist-get (cdr reply) :print_background) t))))))

(ert-deftest ecef-test-context-menu-copy-rich ()
  "Test context-menu \"Copy selection\" delegates to native Chromium \"copy\"."
  (let ((choices-seen nil)
        (reply nil)
        (sent nil)
        (ecef--views (make-hash-table :test 'eql)))
    (puthash 8 (current-buffer) ecef--views)
    (cl-letf (((symbol-function 'ecef--send)
               (lambda (&rest args) (push args sent)))
              ((symbol-function 'ecef--ui-ask)
               (lambda (_vid _ser _buf fn) (setq reply (funcall fn))))
              ((symbol-function 'ecef--ui-choose)
               (lambda (_prompt choices &rest _)
                 (setq choices-seen choices)
                 (assoc "Copy selection" choices))))
      (ecef--handle-context-menu 8 44 (current-buffer)
                                 '(:selectedText "styled" :x 10 :y 20))
      (should (equal (assoc "Copy selection" choices-seen)
                     '("Copy selection" . "copy")))
      (should (equal reply '(t . "copy")))
      (should (null sent)))))

(ert-deftest ecef-test-read-url-empty-history-completion-table ()
  "Ensure `ecef--read-url' sets a non-nil completion table even when history is empty."
  (let ((ecef-url-history nil)
        (seen-table :unset)
        (seen-ignore-case nil))
    (cl-letf (((symbol-function 'read-from-minibuffer)
               (lambda (&rest _)
                 (with-temp-buffer
                   (run-hooks 'minibuffer-setup-hook)
                   (setq seen-table minibuffer-completion-table
                         seen-ignore-case completion-ignore-case))
                 "cujsearch")))
      (should (equal (ecef--read-url "URL or search: ") "cujsearch")))
    (should-not (eq seen-table :unset))
    (should seen-table)
    (should seen-ignore-case)
    (should (null (all-completions "" seen-table))))
  (let ((ecef-url-history '("https://Example.com" "https://Example.com" "https://other.test"))
        (seen-table nil))
    (cl-letf (((symbol-function 'read-from-minibuffer)
               (lambda (&rest _)
                 (with-temp-buffer
                   (run-hooks 'minibuffer-setup-hook)
                   (setq seen-table minibuffer-completion-table))
                 "https://example.com")))
      (should (equal (ecef--read-url "URL or search: ") "https://example.com")))
    (let ((completion-ignore-case t))
      (should (equal (all-completions "https://ex" seen-table)
                     '("https://Example.com")))
      (should (equal (all-completions "" seen-table)
                     '("https://Example.com" "https://other.test"))))))

(load (expand-file-name "test-ecef-polish.el" ecef-test--dir) nil t)

(provide 'test-ecef)
;;; test-ecef.el ends here
