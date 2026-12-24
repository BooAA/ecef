;;; test-ecef-ewm.el --- ERT tests for EWM Wayland integration -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ecef contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Hermetic ERT tests for EWM Wayland startup (`--wayland'), title-before-map
;; pairing race, insert-mode focus (`ECEF_CMD_SET_FOCUS'), and fullscreen.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'ecef)

(ert-deftest ecef-test-ewm-ensure-passes-wayland-arg ()
  "Test `ecef--ensure' passes \"--wayland\" to `ecef-host' when in EWM mode."
  ;; Options that add their own host arguments are off so the exact argv
  ;; can be compared (see test-ecef-hwdecode.el for those).
  (let ((started-args nil)
        (ecef-hardware-video-decode nil)
        (ecef-host-log-file nil)
        (ecef-widevine-cdm-path 'auto))
    (cl-letf (((symbol-function 'ecef--resolve-widevine-cdm-path) (lambda () nil))
              ((symbol-function 'featurep)
               (lambda (feat &optional _sub) (eq feat 'ecef-module)))
              ((symbol-function 'ecef-module-set-pipe) #'ignore)
              ((symbol-function 'ecef-module-stats) (lambda () '(:state idle)))
              ((symbol-function 'ecef-module-start)
               (lambda (_prog args &optional _pipe)
                 (setq started-args args)
                 t))
              ((symbol-function 'ecef--send-keys) #'ignore))
      (let ((ecef--pipe-process (make-pipe-process :name "ecef-test-pipe" :noquery t)))
        (unwind-protect
            (progn
              ;; EWM mode with nil ecef-host-args -> passes '("--wayland")
              (let ((ecef-embed-mode 'ewm)
                    (ecef-host-args nil))
                (setq started-args nil)
                (ecef--ensure)
                (should (equal started-args '("--wayland"))))
              ;; EWM mode with extra args -> prepends "--wayland"
              (let ((ecef-embed-mode 'ewm)
                    (ecef-host-args '("--debug")))
                (setq started-args nil)
                (ecef--ensure)
                (should (equal started-args '("--wayland" "--debug"))))
              ;; EWM mode with "--wayland" already present -> no duplicate
              (let ((ecef-embed-mode 'ewm)
                    (ecef-host-args '("--wayland" "--debug")))
                (setq started-args nil)
                (ecef--ensure)
                (should (equal started-args '("--wayland" "--debug"))))
              ;; Non-EWM mode -> does not add "--wayland"
              (let ((ecef-embed-mode 'reparent)
                    (ecef-host-args '("--debug")))
                (setq started-args nil)
                (ecef--ensure)
                (should (equal started-args '("--debug")))))
          (when (process-live-p ecef--pipe-process)
            (delete-process ecef--pipe-process)))))))

(ert-deftest ecef-test-ewm-title-before-map-pairing-race ()
  "Test ECEF_EVT_TITLE before EWM pairing preserves staging buffer and pairs cleanly."
  (let ((ecef--views (make-hash-table :test 'eql))
        (ecef--pending-views (make-hash-table :test 'equal))
        (ecef--pending-wm-buffers (make-hash-table :test 'equal))
        (staging1 nil)
        (wm1 nil)
        (staging2 nil)
        (wm2 nil))
    (unwind-protect
        (cl-letf (((symbol-function 'ecef--ewm-sync-intercept-keys) #'ignore))
          ;; Case 1: ECEF_EVT_TITLE arrives before EWM surface map; fallback pairing
          ;; via app_id + `ecef--ewm-oldest-pending' still finds the staging buffer.
          (setq staging1 (ecef--create-buffer 401 "https://race1.test" t))
          (should (string-prefix-p " *ecef-pending*" (buffer-name staging1)))
          (ecef--dispatch ecef--evt-title 401 0 '(:title "Fast Local Page"))
          (should (string-prefix-p " *ecef-pending*" (buffer-name staging1)))
          (should (equal (buffer-local-value 'ecef--title staging1) "Fast Local Page"))
          (should (eq (ecef--ewm-oldest-pending) staging1))

          (setq wm1 (generate-new-buffer "*ewm-surface-1*"))
          (with-current-buffer wm1
            (setq-local major-mode 'ewm-surface-mode)
            (setq-local ewm-surface-app ecef-wayland-app-id)
            (setq-local ewm-surface-title "Fast Local Page")
            (ecef--ewm-surface-pair))
          (should-not (buffer-live-p staging1))
          (should (eq (gethash 401 ecef--views) wm1))
          (with-current-buffer wm1
            (should (bound-and-true-p ecef-page-mode))
            (should (equal (buffer-name wm1) "*ecef: Fast Local Page*")))

          ;; Subsequent ECEF_EVT_TITLE on the paired buffer DOES rename it.
          (ecef--dispatch ecef--evt-title 401 0 '(:title "Updated Title"))
          (should (equal (buffer-name wm1) "*ecef: Updated Title*"))

          ;; Case 2: Token-based pairing also works when ECEF_EVT_TITLE precedes map.
          (setq staging2 (ecef--create-buffer 402 "https://race2.test" t))
          (ecef--dispatch ecef--evt-xwindow 402 0 '(:xid 0 :token "ecef-402"))
          (ecef--dispatch ecef--evt-title 402 0 '(:title "Token Page"))
          (should (string-prefix-p " *ecef-pending*" (buffer-name staging2)))
          (setq wm2 (generate-new-buffer "*ewm-surface-2*"))
          (with-current-buffer wm2
            (setq-local major-mode 'ewm-surface-mode)
            (setq-local ewm-surface-app ecef-wayland-app-id)
            (setq-local ewm-surface-title "ecef-402")
            (ecef--ewm-surface-pair))
          (should-not (buffer-live-p staging2))
          (should (eq (gethash 402 ecef--views) wm2))
          (should (equal (buffer-name wm2) "*ecef: Token Page*")))
      (dolist (b (list staging1 wm1 staging2 wm2))
        (when (buffer-live-p b)
          (with-current-buffer b (setq ecef--id nil))
          (kill-buffer b))))))

(ert-deftest ecef-test-ewm-set-buffer-focus-sends-set-focus ()
  "Test EWM `ecef--set-buffer-focus' sends `ECEF_CMD_SET_FOCUS' for both t and nil."
  (let ((ecef--views (make-hash-table :test 'eql))
        (ecef--focused-buffer nil)
        (sent nil)
        (sync-count 0)
        (buf (generate-new-buffer "*ewm-focus-test*")))
    (unwind-protect
        (cl-letf (((symbol-function 'ecef--send)
                   (lambda (vid type &optional plist _ser _flags)
                     (push (list vid type plist) sent)))
                  ((symbol-function 'ecef--ewm-sync-intercept-keys)
                   (lambda () (setq sync-count (1+ sync-count)))))
          (with-current-buffer buf
            (setq-local major-mode 'ewm-surface-mode)
            (setq-local ecef--id 410)
            (setq-local ecef--toplevel t)
            (puthash 410 buf ecef--views)

            ;; Enter insert mode: sends ECEF_CMD_SET_FOCUS (:focused t)
            (ecef--set-buffer-focus buf t)
            (should ecef--insert)
            (should ecef--ewm-insert)
            (should (eq ecef--focused-buffer buf))
            (should (= sync-count 1))
            (should (equal sent (list (list 410 ecef--cmd-set-focus '(:focused t)))))

            ;; Exit insert mode: sends ECEF_CMD_SET_FOCUS (:focused :false)
            (setq sent nil)
            (ecef--set-buffer-focus buf nil)
            (should-not ecef--insert)
            (should-not ecef--ewm-insert)
            (should-not ecef--focused-buffer)
            (should (= sync-count 2))
            (should (equal sent (list (list 410 ecef--cmd-set-focus '(:focused :false)))))))
      (when (buffer-live-p buf)
        (with-current-buffer buf (setq ecef--id nil))
        (kill-buffer buf)))))

(ert-deftest ecef-test-ewm-fullscreen-calls-module ()
  "Test EWM fullscreen invokes `ewm-set-fullscreen-module' with window entry-id."
  (let ((ecef--views (make-hash-table :test 'eql))
        (fs-calls nil)
        (buf (generate-new-buffer "*ewm-fs-test*")))
    (unwind-protect
        (cl-letf (((symbol-function 'ewm-set-fullscreen-module)
                   (lambda (entry-id on) (push (list entry-id on) fs-calls)))
                  ((symbol-function 'ecef--ewm-sync-intercept-keys) #'ignore)
                  ((symbol-function 'get-buffer-window)
                   (lambda (&rest _) (selected-window)))
                  ((symbol-function 'window-parameter)
                   (lambda (_w param) (and (eq param 'ewm-entry-id) 901))))
          (with-current-buffer buf
            (setq-local major-mode 'ewm-surface-mode)
            (setq-local ewm-surface-id 77)
            (setq-local ecef--id 420)
            (setq-local ecef--toplevel t)
            (puthash 420 buf ecef--views)

            ;; Enter fullscreen: must pass entry-id (901), NOT ewm-surface-id (77)
            (ecef--dispatch ecef--evt-fullscreen 420 0 '(:enter t))
            (should (eq ecef--fullscreen-state 'toplevel))
            ;; Duplicate enter is a no-op
            (ecef--dispatch ecef--evt-fullscreen 420 0 '(:enter t))
            ;; Exit fullscreen: passes saved entry-id (901)
            (ecef--dispatch ecef--evt-fullscreen 420 0 '(:enter nil))
            (should-not ecef--fullscreen-state)
            (should (equal (nreverse fs-calls) '((901 t) (901 nil))))))
      (when (buffer-live-p buf)
        (with-current-buffer buf (setq ecef--id nil))
        (kill-buffer buf)))))

(ert-deftest ecef-test-ewm-disposition-transfer-and-consume ()
  "Test `ecef--disposition' transfers on EWM pairing and is consumed once applied."
  (let ((ecef--views (make-hash-table :test 'eql))
        (ecef--pending-views (make-hash-table :test 'equal))
        (ecef--pending-wm-buffers (make-hash-table :test 'equal))
        (ecef--buffers nil)
        (ecef-embed-mode 'ewm)
        (opener nil)
        (staging nil)
        (wm nil))
    (unwind-protect
        (cl-letf (((symbol-function 'ecef--send) #'ignore)
                  ((symbol-function 'ecef--ewm-sync-intercept-keys) #'ignore)
                  ((symbol-function 'ecef--schedule-place) #'ignore)
                  ((symbol-function 'ecef--ewm-sync-visibility) #'ignore))
          (setq opener (ecef--create-buffer 430 "https://opener.test" t))
          (setq wm (generate-new-buffer "*ewm-disp-bg*"))
          (ecef--dispatch ecef--evt-new-view #x80000430 0
                         '(:opener 430
                           :url "https://bg.test/"
                           :disposition "new_background_tab"))
          (setq staging (gethash #x80000430 ecef--views))
          (should (equal (buffer-local-value 'ecef--disposition staging)
                         "new_background_tab"))
          (ecef--dispatch ecef--evt-xwindow #x80000430 0
                         (list :xid 0 :token (format "ecef-%d" #x80000430)))
          ;; Simulate EWM displaying the newly mapped surface in the selected window;
          ;; pairing transfers `ecef--disposition' and `ecef--ewm-setup-page-buffer'
          ;; applies and clears it while restoring `opener' in the window.
          (set-window-buffer (selected-window) wm)
          (with-current-buffer wm
            (setq-local major-mode 'ewm-surface-mode)
            (setq-local ewm-surface-app ecef-wayland-app-id)
            (setq-local ewm-surface-title (format "ecef-%d" #x80000430))
            (ecef--ewm-surface-pair)
            (should-not ecef--disposition)
            (should-not ecef--shown)
            (should (eq (window-buffer (selected-window)) opener))))
      (dolist (b (list staging wm opener))
        (when (buffer-live-p b)
          (with-current-buffer b (setq ecef--id nil))
          (kill-buffer b))))))

(ert-deftest ecef-test-ewm-keep-existing-window-on-late-map ()
  "Test `ecef--ewm-keep-existing-window' prevents late EWM map from clobbering splits."
  (let ((buf1 (generate-new-buffer "*ewm-split-left*"))
        (buf2 (generate-new-buffer "*ewm-split-right*"))
        (other (generate-new-buffer "*ewm-non-ecef*"))
        (refreshes 0))
    (unwind-protect
        (cl-letf (((symbol-function 'ewm-layout--refresh)
                   (lambda () (setq refreshes (1+ refreshes)))))
          (with-current-buffer buf1 (setq-local ecef--id 101))
          (with-current-buffer buf2 (setq-local ecef--id 102))
          ;; 1. Unplaced ecef buffer (first ecef-new / popup): returns nil so EWM places it.
          (delete-other-windows)
          (set-window-buffer (selected-window) buf1)
          (should-not (ecef--ewm-keep-existing-window buf2))
          (should (= refreshes 0))
          ;; 2. Non-ecef EWM buffer already displayed: returns nil (never interferes).
          (let* ((w-left (selected-window))
                 (w-right (split-window-right)))
            (set-window-buffer w-left buf1)
            (set-window-buffer w-right other)
            (select-window w-left)
            (should-not (ecef--ewm-keep-existing-window other))
            (should (= refreshes 0))
            ;; 3. Already-displayed ecef buffer in split: late map-surface hook claims
            ;; placement, refreshes layout, and leaves w-left untouched.
            (set-window-buffer w-right buf2)
            (select-window w-left)
            (dlet ((ewm-place-surface-functions nil)
                   (ecef--ewm-advice-installed nil))
              (ecef--ewm-ensure-advice)
              (should (memq #'ecef--ewm-keep-existing-window ewm-place-surface-functions))
              (unless (run-hook-with-args-until-success 'ewm-place-surface-functions buf2)
                ;; Would have clobbered w-left via pop-to-buffer-same-window.
                (set-window-buffer (selected-window) buf2)))
            (should (= refreshes 1))
            (should (eq (window-buffer w-left) buf1))
            (should (eq (window-buffer w-right) buf2)))
          (delete-other-windows))
      (dolist (b (list buf1 buf2 other))
        (when (buffer-live-p b)
          (with-current-buffer b (setq-local ecef--id nil))
          (kill-buffer b))))))

(provide 'test-ecef-ewm)
;;; test-ecef-ewm.el ends here
