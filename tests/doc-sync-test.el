;;; doc-sync-test.el --- Verify doc/ecef.texi stays in sync with lisp/*.el -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; ERT suite verifying that every public interactive command, every
;; defcustom, every public documented defvar, and every keybinding in
;; ecef's keymaps is accurately documented and indexed in doc/ecef.texi,
;; and that doc/ecef.texi does not document stale symbols or bindings.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'subr-x)

(defconst ecef-doc-sync--repo-root
  (file-name-directory
   (directory-file-name
    (file-name-directory
     (or load-file-name buffer-file-name default-directory))))
  "Root directory of the `ecef' repository.")

(add-to-list 'load-path (expand-file-name "lisp" ecef-doc-sync--repo-root))

(let ((load-prefer-newer t))
  (require 'ecef)
  (require 'ecef-caret)
  (require 'ecef-hints)
  (require 'ecef-report)
  (require 'ecef-scroll)
  (require 'ecef-player)
  (require 'ecef-selftest))

(defvar ecef-version)
(defvar ecef-page-mode-map)
(defvar ecef-caret-mode-map)
(defvar ecef-isearch-minibuffer-map)
(declare-function ecef-hints--keymap "ecef-hints" ())

(defun ecef-doc-sync--texi-file ()
  "Return the absolute path to `doc/ecef.texi'."
  (expand-file-name "doc/ecef.texi" ecef-doc-sync--repo-root))

(defun ecef-doc-sync--parse-texi ()
  "Parse `doc/ecef.texi' and return a plist of documented items.
Keys: :commands (alist of (CMD . KEYS)), :defopts, :defvars, :top-keys."
  (let ((cmds nil)
        (defopts nil)
        (defvars nil)
        (top-keys nil)
        (current-cmd nil)
        (current-keys nil))
    (with-temp-buffer
      (insert-file-contents (ecef-doc-sync--texi-file))
      (goto-char (point-min))
      (while (not (eobp))
        (let ((line (string-trim-right
                     (buffer-substring-no-properties
                      (line-beginning-position) (line-end-position)))))
          (cond
           ((string-match "\\`@deffn Command \\([^ \t]+\\)" line)
            (setq current-cmd (match-string 1 line)
                  current-keys nil))
           ((and current-cmd (string-match-p "\\`@end deffn\\'" line))
            (push (cons current-cmd (nreverse current-keys)) cmds)
            (setq current-cmd nil
                  current-keys nil))
           ((string-match "\\`@kindex \\(.+\\)\\'" line)
            (let ((k (string-trim (match-string 1 line))))
              (if current-cmd
                  (push k current-keys)
                (push k top-keys))))
           ((string-match "\\`@defopt \\([^ \t]+\\)" line)
            (push (match-string 1 line) defopts))
           ((string-match "\\`@defvar \\([^ \t]+\\)" line)
            (push (match-string 1 line) defvars))))
        (forward-line 1)))
    (list :commands (nreverse cmds)
          :defopts (nreverse defopts)
          :defvars (nreverse defvars)
          :top-keys (nreverse top-keys))))

(defun ecef-doc-sync--lisp-commands ()
  "Return sorted list of public interactive command names in `lisp/ecef*.el'."
  (let (out)
    (mapatoms
     (lambda (sym)
       (let ((file (or (symbol-file sym 'defun) "")))
         (when (and (commandp sym)
                    (string-match-p "/lisp/ecef" file)
                    (not (string-match-p "--" (symbol-name sym))))
           (push (symbol-name sym) out)))))
    (sort (delete-dups out) #'string<)))

(defun ecef-doc-sync--lisp-defcustoms ()
  "Return sorted list of `defcustom' option names in `lisp/ecef*.el'."
  (let (out)
    (mapatoms
     (lambda (sym)
       (let ((file (or (symbol-file sym 'defvar) "")))
         (when (and (custom-variable-p sym)
                    (string-match-p "/lisp/ecef" file))
           (push (symbol-name sym) out)))))
    (sort (delete-dups out) #'string<)))

(defun ecef-doc-sync--keymap-bindings (map &optional prefix)
  "Return list of (KEY-DESC . CMD-NAME) for non-remap bindings in MAP."
  (let (out)
    (map-keymap
     (lambda (ev def)
       (unless (eq ev 'remap)
         (let ((vec (if prefix
                        (vconcat prefix (vector ev))
                      (vector ev))))
           (cond
            ((keymapp def)
             (setq out (nconc out (ecef-doc-sync--keymap-bindings def vec))))
            ((and (consp def) (eq (car def) 'menu-item))
             (let ((cmd (nth 2 def)))
               (when (symbolp cmd)
                 (push (cons (key-description vec) (symbol-name cmd)) out))))
            ((symbolp def)
             (push (cons (key-description vec) (symbol-name def)) out))))))
     map)
    out))

(ert-deftest ecef-doc-sync-version ()
  "Ensure `doc/ecef.texi' uses `@value{VERSION}' matching `ecef-version'."
  (let ((texi (with-temp-buffer
                (insert-file-contents (ecef-doc-sync--texi-file))
                (buffer-string)))
        (ver-file (expand-file-name "doc/version.texi" ecef-doc-sync--repo-root)))
    (should (string-match-p "@include version\\.texi" texi))
    (should (string-match-p "@value{VERSION}" texi))
    (when (file-exists-p ver-file)
      (let ((vtxt (with-temp-buffer
                    (insert-file-contents ver-file)
                    (buffer-string))))
        (should (string-match "@set VERSION \\([^\r\n]+\\)" vtxt))
        (should (equal (string-trim (match-string 1 vtxt)) ecef-version))))))

(ert-deftest ecef-doc-sync-commands ()
  "Every public `ecef' interactive command is documented in `doc/ecef.texi' and vice versa."
  (let* ((parsed (ecef-doc-sync--parse-texi))
         (doc-cmds (mapcar #'car (plist-get parsed :commands)))
         (lisp-cmds (ecef-doc-sync--lisp-commands))
         (missing (cl-set-difference lisp-cmds doc-cmds :test #'equal))
         (stale (cl-set-difference doc-cmds lisp-cmds :test #'equal)))
    (should (equal missing nil))
    (should (equal stale nil))))

(ert-deftest ecef-doc-sync-defcustoms ()
  "Every `ecef' defcustom is documented with `@defopt' and vice versa."
  (let* ((parsed (ecef-doc-sync--parse-texi))
         (doc-opts (plist-get parsed :defopts))
         (lisp-opts (ecef-doc-sync--lisp-defcustoms))
         (missing (cl-set-difference lisp-opts doc-opts :test #'equal))
         (stale (cl-set-difference doc-opts lisp-opts :test #'equal)))
    (should (equal missing nil))
    (should (equal stale nil))))

(ert-deftest ecef-doc-sync-defvars ()
  "Every `@defvar' in `doc/ecef.texi' refers to a bound variable."
  (let* ((parsed (ecef-doc-sync--parse-texi))
         (doc-vars (plist-get parsed :defvars))
         (stale (cl-remove-if
                 (lambda (name) (boundp (intern-soft name)))
                 doc-vars)))
    (should doc-vars)
    (should (equal stale nil))))

(ert-deftest ecef-doc-sync-keymaps ()
  "Every binding in `ecef' keymaps matches `@kindex' entries in `doc/ecef.texi'."
  (let* ((parsed (ecef-doc-sync--parse-texi))
         (cmd-alist (plist-get parsed :commands))
         (top-keys (plist-get parsed :top-keys))
         (expected nil)
         (documented nil))
    ;; Page mode bindings
    (pcase-dolist (`(,k . ,cmd) (ecef-doc-sync--keymap-bindings ecef-page-mode-map))
      (cond
       ((string= cmd "digit-argument")
        (unless (member (cons "0 .. 9" "digit-argument") expected)
          (push (cons "0 .. 9" "digit-argument") expected)))
       ((string= cmd "describe-mode")
        (push (cons k "describe-mode") expected))
       (t
        (push (cons k cmd) expected))))
    ;; Caret mode bindings
    (pcase-dolist (`(,k . ,cmd) (ecef-doc-sync--keymap-bindings ecef-caret-mode-map))
      (push (cons (format "%s (caret mode)" k) cmd) expected))
    ;; Isearch minibuffer bindings
    (pcase-dolist (`(,k . ,cmd) (ecef-doc-sync--keymap-bindings ecef-isearch-minibuffer-map))
      (when (string-prefix-p "ecef-" cmd)
        (push (cons (format "%s (isearch)" k) cmd) expected)))
    ;; Hints transient keymap (special control keys + hint-char group)
    (pcase-dolist (`(,k . ,cmd) (ecef-doc-sync--keymap-bindings (ecef-hints--keymap)))
      (unless (string= cmd "ecef-hints-key")
        (push (cons (format "%s (hints)" k) cmd) expected)))
    (push (cons "@var{hint-char} (hints)" "ecef-hints-key") expected)

    ;; Collect documented (key . cmd) pairs from texi
    (pcase-dolist (`(,cmd . ,keys) cmd-alist)
      (dolist (k keys)
        (push (cons k cmd) documented)))
    (when (member "?" top-keys)
      (push (cons "?" "describe-mode") documented))
    (when (member "0 .. 9" top-keys)
      (push (cons "0 .. 9" "digit-argument") documented))

    (let ((missing (cl-set-difference expected documented :test #'equal))
          (stale (cl-set-difference documented expected :test #'equal)))
      (should (equal missing nil))
      (should (equal stale nil)))))

(provide 'doc-sync-test)
;;; doc-sync-test.el ends here
