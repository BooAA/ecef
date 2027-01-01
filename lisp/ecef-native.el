;;; ecef-native.el --- Download and install ecef's native bundle -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ecef contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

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
;; When ecef is installed as a Lisp package (`package-vc-install',
;; `use-package' :vc, or an ELPA tarball) the package contains no
;; compiled code.  The compiled parts -- `ecef-module.so', `ecef-host',
;; `ecef-helper' and the CEF runtime -- ship as a separate release
;; asset, the native bundle `ecef-native-vX.Y.Z-linux-x86_64.tar.gz'.
;;
;; The bundle holds a single top-level `build/' directory laid out
;; exactly like `build/' in the full release tarball, plus
;; `build/BUILD-MANIFEST' and `build/SHA256SUMS'.  It is installed
;; inside the package directory, so the existing `ecef-module-file' and
;; `ecef-host-program' lookup finds it with no extra configuration.
;;
;; The first `M-x ecef' without a matching bundle asks before
;; downloading.  The download runs in a subprocess (Emacs never
;; blocks), must match the SHA-256 pinned in this file at release time,
;; is unpacked into a temporary directory inside the package directory,
;; checked against its own SHA256SUMS, and only then renamed into place.
;;
;; Source builds and full-tarball installs have no `build/BUILD-MANIFEST'
;; and are never offered a download.

;;; Code:

(require 'subr-x)
(require 'url-parse)

(defvar ecef-version)
(defvar ecef--dir)
(defvar ecef-module-file)
(defvar ecef-host-program)
(defvar url-proxy-services)
(defvar url-http-end-of-headers)
(defvar url-http-response-status)
(defvar url-redirect-buffer)
(defvar package-user-dir)
(declare-function url-retrieve "url"
                  (url callback &optional cbargs silent inhibit-cookies))

;;;; Release pin

;; WHY: the checksum lives in the Lisp package, not next to the download.
;; A `.sha256' file served by the same mirror as the bundle proves
;; nothing if the mirror is compromised; a value inside the tagged Lisp
;; does.  The release process (docs/agents/release-process.md) builds the
;; bundle, then commits these values together with ecef.el's `Version:'
;; header, then tags that commit, so the tag and package-vc's
;; :last-release both resolve to pinned Lisp.  A pin for another version
;; than `ecef-version' is ignored, so revisions between releases never
;; download anything.
(defconst ecef-native-pin
  (list :version "1.7.0"
        :sha256 "b25e7c3e8f24010b49b671e8bd6a8618ddc01d05352640b8a56402d8c405dbe9"
        :size 179414557
        :unpacked-size 411573454)
  "Native bundle pinned at release time.
A plist with :version (must equal `ecef-version'), :sha256 (hex
digest of the bundle tarball), :size (tarball size in bytes) and
:unpacked-size (installed size in bytes).")

;;;; Customization

(defcustom ecef-native-download-url
  "https://github.com/BooAA/ecef/releases/download"
  "Base URL from which the native bundle is downloaded.
The bundle for version V is fetched from
BASE/vV/ecef-native-vV-linux-x86_64.tar.gz, the layout of GitHub
release assets.  Point this at a mirror (an https://, http:// or
file:// URL) that uses the same layout.  Every download must match
the checksum pinned in `ecef-native-pin', so a mirror cannot
substitute different binaries."
  :type 'string
  :group 'ecef)

;;;; Internal state

(defvar ecef-native--job nil
  "Plist describing the native bundle install in progress, or nil.")

(defvar ecef-native--last-result nil
  "Outcome of the last install: `ok', or (error . MESSAGE).")

(defconst ecef-native--progress-interval 0.5
  "Seconds between download progress messages.")

(defconst ecef-native--stale-seconds 3600
  "Age after which leftover temporary install directories are deleted.")

;;;; Layout

(defun ecef-native--bundle-file-name (version)
  "Return the native bundle tarball name for VERSION."
  (format "ecef-native-v%s-linux-x86_64.tar.gz" version))

(defun ecef-native--url ()
  "Return the download URL of the native bundle for this ecef version."
  (format "%s/v%s/%s"
          (string-trim-right ecef-native-download-url "/+")
          ecef-version
          (ecef-native--bundle-file-name ecef-version)))

(defun ecef-native--root ()
  "Return the package root directory the bundle's `build/' belongs in.
That is the parent of `ecef--dir' when the Lisp files live in a
`lisp/' subdirectory (git checkout, `package-vc', full tarball),
otherwise `ecef--dir' itself (ELPA package)."
  (let ((dir (file-name-as-directory ecef--dir)))
    (if (equal (file-name-nondirectory (directory-file-name dir)) "lisp")
        (file-name-directory (directory-file-name dir))
      dir)))

(defun ecef-native--read-manifest (file)
  "Return the header of BUILD-MANIFEST FILE as an alist, or nil.
Only the leading \"key: value\" lines are read."
  (when (file-readable-p file)
    (with-temp-buffer
      (insert-file-contents file nil 0 65536)
      (let (alist)
        (goto-char (point-min))
        (while (looking-at "\\([a-z0-9_]+\\): \\(.*\\)$")
          (push (cons (match-string 1) (match-string 2)) alist)
          (forward-line 1))
        (nreverse alist)))))

(defun ecef-native--bundle-version (build-dir)
  "Return the native bundle version installed in BUILD-DIR, or nil.
Nil means BUILD-DIR is not a native bundle (a source build or a
full tarball)."
  (let ((m (ecef-native--read-manifest
            (expand-file-name "BUILD-MANIFEST" build-dir))))
    (when (equal (cdr (assoc "bundle_name" m)) "ecef-native")
      (let ((v (cdr (assoc "bundle_version" m))))
        (and v (string-match "\\`v?\\([^+ ]+\\)" v) (match-string 1 v))))))

(defun ecef-native--host-build-dir ()
  "Return the `build/' directory containing `ecef-host-program', or nil."
  (when (stringp ecef-host-program)
    (file-name-directory
     (directory-file-name
      (file-name-directory (expand-file-name ecef-host-program))))))

(defun ecef-native--package-dir-p (dir)
  "Return non-nil if DIR lies under the package installation directory."
  (let ((pkgs (if (boundp 'package-user-dir)
                  package-user-dir
                (locate-user-emacs-file "elpa"))))
    (and (stringp pkgs) (file-directory-p pkgs)
         (file-in-directory-p dir pkgs))))

(defun ecef-native--source-tree-p (root)
  "Return non-nil if ROOT is a source checkout or unpacked full tarball.
Both carry CMakeLists.txt; a `package-vc' clone does too, but lives
under `package-user-dir'."
  (and (file-exists-p (expand-file-name "CMakeLists.txt" root))
       (not (ecef-native--package-dir-p root))))

(defun ecef-native-status ()
  "Return the state of ecef's native code as a list (STATE . DETAILS).
STATE is one of:
  `external'  binaries from a source build or full tarball are present;
  `ok'        the native bundle matching `ecef-version' is installed;
  `mismatch'  a native bundle for another version is installed
              (DETAILS is its version);
  `unbuilt'   binaries are missing from a source tree;
  `missing'   binaries are missing from a package install."
  (if (and (stringp ecef-module-file) (file-exists-p ecef-module-file)
           (stringp ecef-host-program) (file-executable-p ecef-host-program))
      (let ((v (ecef-native--bundle-version (ecef-native--host-build-dir))))
        (cond ((null v) '(external))
              ((equal v ecef-version) (list 'ok v))
              (t (list 'mismatch v))))
    (if (ecef-native--source-tree-p (ecef-native--root))
        '(unbuilt)
      '(missing))))

(defun ecef-native--pin-valid-p ()
  "Return non-nil if `ecef-native-pin' describes this ecef version."
  (and (equal (plist-get ecef-native-pin :version) ecef-version)
       (stringp (plist-get ecef-native-pin :sha256))))

(defun ecef-native--size-string (bytes)
  "Return BYTES as a human-readable size, or nil."
  (and (integerp bytes) (file-size-human-readable bytes 'si " " "B")))

(defun ecef-native--prompt (status)
  "Return the y/n download prompt for STATUS."
  (let* ((dl (ecef-native--size-string (plist-get ecef-native-pin :size)))
         (disk (ecef-native--size-string
                (plist-get ecef-native-pin :unpacked-size)))
         (sizes (string-join
                 (delq nil (list (and dl (concat dl " download"))
                                 (and disk (concat disk " on disk"))))
                 ", ")))
    (if (eq (car status) 'mismatch)
        (format "ecef v%s needs native bundle v%s (installed: v%s%s).  Download it? "
                ecef-version ecef-version (cadr status)
                (if (string-empty-p sizes) "" (concat "; " sizes)))
      (format "ecef needs its native bundle v%s%s.  Download now? "
              ecef-version
              (if (string-empty-p sizes) "" (format " (%s)" sizes))))))

;;;; Entry point used by `ecef-new'

(defun ecef-native-ensure (continuation)
  "Return non-nil if ecef's native code is ready to start.
Otherwise offer to install the native bundle and return nil; after a
successful install, call CONTINUATION with no arguments.  Signal a
`user-error' when nothing can be installed."
  (or (featurep 'ecef-module)
      (let ((status (ecef-native-status)))
        (pcase (car status)
          ((or 'external 'ok) t)
          ('unbuilt
           (user-error "ecef: Native module not found (%s); run `make' in %s, or M-x ecef-install-native"
                       ecef-module-file (ecef-native--root)))
          (_
           (cond
            (ecef-native--job
             (when continuation
               (plist-put ecef-native--job :continuations
                          (append (plist-get ecef-native--job :continuations)
                                  (list continuation))))
             (message "ecef: native bundle install in progress")
             nil)
            ((not (ecef-native--pin-valid-p))
             (user-error "ecef: Native bundle v%s is not installed, and this revision pins no bundle (install a release tag such as v%s, build with `make', or use M-x ecef-install-native-from-file)"
                         ecef-version ecef-version))
            (noninteractive
             (user-error "ecef: Native bundle v%s is not installed; run M-x ecef-install-native"
                         ecef-version))
            ((y-or-n-p (ecef-native--prompt status))
             ;; Another command may have started an install while the
             ;; prompt was waiting; join it instead of starting a second.
             (if ecef-native--job
                 (ecef-native-ensure continuation)
               (ecef-native--start (list :url (ecef-native--url))
                                   (and continuation (list continuation))))
             nil)
            (t
             (user-error "ecef: Native bundle not installed; M-x ecef-install-native installs it"))))))))

;;;; Commands

;;;###autoload
(defun ecef-install-native (&optional force)
  "Download, verify and install the native bundle for this ecef version.
The download runs in the background.  With prefix argument FORCE,
reinstall even if the matching bundle is already installed."
  (interactive "P")
  (require 'ecef)
  (let ((status (ecef-native-status)))
    (cond
     (ecef-native--job
      (user-error "ecef: Native bundle install already in progress"))
     ((not (ecef-native--pin-valid-p))
      (user-error "ecef: This revision pins no native bundle (install a release tag such as v%s, build with `make', or use M-x ecef-install-native-from-file)"
                  ecef-version))
     ((and (eq (car status) 'ok) (not force))
      (message "ecef: native bundle v%s is already installed" ecef-version))
     (t
      (ecef-native--start (list :url (ecef-native--url)) nil)))))

;;;###autoload
(defun ecef-install-native-from-file (file)
  "Install the native bundle from tarball FILE, for offline machines.
FILE must be the bundle matching this ecef version.  When this
version pins a checksum, FILE must match it."
  (interactive
   (list (read-file-name "Native bundle tarball: " nil nil t nil
                         (lambda (f)
                           (or (file-directory-p f)
                               (string-match-p "\\.tar\\.gz\\'" f))))))
  (require 'ecef)
  (when ecef-native--job
    (user-error "ecef: Native bundle install already in progress"))
  (setq file (expand-file-name file))
  (unless (file-regular-p file)
    (user-error "ecef: No such file: %s" file))
  (ecef-native--start (list :file file) nil))

;;;###autoload
(defun ecef-native-info ()
  "Show which native code ecef uses and whether it matches the Lisp.
Return the report as a string."
  (interactive)
  (require 'ecef)
  (let* ((status (ecef-native-status))
         (pin ecef-native-pin)
         (report
          (concat
           (format "ecef Lisp version:  %s (%s)\n" ecef-version ecef--dir)
           (format "Native code:        %s\n"
                   (pcase (car status)
                     ('external "source build or full tarball (never downloaded)")
                     ('ok (format "native bundle v%s (matches)" (cadr status)))
                     ('mismatch (format "native bundle v%s (MISMATCH: needs v%s)"
                                        (cadr status) ecef-version))
                     ('unbuilt "not built (source tree: run `make')")
                     ('missing "not installed (M-x ecef-install-native)")))
           (format "Module:             %s%s\n" ecef-module-file
                   (if (and (stringp ecef-module-file)
                            (file-exists-p ecef-module-file))
                       "" " [missing]"))
           (format "Host:               %s%s\n" ecef-host-program
                   (if (and (stringp ecef-host-program)
                            (file-executable-p ecef-host-program))
                       "" " [missing]"))
           (format "Bundle directory:   %s\n"
                   (expand-file-name "build" (ecef-native--root)))
           (if (ecef-native--pin-valid-p)
               (format "Pinned bundle:      %s\n  sha256 %s%s\n"
                       (ecef-native--bundle-file-name ecef-version)
                       (plist-get pin :sha256)
                       (let ((s (ecef-native--size-string
                                 (plist-get pin :size))))
                         (if s (format ", %s" s) "")))
             "Pinned bundle:      none (development version)\n")
           (format "Download URL:       %s\n" (ecef-native--url))
           (if ecef-native--job
               (format "Install:            in progress (%s)\n"
                       (plist-get ecef-native--job :phase))
             ""))))
    (when (called-interactively-p 'interactive)
      (with-help-window "*ecef-native*"
        (princ report)))
    report))

;;;; Installer

(defun ecef-native--message (fmt &rest args)
  "Show a progress message FMT with ARGS without logging it."
  (let ((message-log-max nil))
    (apply #'message fmt args)))

(defun ecef-native--cleanup ()
  "Stop the running install and delete its temporary files."
  (when-let* ((job ecef-native--job))
    (setq ecef-native--job nil)
    (remove-hook 'kill-emacs-hook #'ecef-native--cleanup)
    (when-let* ((timer (plist-get job :timer)))
      (cancel-timer timer))
    (when-let* ((proc (plist-get job :proc)))
      (when (process-live-p proc)
        (delete-process proc)))
    (ecef-native--kill-url-buffers (plist-get job :url-buffer))
    (when-let* ((tmp (plist-get job :tmpdir)))
      (when (file-directory-p tmp)
        (delete-directory tmp t)))))

(defun ecef-native--fail (fmt &rest args)
  "Abort the running install with the error FMT formatted with ARGS."
  (let ((msg (apply #'format fmt args)))
    (ecef-native--cleanup)
    (setq ecef-native--last-result (cons 'error msg))
    (message "ecef: native bundle not installed: %s" msg)))

(defmacro ecef-native--guard (&rest body)
  "Run BODY, turning any error into an install failure."
  (declare (indent 0) (debug t))
  `(condition-case err
       (progn ,@body)
     (error (ecef-native--fail "%s" (error-message-string err)))))

(defun ecef-native--delete-stale (root)
  "Delete temporary install directories in ROOT left by crashed sessions."
  (dolist (dir (directory-files root t "\\`\\.ecef-native-" t))
    (when (and (file-directory-p dir)
               (> (float-time (time-since
                               (file-attribute-modification-time
                                (file-attributes dir))))
                  ecef-native--stale-seconds))
      (ignore-errors (delete-directory dir t)))))

(defun ecef-native--start (source continuations)
  "Start installing the native bundle from SOURCE.
SOURCE is (:url URL) or (:file FILE).  CONTINUATIONS are called
with no arguments after a successful install."
  (when ecef-native--job
    (user-error "ecef: Native bundle install already in progress"))
  (let ((root (ecef-native--root)))
    (dolist (prog '("tar" "sha256sum"))
      (unless (executable-find prog)
        (user-error "ecef: Installing the native bundle needs `%s'" prog)))
    (unless (file-writable-p root)
      (user-error "ecef: Cannot install the native bundle: %s is not writable"
                  root))
    (let ((build (expand-file-name "build" root)))
      (when (and (file-exists-p build)
                 (not (ecef-native--bundle-version build)))
        (user-error "ecef: %s holds a source build or full tarball; not replacing it"
                    build)))
    (ecef-native--delete-stale root)
    (setq ecef-native--last-result nil
          ecef-native--job
          (list :root root
                :tmpdir (make-temp-file
                         (expand-file-name ".ecef-native-" root) t)
                :continuations continuations
                :phase 'starting))
    (add-hook 'kill-emacs-hook #'ecef-native--cleanup)
    (ecef-native--guard
      (if-let* ((file (plist-get source :file)))
          (progn
            (plist-put ecef-native--job :tarball file)
            (ecef-native--verify-tarball))
        (ecef-native--download (plist-get source :url))))))

(defun ecef-native--run (program args dir on-success)
  "Run PROGRAM with ARGS in DIR asynchronously for the running install.
Call ON-SUCCESS with the output when it exits 0; fail otherwise."
  (let* ((job ecef-native--job)
         (default-directory (file-name-as-directory dir))
         (buf (generate-new-buffer " *ecef-native*"))
         (proc
          (condition-case err
              (make-process
               :name "ecef-native" :buffer buf :noquery t
               :connection-type 'pipe
               :command (cons program args)
               :sentinel
               (lambda (p _event)
                 (unless (process-live-p p)
                   (let* ((pbuf (process-buffer p))
                          (out (if (buffer-live-p pbuf)
                                   (with-current-buffer pbuf (buffer-string))
                                 "")))
                     (when (buffer-live-p pbuf)
                       (kill-buffer pbuf))
                     ;; A newer job (or none) means this one was cancelled.
                     (when (eq job ecef-native--job)
                       (if (and (eq (process-status p) 'exit)
                                (zerop (process-exit-status p)))
                           (ecef-native--guard (funcall on-success out))
                         (ecef-native--fail "%s failed: %s" program
                                            (string-trim out))))))))
            (error (kill-buffer buf)
                   (signal (car err) (cdr err))))))
    (plist-put job :proc proc)
    proc))

(defun ecef-native--proxy-args (url)
  "Return curl arguments that apply `url-proxy-services' to URL."
  (let* ((u (url-generic-parse-url url))
         (scheme (url-type u))
         (host (url-host u)))
    (when (and (boundp 'url-proxy-services) url-proxy-services
               (member scheme '("http" "https")))
      (let ((no-proxy (cdr (assoc "no_proxy" url-proxy-services)))
            (proxy (cdr (assoc scheme url-proxy-services))))
        (cond ((and no-proxy host (string-match-p no-proxy host))
               '("--noproxy" "*"))
              (proxy
               (list "--proxy" (if (string-match-p "://" proxy)
                                   proxy
                                 (concat "http://" proxy)))))))))

(defun ecef-native--downloaded-bytes ()
  "Return the number of bytes downloaded so far by the running install."
  (let ((job ecef-native--job))
    (if-let* ((buf (plist-get job :url-buffer)))
        (let ((cur (car (last (ecef-native--url-buffers buf)))))
          (if cur (buffer-size cur) 0))
      (or (file-attribute-size
           (file-attributes (plist-get job :tarball)))
          0))))

(defun ecef-native--progress ()
  "Report download progress of the running install."
  (when ecef-native--job
    (let ((got (ecef-native--downloaded-bytes))
          (total (plist-get ecef-native-pin :size)))
      (ecef-native--message
       "ecef: downloading native bundle v%s... %s%s"
       ecef-version
       (if (and (integerp total) (> total 0))
           (format "%d%% " (min 100 (/ (* 100 got) total)))
         "")
       (format "(%s%s)" (ecef-native--size-string got)
               (if (integerp total)
                   (concat " of " (ecef-native--size-string total))
                 ""))))))

(defun ecef-native--download (url)
  "Download URL into the running install's temporary directory."
  (let* ((job ecef-native--job)
         (file (expand-file-name (ecef-native--bundle-file-name ecef-version)
                                 (plist-get job :tmpdir))))
    (plist-put job :tarball file)
    (plist-put job :phase 'download)
    (plist-put job :timer (run-with-timer 0 ecef-native--progress-interval
                                          #'ecef-native--progress))
    (if (executable-find "curl")
        (ecef-native--run
         "curl"
         (append '("--fail" "--location" "--silent" "--show-error")
                 (ecef-native--proxy-args url)
                 (list "--output" file "--" url))
         (plist-get job :tmpdir)
         (lambda (_) (ecef-native--download-done)))
      (ecef-native--download-with-url url file))))

(defun ecef-native--url-buffers (buf)
  "Return the live response buffers of `url-retrieve' buffer BUF.
That is BUF followed by the buffers of the redirects it was
forwarded to via `url-redirect-buffer', oldest first."
  (let (bufs)
    (while (and (buffer-live-p buf) (not (memq buf bufs)))
      (push buf bufs)
      (setq buf (buffer-local-value 'url-redirect-buffer buf)))
    (nreverse bufs)))

(defun ecef-native--kill-url-buffers (buf)
  "Stop the transfer of `url-retrieve' buffer BUF and its redirects."
  (dolist (b (ecef-native--url-buffers buf))
    (when-let* ((p (get-buffer-process b)))
      (delete-process p))
    (kill-buffer b)))

(defun ecef-native--download-with-url (url file)
  "Download URL to FILE with `url-retrieve' when curl is unavailable."
  (require 'url)
  (unless (string-match-p "\\`https?://" url)
    (error "Downloading %s needs curl" url))
  (let ((job ecef-native--job))
    (plist-put
     job :url-buffer
     (url-retrieve
      url
      (lambda (status)
        ;; Runs in the final response buffer (after any redirects).
        (when (eq job ecef-native--job)
          (ecef-native--guard
            (cond
             ((plist-get status :error)
              (error "Download failed: %S" (plist-get status :error)))
             ((not (eql url-http-response-status 200))
              (error "Download failed: HTTP %s" url-http-response-status))
             ((not (integer-or-marker-p url-http-end-of-headers))
              (error "Download failed: malformed response"))
             (t
              (let ((coding-system-for-write 'no-conversion))
                (write-region (1+ url-http-end-of-headers) (point-max)
                              file nil 'silent))
              (ecef-native--kill-url-buffers (plist-get job :url-buffer))
              (plist-put job :url-buffer nil)
              (ecef-native--download-done))))))
      nil t t))))

(defun ecef-native--download-done ()
  "Continue the running install after the download finished."
  (let ((job ecef-native--job))
    (when-let* ((timer (plist-get job :timer)))
      (cancel-timer timer)
      (plist-put job :timer nil))
    (ecef-native--verify-tarball)))

(defun ecef-native--verify-tarball ()
  "Check the running install's tarball against the release pin."
  (let* ((job ecef-native--job)
         (file (plist-get job :tarball))
         (size (plist-get ecef-native-pin :size)))
    (plist-put job :phase 'verify)
    (cond
     ((not (ecef-native--pin-valid-p))
      ;; Only offline installs get here: the download commands refuse
      ;; to run without a pin.  The bundle's own SHA256SUMS and version
      ;; checks below still apply.
      (ecef-native--extract))
     ((and (integerp size)
           (not (eql size (file-attribute-size (file-attributes file)))))
      (ecef-native--fail "%s has %s bytes, expected %d (truncated download?)"
                         (file-name-nondirectory file)
                         (file-attribute-size (file-attributes file)) size))
     (t
      (ecef-native--message "ecef: verifying native bundle v%s..." ecef-version)
      (ecef-native--run
       "sha256sum" (list "--" file) (plist-get job :tmpdir)
       (lambda (out)
         (let ((sum (car (split-string out))))
           (if (equal sum (plist-get ecef-native-pin :sha256))
               (ecef-native--extract)
             (ecef-native--fail "%s has SHA-256 %s, expected %s"
                                (file-name-nondirectory file) sum
                                (plist-get ecef-native-pin :sha256))))))))))

(defun ecef-native--extract ()
  "Unpack the running install's tarball into its temporary directory."
  (let* ((job ecef-native--job)
         (dest (expand-file-name "x" (plist-get job :tmpdir))))
    (plist-put job :phase 'extract)
    (make-directory dest)
    (ecef-native--message "ecef: unpacking native bundle v%s..." ecef-version)
    (ecef-native--run
     "tar" (list "-xzf" (plist-get job :tarball) "-C" dest
                 "--no-same-owner")
     dest
     (lambda (_) (ecef-native--check-tree dest)))))

(defun ecef-native--check-tree (dest)
  "Check the unpacked bundle in DEST, then verify its SHA256SUMS."
  (let ((top (directory-files dest nil directory-files-no-dot-files-regexp))
        (build (expand-file-name "build" dest)))
    (unless (equal top '("build"))
      (error "Not a native bundle: top-level entries %S" top))
    (let ((v (ecef-native--bundle-version build)))
      (unless v
        (error "Not a native bundle: build/BUILD-MANIFEST missing or wrong"))
      (unless (equal v ecef-version)
        (error "Bundle is v%s; ecef v%s needs v%s" v ecef-version ecef-version)))
    (dolist (f '("module/ecef-module.so" "host/ecef-host" "SHA256SUMS"))
      (unless (file-exists-p (expand-file-name f build))
        (error "Bundle lacks build/%s" f)))
    (plist-put ecef-native--job :phase 'check)
    (ecef-native--run
     "sha256sum" '("--check" "--quiet" "--strict" "SHA256SUMS") build
     (lambda (_) (ecef-native--install build)))))

(defun ecef-native--refresh-paths ()
  "Re-resolve `ecef-module-file' and `ecef-host-program' if they are missing."
  (dolist (sym '(ecef-module-file ecef-host-program))
    (unless (and (stringp (symbol-value sym))
                 (file-exists-p (symbol-value sym)))
      (when-let* ((std (get sym 'standard-value)))
        (set sym (eval (car std) t))))))

(defun ecef-native--install (new-build)
  "Move NEW-BUILD into place as the package's `build/' directory."
  (let* ((job ecef-native--job)
         (root (plist-get job :root))
         (target (expand-file-name "build" root))
         (old nil))
    (plist-put job :phase 'install)
    ;; WHY: two renames on the same file system, never a copy.  A crash
    ;; between them leaves no `build/' at all (the next start offers the
    ;; download again), never a mix of two versions.
    (when (file-exists-p target)
      (unless (ecef-native--bundle-version target)
        (error "%s holds a source build or full tarball; not replacing it"
               target))
      (setq old (make-temp-name (expand-file-name ".ecef-native-old-" root)))
      (rename-file target old))
    (condition-case err
        (rename-file new-build target)
      (error
       (when old (rename-file old target))
       (signal (car err) (cdr err))))
    ;; Leftovers are removed by `ecef-native--delete-stale' next time.
    (when old
      (ignore-errors (delete-directory old t)))
    (let ((conts (plist-get job :continuations))
          (loaded (featurep 'ecef-module)))
      (ecef-native--cleanup)
      (ecef-native--refresh-paths)
      (setq ecef-native--last-result 'ok)
      (if loaded
          ;; A dynamic module cannot be unloaded; the new bundle takes
          ;; effect when Emacs restarts.
          (message "ecef: native bundle v%s installed in %s; restart Emacs to use it"
                   ecef-version target)
        (message "ecef: native bundle v%s installed in %s" ecef-version target)
        (dolist (k conts)
          (condition-case err
              (funcall k)
            (error (message "ecef: %s" (error-message-string err)))))))))

(provide 'ecef-native)
;;; ecef-native.el ends here
