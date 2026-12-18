;;; test-init.el --- Hermetic test init & package setup -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Loaded by `emacs -Q -l tests/test-init.el' for ecef tests and `make test-deps'.
;; Keeps all downloaded Emacs packages in `ECEF_TEST_ELPA' (default:
;; `$XDG_CACHE_HOME/ecef-test-elpa', falling back to `~/.cache/ecef-test-elpa'),
;; never touching `~/.emacs.d'.  Installs missing packages on first run and
;; operates offline thereafter.

;;; Code:

(require 'cl-lib)
(require 'package)
(require 'subr-x)

(defun ecef-test--elpa-has-exwm-p (dir)
  "Return non-nil when DIR exists and contains an installed exwm-* package."
  (and dir
       (file-directory-p dir)
       (cl-some #'file-directory-p
                (directory-files dir t "\\`exwm-"))))

(defvar ecef-test-elpa-dir
  (expand-file-name
   (or (let ((d (getenv "ECEF_TEST_ELPA")))
         (and d (not (string-empty-p d)) d))
       (let ((cand (expand-file-name
                    "ecef-test-elpa"
                    (or (let ((x (getenv "XDG_CACHE_HOME")))
                          (and x (not (string-empty-p x)) x))
                        "~/.cache")))
             (home-def (expand-file-name "~/.cache/ecef-test-elpa")))
         (cond
          ((ecef-test--elpa-has-exwm-p cand) cand)
          ((ecef-test--elpa-has-exwm-p home-def) home-def)
          (t cand)))))
  "Private package directory for ecef test dependencies.")

(defconst ecef-test-required-packages
  '((xelb . "0.18")
    (exwm . "0.28"))
  "Alist of (PACKAGE . MIN-VERSION) required by EXWM test suites.")

(setq package-user-dir ecef-test-elpa-dir
      package-archives '(("gnu"    . "https://elpa.gnu.org/packages/")
                         ("nongnu" . "https://elpa.nongnu.org/nongnu/"))
      package-archive-priorities '(("gnu" . 10) ("nongnu" . 5))
      package-pinned-packages '((xelb . "gnu")
                                (exwm . "gnu"))
      package-gnupghome-dir (expand-file-name "gnupg" ecef-test-elpa-dir))

(package-initialize)

(defun ecef-test-ensure-packages (&optional packages)
  "Ensure PACKAGES (default `ecef-test-required-packages') are installed.
Offline no-op when every required package is already installed in
`package-user-dir'.  Returns `package-user-dir'."
  (let* ((specs (or packages ecef-test-required-packages))
         (missing
          (cl-loop for spec in specs
                   for pkg = (if (consp spec) (car spec) spec)
                   for min-ver = (and (consp spec) (cdr spec)
                                      (version-to-list (cdr spec)))
                   unless (package-installed-p pkg min-ver)
                   collect pkg)))
    (when missing
      (let ((had-dir (file-directory-p package-user-dir)))
        (make-directory package-user-dir t)
        (condition-case err
            (progn
              (message "[test-init] installing %S into %s" missing package-user-dir)
              (package-refresh-contents)
              (dolist (pkg missing)
                (package-install pkg)))
          (error
           (when (and (not had-dir)
                      (not (ecef-test--elpa-has-exwm-p package-user-dir)))
             (ignore-errors (delete-directory package-user-dir t)))
           (signal (car err) (cdr err))))))
    package-user-dir))

(defun ecef-test-install-deps ()
  "Batch entry point for `make test-deps'."
  (ecef-test-ensure-packages)
  (princ (format "ecef test packages ready in %s\n" package-user-dir)))

(provide 'test-init)
;;; test-init.el ends here
