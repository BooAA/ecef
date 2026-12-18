;;; test-ecef-settings.el --- ERT tests for autoplay policy and JavaScript toggle -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ecef contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Hermetic Emacs --batch ERT tests for `ecef-autoplay',
;; `ecef-enable-javascript', `ECEF_CMD_SET_SETTINGS', and settings
;; propagation across view creation, popups, and host restarts.

;;; Code:

(require 'ert)
(require 'cl-lib)

(defconst ecef-settings-test--dir
  (file-name-directory (or load-file-name buffer-file-name default-directory)))

(add-to-list 'load-path (expand-file-name ".." ecef-settings-test--dir))
(require 'ecef)

(ert-deftest ecef-test-autoplay-default-is-allow ()
  "Default `ecef-autoplay' is `allow' and emits non-gesture, unmuted settings."
  (should (eq (default-value 'ecef-autoplay) 'allow))
  (let ((ecef-autoplay 'allow))
    (should (equal (ecef--autoplay-settings)
                   '(:playback_requires_gesture :false :audio_muted :false)))))

(ert-deftest ecef-test-autoplay-policies-on-create-view ()
  "`ecef-new' sends the expected initial settings for `allow', `muted', and `deny'."
  (dolist (case '((allow :false :false)
                  (muted :false t)
                  (deny  t           :false)))
    (let* ((policy (nth 0 case))
           (want-prg (nth 1 case))
           (want-muted (nth 2 case))
           (ecef-autoplay policy)
           (ecef-embed-mode 'reparent)
           (ecef--views (make-hash-table :test 'eql))
           (ecef--buffers nil)
           (ecef--next-id 100)
           (sent nil)
           (buf nil))
      (unwind-protect
          (cl-letf (((symbol-function 'ecef--ensure) #'ignore)
                    ((symbol-function 'ecef--install-hooks) #'ignore)
                    ((symbol-function 'ecef--remove-hooks) #'ignore)
                    ((symbol-function 'ecef--schedule-place) #'ignore)
                    ((symbol-function 'ecef--apply-site-user-agent) #'ignore)
                    ((symbol-function 'switch-to-buffer) #'ignore)
                    ((symbol-function 'ecef--send)
                     (lambda (vid type data &optional serial flags)
                       (push (list vid type data serial flags) sent))))
            (setq buf (ecef-new "https://media.example/"))
            (let ((cv (cl-find ecef--cmd-create-view sent :key #'cadr)))
              (should cv)
              (should (= (nth 4 cv) ecef--flag-essential))
              (let ((plist (nth 2 cv)))
                (should (eq (plist-get plist :javascript) t))
                (should (eq (plist-get plist :playback_requires_gesture) want-prg))
                (should (eq (plist-get plist :audio_muted) want-muted)))))
        (when (buffer-live-p buf)
          (with-current-buffer buf (setq ecef--id nil))
          (kill-buffer buf))))))

(ert-deftest ecef-test-enable-javascript-programmatic-and-explicit-view ()
  "`ecef-enable-javascript' sends `ECEF_CMD_SET_SETTINGS' and updates buffer state."
  (let ((ecef--views (make-hash-table :test 'eql))
        (ecef--buffers nil)
        (sent nil)
        (buf nil))
    (unwind-protect
        (cl-letf (((symbol-function 'ecef--install-hooks) #'ignore)
                  ((symbol-function 'ecef--remove-hooks) #'ignore)
                  ((symbol-function 'ecef--send)
                   (lambda (vid type data &optional serial flags)
                     (push (list vid type data serial flags) sent))))
          (setq buf (ecef--create-buffer 42 "https://js.example/" nil))
          (with-current-buffer buf
            (should (eq ecef--javascript-enabled t))
            (should (eq (ecef-enable-javascript nil) nil))
            (should (eq ecef--javascript-enabled nil))
            (should (equal (car sent)
                           (list 42 ecef--cmd-set-settings
                                 '(:javascript :false)
                                 0 ecef--flag-essential)))
            (should (eq (ecef-enable-javascript t) t))
            (should (eq ecef--javascript-enabled t))
            (should (equal (car sent)
                           (list 42 ecef--cmd-set-settings
                                 '(:javascript t)
                                 0 ecef--flag-essential)))
            (should (eq (ecef-enable-javascript 'toggle) nil))
            (should (eq ecef--javascript-enabled nil)))
          ;; Explicit VIEW-ID from another buffer updates the target view buffer.
          (with-temp-buffer
            (should (eq (ecef-enable-javascript t 42) t))
            (should (eq (buffer-local-value 'ecef--javascript-enabled buf) t))
            (should (equal (car sent)
                           (list 42 ecef--cmd-set-settings
                                 '(:javascript t)
                                 0 ecef--flag-essential)))))
      (when (buffer-live-p buf)
        (with-current-buffer buf (setq ecef--id nil))
        (kill-buffer buf)))))

(ert-deftest ecef-test-enable-javascript-interactive ()
  "Interactive `ecef-enable-javascript' toggles and honors prefix arguments."
  (let ((ecef--views (make-hash-table :test 'eql))
        (ecef--buffers nil)
        (sent nil)
        (buf nil))
    (unwind-protect
        (cl-letf (((symbol-function 'ecef--install-hooks) #'ignore)
                  ((symbol-function 'ecef--remove-hooks) #'ignore)
                  ((symbol-function 'message) #'ignore)
                  ((symbol-function 'ecef--send)
                   (lambda (vid type data &optional serial flags)
                     (push (list vid type data serial flags) sent))))
          (setq buf (ecef--create-buffer 77 "https://js.example/" nil))
          (with-current-buffer buf
            ;; First call toggles off
            (call-interactively #'ecef-enable-javascript)
            (should-not ecef--javascript-enabled)
            (should (eq (plist-get (nth 2 (car sent)) :javascript) :false))
            ;; Second call toggles back on
            (call-interactively #'ecef-enable-javascript)
            (should ecef--javascript-enabled)
            (should (eq (plist-get (nth 2 (car sent)) :javascript) t))
            ;; C-u 0 disables explicitly
            (let ((current-prefix-arg 0))
              (call-interactively #'ecef-enable-javascript))
            (should-not ecef--javascript-enabled)
            ;; C-u enables explicitly
            (let ((current-prefix-arg '(4)))
              (call-interactively #'ecef-enable-javascript))
            (should ecef--javascript-enabled))
          ;; Calling outside an ecef buffer signals user-error
          (with-temp-buffer
            (should-error (call-interactively #'ecef-enable-javascript)
                          :type 'user-error)))
      (when (buffer-live-p buf)
        (with-current-buffer buf (setq ecef--id nil))
        (kill-buffer buf)))))

(ert-deftest ecef-test-recreate-views-and-popups-preserve-settings ()
  "Host restart preserves per-view JS state and popups receive `ecef-autoplay'."
  (let ((ecef--views (make-hash-table :test 'eql))
        (ecef--buffers nil)
        (ecef-embed-mode 'reparent)
        (ecef-autoplay 'deny)
        (sent nil)
        (buf nil)
        (popup nil))
    (unwind-protect
        (cl-letf (((symbol-function 'ecef--install-hooks) #'ignore)
                  ((symbol-function 'ecef--remove-hooks) #'ignore)
                  ((symbol-function 'ecef--schedule-place) #'ignore)
                  ((symbol-function 'ecef--apply-site-user-agent) #'ignore)
                  ((symbol-function 'ecef--sync-user-scripts) #'ignore)
                  ((symbol-function 'switch-to-buffer) #'ignore)
                  ((symbol-function 'ecef--send)
                   (lambda (vid type data &optional serial flags)
                     (push (list vid type data serial flags) sent))))
          (setq buf (ecef--create-buffer 55 "https://nojs.example/" nil))
          (with-current-buffer buf
            (setq ecef--javascript-enabled nil))
          (ecef--recreate-views)
          (let ((cv (cl-find ecef--cmd-create-view sent :key #'cadr)))
            (should cv)
            (let ((plist (nth 2 cv)))
              (should (eq (plist-get plist :javascript) :false))
              (should (eq (plist-get plist :playback_requires_gesture) t))
              (should (eq (plist-get plist :audio_muted) :false))))
          ;; Host-allocated popup receives ECEF_CMD_SET_SETTINGS with autoplay policy
          (setq sent nil)
          (ecef--dispatch ecef--evt-new-view #x80000055 0
                         '(:opener 55 :url "https://popup.example/" :disposition "new_tab"))
          (setq popup (gethash #x80000055 ecef--views))
          (let ((ss (cl-find ecef--cmd-set-settings sent :key #'cadr)))
            (should ss)
            (should (= (car ss) #x80000055))
            (should (eq (plist-get (nth 2 ss) :playback_requires_gesture) t))))
      (dolist (b (list popup buf))
        (when (buffer-live-p b)
          (with-current-buffer b (setq ecef--id nil))
          (kill-buffer b))))))

(provide 'test-ecef-settings)
;;; test-ecef-settings.el ends here
