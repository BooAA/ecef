;;; ecef-report.el --- One-command bug reports for ecef -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ecef contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Author: ecef contributors
;; Version: 1.1.0
;; Package-Requires: ((emacs "32.0.50") (ecef "1.1.0"))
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
;; `M-x ecef-bug-report' collects versions, display facts, module/host
;; statistics (`stats.json'), recent IPC events (`events.log'), a page
;; state snapshot (`page-state.json'), and a best-effort screenshot
;; (`screenshot.png') into `ecef-bug-report-directory'/TIMESTAMP/ and
;; archives it to TIMESTAMP.tar.gz.

;;; Code:

(require 'ecef)
(require 'json)
(require 'seq)

(defcustom ecef-bug-report-directory
  (file-name-as-directory
   (expand-file-name "ecef/bug-reports"
                     (or (getenv "XDG_STATE_HOME") "~/.local/state")))
  "Directory where `ecef-bug-report' writes its reports.
The default is `${XDG_STATE_HOME:-~/.local/state}/ecef/bug-reports/',
next to `ecef-host-log-file'."
  :type 'directory
  :group 'ecef)

(defconst ecef--report-page-js
  "(function () {
  var d = document;
  function desc(e) {
    if (!e || e.nodeType !== 1) return null;
    var r = e.getBoundingClientRect();
    var c = String(e.className && e.className.baseVal !== undefined
                   ? e.className.baseVal : e.className || '');
    return e.tagName.toLowerCase() + (e.id ? '#' + e.id : '') +
      c.split(/\\s+/).filter(Boolean).slice(0, 4)
        .map(function (k) { return '.' + k; }).join('') +
      (e.getAttribute('role') ? '[role=' + e.getAttribute('role') + ']' : '') +
      ' ' + [r.left, r.top, r.width, r.height].map(Math.round).join(',');
  }
  function chain(e) {
    for (var a = []; e && a.length < 15; e = e.parentElement || (e.parentNode || {}).host)
      a.push(desc(e));
    return a;
  }
  var s = {
    viewport: [innerWidth, innerHeight],
    devicePixelRatio: devicePixelRatio,
    scroll: [scrollX, scrollY],
    readyState: d.readyState,
    visibilityState: d.visibilityState,
    hasFocus: d.hasFocus(),
    fullscreen: !!d.fullscreenElement,
    activeElement: chain(d.activeElement)
  };
  try {
    s.openPopups = [].slice.call(d.querySelectorAll(
      '[role=menu],[role=listbox],[role=dialog],[role=tooltip],' +
      '[aria-expanded=true],dialog[open],:popover-open'
    )).filter(function (e) { return e.getClientRects().length; })
      .slice(0, 20).map(desc);
  } catch (e) { s.openPopups = String(e); }
  return JSON.stringify(s);
})();"
  "JavaScript snippet capturing a page state snapshot for `ecef-bug-report'.")

(defun ecef--report-strip (text keep)
  "Return TEXT without URL query strings and fragments, unless KEEP.
Also redacts URL-tail query/fragment strings emitted in JSON `title'
events before a document title is parsed."
  (if keep
      text
    (let ((s (replace-regexp-in-string
              "\\([a-z][a-z0-9+.-]*://[^?# \t\n\"']*\\)[?#][^ \t\n\"']*"
              "\\1" text)))
      (replace-regexp-in-string
       "\\(\"title\":\"[^?#\"\n \t]+\\)\\(\\?[^\" \t\n][^\"\n]*\\|#[^\" \t\n]+\\)"
       "\\1" s))))

(defun ecef--report-clean-env ()
  "Return `process-environment' without `LD_PRELOAD' for external helper tools."
  (seq-remove (lambda (e) (string-prefix-p "LD_PRELOAD=" e))
              process-environment))

(defun ecef--report-run-async (name command callback)
  "Run COMMAND asynchronously as NAME and pass stdout or nil to CALLBACK."
  (let* ((buf (generate-new-buffer (format " *ecef-report-%s*" name)))
         (done nil)
         (timer nil)
         (process-environment (ecef--report-clean-env))
         (finish (lambda (out)
                   (unless done
                     (setq done t)
                     (when (timerp timer) (cancel-timer timer))
                     (when (buffer-live-p buf) (kill-buffer buf))
                     (funcall callback out))))
         (proc (condition-case nil
                   (make-process
                    :name (concat "ecef-report-" name)
                    :buffer buf
                    :command command
                    :connection-type 'pipe
                    :noquery t
                    :sentinel
                    (lambda (p _ev)
                      (unless (process-live-p p)
                        (funcall finish
                                 (and (eq (process-status p) 'exit)
                                      (= (process-exit-status p) 0)
                                      (buffer-live-p buf)
                                      (with-current-buffer buf (buffer-string)))))))
                 (error nil))))
    (if (not proc)
        (funcall finish nil)
      (setq timer (run-with-timer
                   5 nil
                   (lambda ()
                     (unless done
                       (when (process-live-p proc)
                         (delete-process proc))
                       (funcall finish nil))))))))

(defun ecef--report-facts (&optional git-rev)
  "Return the Emacs and display facts section as a string using GIT-REV."
  (format "ecef: version %s, %s, in %s
Version: %s
Emacs: %s (%s), window system %s
  features: %s
Display mode: %s, ecef-embed-mode %s, %s views
Frame: outer %S, inner %S
Environment: %s
Portal: %s
"
          ecef-version
          (or (and (stringp git-rev) (not (string-empty-p git-rev)) git-rev)
              "not a git checkout")
          ecef--dir
          (ecef-version)
          emacs-version system-configuration window-system
          system-configuration-features
          (cond ((ecef--ewm-p) "EWM")
                ((bound-and-true-p exwm--connection) "EXWM")
                (t (format "%s" (or window-system "batch"))))
          ecef-embed-mode (if (ecef--toplevel-p) "top-level" "reparented")
          (ignore-errors (frame-edges nil 'outer-edges))
          (ignore-errors (frame-edges nil 'inner-edges))
          (or (append
               (seq-filter
                (lambda (e)
                  (string-match-p
                   "\\`\\(ECEF\\|QT\\|DISPLAY\\|WAYLAND\\|XDG_SESSION_TYPE\\|XDG_CURRENT_DESKTOP\\)"
                   e))
                process-environment)
               (list (format "DBUS_SESSION_BUS_ADDRESS=%s"
                             (if (getenv "DBUS_SESSION_BUS_ADDRESS") "set" "unset"))
                     (format "XDG_RUNTIME_DIR=%s"
                             (if (getenv "XDG_RUNTIME_DIR") "set" "unset"))))
              "none")
          (ecef--report-portal-summary)))

(defun ecef--report-portal-summary ()
  "Return a passive one-line summary of installed xdg-desktop-portal backends.
Never activates or restarts any D-Bus/systemd service."
  (let* ((pdir "/usr/share/xdg-desktop-portal/portals")
         (portals (and (file-directory-p pdir)
                       (sort (seq-filter (lambda (f) (string-suffix-p ".portal" f))
                                         (directory-files pdir nil nil t))
                             #'string<)))
         (unit-state
          (lambda (unit)
            (if (executable-find "systemctl")
                (string-trim
                 (with-output-to-string
                   (with-current-buffer standard-output
                     (ignore-errors
                       (call-process "systemctl" nil t nil "--user" "is-active" unit)))))
              "no-systemctl"))))
    (format "backends=%s xdg-desktop-portal=%s xdg-desktop-portal-gnome=%s"
            (if portals (string-join portals ",") "none")
            (funcall unit-state "xdg-desktop-portal")
            (funcall unit-state "xdg-desktop-portal-gnome"))))

(defun ecef--report-format-crashes (output)
  "Format recent ecef/Emacs crash lines from coredumpctl OUTPUT."
  (let ((lines (and (stringp output)
                    (last (seq-filter
                           (lambda (l) (string-match-p "ecef-host\\|ecef-helper\\|emacs" l))
                           (split-string output "\n" t))
                          8))))
    (if lines
        (mapconcat (lambda (l)
                     (concat "  " (replace-regexp-in-string " +" " " l) "\n"))
                   lines "")
      "  none found\n")))

(defun ecef--report-serialize-stats (stats)
  "Convert module STATS plist to a JSON-serializable plist."
  (let ((out nil)
        (tail stats))
    (while tail
      (let ((k (car tail))
            (v (cadr tail)))
        (setq out (plist-put out k
                             (cond
                              ((null v) :null)
                              ((eq v t) t)
                              ((symbolp v) (symbol-name v))
                              (t v))))
        (setq tail (cddr tail))))
    out))

(defcustom ecef-bug-report-host-log-lines 200
  "Number of trailing `ecef-host-log-file' lines included in bug reports."
  :type 'natnum
  :group 'ecef)

(defun ecef--report-host-log-tail (lines)
  "Return the last LINES lines of `ecef-host-log-file', or nil."
  (let ((file (and ecef-host-log-file (expand-file-name ecef-host-log-file))))
    (when (and file (file-readable-p file))
      (with-temp-buffer
        (let* ((size (file-attribute-size (file-attributes file)))
               (beg (max 0 (- size (* 400 lines)))))
          (insert-file-contents file nil beg size)
          (goto-char (point-max))
          (forward-line (- lines))
          (buffer-substring-no-properties (point) (point-max)))))))

(defun ecef--report-jsonify (value)
  "Convert VALUE, as decoded by the IPC filter, back to `json-serialize' form.
The filter decodes JSON objects as plists and arrays as lists; plists
stay objects, other lists become vectors, and nil becomes :false."
  (cond
   ((null value) :false)
   ((and (consp value) (keywordp (car value)))
    (let (out)
      (while value
        (push (car value) out)
        (push (ecef--report-jsonify (cadr value)) out)
        (setq value (cddr value)))
      (nreverse out)))
   ((consp value) (vconcat (mapcar #'ecef--report-jsonify value)))
   (t value)))

(defun ecef--report-format-diag (diag)
  "Return a short human-readable summary of host DIAG facts."
  (if (not diag)
      "Diagnostics: not available (host did not answer)\n"
    (let* ((gl (plist-get diag :gl))
           (va (plist-get diag :vaapi))
           (cr (plist-get diag :chromium))
           (x11 (plist-get diag :x11))
           (drm (plist-get diag :drm))
           (wv (plist-get diag :widevine)))
      (concat
       (format "GL: %s | %s | %s\n"
               (or (plist-get gl :vendor) "?") (or (plist-get gl :renderer) "?")
               (or (plist-get gl :version) (plist-get gl :error) "?"))
       (mapconcat (lambda (n)
                    (format "DRM: %s vendor=%s device=%s driver=%s\n"
                            (plist-get n :node) (plist-get n :vendor)
                            (plist-get n :device) (plist-get n :driver)))
                  drm "")
       (let ((off (and (listp va) (plist-get va :hw_decode_disabled_reason)))
             (path (and (listp va) (plist-get va :decode_path)))
             (mod (and (listp va) (plist-get va :vpp_modifier))))
         (concat
          (if (and (stringp off) (> (length off) 0))
              (format "Hardware decode disabled this session: %s\n" off)
            "")
          (if (or (and (stringp path) (> (length path) 0))
                  (and (stringp mod) (> (length mod) 0)))
              (format "VA-API runtime: path=%s%s\n"
                      (or path "unknown")
                      (if (and (stringp mod) (> (length mod) 0))
                          (format " modifier=%s" mod)
                        ""))
            "")))
       (format "VA-API: %s%s%s\n"
               (or (plist-get va :status) "?")
               (if (plist-get va :vendor) (format " | %s" (plist-get va :vendor)) "")
               (if (plist-get va :api) (format " | API %s" (plist-get va :api)) ""))
       (if wv
           (if (eq (plist-get wv :enabled) t)
               (format "Widevine CDM: enabled (version %s, path %s)\n"
                       (let ((v (plist-get wv :version)))
                         (if (and (stringp v) (not (string-empty-p v))) v "unknown"))
                       (or (plist-get wv :path) "?"))
             "Widevine CDM: disabled\n")
         "")
       (format "X server: %s %s DRI3=%s XWAYLAND=%s\n"
               (or (plist-get x11 :vendor) "-") (or (plist-get x11 :release) "")
               (if (eq (plist-get x11 :DRI3) t) "yes" "no")
               (if (eq (plist-get x11 :XWAYLAND) t) "yes" "no"))
       (format "CEF %s (Chromium %s%s%s)\nChromium flags: %s\n"
               (or (plist-get cr :cef) "?") (or (plist-get cr :chromium) "?")
               (if (plist-get cr :patch_set)
                   (format ", patch_set=%s" (plist-get cr :patch_set))
                 "")
               (if (plist-get cr :cef_build_id)
                   (format ", build_id=%s" (plist-get cr :cef_build_id))
                 "")
               (or (plist-get cr :flags) ""))))))

(defun ecef--report-finalize (state)
  "Write all report files from STATE and create the tar.gz archive."
  (let* ((dir (plist-get state :dir))
         (root (plist-get state :root))
         (name (plist-get state :name))
         (archive (plist-get state :archive))
         (tmp (concat archive ".tmp"))
         (id (plist-get state :id))
         (keep-query (plist-get state :keep-query))
         (stats (plist-get state :stats))
         (page (plist-get state :page)))
    (with-temp-file (expand-file-name "report.txt" dir)
      (insert "ecef bug report " name "\n\nDescription: "
              (or (plist-get state :description) "") "\n\n")
      (when id
        (insert (format "Page: %s\nURL: %s\nZoom: %s\nXID: %s\n\n"
                        (let ((title (or (plist-get state :title) "")))
                          (if keep-query
                              title
                            (replace-regexp-in-string
                             "\\`\\([^?# \t\n]+\\)\\(\\?[^ \t\n].*\\|#[^ \t\n]+\\)\\'"
                             "\\1"
                             (ecef--report-strip title nil))))
                        (truncate-string-to-width
                         (ecef--report-strip (or (plist-get state :url) "") keep-query)
                         300)
                        (or (plist-get state :zoom) 1.0)
                        (or (plist-get state :xid) "none"))))
      (let* ((hi (and (boundp 'ecef--hello-info) ecef--hello-info))
             (nf-soft (plist-get hi :nofile_soft))
             (nf-hard (plist-get hi :nofile_hard))
             (host-pid (and stats (plist-get stats :host-pid)))
             (fd-stats (and (fboundp 'ecef--host-fd-stats)
                            (ecef--host-fd-stats host-pid))))
        (insert (ecef--report-facts (plist-get state :git-rev))
                (format "\nHost pipeline: backend=%s platform=%s hw_accel=%s vaapi_requested=%s pipewire=%s\n"
                        (or (plist-get hi :backend) "unknown")
                        (or (plist-get hi :platform) "unknown")
                        (if (plist-get hi :hw_accel) "yes" "no")
                        (if (plist-get hi :vaapi_requested) "yes" "no")
                        (if (plist-get hi :pipewire) "yes" "no"))
                (format "Hardware video decode option: %S\n" ecef-hardware-video-decode)
                (format "Widevine CDM option: %S\n" ecef-widevine-cdm-path)
                (ecef--report-format-diag (plist-get state :diag))
                (format "Module stats: %S\nViews open: %d\n"
                        stats (hash-table-count ecef--views))
                (if (and nf-soft nf-hard)
                    (format "Host RLIMIT_NOFILE: %s/%s\n" nf-soft nf-hard)
                  "")
                (if fd-stats
                    (format "Host open FDs: %d (shm4k: %d)\n"
                            (plist-get fd-stats :fds)
                            (plist-get fd-stats :shm4k))
                  "")
                "\nRecent crashes:\n"
                (ecef--report-format-crashes (plist-get state :crashes)))))
    (let* ((hi (and (boundp 'ecef--hello-info) ecef--hello-info))
           (host-pid (and stats (plist-get stats :host-pid)))
           (fd-stats (and (fboundp 'ecef--host-fd-stats)
                          (ecef--host-fd-stats host-pid))))
      (with-temp-file (expand-file-name "stats.json" dir)
        (insert (json-serialize
                 (list :module (if stats (ecef--report-serialize-stats stats) :null)
                       :views (hash-table-count ecef--views)
                       :embed_mode (symbol-name ecef-embed-mode)
                       :host_ready (ecef--json-bool ecef--host-ready)
                       :backend (or (plist-get hi :backend) :null)
                       :cef_build_id (or (plist-get hi :cef_build_id) :null)
                       :patch_set (or (plist-get hi :patch_set) :null)
                       :platform (or (plist-get hi :platform) :null)
                       :hw_accel (if hi (ecef--json-bool (plist-get hi :hw_accel)) :null)
                       :vaapi_requested (if hi (ecef--json-bool (plist-get hi :vaapi_requested)) :null)
                       :hardware_video_decode (symbol-name ecef-hardware-video-decode)
                       :pipewire (if hi (ecef--json-bool (plist-get hi :pipewire)) :null)
                       :nofile_soft (or (plist-get hi :nofile_soft) :null)
                       :nofile_hard (or (plist-get hi :nofile_hard) :null)
                       :host_fds (or (plist-get fd-stats :fds) :null)
                       :host_shm4k (or (plist-get fd-stats :shm4k) :null))))
        (ignore-errors (json-pretty-print-buffer))))
    (with-temp-file (expand-file-name "events.log" dir)
      (let* ((max (if (boundp 'ecef--event-log-max) ecef--event-log-max 200))
             (head (seq-take ecef--event-log max)))
        (dolist (entry (reverse head))
          (let ((line (if (fboundp 'ecef--format-event-log-entry)
                          (ecef--format-event-log-entry entry)
                        entry)))
            (insert (ecef--report-strip line keep-query) "\n")))))
    (when (plist-get state :diag)
      (with-temp-file (expand-file-name "diag.json" dir)
        (insert (json-serialize (ecef--report-jsonify (plist-get state :diag))))
        (ignore-errors (json-pretty-print-buffer))))
    (let ((tail (ecef--report-host-log-tail ecef-bug-report-host-log-lines)))
      (when tail
        (with-temp-file (expand-file-name "host-log.txt" dir)
          (insert (ecef--report-strip tail keep-query)))))
    (when page
      (with-temp-file (expand-file-name "page-state.json" dir)
        (insert (if (stringp page) page (json-serialize page)))
        (ignore-errors (json-pretty-print-buffer))))
    (condition-case err
        (let ((process-environment (ecef--report-clean-env)))
          (make-process
           :name "ecef-report-tar"
           :buffer nil
           :command (list "tar" "-czf" tmp "-C" root name)
           :connection-type 'pipe
           :noquery t
           :sentinel
           (lambda (p _ev)
             (unless (process-live-p p)
               (if (and (eq (process-status p) 'exit) (= (process-exit-status p) 0))
                   (progn
                     (rename-file tmp archive t)
                     (message "ecef: bug report written to %s" archive))
                 (ignore-errors (delete-file tmp))
                 (message "ecef: bug report directory written to %s (tar failed)" dir))))))
      (error
       (ignore-errors (delete-file tmp))
       (message "ecef: bug report directory written to %s (tar failed: %s)"
                dir (error-message-string err))))))

;;;###autoload
(defun ecef-bug-report (&optional description keep-query)
  "Write a self-contained `ecef' bug report and return its archive path.
DESCRIPTION is an optional one-line problem description.  URL query
strings are stripped unless KEEP-QUERY (the prefix argument) is non-nil."
  (interactive (list (read-string "Describe the problem (optional): ")
                     current-prefix-arg))
  (let* ((buf (seq-find (lambda (b) (buffer-local-value 'ecef--id b))
                        (cons (current-buffer) (buffer-list))))
         (id (and buf (buffer-local-value 'ecef--id buf)))
         (xid (and buf (buffer-local-value 'ecef--xid buf)))
         (name (format-time-string "%Y%m%d-%H%M%S"))
         (root (expand-file-name ecef-bug-report-directory))
         (dir (expand-file-name name root))
         (archive (concat dir ".tar.gz"))
         (state (list :name name :root root :dir dir :archive archive
                      :description description :keep-query keep-query
                      :id id
                      :xid xid
                      :title (and buf (buffer-local-value 'ecef--title buf))
                      :url (and buf (buffer-local-value 'ecef--url buf))
                      :zoom (and buf (buffer-local-value 'ecef--zoom buf))
                      :stats (and (fboundp 'ecef-module-stats)
                                  (ignore-errors (ecef-module-stats)))
                      :pending 5))
         (step-done (lambda ()
                      (let ((left (1- (plist-get state :pending))))
                        (plist-put state :pending left)
                        (when (= left 0)
                          (ecef--report-finalize state))))))
    (make-directory dir t)
    ;; 1. Git revision
    (ecef--report-run-async
     "git" (list "git" "-C" ecef--dir "describe" "--always" "--dirty" "--tags")
     (lambda (out)
       (plist-put state :git-rev (and (stringp out) (string-trim out)))
       (funcall step-done)))
    ;; 2. Recent crashes
    (ecef--report-run-async
     "coredumpctl" '("coredumpctl" "list" "--no-pager" "--no-legend" "--since=-2d")
     (lambda (out)
       (plist-put state :crashes out)
       (funcall step-done)))
    (let ((use-x11-import (and (not (ecef--ewm-p))
                               (eq (window-system) 'x)
                               (integerp xid) (> xid 0)
                               (executable-find "import")))
          (shot-path (expand-file-name "screenshot.png" dir)))
      ;; 3. Screenshot of the view window (X11 via `import', Wayland via ECEF_CMD_DIAG)
      (if use-x11-import
          (ecef--report-run-async
           "screenshot"
           (list "import" "-window" (number-to-string xid) shot-path)
           (lambda (_out) (funcall step-done)))
        (funcall step-done))
      ;; 4. Page state snapshot via EXEC_JS (with 2s timeout)
      (if (not (and id (fboundp 'ecef-module-send)))
          (funcall step-done)
        (let* ((done nil)
               (timer nil)
               (finish (lambda (val)
                         (unless done
                           (setq done t)
                           (when (timerp timer) (cancel-timer timer))
                           (plist-put state :page val)
                           (funcall step-done)))))
          (setq timer (run-with-timer 2 nil (lambda () (funcall finish nil))))
          (condition-case nil
              (ecef--eval-js id ecef--report-page-js
                            (lambda (val _err) (funcall finish val)))
            (error (funcall finish nil)))))
      ;; 5. Host diagnostics (GPU, DRM, VA-API, X11, Chromium; 3s timeout)
      (if (not (and ecef--host-ready (fboundp 'ecef-module-send)))
          (funcall step-done)
        (let* ((done nil)
               (timer nil)
               (diag-serial nil)
               (finish (lambda (val)
                         (unless done
                           (setq done t)
                           (when (timerp timer) (cancel-timer timer))
                           (when diag-serial
                             (remhash diag-serial ecef--diag-callbacks))
                           (plist-put state :diag val)
                           (funcall step-done)))))
          (setq timer (run-with-timer 3 nil (lambda () (funcall finish nil))))
          (condition-case nil
              (setq diag-serial
                    (ecef--request-diag finish
                                        (and (not use-x11-import) id)
                                        (and (not use-x11-import) id shot-path)))
            (error (funcall finish nil))))))
    archive))

(provide 'ecef-report)
;;; ecef-report.el ends here
