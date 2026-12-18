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

(ert-deftest ecef-test-host-extra-env-merges-without-clobbering ()
  "`ecef-host-extra-env' merges cleanly without mutating global `process-environment'."
  (let* ((orig-env '("PATH=/usr/bin" "XMODIFIERS=@im=none" "KEEP_ME=1"))
         (process-environment (copy-sequence orig-env))
         (ecef-host-extra-env '("XMODIFIERS=@im=fcitx"
                                "GTK_IM_MODULE=fcitx"
                                "INVALID_NO_EQUALS"
                                "=empty-key"))
         (ecef-embed-mode 'reparent)
         (ecef-hardware-video-decode nil)
         (ecef-pdf-viewer t)
         (ecef-enable-geolocation nil)
         (ecef-allow-no-sandbox nil)
         (ecef-host-log-file nil)
         (ecef-host-args nil)
         (started-args nil)
         (seen-env nil))
    (cl-letf (((symbol-function 'ecef--resolve-widevine-cdm-path) (lambda () nil))
              ((symbol-function 'featurep)
               (lambda (feat &optional _sub) (eq feat 'ecef-module)))
              ((symbol-function 'ecef-module-set-pipe) #'ignore)
              ((symbol-function 'ecef-module-stats) (lambda () '(:state idle)))
              ((symbol-function 'ecef-module-start)
               (lambda (_prog args &optional _pipe)
                 (setq started-args args
                       seen-env (copy-sequence process-environment))
                 t))
              ((symbol-function 'ecef--send-keys) #'ignore))
      (let ((ecef--pipe-process (make-pipe-process :name "ecef-test-env-pipe" :noquery t)))
        (unwind-protect
            (progn
              (ecef--ensure)
              ;; Host start args receive valid --env= entries only.
              (should (equal started-args
                             '("--env=XMODIFIERS=@im=fcitx"
                               "--env=GTK_IM_MODULE=fcitx")))
              ;; Merged process-environment overrides/adds cleanly and keeps existing vars.
              (let ((process-environment seen-env))
                (should (equal (getenv "XMODIFIERS") "@im=fcitx"))
                (should (equal (getenv "GTK_IM_MODULE") "fcitx"))
                (should (equal (getenv "KEEP_ME") "1"))
                (should (equal (getenv "PATH") "/usr/bin")))
              ;; Outer/global process-environment was NOT mutated.
              (should (equal process-environment orig-env)))
          (when (process-live-p ecef--pipe-process)
            (delete-process ecef--pipe-process)))))))

(ert-deftest ecef-test-enable-geolocation-host-arg ()
  "`ecef-enable-geolocation' defaults to nil and passes `--enable-geolocation' when non-nil."
  (should (eq (default-value 'ecef-enable-geolocation) nil))
  (let ((ecef-embed-mode 'reparent)
        (ecef-hardware-video-decode nil)
        (ecef-pdf-viewer t)
        (ecef-allow-no-sandbox nil)
        (ecef-host-log-file nil)
        (ecef-host-extra-env nil)
        (ecef-host-args nil))
    (cl-letf (((symbol-function 'ecef--resolve-widevine-cdm-path) (lambda () nil)))
      (let ((ecef-enable-geolocation nil))
        (should-not (member "--enable-geolocation" (ecef--host-start-args))))
      (let ((ecef-enable-geolocation t))
        (should (member "--enable-geolocation" (ecef--host-start-args)))))))

(ert-deftest ecef-test-customize-keys-syncs-immediately ()
  "Customizing `ecef-unfocus-keys' or `ecef-forward-keys' pushes keys via `ecef--send-keys'."
  (let ((orig-unfocus (default-value 'ecef-unfocus-keys))
        (orig-forward (default-value 'ecef-forward-keys))
        (sent nil))
    (unwind-protect
        (progn
          ;; Safe when module is unbound (host not started yet)
          (should-not (fboundp 'ecef-module-send))
          (customize-set-variable 'ecef-unfocus-keys '("C-g"))
          (should (equal ecef-unfocus-keys '("C-g")))
          ;; Pushes updated keys immediately when module is available
          (cl-letf (((symbol-function 'ecef-module-send)
                     (lambda (vid type json &optional _ser _flags)
                       (push (list vid type (json-parse-string json :object-type 'plist
                                                              :array-type 'list))
                             sent)
                       t)))
            (setq sent nil)
            (customize-set-variable 'ecef-unfocus-keys '("C-g" "C-]"))
            (should (= (length sent) 1))
            (should (= (nth 1 (car sent)) ecef--cmd-set-keys))
            (should (equal (plist-get (nth 2 (car sent)) :unfocus)
                           '((:key "C-g") (:key "C-]"))))
            (setq sent nil)
            (customize-set-variable 'ecef-forward-keys '("M-x" "C-x" "M-g"))
            (should (= (length sent) 1))
            (should (= (nth 1 (car sent)) ecef--cmd-set-keys))
            (should (equal (plist-get (nth 2 (car sent)) :forward)
                           '((:key "M-x") (:key "C-x") (:key "M-g"))))))
      (set-default 'ecef-unfocus-keys orig-unfocus)
      (set-default 'ecef-forward-keys orig-forward)
      (when (fboundp 'ecef--ewm-rebuild-insert-map)
        (ecef--ewm-rebuild-insert-map)))))

(provide 'test-ecef-settings)
;;; test-ecef-settings.el ends here
