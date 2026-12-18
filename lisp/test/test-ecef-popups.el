;;; test-ecef-popups.el --- ERT tests for popup dispositions and crash fullscreen restore -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ecef contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Hermetic Emacs --batch ERT tests for `ECEF_EVT_NEW_VIEW' disposition
;; handling (new_background_tab, new_dialog, about:blank, new_tab,
;; new_window) and fullscreen restoration on `ECEF_EVT_RENDER_CRASH' and
;; `ECEF_EVT_HOST_DIED'.

;;; Code:

(require 'ert)
(require 'cl-lib)

(defconst ecef-popups-test--dir
  (file-name-directory (or load-file-name buffer-file-name default-directory)))

(add-to-list 'load-path (expand-file-name ".." ecef-popups-test--dir))
(require 'ecef)

(ert-deftest ecef-test-new-view-background-tab-keeps-focus ()
  "Background tab disposition creates buffer without switching or scheduling place."
  (let ((ecef--views (make-hash-table :test 'eql))
        (ecef--buffers nil)
        (ecef-embed-mode 'reparent)
        (placed 0)
        (switched 0)
        (displayed 0)
        (messages nil)
        (opener nil)
        (child nil))
    (unwind-protect
        (cl-letf (((symbol-function 'ecef--schedule-place)
                   (lambda () (setq placed (1+ placed))))
                  ((symbol-function 'ecef--install-hooks) #'ignore)
                  ((symbol-function 'ecef--remove-hooks) #'ignore)
                  ((symbol-function 'ecef--send) #'ignore)
                  ((symbol-function 'switch-to-buffer)
                   (lambda (&rest _) (setq switched (1+ switched))))
                  ((symbol-function 'display-buffer)
                   (lambda (&rest _) (setq displayed (1+ displayed))))
                  ((symbol-function 'message)
                   (lambda (fmt &rest args)
                     (push (apply #'format fmt args) messages))))
          (setq opener (ecef--create-buffer 10 "https://opener.example/" nil))
          (set-window-buffer (selected-window) opener)
          (ecef--dispatch ecef--evt-new-view #x80000010 0
                         '(:opener 10
                           :url "https://bg.example/article"
                           :disposition "new_background_tab"))
          (setq child (gethash #x80000010 ecef--views))
          (should (buffer-live-p child))
          (should (eq (window-buffer (selected-window)) opener))
          (should (= switched 0))
          (should (= displayed 0))
          (should (= placed 0))
          (should-not (buffer-local-value 'ecef--shown child))
          (should (cl-some (lambda (m) (string-match-p "background" m)) messages)))
      (dolist (b (list child opener))
        (when (buffer-live-p b)
          (with-current-buffer b (setq ecef--id nil))
          (kill-buffer b))))))

(ert-deftest ecef-test-new-view-dialog-uses-display-buffer ()
  "Dialog disposition displays via `display-buffer' without replacing opener."
  (let ((ecef--views (make-hash-table :test 'eql))
        (ecef--buffers nil)
        (ecef-embed-mode 'reparent)
        (ecef-popup-display-action
         '((display-buffer-pop-up-window display-buffer-use-some-window)
           (inhibit-same-window . t)))
        (placed 0)
        (got-action nil)
        (opener nil)
        (child nil))
    (unwind-protect
        (cl-letf (((symbol-function 'ecef--schedule-place)
                   (lambda () (setq placed (1+ placed))))
                  ((symbol-function 'ecef--install-hooks) #'ignore)
                  ((symbol-function 'ecef--remove-hooks) #'ignore)
                  ((symbol-function 'ecef--send) #'ignore)
                  ((symbol-function 'switch-to-buffer)
                   (lambda (&rest _)
                     (error "new_dialog must not call switch-to-buffer"))))
          (delete-other-windows)
          (setq opener (ecef--create-buffer 11 "https://meet.example/call" nil))
          (set-window-buffer (selected-window) opener)
          (let ((orig-display (symbol-function 'display-buffer)))
            (cl-letf (((symbol-function 'display-buffer)
                       (lambda (buf &optional action frame)
                         (setq got-action action)
                         (funcall orig-display buf action frame))))
              (ecef--dispatch ecef--evt-new-view #x80000011 0
                             '(:opener 11
                               :url "https://meet.example/popup"
                               :disposition "new_dialog"))))
          (setq child (gethash #x80000011 ecef--views))
          (should (buffer-live-p child))
          (should (equal got-action ecef-popup-display-action))
          (should (eq (window-buffer (selected-window)) opener))
          (should (get-buffer-window child 'visible))
          (should-not (eq (get-buffer-window child 'visible)
                          (get-buffer-window opener 'visible)))
          (should (= placed 1)))
      (delete-other-windows)
      (dolist (b (list child opener))
        (when (buffer-live-p b)
          (with-current-buffer b (setq ecef--id nil))
          (kill-buffer b))))))

(ert-deftest ecef-test-new-view-blank-popup-uses-display-buffer ()
  "Empty or about:blank popups use `display-buffer', while background stays hidden."
  (let ((ecef--views (make-hash-table :test 'eql))
        (ecef--buffers nil)
        (ecef-embed-mode 'reparent)
        (displayed-bufs nil)
        (switched-bufs nil)
        (opener nil)
        (c1 nil)
        (c2 nil)
        (c3 nil))
    (unwind-protect
        (cl-letf (((symbol-function 'ecef--schedule-place) #'ignore)
                  ((symbol-function 'ecef--install-hooks) #'ignore)
                  ((symbol-function 'ecef--remove-hooks) #'ignore)
                  ((symbol-function 'ecef--send) #'ignore)
                  ((symbol-function 'display-buffer)
                   (lambda (b &optional _act _fr) (push b displayed-bufs) nil))
                  ((symbol-function 'switch-to-buffer)
                   (lambda (b &rest _) (push b switched-bufs) b)))
          (setq opener (ecef--create-buffer 12 "https://teams.example/call" nil))
          ;; Document PiP / about:blank with new_window -> display-buffer
          (ecef--dispatch ecef--evt-new-view #x80000012 0
                         '(:opener 12 :url "about:blank" :disposition "new_window"))
          (setq c1 (gethash #x80000012 ecef--views))
          ;; Empty URL popup with new_tab -> display-buffer
          (ecef--dispatch ecef--evt-new-view #x80000013 0
                         '(:opener 12 :url "" :disposition "new_tab"))
          (setq c2 (gethash #x80000013 ecef--views))
          ;; Background tab with about:blank still stays in background
          (ecef--dispatch ecef--evt-new-view #x80000014 0
                         '(:opener 12 :url "about:blank" :disposition "new_background_tab"))
          (setq c3 (gethash #x80000014 ecef--views))
          (should (memq c1 displayed-bufs))
          (should (memq c2 displayed-bufs))
          (should-not (memq c3 displayed-bufs))
          (should-not switched-bufs))
      (dolist (b (list c1 c2 c3 opener))
        (when (buffer-live-p b)
          (with-current-buffer b (setq ecef--id nil))
          (kill-buffer b))))))

(ert-deftest ecef-test-new-view-tab-and-window-switch-to-buffer ()
  "Dispositions new_tab and new_window with URLs call `switch-to-buffer'."
  (let ((ecef--views (make-hash-table :test 'eql))
        (ecef--buffers nil)
        (ecef-embed-mode 'reparent)
        (switched nil)
        (placed 0)
        (opener nil)
        (c1 nil)
        (c2 nil))
    (unwind-protect
        (cl-letf (((symbol-function 'ecef--schedule-place)
                   (lambda () (setq placed (1+ placed))))
                  ((symbol-function 'ecef--install-hooks) #'ignore)
                  ((symbol-function 'ecef--remove-hooks) #'ignore)
                  ((symbol-function 'ecef--send) #'ignore)
                  ((symbol-function 'display-buffer)
                   (lambda (&rest _) (error "Unexpected display-buffer")))
                  ((symbol-function 'switch-to-buffer)
                   (lambda (b &rest _) (push b switched) b)))
          (setq opener (ecef--create-buffer 13 "https://opener.example/" nil))
          (ecef--dispatch ecef--evt-new-view #x80000015 0
                         '(:opener 13 :url "https://a.example/" :disposition "new_tab"))
          (setq c1 (gethash #x80000015 ecef--views))
          (ecef--dispatch ecef--evt-new-view #x80000016 0
                         '(:opener 13 :url "https://b.example/" :disposition "new_window"))
          (setq c2 (gethash #x80000016 ecef--views))
          (should (equal (nreverse switched) (list c1 c2)))
          (should (= placed 2)))
      (dolist (b (list c1 c2 opener))
        (when (buffer-live-p b)
          (with-current-buffer b (setq ecef--id nil))
          (kill-buffer b))))))

(ert-deftest ecef-test-render-crash-restores-fullscreen ()
  "Dispatching `ECEF_EVT_RENDER_CRASH' restores reparent and top-level fullscreen."
  (let ((ecef--views (make-hash-table :test 'eql))
        (ecef--buffers nil)
        (ecef--js-callbacks (make-hash-table :test 'eql))
        (ecef-embed-mode 'reparent)
        (restored-params nil)
        (exwm-unset 0)
        (ewm-unset 0)
        (buf-rep nil)
        (buf-top nil))
    (unwind-protect
        (cl-letf (((symbol-function 'ecef--schedule-place) #'ignore)
                  ((symbol-function 'ecef--install-hooks) #'ignore)
                  ((symbol-function 'ecef--remove-hooks) #'ignore)
                  ((symbol-function 'ecef--send) #'ignore)
                  ((symbol-function 'modify-frame-parameters)
                   (lambda (_f p) (setq restored-params p)))
                  ((symbol-function 'set-window-configuration) #'ignore)
                  ((symbol-function 'ecef--exwm-unset-fullscreen)
                   (lambda () (setq exwm-unset (1+ exwm-unset))))
                  ((symbol-function 'ecef--ewm-set-fullscreen)
                   (lambda (on) (unless on (setq ewm-unset (1+ ewm-unset))))))
          ;; 1. Reparent fullscreen state
          (setq buf-rep (ecef--create-buffer 20 "https://video.example/" nil))
          (with-current-buffer buf-rep
            (setq-local mode-line-format nil)
            (setq ecef--fullscreen-state
                  (list (selected-frame) (current-window-configuration)
                        '((fullscreen . nil) (menu-bar-lines . 1))
                        nil nil)))
          (ecef--dispatch ecef--evt-render-crash 20 0 '(:status "crashed" :exit_code 11))
          (with-current-buffer buf-rep
            (should-not ecef--fullscreen-state)
            (should-not (local-variable-p 'mode-line-format)))
          (should (equal restored-params '((fullscreen . nil) (menu-bar-lines . 1))))

          ;; 2. Top-level fullscreen state
          (setq buf-top (ecef--create-buffer 21 "https://video2.example/" t))
          (with-current-buffer buf-top
            (setq ecef--fullscreen-state 'toplevel))
          (ecef--dispatch ecef--evt-render-crash 21 0 '(:status "crashed" :exit_code 11))
          (with-current-buffer buf-top
            (should-not ecef--fullscreen-state))
          (should (= exwm-unset 1))
          (should (= ewm-unset 1)))
      (dolist (b (list buf-rep buf-top))
        (when (buffer-live-p b)
          (with-current-buffer b (setq ecef--id nil))
          (kill-buffer b))))))

(ert-deftest ecef-test-host-died-restores-fullscreen-all-buffers ()
  "Dispatching `ECEF_EVT_HOST_DIED' restores fullscreen across all live views."
  (let ((ecef--views (make-hash-table :test 'eql))
        (ecef--buffers nil)
        (ecef--js-callbacks (make-hash-table :test 'eql))
        (ecef-embed-mode 'reparent)
        (restored-frames 0)
        (exwm-unset 0)
        (ewm-unset 0)
        (b1 nil)
        (b2 nil)
        (b3 nil))
    (unwind-protect
        (cl-letf (((symbol-function 'ecef--schedule-place) #'ignore)
                  ((symbol-function 'ecef--install-hooks) #'ignore)
                  ((symbol-function 'ecef--remove-hooks) #'ignore)
                  ((symbol-function 'ecef--send) #'ignore)
                  ((symbol-function 'modify-frame-parameters)
                   (lambda (_f _p) (setq restored-frames (1+ restored-frames))))
                  ((symbol-function 'set-window-configuration) #'ignore)
                  ((symbol-function 'ecef--exwm-unset-fullscreen)
                   (lambda () (setq exwm-unset (1+ exwm-unset))))
                  ((symbol-function 'ecef--ewm-set-fullscreen)
                   (lambda (on) (unless on (setq ewm-unset (1+ ewm-unset))))))
          (setq b1 (ecef--create-buffer 30 "https://a.example/" nil)
                b2 (ecef--create-buffer 31 "https://b.example/" t)
                b3 (ecef--create-buffer 32 "https://c.example/" nil))
          (with-current-buffer b1
            (setq-local mode-line-format nil)
            (setq ecef--fullscreen-state
                  (list (selected-frame) (current-window-configuration)
                        '((fullscreen . nil)) nil nil)))
          (with-current-buffer b2
            (setq ecef--fullscreen-state 'toplevel))
          (ecef--dispatch ecef--evt-host-died 0 0 '(:reason "signal 11" :restarting t))
          (should-not (buffer-local-value 'ecef--fullscreen-state b1))
          (should-not (buffer-local-value 'ecef--fullscreen-state b2))
          (should-not (buffer-local-value 'ecef--fullscreen-state b3))
          (with-current-buffer b1
            (should-not (local-variable-p 'mode-line-format)))
          (should (= restored-frames 1))
          (should (= exwm-unset 1))
          (should (= ewm-unset 1)))
      (dolist (b (list b1 b2 b3))
        (when (buffer-live-p b)
          (with-current-buffer b (setq ecef--id nil))
          (kill-buffer b))))))

(provide 'test-ecef-popups)
;;; test-ecef-popups.el ends here
