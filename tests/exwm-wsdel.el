;;; exwm-wsdel.el --- X focus stays on page across EXWM workspace switch & delete -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; EXWM workspace-deletion regression tests:
;; Verifies X11 input focus remains on a selected EXWM char-mode browser page
;; after switching away/back across workspaces and deleting an extra workspace,
;; even with a 50ms busy stall past EXWM's 10ms focus debounce.

;;; Code:

(require 'ecef-test-lib)

(defvar exwm--id)
(defvar exwm--input-mode)
(defvar exwm-workspace--list)
(declare-function exwm-wm-mode "exwm" (&optional arg))
(declare-function exwm-workspace-switch "exwm-workspace" (frame-or-index &optional force))
(declare-function exwm-workspace-add "exwm-workspace" (&optional index))
(declare-function exwm-workspace-delete "exwm-workspace" (&optional frame-or-index))

(defvar ecef-test-wsd-dir
  (file-name-as-directory (expand-file-name "exwm-wsdel" ecef-test-out-dir)))
(make-directory ecef-test-wsd-dir t)

(with-temp-file (expand-file-name "w1.html" ecef-test-wsd-dir)
  (insert "<!doctype html><html><head><title>WSD-W1</title></head><body><input id='q' autofocus></body></html>"))

(defun ecef-test-wsd--load-exwm ()
  "Load EXWM from cached ELPA directory; return non-nil on success."
  (dolist (elpa (delq nil (list (getenv "ECEF_TEST_ELPA")
                                (expand-file-name "~/.cache/ecef-test-elpa"))))
    (when (file-directory-p elpa)
      (dolist (d (directory-files elpa t "\\`\\(xelb\\|exwm\\)-"))
        (when (file-directory-p d)
          (add-to-list 'load-path d)))))
  (require 'exwm nil t))

(defun ecef-test-wsd--paired-buf (vid)
  "Return the paired `exwm-mode' buffer for view VID, or nil."
  (let ((b (gethash vid ecef--views)))
    (and (buffer-live-p b)
         (with-current-buffer b
           (and (derived-mode-p 'exwm-mode)
                (bound-and-true-p ecef-page-mode)
                (integerp (bound-and-true-p exwm--id))))
         b)))

(defun ecef-test-wsd--focus-raw ()
  "Return the currently focused X11 window ID as an integer, or nil."
  (let ((s (string-trim (ecef-test-call "xdotool" "getwindowfocus" "-f"))))
    (and (string-match-p "\\`[0-9]+\\'" s) (string-to-number s))))

(defun ecef-test-wsd--focus-in-p (vxid)
  "Return non-nil if current X11 focus is VXID or a descendant window of VXID."
  (let ((xf (ecef-test-wsd--focus-raw)))
    (and (integerp xf) (integerp vxid) (> xf 0)
         (or (eql xf vxid)
             (and (string-match-p
                   (format "\\b0x%x\\b" xf)
                   (ecef-test-call "xwininfo" "-tree" "-id" (format "0x%x" vxid)))
                  t)))))

(defun ecef-test-wsd--busy ()
  "Block 50ms without running timers or process filters."
  (call-process "sleep" nil nil nil "0.05"))

(ecef-test-deftest
  (if (not (ecef-test-wsd--load-exwm))
      (ecef-test-skip "exwm-wsdel" "EXWM not installed")
    (when (fboundp 'exwm-wm-mode)
      (exwm-wm-mode 1))
    (setq ecef-embed-mode 'toplevel)
    (let* ((srv (ecef-test-http-start ecef-test-wsd-dir))
           (url (format "http://127.0.0.1:%d/w1.html" (cdr srv)))
           (scratch (get-buffer-create "*scratch*"))
           (st (ecef-new url))
           (vid (buffer-local-value 'ecef--id st))
           (b1 (ecef-test-await (ecef-test-wsd--paired-buf vid) 20))
           (iters (string-to-number (or (getenv "ECEF_TEST_WSD_ITERS") "6")))
           (sw-fails 0)
           (del-fails 0)
           (last nil))
      (if (not (buffer-live-p b1))
          (ecef-test-report "exwm-wsdel-pair" nil "EXWM buffer did not pair")
        (ecef-test-await (equal (buffer-local-value 'ecef--title b1) "WSD-W1") 15)
        (while (< (length exwm-workspace--list) 2)
          (exwm-workspace-add))
        (delete-other-windows)
        (exwm-workspace-switch 0)
        (switch-to-buffer b1)
        (with-current-buffer b1 (ecef-insert-mode))
        (ecef-test-await (eq (buffer-local-value 'exwm--input-mode b1) 'char-mode) 3)
        (dotimes (i iters)
          ;; Switch to ws 1, then back to ws 0 with a 50ms busy stall.
          (exwm-workspace-switch 1)
          (switch-to-buffer scratch)
          (ecef-test-sleep 0.15)
          (exwm-workspace-switch 0)
          (ecef-test-wsd--busy)
          (ecef-test-sleep 0.1)
          (let ((xid (buffer-local-value 'exwm--id b1)))
            (unless (ecef-test-await (ecef-test-wsd--focus-in-p xid) 1.5)
              (cl-incf sw-fails)
              (setq last (format "switch iter=%d want=0x%x got=0x%x"
                                 i xid (or (ecef-test-wsd--focus-raw) 0)))))
          ;; Add ws 2, switch to ws 2, switch back to ws 0 and delete ws 2.
          (while (< (length exwm-workspace--list) 3)
            (exwm-workspace-add))
          (ecef-test-await (= (length exwm-workspace--list) 3) 3)
          (exwm-workspace-switch 2)
          (switch-to-buffer scratch)
          (ecef-test-sleep 0.15)
          (exwm-workspace-switch 0)
          (exwm-workspace-delete 2)
          (ecef-test-wsd--busy)
          (ecef-test-sleep 0.1)
          (let ((xid (buffer-local-value 'exwm--id b1)))
            (unless (ecef-test-await (ecef-test-wsd--focus-in-p xid) 1.5)
              (cl-incf del-fails)
              (setq last (format "delete iter=%d want=0x%x got=0x%x"
                                 i xid (or (ecef-test-wsd--focus-raw) 0))))))
        (ecef-test-report "exwm-ws-switch-keeps-page-focus"
                         (and (= sw-fails 0) (= del-fails 0))
                         (format "iters=%d switch-fails=%d delete-fails=%d mode=%S last=%s"
                                 iters sw-fails del-fails
                                 (buffer-local-value 'exwm--input-mode b1) last))))))

;;; exwm-wsdel.el ends here
