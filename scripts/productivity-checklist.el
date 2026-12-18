;;; productivity-checklist.el --- Interactive user-run authenticated productivity checklist  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Manual authenticated smoke checklist for real productivity accounts:
;;   M-x ecef-productivity-checklist
;; or:
;;   emacs -L lisp -l scripts/productivity-checklist.el -f ecef-productivity-checklist
;;
;; Privacy & hygiene:
;; - Never runs automatically in CI or release gates.
;; - Never reads, prompts for, or stores credentials, cookies, or URL query
;;   strings (`ecef-bug-report' is always invoked with `keep-query' = nil).

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'ecef)
(require 'ecef-report)

(defvar ecef-productivity-checklist-items
  '((:id "calendar"
     :title "Google Calendar"
     :url "https://calendar.google.com"
     :steps "Create an event, drag to another slot, resize duration, delete event, reload to verify persistence.")
    (:id "docs"
     :title "Google Docs (fcitx5-chewing)"
     :url "https://docs.google.com"
     :steps "Type Zhuyin (你好世界), verify candidate popup tracks caret, test Ctrl+B/I/U/Z/Y, paste styled HTML & PNG, File -> Print -> Save PDF.")
    (:id "sheets"
     :title "Google Sheets"
     :url "https://sheets.google.com"
     :steps "Enter numbers + =SUM(A1:A3), navigate with Tab/Enter, copy/paste cell range, File -> Download -> .xlsx.")
    (:id "slides"
     :title "Google Slides"
     :url "https://slides.google.com"
     :steps "Enter Slideshow fullscreen, advance slides with arrows, exit with Esc, verify Emacs focus returns cleanly.")
    (:id "drive"
     :title "Google Drive"
     :url "https://drive.google.com"
     :steps "Upload a local file via chooser and drag-and-drop, download it back and verify it opens cleanly.")
    (:id "meet"
     :title "Google Meet"
     :url "https://meet.google.com"
     :steps "Join a test meeting, check camera/mic meter, share a single window, switch Emacs buffer while sharing (share stays live), leave call."))
  "Default authenticated productivity smoke checklist items.")

(defvar-local ecef-checklist--state nil
  "Vector of plists (:id :title :url :steps :status :note) for checklist buffer.")

(defun ecef-checklist--current-index ()
  "Return the 0-based checklist item index at point, or nil."
  (get-text-property (point) 'ecef-checklist-idx))

(defun ecef-checklist--status-label (st)
  "Return formatted status label for symbol ST."
  (pcase st
    ('pass "[PASS]")
    ('fail "[FAIL]")
    ('skip "[SKIP]")
    (_     "[TODO]")))

(defun ecef-checklist--render ()
  "Re-render `*ecef-productivity-checklist*' preserving point line."
  (let ((inhibit-read-only t)
        (line (line-number-at-pos)))
    (erase-buffer)
    (insert "ECEF Authenticated Productivity Checklist\n")
    (insert "Keys: [o] open URL   [p] PASS   [f] FAIL   [s] SKIP   [n] note   [r] report via M-x ecef-bug-report   [q] quit\n")
    (insert "Privacy: never stores credentials, cookies, or URL query parameters.\n\n")
    (dotimes (i (length ecef-checklist--state))
      (let* ((item (aref ecef-checklist--state i))
             (beg (point)))
        (insert (format "%d. %-6s %s (%s)\n"
                        (1+ i)
                        (ecef-checklist--status-label (plist-get item :status))
                        (plist-get item :title)
                        (plist-get item :url)))
        (insert (format "   Check: %s\n" (plist-get item :steps)))
        (when-let* ((note (plist-get item :note))
                    ((not (string-empty-p note))))
          (insert (format "   Note:  %s\n" note)))
        (insert "\n")
        (put-text-property beg (point) 'ecef-checklist-idx i)))
    (goto-char (point-min))
    (forward-line (1- line))))

(defun ecef-checklist--require-item ()
  "Return (IDX . ITEM) at point, or signal a user-error."
  (let ((idx (ecef-checklist--current-index)))
    (unless (integerp idx)
      (user-error "Move point onto a checklist item first"))
    (cons idx (aref ecef-checklist--state idx))))

(defun ecef-checklist-open-url ()
  "Open the current checklist item's base URL in `ecef'."
  (interactive)
  (pcase-let ((`(,_idx . ,item) (ecef-checklist--require-item)))
    (ecef-new (plist-get item :url))))

(defun ecef-checklist--set-status (status)
  "Mark the current checklist item with STATUS."
  (pcase-let ((`(,idx . ,item) (ecef-checklist--require-item)))
    (plist-put item :status status)
    (aset ecef-checklist--state idx item)
    (ecef-checklist--render)))

(defun ecef-checklist-mark-pass ()
  "Mark the current checklist item as PASS."
  (interactive)
  (ecef-checklist--set-status 'pass))

(defun ecef-checklist-mark-fail ()
  "Mark the current checklist item as FAIL."
  (interactive)
  (ecef-checklist--set-status 'fail))

(defun ecef-checklist-mark-skip ()
  "Mark the current checklist item as SKIP."
  (interactive)
  (ecef-checklist--set-status 'skip))

(defun ecef-checklist-add-note ()
  "Attach or update a note on the current checklist item."
  (interactive)
  (pcase-let ((`(,idx . ,item) (ecef-checklist--require-item)))
    (let ((note (read-string (format "Note for %s: " (plist-get item :title))
                             (or (plist-get item :note) ""))))
      (plist-put item :note (string-trim note))
      (aset ecef-checklist--state idx item)
      (ecef-checklist--render))))

(defun ecef-checklist--format-markdown ()
  "Return sanitized Markdown summary of the checklist state."
  (let ((lines (list "# ecef Authenticated Productivity Checklist\n\n"
                     "| Item | Status | Notes |\n"
                     "|---|---|---|\n")))
    (dotimes (i (length ecef-checklist--state))
      (let* ((item (aref ecef-checklist--state i))
             (title (plist-get item :title))
             (st (ecef-checklist--status-label (plist-get item :status)))
             (note (replace-regexp-in-string
                    "|" "/" (or (plist-get item :note) ""))))
        (push (format "| %s | %s | %s |\n" title st note) lines)))
    (apply #'concat (nreverse lines))))

(defun ecef-checklist--summary-line ()
  "Return a single-line pass/fail/skip summary for `ecef-bug-report'."
  (let ((pass 0) (fail 0) (skip 0) (todo 0))
    (dotimes (i (length ecef-checklist--state))
      (pcase (plist-get (aref ecef-checklist--state i) :status)
        ('pass (cl-incf pass))
        ('fail (cl-incf fail))
        ('skip (cl-incf skip))
        (_     (cl-incf todo))))
    (format "Productivity checklist: %d pass, %d fail, %d skip, %d todo"
            pass fail skip todo)))

(defun ecef-checklist-report ()
  "Export sanitized checklist summary via `M-x ecef-bug-report' (keep-query = nil)."
  (interactive)
  (let* ((md (ecef-checklist--format-markdown))
         (summary (ecef-checklist--summary-line))
         ;; Explicitly pass nil for KEEP-QUERY so no URL query strings leak.
         (archive (ecef-bug-report summary nil))
         (report-dir (and (stringp archive)
                          (string-remove-suffix ".tar.gz" archive))))
    (when (and report-dir (file-directory-p report-dir))
      (with-temp-file (expand-file-name "productivity-checklist.md" report-dir)
        (insert md)))
    (message "Checklist exported into %s (%s)" report-dir summary)))

(defvar-keymap ecef-productivity-checklist-mode-map
  :parent special-mode-map
  "o" #'ecef-checklist-open-url
  "p" #'ecef-checklist-mark-pass
  "f" #'ecef-checklist-mark-fail
  "s" #'ecef-checklist-mark-skip
  "n" #'ecef-checklist-add-note
  "r" #'ecef-checklist-report)

(define-derived-mode ecef-productivity-checklist-mode special-mode "ECEF-Checklist"
  "Major mode for the interactive authenticated productivity checklist."
  (setq-local truncate-lines nil))

;;;###autoload
(defun ecef-productivity-checklist ()
  "Open the interactive authenticated productivity smoke checklist."
  (interactive)
  (let ((buf (get-buffer-create "*ecef-productivity-checklist*")))
    (with-current-buffer buf
      (ecef-productivity-checklist-mode)
      (unless ecef-checklist--state
        (setq ecef-checklist--state
              (vconcat (mapcar #'copy-sequence ecef-productivity-checklist-items))))
      (ecef-checklist--render))
    (pop-to-buffer buf)))

(provide 'productivity-checklist)
;;; productivity-checklist.el ends here
