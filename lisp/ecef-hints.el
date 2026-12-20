;;; ecef-hints.el --- Vimium-style link hints for ecef -*- lexical-binding: t; -*-

;; Copyright (C) 2020 Akira Kyle
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Copyright (C) 2026 ecef contributors

;; Author: ecef contributors
;; Version: 0.1.0
;; Package-Requires: ((emacs "32.0.50") (ecef "1.0.0"))
;; Keywords: hypermedia, web

;; This file is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published
;; by the Free Software Foundation; either version 3, or (at your
;; option) any later version.
;;
;; This file is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.
;;
;; For a full copy of the GNU General Public License
;; see <https://www.gnu.org/licenses/>.

;;; Commentary:
;; Vimium-style link hints for `ecef'.  `ecef-hints' (bound to f in
;; `ecef-mode') labels visible clickable elements in the page; typing a
;; label clicks the element, or focuses it and enters insert mode if it
;; is a text input.  Hint keys are read through a transient keymap so
;; nothing ever blocks Emacs or waits inside the process filter.

;;; Code:

(require 'ecef)

(defconst ecef-hints--dir
  (file-name-directory (or load-file-name buffer-file-name default-directory))
  "Directory containing `ecef-hints.el' and `hints.js'.")

(defcustom ecef-hints-chars "asdfghjklweio"
  "Characters used to generate link hint labels."
  :type 'string
  :group 'ecef)

(defvar ecef-hints--script nil
  "Cached contents of `hints.js'.")

(defvar ecef-hints--state nil
  "Plist describing the active hint session, or nil.
Keys: :buffer, :id, :mode, :typed, :session, and :exit.")

(defvar ecef-hints--session 0
  "Monotonically increasing hint session counter.")

(defvar-local ecef-hints--installed-id nil
  "View ID on which `hints.js' user script has been installed.")

(defun ecef-hints--load-script ()
  "Return the contents of `hints.js', loading it on first use."
  (or ecef-hints--script
      (setq ecef-hints--script
            (ecef--file-to-string (expand-file-name "hints.js" ecef-hints--dir)))))

(defun ecef-hints--install-script (view-id)
  "Register `hints.js' as a world-1 user script on VIEW-ID."
  (when (and view-id (fboundp 'ecef-module-send))
    (ecef--add-user-script view-id (ecef-hints--load-script)
                          ecef--internal-world "document_ready" nil)))

(defun ecef-hints-init (&optional view-id)
  "Ensure `hints.js' is registered for VIEW-ID (default: current buffer).
Return non-nil when VIEW-ID was newly initialized."
  (let* ((id (or view-id ecef--id))
         (buf (and id (boundp 'ecef--views) (hash-table-p ecef--views)
                   (gethash id ecef--views))))
    (when id
      (let ((already (if (buffer-live-p buf)
                         (eq (buffer-local-value 'ecef-hints--installed-id buf) id)
                       (eq ecef-hints--installed-id id))))
        (unless already
          (if (buffer-live-p buf)
              (with-current-buffer buf
                (setq ecef-hints--installed-id id))
            (setq ecef-hints--installed-id id))
          (ecef-hints--install-script id)
          t)))))

(defun ecef-hints--after-sync-scripts (view-id)
  "Re-install `hints.js' after `ecef--sync-user-scripts' clears VIEW-ID."
  (let ((buf (and view-id (boundp 'ecef--views) (hash-table-p ecef--views)
                  (gethash view-id ecef--views))))
    (when (and buf (buffer-live-p buf)
               (eq (buffer-local-value 'ecef-hints--installed-id buf) view-id))
      (ecef-hints--install-script view-id))))

(defun ecef-hints--keymap ()
  "Return the transient keymap active while hints are displayed."
  (let ((map (make-sparse-keymap)))
    (seq-doseq (c ecef-hints-chars)
      (define-key map (vector c) #'ecef-hints-key))
    (define-key map (kbd "DEL") #'ecef-hints-backspace)
    (define-key map (kbd "<backspace>") #'ecef-hints-backspace)
    (define-key map (kbd "C-g") #'ecef-hints-cancel)
    (define-key map (kbd "<escape>") #'ecef-hints-cancel)
    map))

(defun ecef-hints--prompt ()
  "Display the current hint input in the echo area."
  (let ((message-log-max nil))
    (message "Hint (C-g to cancel): %s" (plist-get ecef-hints--state :typed))))

(defun ecef-hints--finish (&optional keep-message)
  "Deactivate the transient keymap and clear `ecef-hints--state'.
When KEEP-MESSAGE is non-nil, leave the current echo-area message intact.
Return the previous state plist, or nil."
  (let ((st ecef-hints--state))
    (setq ecef-hints--state nil)
    (when st
      (unless keep-message
        (let ((message-log-max nil))
          (message nil)))
      (when (and (plist-get st :hold-focus)
                 (buffer-live-p (plist-get st :buffer)))
        (plist-put st :hold-focus nil)
        (ignore-errors
          (ecef--send (plist-get st :id) ecef--cmd-set-focus
                      (list :hold_focus :false) 0 ecef--flag-essential)))
      (when (functionp (plist-get st :exit))
        (funcall (plist-get st :exit)))
      (ecef--ewm-sync-intercept-keys)
      ;; WHY: `ecef-hints--finish' runs inside the async JS_RESULT filter, not
      ;; an interactive command, so EWM's post-command hook does not fire to
      ;; clear its transient-map menu-active latch until we refresh it.
      (when (and (fboundp 'ecef--ewm-p) (ecef--ewm-p)
                 (fboundp 'ewm-layout--on-post-command))
        (ignore-errors (ewm-layout--on-post-command))))
    st))

(defun ecef-hints--on-exit ()
  "Clear hints in the page when the transient keymap exits."
  (let ((st (ecef-hints--finish)))
    (when (and st (buffer-live-p (plist-get st :buffer)))
      (ecef--eval-js (plist-get st :id)
                    "typeof __ecefHints !== 'undefined' && __ecefHints.clear();"))))

(defun ecef-hints-cancel-for-buffer (buffer)
  "Cancel any active hint session belonging to BUFFER."
  (when (and ecef-hints--state
             (eq (plist-get ecef-hints--state :buffer) buffer))
    (ecef-hints--finish)))

(defun ecef-hints--keep-p ()
  "Return non-nil while the current command is a hint input command."
  (and ecef-hints--state
       (eq (plist-get ecef-hints--state :buffer) (current-buffer))
       (memq this-command '(ecef-hints-key ecef-hints-backspace))))

(defun ecef-hints--choose (buffer options selected)
  "Prompt for an option of a <select> in BUFFER and apply the choice.
OPTIONS is a list of plists (:label :disabled) and SELECTED is the
current option index."
  (when (buffer-live-p buffer)
    (let* ((i -1)
           (choices (delq nil
                          (mapcar (lambda (o)
                                    (setq i (1+ i))
                                    (unless (plist-get o :disabled)
                                      (cons (format "%s" (plist-get o :label)) i)))
                                  options)))
           (default (car (rassq selected choices)))
           (sel (condition-case nil
                    (completing-read (format-prompt "Select" default)
                                     choices nil t nil nil default)
                  (quit nil)))
           (index (cdr (assoc sel choices))))
      (when (buffer-live-p buffer)
        (let ((id (buffer-local-value 'ecef--id buffer)))
          (when id
            (ecef--eval-js id (format "__ecefHints.choose(%d);" (or index -1)))))))))

(defun ecef-hints--dispatch-click (view-id answer)
  "Send a trusted click to VIEW-ID if ANSWER carries viewport coordinates."
  (let ((x (plist-get answer :x))
        (y (plist-get answer :y)))
    (when (and view-id (numberp x) (numberp y))
      (ecef--send view-id ecef--cmd-click (list :x (float x) :y (float y))))))

(defun ecef-hints--act (done answer &optional view-id)
  "Perform post-activation action DONE for hint result ANSWER in VIEW-ID."
  (let ((id (or view-id ecef--id)))
    (pcase done
      ("hover"
       (let ((x (plist-get answer :x))
             (y (plist-get answer :y)))
         (when (and id (numberp x) (numberp y))
           (ecef--send id ecef--cmd-pointer-move
                      (list :x (float x) :y (float y))))))
      ("click"
       (ecef-hints--dispatch-click id answer))
      ("select"
       (run-at-time 0 nil #'ecef-hints--choose (current-buffer)
                    (plist-get answer :options) (plist-get answer :selected)))
      ("input"
       (ecef-hints--dispatch-click id answer)
       (when (eq (window-buffer (selected-window)) (current-buffer))
         (ecef-insert-mode)))
      ("new"
       (let ((href (plist-get answer :href))
             (opener (current-buffer)))
         (when (and (stringp href) (not (string-empty-p href)))
           (run-at-time 0 nil
                        (lambda ()
                          (let ((new-buf (ecef-new href)))
                            (when (and (buffer-live-p new-buf)
                                       (buffer-live-p opener))
                              (with-current-buffer new-buf
                                (setq ecef--opener opener)))))))))
      ("copy"
       (let ((href (plist-get answer :href)))
         (if (or (null href) (string-empty-p href))
             (message "Not a link")
           (kill-new href)
           (message "Copied %s" href))))
      ("nomatch"
       (message "No such hint")))))

(defun ecef-hints--callback (val err &optional session)
  "Handle `JS_RESULT' VAL (or error ERR) from a hint command.
Optional SESSION identifies the hint session that issued the call."
  (let* ((v (if (stringp val)
                (ignore-errors
                  (json-parse-string val :object-type 'plist :array-type 'list
                                     :null-object nil :false-object nil))
              val))
         (st ecef-hints--state)
         (req-session (or session (and (consp v) (plist-get v :s)))))
    (when (and st
               (eq (plist-get st :buffer) (current-buffer))
               (or (null req-session)
                   (eql req-session (plist-get st :session))))
      (cond
       ((or err (not (consp v)))
        (ecef-hints--finish)
        (message "ecef: hints unavailable%s"
                 (if (and (stringp err) (not (string-empty-p err)))
                     (format " (%s)" err)
                   "")))
       ((plist-get v :done)
        ;; WHY: Dispatch the hint action (e.g. ECEF_CMD_CLICK) BEFORE
        ;; releasing `:hold_focus' in `ecef-hints--finish'; FIFO IPC ordering
        ;; guarantees the click lands before any deferred Wayland blur fires.
        (let ((id (plist-get st :id)))
          (ecef-hints--act (plist-get v :done) v id)
          (ecef-hints--finish t)))
       ((and (numberp (plist-get v :n)) (> (plist-get v :n) 0))
        (unless (plist-get st :exit)
          ;; Hold Chromium focus while the transient keymap is active so EWM's
          ;; `ewm-layout--reading-key-p' deactivation does not fire window.blur
          ;; and dismiss blur-sensitive dropdown menus before the hint click.
          (when (buffer-live-p (plist-get st :buffer))
            (plist-put st :hold-focus t)
            (ignore-errors
              (ecef--send (plist-get st :id) ecef--cmd-set-focus
                          (list :hold_focus t) 0 ecef--flag-essential)))
          (plist-put st :exit
                     (set-transient-map (plist-get st :map)
                                        #'ecef-hints--keep-p
                                        #'ecef-hints--on-exit))
          (ecef--ewm-sync-intercept-keys))
        (ecef-hints--prompt))
       (t
        (ecef-hints--finish)
        (message (if (memq (plist-get st :mode) '(click hover))
                     "No hints"
                   "No links")))))))

(defun ecef-hints--send (typed)
  "Filter displayed hints to those starting with TYPED."
  (let ((st ecef-hints--state))
    (when st
      (let ((session (plist-get st :session)))
        (setq ecef-hints--state (plist-put st :typed typed))
        (ecef--eval-js
         (plist-get st :id)
         (format "(typeof __ecefHints !== 'undefined' && __ecefHints ? __ecefHints.update(%S, %d) : null);"
                 typed session)
         (lambda (val err)
           (ecef-hints--callback val err session)))))))

(defun ecef-hints-key ()
  "Append the last typed hint character to the current hint filter."
  (interactive)
  (when (and ecef-hints--state (characterp last-command-event))
    (ecef-hints--send (concat (plist-get ecef-hints--state :typed)
                             (string last-command-event)))))

(defun ecef-hints-backspace ()
  "Delete the last typed hint character, or cancel if none."
  (interactive)
  (let ((typed (plist-get ecef-hints--state :typed)))
    (if (or (null typed) (string-empty-p typed))
        (ecef-hints-cancel)
      (ecef-hints--send (substring typed 0 -1)))))

(defun ecef-hints-cancel ()
  "Cancel link hints and remove overlays from the page."
  (interactive)
  (ecef-hints--on-exit))

(defun ecef-hints--start (mode &optional view-id)
  "Start a link-hint session in MODE (`click', `new', `copy', `hover').
Optional VIEW-ID defaults to the current buffer's view."
  (let ((id (or view-id ecef--id)))
    (unless id
      (user-error "No ecef view in this buffer"))
    (when ecef-hints--state
      (ecef-hints--on-exit))
    (when (and (eq id ecef--id) ecef--insert)
      (ecef--set-buffer-focus (current-buffer) nil))
    (let* ((session (setq ecef-hints--session (1+ ecef-hints--session)))
           (newly (ecef-hints-init id))
           (call (format "(typeof __ecefHints !== 'undefined' && __ecefHints ? __ecefHints.init(%S, '%s', %d) : null);"
                         ecef-hints-chars mode session))
           (code (if newly
                     (concat "if (typeof __ecefHints === 'undefined') {\n"
                             (ecef-hints--load-script) "\n}\n" call)
                   call))
           (map (ecef-hints--keymap)))
      (setq ecef-hints--state
            (list :buffer (current-buffer)
                  :id id
                  :mode mode
                  :typed ""
                  :session session
                  :map map
                  :exit nil))
      (ecef--eval-js id code
                    (lambda (val err)
                      (ecef-hints--callback val err session))))))

;;;###autoload
(defun ecef-hints (&optional view-id)
  "Show link hints in VIEW-ID; typing a label activates its element."
  (interactive)
  (ecef-hints--start 'click view-id))

;;;###autoload
(defun ecef-hints-new-buffer (&optional view-id)
  "Show link hints in VIEW-ID; typing a label opens it in a new buffer."
  (interactive)
  (ecef-hints--start 'new view-id))

;;;###autoload
(defun ecef-hints-copy-link (&optional view-id)
  "Show link hints in VIEW-ID; typing a label copies its URL."
  (interactive)
  (ecef-hints--start 'copy view-id))

;;;###autoload
(defun ecef-hints-hover (&optional view-id)
  "Show link hints in VIEW-ID; typing a label hovers its element.
Dispatches pointer and mouse enter, over, and move events without
clicking so hover-only menus and tooltips can be opened by keyboard."
  (interactive)
  (ecef-hints--start 'hover view-id))

(when (fboundp 'ecef--sync-user-scripts)
  (advice-add 'ecef--sync-user-scripts :after #'ecef-hints--after-sync-scripts))

(provide 'ecef-hints)
;;; ecef-hints.el ends here
