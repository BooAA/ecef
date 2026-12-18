;;; ecef_adapter.el --- Thin black-box CUJ adapter for ecef -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'json)

(defvar cuj-ecef-root (or (getenv "CUJ_ECEF_ROOT")
                         (expand-file-name "../../.." (file-name-directory (or load-file-name buffer-file-name)))))
(add-to-list 'load-path (expand-file-name "lisp" cuj-ecef-root))
(require 'ecef)
(require 'ecef-hints nil t)
(require 'ecef-scroll nil t)

;; Prompt automation hooks (used ONLY when an interactive browser-triggered prompt appears,
;; simulating a user typing the chosen answer).
(defvar cuj--yn-answer t)
(defvar cuj--yn-count 0)
(defvar cuj--read-string-answer nil)
(defvar cuj--completing-answer nil)
(defvar cuj--file-answer nil)
(defvar cuj--notifications nil)

(advice-add 'y-or-n-p :override
            (lambda (_prompt)
              (cl-incf cuj--yn-count)
              cuj--yn-answer))
(advice-add 'read-string :around
            (lambda (orig prompt &optional init hist def inh &rest rest)
              (if cuj--read-string-answer
                  cuj--read-string-answer
                (apply orig prompt init hist def inh rest))))
(advice-add 'completing-read :around
            (lambda (orig prompt collection &rest rest)
              (cond
               ((stringp cuj--completing-answer) cuj--completing-answer)
               ((eq cuj--completing-answer t)
                (cond
                 ((and (listp collection) (consp (car collection))) (caar collection))
                 ((and (listp collection) (stringp (car collection))) (car collection))
                 (t "")))
               (t (apply orig prompt collection rest)))))
(advice-add 'read-file-name :around
            (lambda (orig prompt &optional dir default mustmatch initial pred)
              (if cuj--file-answer
                  cuj--file-answer
                (funcall orig prompt dir default mustmatch initial pred))))
(advice-add 'read-file-name-multiple :around
            (lambda (orig &rest args)
              (if cuj--file-answer
                  (list cuj--file-answer)
                (apply orig args))))
(when (fboundp 'ecef--dispatch)
  (advice-add 'ecef--dispatch :before
              (lambda (type _vid _ser data)
                (when (and (boundp 'ecef--evt-notification) (= type ecef--evt-notification))
                  (push data cuj--notifications)))))

(defun cuj-adapter-engine () "ecef")

(defun cuj-adapter-buffers ()
  (seq-filter (lambda (b)
                (and (buffer-live-p b)
                     (or (eq (buffer-local-value 'major-mode b) 'ecef-mode)
                         (buffer-local-value 'ecef-page-mode b))))
              (buffer-list)))

(defun cuj-adapter-active-buf ()
  (let ((cur (window-buffer (selected-window))))
    (if (memq cur (cuj-adapter-buffers))
        cur
      (car (cuj-adapter-buffers)))))

(defun cuj-adapter--buf-rect (buf)
  (let* ((win (and buf (get-buffer-window buf 'visible)))
         (f (and win (window-frame win)))
         (fe (and f (frame-edges f 'native-edges)))
         (we (and win (window-inside-pixel-edges win))))
    (if (and fe we)
        (vector (+ (nth 0 fe) (nth 0 we))
                (+ (nth 1 fe) (nth 1 we))
                (- (nth 2 we) (nth 0 we))
                (- (nth 3 we) (nth 1 we)))
      (vector 0 0 0 0))))

(defun cuj-adapter--buf-mode-line (buf)
  (if (not (buffer-live-p buf))
      ""
    (let ((win (get-buffer-window buf 'visible)))
      (with-current-buffer buf
        (string-trim (format-mode-line mode-line-format nil win buf))))))

(defun cuj-adapter-open (url &optional new-buf)
  (let ((buf (cuj-adapter-active-buf)))
    (if (or new-buf (null buf))
        (ecef-new url)
      (unless (eq (window-buffer (selected-window)) buf)
        (switch-to-buffer buf))
      (with-current-buffer buf
        (ecef-open url))))
  t)

(defun cuj-adapter-state ()
  (let* ((buf (cuj-adapter-active-buf))
         (win (and buf (get-buffer-window buf 'visible)))
         (f (if win (window-frame win) (selected-frame)))
         (outer (or (ignore-errors (string-to-number (frame-parameter f 'outer-window-id))) 0))
         (rect (if buf (cuj-adapter--buf-rect buf) (vector 0 0 0 0)))
         (bufs (mapcar
                (lambda (b)
                  (let ((w (get-buffer-window b 'visible)))
                    (list :name (buffer-name b)
                          :title (or (buffer-local-value 'ecef--title b) "")
                          :url (or (buffer-local-value 'ecef--url b) "")
                          :visible (if w t :false)
                          :insert (if (buffer-local-value 'ecef--insert b) t :false)
                          :mode_line (cuj-adapter--buf-mode-line b)
                          :view_rect (cuj-adapter--buf-rect b))))
                (cuj-adapter-buffers))))
    (json-serialize
     (list :engine "ecef"
           :buf_count (length bufs)
           :buf_name (if buf (buffer-name buf) "")
           :title (if buf (or (buffer-local-value 'ecef--title buf) "") "")
           :url (if buf (or (buffer-local-value 'ecef--url buf) "") "")
           :insert (if (and buf (buffer-local-value 'ecef--insert buf)) t :false)
           :fullscreen (if (and buf (buffer-local-value 'ecef--fullscreen-state buf)) t :false)
           :muted (if (and buf (boundp 'ecef--muted) (buffer-local-value 'ecef--muted buf)) t :false)
           :mute_supported t
           :xid (or (and buf (buffer-local-value 'ecef--xid buf)) 0)
           :x_outer outer
           :kill_head (or (car kill-ring) "")
           :yn_count cuj--yn-count
           :notif_count (length cuj--notifications)
           :mode_line (if buf (cuj-adapter--buf-mode-line buf) "")
           :minibuffer_active (if (active-minibuffer-window) t :false)
           :echo (or (current-message) "")
           :view_rect rect
           :bufs (vconcat bufs)))))

(defvar cuj--js-done nil)
(defvar cuj--js-val nil)

(defun cuj-adapter--buf-for-title (&optional title-substr)
  "Return the matching buffer for TITLE-SUBSTR, or the active `ecef' buffer."
  (if (and (stringp title-substr) (not (string-empty-p title-substr)))
      (or (seq-find (lambda (b)
                      (string-search title-substr (or (buffer-local-value 'ecef--title b) "")))
                    (cuj-adapter-buffers))
          (cuj-adapter-active-buf))
    (cuj-adapter-active-buf)))

(defun cuj-adapter-click-at (x y &optional title-substr)
  "Send synthetic click at (X, Y) in buffer matching TITLE-SUBSTR."
  (let ((buf (cuj-adapter--buf-for-title title-substr)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when ecef--id
          (ecef--send ecef--id ecef--cmd-click
                      (list :x (float x) :y (float y)))))))
  t)

(defun cuj-adapter-eval-js-start (code &optional world title-substr)
  "Secondary DOM oracle only (never used to drive user actions)."
  (let ((buf (cuj-adapter--buf-for-title title-substr)))
    (setq cuj--js-done nil cuj--js-val nil)
    (when buf
      (let ((vid (buffer-local-value 'ecef--id buf)))
        (when vid
          (ecef--eval-js vid code
                        (lambda (val err)
                          (setq cuj--js-val (if err (list :err err) (list :val val))
                                cuj--js-done t))
                        (or world 0)))))
    t))

(defun cuj-adapter-eval-js-poll ()
  (if cuj--js-done
      (let ((v (plist-get cuj--js-val :val))
            (e (plist-get cuj--js-val :err)))
        (json-serialize (list :done t
                              :res (if (stringp v) v (format "%S" v))
                              :err (or e :null))))
    (json-serialize (list :done :false))))

(defun cuj-adapter-clear-permissions ()
  (when (fboundp 'ecef-clear-permissions)
    (ecef-clear-permissions))
  t)

(defun cuj-adapter-toggle-mute ()
  (when-let* ((buf (cuj-adapter-active-buf)))
    (with-current-buffer buf
      (when (fboundp 'ecef-toggle-mute)
        (ecef-toggle-mute))))
  t)

(defun cuj-adapter-set-download-dir (dir)
  (when (boundp 'ecef-download-directory)
    (setq ecef-download-directory dir))
  t)

(defun cuj-adapter-set-search-url (tmpl)
  (when (boundp 'ecef-search-url)
    (setq ecef-search-url tmpl))
  t)

(defun cuj-adapter-set-scale (scale)
  (when (boundp 'ecef-scale-factor)
    (setq ecef-scale-factor (float scale)))
  t)

(provide 'ecef_adapter)
;;; ecef_adapter.el ends here
