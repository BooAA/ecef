;;; test-ecef-close.el --- ERT tests for ECEF_EVT_CLOSE_REQUESTED (window.close) -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ecef contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Verifies that `ECEF_EVT_CLOSE_REQUESTED' (519) closes popup buffers
;; cleanly outside the process filter, restores the opener window/buffer,
;; and preserves `exwm-manage--kill-buffer-query-function' in EXWM mode.

;;; Code:

(require 'ert)
(require 'cl-lib)

(defconst ecef-close-test--dir
  (file-name-directory (or load-file-name buffer-file-name default-directory)))

(add-to-list 'load-path (expand-file-name ".." ecef-close-test--dir))
(require 'ecef)

(defvar exwm--id)

(ert-deftest ecef-test-close-requested-restores-opener ()
  "Closing a popup via `ECEF_EVT_CLOSE_REQUESTED' kills it and restores opener."
  (let ((ecef--views (make-hash-table :test 'eql))
        (ecef--buffers nil)
        (sent nil))
    (cl-letf (((symbol-function 'ecef--send)
               (lambda (vid type &optional plist _ser _flags)
                 (push (list vid type plist) sent)))
              ((symbol-function 'ecef--install-hooks) #'ignore)
              ((symbol-function 'ecef--remove-hooks) #'ignore)
              ((symbol-function 'ecef--schedule-place) #'ignore))
      (let* ((opener (ecef--create-buffer 10 "https://app.test/"))
             (popup-id #x80000010))
        (unwind-protect
            (progn
              (switch-to-buffer opener)
              (ecef--dispatch ecef--evt-new-view popup-id 0
                             '(:opener 10 :url "https://sso.test/auth" :disposition "new_tab"))
              (let ((popup (gethash popup-id ecef--views)))
                (should (buffer-live-p popup))
                (should (eq (buffer-local-value 'ecef--opener popup) opener))
                (should (eq (current-buffer) popup))
                ;; Dispatch CLOSE_REQUESTED (runs via 0-delay timer)
                (ecef--dispatch ecef--evt-close-requested popup-id 0 nil)
                (sleep-for 0.05)
                (should-not (buffer-live-p popup))
                (should-not (gethash popup-id ecef--views))
                (should (eq (window-buffer (selected-window)) opener))
                (should (cl-some (lambda (ev)
                                   (and (= (nth 0 ev) popup-id)
                                        (= (nth 1 ev) ecef--cmd-destroy-view)))
                                 sent))))
          (when (buffer-live-p opener)
            (with-current-buffer opener (setq ecef--id nil))
            (kill-buffer opener)))))))

(ert-deftest ecef-test-close-requested-preserves-exwm-query-hook ()
  "`ECEF_EVT_CLOSE_REQUESTED' in EXWM preserves `exwm-manage--kill-buffer-query-function'."
  (let ((ecef--views (make-hash-table :test 'eql))
        (ecef--buffers nil)
        (exwm-query-called nil)
        (proc-query-called nil))
    (cl-letf (((symbol-function 'ecef--send) #'ignore)
              ((symbol-function 'ecef--install-hooks) #'ignore)
              ((symbol-function 'ecef--remove-hooks) #'ignore)
              ((symbol-function 'ecef--schedule-place) #'ignore))
      (let ((buf (generate-new-buffer "*exwm-popup-close*"))
            (exwm-q (lambda () (setq exwm-query-called t) t))
            (proc-q (lambda () (setq proc-query-called t) t)))
        (unwind-protect
            (let ((kill-buffer-query-functions
                   (list exwm-q 'process-kill-buffer-query-function)))
              (cl-letf (((symbol-function 'process-kill-buffer-query-function) proc-q))
                (with-current-buffer buf
                  (setq-local major-mode 'exwm-mode)
                  (setq-local exwm--id 55555)
                  (setq ecef--id 20
                        ecef--toplevel t)
                  (add-hook 'kill-buffer-hook #'ecef--kill-buffer nil t))
                (puthash 20 buf ecef--views)
                (ecef--dispatch ecef--evt-close-requested 20 0 nil)
                (sleep-for 0.05)
                (should-not (buffer-live-p buf))
                (should exwm-query-called)
                (should-not proc-query-called)))
          (when (buffer-live-p buf)
            (with-current-buffer buf (setq ecef--id nil))
            (kill-buffer buf)))))))

(ert-deftest ecef-test-close-requested-defers-until-download-completes ()
  "`ECEF_EVT_CLOSE_REQUESTED' hides popup while download runs, then closes it."
  (let ((ecef--views (make-hash-table :test 'eql))
        (ecef--buffers nil)
        (ecef--downloads nil)
        (ecef-download-directory (make-temp-file "ecef-close-dl-" t))
        (ecef-download-action-alist '((".*" . ecef-download-save)))
        (sent nil))
    (unwind-protect
        (cl-letf (((symbol-function 'ecef--send)
                   (lambda (vid type &optional plist _ser _flags)
                     (push (list vid type plist) sent)))
                  ((symbol-function 'ecef--install-hooks) #'ignore)
                  ((symbol-function 'ecef--remove-hooks) #'ignore)
                  ((symbol-function 'ecef--schedule-place) #'ignore))
          (let* ((opener (ecef--create-buffer 10 "https://app.test/"))
                 (popup-id #x80000020))
            (unwind-protect
                (progn
                  (switch-to-buffer opener)
                  (ecef--dispatch ecef--evt-new-view popup-id 0
                                 '(:opener 10 :url "https://dl.test/pop" :disposition "new_tab"))
                  (let ((popup (gethash popup-id ecef--views)))
                    (should (buffer-live-p popup))
                    (ecef--dispatch ecef--evt-download popup-id 0
                                   '(:id 99 :state "requested"
                                     :url "https://dl.test/file.bin"
                                     :filename "file.bin" :total 512))
                    (ecef--dispatch ecef--evt-close-requested popup-id 0 nil)
                    (sleep-for 0.05)
                    ;; Opener restored immediately, popup deferred while downloading
                    (should (eq (window-buffer (selected-window)) opener))
                    (should (buffer-live-p popup))
                    (should (buffer-local-value 'ecef--pending-close popup))
                    (should-not (cl-some (lambda (ev)
                                           (and (= (nth 0 ev) popup-id)
                                                (= (nth 1 ev) ecef--cmd-destroy-view)))
                                         sent))
                    ;; Completion triggers final close
                    (ecef--dispatch ecef--evt-download popup-id 0
                                   (list :id 99 :state "completed"
                                         :path (expand-file-name "file.bin"
                                                                 ecef-download-directory)))
                    (sleep-for 0.05)
                    (should-not (buffer-live-p popup))
                    (should-not (gethash popup-id ecef--views))
                    (should (cl-some (lambda (ev)
                                       (and (= (nth 0 ev) popup-id)
                                            (= (nth 1 ev) ecef--cmd-destroy-view)))
                                     sent))))
              (when (buffer-live-p opener)
                (with-current-buffer opener (setq ecef--id nil))
                (kill-buffer opener)))))
      (delete-directory ecef-download-directory t))))

(ert-deftest ecef-test-close-requested-before-ewm-pair-transfers-pending-close ()
  "Deferred close on a staging buffer survives pairing into an EWM surface buffer."
  (let ((ecef--views (make-hash-table :test 'eql))
        (ecef--buffers nil)
        (ecef--downloads nil)
        (ecef-download-directory (make-temp-file "ecef-ewm-close-dl-" t))
        (ecef-download-action-alist '((".*" . ecef-download-save)))
        (sent nil))
    (unwind-protect
        (cl-letf (((symbol-function 'ecef--send)
                   (lambda (vid type &optional plist _ser _flags)
                     (push (list vid type plist) sent)))
                  ((symbol-function 'ecef--install-hooks) #'ignore)
                  ((symbol-function 'ecef--remove-hooks) #'ignore)
                  ((symbol-function 'ecef--schedule-place) #'ignore)
                  ((symbol-function 'ecef--ewm-setup-page-buffer) #'ignore)
                  ((symbol-function 'ecef--ewm-sync-intercept-keys) #'ignore)
                  ((symbol-function 'ecef--ewm-flush-mode-line) #'ignore))
          (let* ((opener (ecef--create-buffer 10 "https://app.test/" t))
                 (popup-id #x80000030)
                 (wm-buf (generate-new-buffer "*ewm-popup-surf*")))
            (unwind-protect
                (progn
                  (with-current-buffer wm-buf
                    (setq-local major-mode 'ewm-surface-mode))
                  (ecef--dispatch ecef--evt-new-view popup-id 0
                                 '(:opener 10 :url "https://dl.test/pop" :disposition "new_tab"))
                  (let ((staging (gethash popup-id ecef--views)))
                    (should (buffer-live-p staging))
                    (ecef--dispatch ecef--evt-download popup-id 0
                                   '(:id 101 :state "requested"
                                     :url "https://dl.test/ewm.bin"
                                     :filename "ewm.bin" :total 256))
                    (ecef--dispatch ecef--evt-close-requested popup-id 0 nil)
                    (sleep-for 0.05)
                    (should (buffer-live-p staging))
                    (should (buffer-local-value 'ecef--pending-close staging))
                    ;; Now EWM surface pairs with staging buffer
                    (ecef--pair-toplevel-buffer staging wm-buf "ecef-test-tok")
                    (should-not (buffer-live-p staging))
                    (should (eq (gethash popup-id ecef--views) wm-buf))
                    (should (buffer-local-value 'ecef--pending-close wm-buf))
                    ;; Download completes -> paired EWM surface buffer closes cleanly
                    (ecef--dispatch ecef--evt-download popup-id 0
                                   (list :id 101 :state "completed"
                                         :path (expand-file-name "ewm.bin"
                                                                 ecef-download-directory)))
                    (sleep-for 0.05)
                    (should-not (buffer-live-p wm-buf))
                    (should-not (gethash popup-id ecef--views))
                    (should (cl-some (lambda (ev)
                                       (and (= (nth 0 ev) popup-id)
                                            (= (nth 1 ev) ecef--cmd-destroy-view)))
                                     sent))))
              (when (buffer-live-p wm-buf)
                (with-current-buffer wm-buf (setq ecef--id nil))
                (kill-buffer wm-buf))
              (when (buffer-live-p opener)
                (with-current-buffer opener (setq ecef--id nil))
                (kill-buffer opener)))))
      (delete-directory ecef-download-directory t))))

(provide 'test-ecef-close)
;;; test-ecef-close.el ends here
