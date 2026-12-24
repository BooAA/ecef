;;; ecef-media.el --- Media sniffer, HLS downloader, and downloads buffer -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ecef contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Media sniffer UI (`M-x ecef-media-download') and the `*ecef-downloads*'
;; management buffer for `ecef'.
;;
;; HLS manifests, encryption keys, and media segments are fetched inside
;; `ecef-host' via `CefURLRequest' in the page's own request context so
;; cookies, referrer, user agent, and proxy settings never leave the browser
;; process.  Only local files in a private 0700 temporary directory are passed
;; to system `ffmpeg' via `make-process' with `-protocol_whitelist file,crypto'
;; and `-allowed_extensions ALL'.

;;; Code:

(require 'cl-lib)
(require 'dired)
(require 'seq)
(require 'subr-x)
(require 'tabulated-list)

;; Forward declarations for symbols defined in `ecef.el'.
(defvar ecef--id)
(defvar ecef--title)
(defvar ecef--url)
(defvar ecef--views)
(defvar ecef--downloads)
(defvar ecef--next-serial)
(defvar ecef--cmd-media-list)
(defvar ecef--cmd-media-download)
(defvar ecef--flag-essential)

(declare-function ecef--send "ecef" (view-id type &optional data serial flags))
(declare-function ecef--ui-enqueue "ecef" (thunk))
(declare-function ecef--with-ui-focus "ecef" (buf prompt-fn reply-fn))
(declare-function ecef--download-action "ecef" (view-id dl-id action &optional path))
(declare-function ecef--download-unique-path "ecef" (filename &optional directory))
(declare-function ecef--downloads-touch "ecef" ())
(declare-function ecef--prune-downloads "ecef" ())
(declare-function browse-url-xdg-open "browse-url" (url &optional ignored))

;;;; Customization

(defcustom ecef-media-download-directory "~/Downloads"
  "Directory where `ecef-media-download' saves downloaded media files."
  :type 'directory
  :group 'ecef)

(defcustom ecef-media-ffmpeg-program "ffmpeg"
  "Executable name or path of `ffmpeg' used to remux HLS downloads.
Only needed for HLS (`.m3u8') streams; direct MP4/WebM/audio downloads
use CEF's native download pipeline without `ffmpeg'."
  :type 'string
  :group 'ecef)

(defcustom ecef-media-concurrency 6
  "Number of concurrent segment requests used for HLS downloads."
  :type 'integer
  :group 'ecef)

;;;; Internal State

(defvar ecef--media-pending-lists (make-hash-table :test 'eql)
  "Hash table mapping protocol serial to callback for `ECEF_CMD_MEDIA_LIST'.")

(defconst ecef--downloads-buffer-name "*ecef-downloads*"
  "Name of the buffer displaying active and recent downloads.")

;;;; Formatting & Sanitization Helpers

(defun ecef--media-format-bytes (bytes)
  "Format integer BYTES into a compact human-readable string, or empty string."
  (cond
   ((or (not (numberp bytes)) (<= bytes 0)) "")
   ((>= bytes (* 1024 1024 1024))
    (format "%.2f GiB" (/ (float bytes) (* 1024.0 1024.0 1024.0))))
   ((>= bytes (* 1024 1024))
    (format "%.1f MiB" (/ (float bytes) (* 1024.0 1024.0))))
   ((>= bytes 1024)
    (format "%.1f KiB" (/ (float bytes) 1024.0)))
   (t (format "%d B" (truncate bytes)))))

(defun ecef--media-format-speed (bps)
  "Format transfer speed BPS (bytes per second) for display."
  (if (and (numberp bps) (> bps 0))
      (concat (ecef--media-format-bytes bps) "/s")
    ""))

(defun ecef--media-format-bitrate (bps)
  "Format stream bitrate BPS (bits per second) for display."
  (cond
   ((or (not (numberp bps)) (<= bps 0)) "")
   ((>= bps 1000000) (format "%.1f Mbps" (/ (float bps) 1000000.0)))
   ((>= bps 1000) (format "%d kbps" (round (/ (float bps) 1000.0))))
   (t (format "%d bps" (truncate bps)))))

(defun ecef--media-sanitize-filename (raw &optional default-ext)
  "Sanitize RAW title or basename into a safe filename ending in DEFAULT-EXT.
Strips path separators, control characters, and leading/trailing dots so
untrusted page titles or URLs can never traverse outside the target directory."
  (let* ((s (or raw ""))
         (s (replace-regexp-in-string "[\000-\037\177]" "" s))
         (s (replace-regexp-in-string "[/\\\\:*?\"<>|]+" "_" s))
         (s (replace-regexp-in-string "[ \t\n\r]+" " " s))
         (s (replace-regexp-in-string "\\`[ ._]+\\|[ ._]+\\'" "" s))
         (s (if (> (length s) 120) (substring s 0 120) s))
         (s (replace-regexp-in-string "[ ._]+\\'" "" s))
         (base (if (string-empty-p s) "media" s)))
    (if (and (stringp default-ext) (not (string-empty-p default-ext)))
        (if (string-suffix-p default-ext base t)
            base
          (concat base default-ext))
      base)))

(defun ecef--media-default-extension (item)
  "Determine a safe filename extension for media ITEM."
  (let ((kind (or (plist-get item :kind) ""))
        (type (downcase (or (plist-get item :type) ""))))
    (cond
     ((equal kind "hls") ".mp4")
     ((equal type "mp4") ".mp4")
     ((equal type "webm") ".webm")
     ((equal type "mkv") ".mkv")
     ((equal type "mov") ".mov")
     ((equal type "mp3") ".mp3")
     ((equal type "m4a") ".m4a")
     ((equal type "ogg") ".ogg")
     ((equal type "opus") ".opus")
     ((equal type "flac") ".flac")
     ((equal type "wav") ".wav")
     ((equal type "aac") ".aac")
     ((equal kind "audio") ".m4a")
     (t ".mp4"))))

(defun ecef--media-url-tail (url)
  "Return a short display suffix extracted from URL."
  (let* ((clean (replace-regexp-in-string "[?#].*\\'" "" (or url "")))
         (base (file-name-nondirectory clean)))
    (if (string-empty-p base) clean base)))

(defun ecef--media-format-variant (variant)
  "Format HLS master VARIANT plist for `completing-read'."
  (let* ((w (or (plist-get variant :width) 0))
         (h (or (plist-get variant :height) 0))
         (bw (or (plist-get variant :bandwidth) 0))
         (res (if (and (> w 0) (> h 0))
                  (format "%dx%d (%dp)" w h h)
                (or (plist-get variant :name) "stream")))
         (br (ecef--media-format-bitrate bw))
         (aud (plist-get variant :audio_url))
         (aud-name (plist-get variant :audio_name))
         (parts (delq nil
                      (list res
                            (unless (string-empty-p br) br)
                            (when (and (stringp aud) (not (string-empty-p aud)))
                              (format "+ audio%s"
                                      (if (and (stringp aud-name)
                                               (not (string-empty-p aud-name)))
                                          (format " (%s)" aud-name)
                                        "")))))))
    (string-join parts "  ")))

(defun ecef--media-format-candidate (item index)
  "Format sniffed media ITEM (at INDEX) for `completing-read'."
  (let* ((title (let ((raw (or (plist-get item :title) "")))
                  (if (string-empty-p raw)
                      (ecef--media-url-tail (plist-get item :url))
                    raw)))
         (type (or (plist-get item :type) "media"))
         (size-str (ecef--media-format-bytes (plist-get item :size)))
         (hls-status (plist-get item :hls_status))
         (variants (plist-get item :variants))
         (extra
          (cond
           ((and (equal hls-status "master") (sequencep variants) (> (length variants) 0))
            (let* ((top (seq-take variants 3))
                   (desc (mapconcat
                          (lambda (v)
                            (let ((h (or (plist-get v :height) 0))
                                  (br (ecef--media-format-bitrate
                                       (plist-get v :bandwidth))))
                              (string-trim
                               (concat (if (> h 0) (format "%dp" h) "")
                                       (if (string-empty-p br) "" (concat " " br))))))
                          top ", ")))
              (format "[%s]" desc)))
           ((equal hls-status "vod")
            (let ((segs (plist-get item :segments)))
              (if (and (numberp segs) (> segs 0))
                  (format "(%d segments)" segs)
                "")))
           ((equal hls-status "drm") "[DRM - unsupported]")
           ((equal hls-status "live") "[Live - unsupported]")
           (t "")))
         (tail (ecef--media-url-tail (plist-get item :url))))
    (string-join
     (delq nil
           (list (format "%d." index)
                 title
                 (format "[%s]" type)
                 (unless (string-empty-p extra) extra)
                 (unless (string-empty-p size-str) size-str)
                 (unless (string-empty-p tail) (format "(%s)" tail))))
     " ")))

;;;; IPC Media List & Download Dispatch

(defun ecef-media-request-list (view-id callback)
  "Request the sniffed media list for VIEW-ID and invoke CALLBACK with items."
  (let ((serial ecef--next-serial))
    (setq ecef--next-serial (1+ ecef--next-serial))
    (puthash serial callback ecef--media-pending-lists)
    (ecef--send view-id ecef--cmd-media-list nil serial ecef--flag-essential)
    serial))

(defun ecef--handle-media-list (serial data)
  "Dispatch `ECEF_EVT_MEDIA_LIST' DATA for SERIAL."
  (when-let* ((cb (gethash serial ecef--media-pending-lists)))
    (remhash serial ecef--media-pending-lists)
    (let* ((raw (plist-get data :items))
           (items (if (vectorp raw) (append raw nil) raw)))
      (funcall cb items))))

(defun ecef--media-remove-temp-dir (temp-dir)
  "Safely remove private temporary directory TEMP-DIR created by `ecef-host'."
  (when (and (stringp temp-dir)
             (not (string-empty-p temp-dir))
             (not (string-search ".." temp-dir))
             (not (file-symlink-p temp-dir))
             (string-prefix-p "ecef-media-"
                              (file-name-nondirectory (directory-file-name temp-dir)))
             (file-directory-p temp-dir))
    (ignore-errors (delete-directory temp-dir t))))

(defun ecef--media-remove-staged-file (path)
  "Safely remove hidden staging file PATH created for an in-progress remux."
  (when (and (stringp path)
             (not (string-empty-p path))
             (not (file-symlink-p path))
             (string-suffix-p ".ecef-part.mp4" path)
             (file-exists-p path))
    (ignore-errors (delete-file path))))

(defun ecef--media-make-staged-path (dir name dl-id)
  "Return a unique, symlink-safe staging path in DIR for NAME and DL-ID.
WHY: Writing `ffmpeg' output inside the destination directory makes the final
`rename-file' a true same-filesystem atomic rename rather than a cross-device
copy."
  (let* ((base (file-name-sans-extension (file-name-nondirectory (or name "media"))))
         (pid (emacs-pid))
         (n 0)
         (cand nil))
    (while (progn
             (setq cand (expand-file-name
                         (format ".%s.%s.%d.%d.ecef-part.mp4" base (or dl-id 0) pid n)
                         dir)
                   n (1+ n))
             (or (file-exists-p cand) (file-symlink-p cand))))
    cand))

(defun ecef--media-handle-host-down (err)
  "Clean up pending media lists, active merges, and temp dirs on host down.
ERR describes the disconnection or crash."
  (clrhash ecef--media-pending-lists)
  (when (boundp 'ecef--downloads)
    (let ((changed nil))
      (dolist (cell ecef--downloads)
        (let ((d (cdr cell)))
          (when (memq (plist-get d :state) '(prompt downloading merging))
            (setq changed t)
            (when-let* ((proc (plist-get d :ffmpeg-proc)))
              (when (process-live-p proc)
                (delete-process proc))
              (plist-put d :ffmpeg-proc nil))
            (when-let* ((staged (plist-get d :staged-path)))
              (ecef--media-remove-staged-file staged)
              (plist-put d :staged-path nil))
            (when-let* ((tdir (plist-get d :temp-dir)))
              (ecef--media-remove-temp-dir tdir)
              (plist-put d :temp-dir nil))
            (plist-put d :state 'failed)
            (plist-put d :error (or (and (stringp err) (not (string-empty-p err)) err)
                                    "host stopped")))))
      (when changed
        (ecef--prune-downloads)
        (force-mode-line-update t)))))

(defun ecef--media-cleanup-on-exit ()
  "Kill in-flight `ffmpeg' remux processes and clean temp/staged files on exit."
  (when (boundp 'ecef--downloads)
    (dolist (cell ecef--downloads)
      (let ((d (cdr cell)))
        (when-let* ((proc (plist-get d :ffmpeg-proc)))
          (when (process-live-p proc)
            (ignore-errors (delete-process proc))))
        (when-let* ((staged (plist-get d :staged-path)))
          (ecef--media-remove-staged-file staged))
        (when-let* ((tdir (plist-get d :temp-dir)))
          (ecef--media-remove-temp-dir tdir))))))

(add-hook 'kill-emacs-hook #'ecef--media-cleanup-on-exit)

(defun ecef--media-ffmpeg-executable ()
  "Return the resolved `ffmpeg' executable path, or nil if missing."
  (and (stringp ecef-media-ffmpeg-program)
       (not (string-empty-p ecef-media-ffmpeg-program))
       (executable-find ecef-media-ffmpeg-program)))

(defun ecef-media-start-download (view-id item &optional variant)
  "Start downloading media ITEM (and optional HLS VARIANT) from VIEW-ID.
Returns non-nil when the download request was dispatched, or nil if refused."
  (let* ((kind (or (plist-get item :kind) "video"))
         (is-hls (equal kind "hls"))
         (hls-status (plist-get item :hls_status))
         (hls-error (plist-get item :hls_error)))
    (cond
     ((and is-hls (member hls-status '("drm" "live")))
      (message "ecef: cannot download: %s"
               (or hls-error (format "unsupported HLS stream (%s)" hls-status)))
      nil)
     ((and is-hls (not (ecef--media-ffmpeg-executable)))
      (message "ecef: ffmpeg is required to download HLS streams (install ffmpeg or set `ecef-media-ffmpeg-program')")
      nil)
     (t
      (let* ((dir (file-name-as-directory
                   (expand-file-name (or ecef-media-download-directory "~/Downloads"))))
             (_ (make-directory dir t))
             (title (let ((raw (or (plist-get item :title) "")))
                      (if (string-empty-p raw)
                          (ecef--media-url-tail (plist-get item :url))
                        raw)))
             (ext (ecef--media-default-extension item))
             (safe-name (ecef--media-sanitize-filename title ext))
             (target-path (ecef--download-unique-path safe-name dir))
             (final-name (file-name-nondirectory target-path))
             (dl-url (or (and variant (plist-get variant :url))
                         (plist-get item :url)))
             (audio-url (and variant (plist-get variant :audio_url)))
             (referrer (or (plist-get item :referrer) ""))
             (payload (list :kind (if is-hls "hls" "direct")
                            :url dl-url
                            :referrer referrer
                            :path target-path
                            :filename final-name
                            :concurrency (max 1 (min 16 (or ecef-media-concurrency 6))))))
        (when (and (stringp audio-url) (not (string-empty-p audio-url)))
          (setq payload (plist-put payload :audio_url audio-url)))
        (ecef--send view-id ecef--cmd-media-download payload 0 ecef--flag-essential)
        (message "ecef: downloading %s -> %s" final-name target-path)
        t)))))

(defun ecef--media-build-ffmpeg-args (playlist-path audio-playlist-path out-path)
  "Build `ffmpeg' argv to remux local PLAYLIST-PATH into OUT-PATH.
When AUDIO-PLAYLIST-PATH is non-nil, maps video from the first playlist
and audio from the second.  `-protocol_whitelist file,crypto' ensures
`ffmpeg' can never reach the network even if a playlist contained a remote URI."
  (let ((args (list "-nostdin" "-v" "error"
                    "-protocol_whitelist" "file,crypto"
                    "-allowed_extensions" "ALL"
                    "-i" playlist-path)))
    (when (and (stringp audio-playlist-path)
               (not (string-empty-p audio-playlist-path)))
      (setq args (append args (list "-protocol_whitelist" "file,crypto"
                                    "-allowed_extensions" "ALL"
                                    "-i" audio-playlist-path
                                    "-map" "0:v" "-map" "1:a"))))
    (append args (list "-c" "copy" "-movflags" "+faststart" out-path))))

(defun ecef--media-start-ffmpeg-merge (entry data)
  "Run `ffmpeg' asynchronously via `make-process' to remux fetched HLS ENTRY.
DATA is the `ECEF_EVT_DOWNLOAD' plist for state \"fetched\".
WHY: Launching `ffmpeg' from Emacs via `make-process' keeps Emacs non-blocking
and avoids `fork()' inside the multithreaded CEF host process (see ADR-021)."
  (let* ((dl-id (plist-get entry :id))
         (view-id (plist-get entry :view))
         (temp-dir (plist-get data :temp_dir))
         (pl-path (plist-get data :playlist_path))
         (aud-path (plist-get data :audio_playlist_path))
         (target-path (or (plist-get data :path) (plist-get entry :path)))
         (ffmpeg (ecef--media-ffmpeg-executable)))
    (plist-put entry :temp-dir temp-dir)
    (cond
     ((not ffmpeg)
      (ecef--media-remove-temp-dir temp-dir)
      (ecef--download-action view-id dl-id "cleanup")
      (plist-put entry :state 'failed)
      (plist-put entry :error "ffmpeg not found")
      (ecef--prune-downloads)
      (force-mode-line-update t)
      (message "ecef: ffmpeg is required to remux HLS streams (install ffmpeg or set `ecef-media-ffmpeg-program')"))
     ((or (not (stringp temp-dir)) (not (stringp pl-path)) (not (file-exists-p pl-path)))
      (ecef--media-remove-temp-dir temp-dir)
      (ecef--download-action view-id dl-id "cleanup")
      (plist-put entry :state 'failed)
      (plist-put entry :error "missing local HLS playlist")
      (ecef--prune-downloads)
      (force-mode-line-update t))
     (t
      ;; Write directly to a hidden staging file inside the destination
      ;; directory so the final rename is same-filesystem and atomic, and a
      ;; crash or failed/cancelled merge never leaves a partial .mp4 at the
      ;; target name or follows a dangling symlink.
      (condition-case err
          (let* ((dest-dir (file-name-directory target-path))
                 (dest-name (file-name-nondirectory target-path))
                 (_ (make-directory dest-dir t))
                 (staged-out (ecef--media-make-staged-path dest-dir dest-name dl-id))
                 (argv (cons ffmpeg (ecef--media-build-ffmpeg-args pl-path aud-path staged-out)))
                 (err-buf (generate-new-buffer " *ecef-ffmpeg-stderr*")))
            (plist-put entry :state 'merging)
            (plist-put entry :staged-path staged-out)
            (ecef--downloads-touch)
            (force-mode-line-update t)
            (let ((proc (make-process
                         :name (format "ecef-ffmpeg-%s" dl-id)
                         :buffer err-buf
                         :command argv
                         :connection-type 'pipe
                         :noquery t
                         :sentinel
                         (lambda (p _event)
                           (when (memq (process-status p) '(exit signal))
                             (let ((exit-code (process-exit-status p))
                                   (err-text (when (buffer-live-p err-buf)
                                               (with-current-buffer err-buf
                                                 (string-trim (buffer-string))))))
                               (when (buffer-live-p err-buf)
                                 (kill-buffer err-buf))
                               (plist-put entry :ffmpeg-proc nil)
                               (cond
                                ((eq (plist-get entry :state) 'cancelled)
                                 (ecef--media-remove-staged-file staged-out)
                                 (ecef--media-remove-temp-dir temp-dir)
                                 (plist-put entry :staged-path nil)
                                 (plist-put entry :temp-dir nil)
                                 (ecef--download-action view-id dl-id "cleanup"))
                                ((and (eq (process-status p) 'exit)
                                      (= exit-code 0)
                                      (file-exists-p staged-out))
                                 (condition-case rerr
                                     (let* ((dir (file-name-directory target-path))
                                            (name (file-name-nondirectory target-path))
                                            (final-path (if (or (file-exists-p target-path)
                                                                (file-symlink-p target-path))
                                                            (ecef--download-unique-path name dir)
                                                          target-path)))
                                       (make-directory dir t)
                                       (rename-file staged-out final-path)
                                       (ecef--media-remove-temp-dir temp-dir)
                                       (ecef--download-action view-id dl-id "cleanup")
                                       (plist-put entry :state 'completed)
                                       (plist-put entry :path final-path)
                                       (plist-put entry :filename (file-name-nondirectory final-path))
                                       (plist-put entry :staged-path nil)
                                       (plist-put entry :temp-dir nil)
                                       (ecef--prune-downloads)
                                       (force-mode-line-update t)
                                       (message "ecef: downloaded %s" final-path))
                                   (error
                                    (ecef--media-remove-staged-file staged-out)
                                    (ecef--media-remove-temp-dir temp-dir)
                                    (ecef--download-action view-id dl-id "cleanup")
                                    (plist-put entry :state 'failed)
                                    (plist-put entry :staged-path nil)
                                    (plist-put entry :temp-dir nil)
                                    (plist-put entry :error (error-message-string rerr))
                                    (ecef--prune-downloads)
                                    (force-mode-line-update t)
                                    (message "ecef: failed to save %s: %s"
                                             target-path (error-message-string rerr)))))
                                (t
                                 (ecef--media-remove-staged-file staged-out)
                                 (ecef--media-remove-temp-dir temp-dir)
                                 (ecef--download-action view-id dl-id "cleanup")
                                 (plist-put entry :state 'failed)
                                 (plist-put entry :staged-path nil)
                                 (plist-put entry :temp-dir nil)
                                 (plist-put entry :error
                                            (if (and (stringp err-text) (not (string-empty-p err-text)))
                                                (car (last (split-string err-text "\n" t)))
                                              (format "ffmpeg exited with status %d" exit-code)))
                                 (ecef--prune-downloads)
                                 (force-mode-line-update t)
                                 (message "ecef: HLS merge failed: %s"
                                          (plist-get entry :error))))))))))
              (plist-put entry :ffmpeg-proc proc)))
        (error
         (ecef--media-remove-temp-dir temp-dir)
         (ecef--download-action view-id dl-id "cleanup")
         (plist-put entry :state 'failed)
         (plist-put entry :temp-dir nil)
         (plist-put entry :error (error-message-string err))
         (ecef--prune-downloads)
         (force-mode-line-update t)
         (message "ecef: HLS merge failed: %s" (error-message-string err))))))))

;;;###autoload
(defun ecef-media-download ()
  "List media loaded by the current `ecef' page and download the selection."
  (interactive)
  (unless (and (boundp 'ecef--id) ecef--id)
    (user-error "Not in an ecef buffer"))
  (let ((buf (current-buffer))
        (view-id ecef--id))
    (message "ecef: inspecting media on page...")
    (ecef-media-request-list
     view-id
     (lambda (items)
       (if (null items)
           (message "ecef: no downloadable media detected on this page")
         (ecef--ui-enqueue
          (lambda ()
            (when (buffer-live-p buf)
              (ecef--with-ui-focus
               buf
               (lambda ()
                 (let* ((idx 0)
                        (choices
                         (mapcar (lambda (it)
                                   (setq idx (1+ idx))
                                   (cons (ecef--media-format-candidate it idx) it))
                                 items))
                        (picked-label
                         (completing-read "Download media: " choices nil t))
                        (item (cdr (assoc picked-label choices)))
                        (variant nil))
                   (when (and item
                              (equal (plist-get item :kind) "hls")
                              (equal (plist-get item :hls_status) "master"))
                     (let* ((raw-vars (plist-get item :variants))
                            (vars (if (vectorp raw-vars) (append raw-vars nil) raw-vars)))
                       (when vars
                         (let* ((vchoices
                                 (mapcar (lambda (v)
                                           (cons (ecef--media-format-variant v) v))
                                         vars))
                                (vlabel (completing-read "HLS quality: " vchoices nil t)))
                           (setq variant (cdr (assoc vlabel vchoices)))))))
                   (cons item variant)))
               (lambda (res)
                 (when (and (consp res) (car res))
                   (ecef-media-start-download view-id (car res) (cdr res)))))))))))))

;;;; *ecef-downloads* Buffer

(defun ecef--downloads-format-progress (d)
  "Format progress column for download plist D."
  (let ((kind (plist-get d :kind))
        (seg-done (plist-get d :segments-done))
        (seg-total (plist-get d :segments-total))
        (rec (or (plist-get d :received) 0))
        (tot (or (plist-get d :total) 0))
        (state (plist-get d :state))
        (err (plist-get d :error)))
    (cond
     ((and (eq state 'failed) (stringp err) (not (string-empty-p err)))
      err)
     ((and (equal kind "hls") (numberp seg-total) (> seg-total 0))
      (let ((bytes-s (ecef--media-format-bytes rec)))
        (if (string-empty-p bytes-s)
            (format "%d/%d segs" (or seg-done 0) seg-total)
          (format "%d/%d segs (%s)" (or seg-done 0) seg-total bytes-s))))
     ((and (numberp tot) (> tot 0))
      (format "%s / %s (%d%%)"
              (ecef--media-format-bytes rec)
              (ecef--media-format-bytes tot)
              (min 100 (round (* 100.0 (/ (float rec) (float tot)))))))
     ((and (numberp rec) (> rec 0))
      (ecef--media-format-bytes rec))
     (t ""))))

(defun ecef--downloads-entries ()
  "Build `tabulated-list-entries' from `ecef--downloads'."
  (mapcar
   (lambda (cell)
     (let* ((id (car cell))
            (d (cdr cell))
            (file (or (plist-get d :filename)
                      (and (stringp (plist-get d :path))
                           (file-name-nondirectory (plist-get d :path)))
                      "download"))
            (state (symbol-name (or (plist-get d :state) 'unknown)))
            (prog (ecef--downloads-format-progress d))
            (speed (if (eq (plist-get d :state) 'downloading)
                       (ecef--media-format-speed (plist-get d :speed))
                     "")))
       (list id (vector (number-to-string id) file state prog speed))))
   ecef--downloads))

(defun ecef--downloads-refresh ()
  "Refresh the `*ecef-downloads*' buffer if it exists."
  (when-let* ((buf (get-buffer ecef--downloads-buffer-name)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when (derived-mode-p 'ecef-downloads-mode)
          (setq tabulated-list-entries (ecef--downloads-entries))
          (tabulated-list-print t))))))

(defun ecef-downloads-cancel ()
  "Cancel the download at point in `*ecef-downloads*'."
  (interactive)
  (let* ((id (tabulated-list-get-id))
         (d (and id (alist-get id ecef--downloads))))
    (unless d
      (user-error "No download at point"))
    (unless (memq (plist-get d :state) '(prompt downloading merging))
      (user-error "Download #%s is already %s" id (plist-get d :state)))
    (plist-put d :state 'cancelled)
    (when-let* ((proc (plist-get d :ffmpeg-proc)))
      (when (process-live-p proc)
        (delete-process proc))
      (plist-put d :ffmpeg-proc nil))
    (when-let* ((tdir (plist-get d :temp-dir)))
      (ecef--media-remove-temp-dir tdir)
      (plist-put d :temp-dir nil))
    (when-let* ((staged (plist-get d :staged-path)))
      (ecef--media-remove-staged-file staged)
      (plist-put d :staged-path nil))
    (ecef--download-action (plist-get d :view) id "cancel")
    (ecef--prune-downloads)
    (force-mode-line-update t)
    (message "ecef: cancelled download #%s" id)))

(defun ecef-downloads-open-file ()
  "Open the downloaded file at point."
  (interactive)
  (let* ((id (tabulated-list-get-id))
         (d (and id (alist-get id ecef--downloads)))
         (path (and d (plist-get d :path))))
    (unless (and (stringp path) (not (string-empty-p path)))
      (user-error "No file path for download at point"))
    (unless (file-exists-p path)
      (user-error "File does not exist: %s" path))
    (cond
     ((or (fboundp 'browse-url-xdg-open)
          (and (require 'browse-url nil t) (fboundp 'browse-url-xdg-open)))
      (browse-url-xdg-open path))
     (t
      (start-process "ecef-xdg-open" nil "xdg-open" path)))))

(defun ecef-downloads-open-directory ()
  "Open the directory containing the download at point in Dired."
  (interactive)
  (let* ((id (tabulated-list-get-id))
         (d (and id (alist-get id ecef--downloads)))
         (path (and d (plist-get d :path))))
    (unless (and (stringp path) (not (string-empty-p path)))
      (user-error "No directory for download at point"))
    (let ((dir (file-name-directory path)))
      (unless (and dir (file-directory-p dir))
        (user-error "Directory does not exist: %s" dir))
      (dired dir)
      (when (file-exists-p path)
        (dired-goto-file path)))))

(defvar ecef-downloads-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "k") #'ecef-downloads-cancel)
    (define-key map (kbd "RET") #'ecef-downloads-open-file)
    (define-key map (kbd "d") #'ecef-downloads-open-directory)
    (define-key map (kbd "g") #'ecef--downloads-refresh)
    map)
  "Keymap for `ecef-downloads-mode'.")

(define-derived-mode ecef-downloads-mode tabulated-list-mode "ecef-downloads"
  "Major mode for viewing and managing `ecef' downloads.
\\{ecef-downloads-mode-map}"
  (setq tabulated-list-format [("ID" 5 nil)
                               ("File" 36 t)
                               ("State" 12 t)
                               ("Progress" 28 nil)
                               ("Speed" 12 nil)]
        tabulated-list-padding 2)
  (tabulated-list-init-header)
  (setq tabulated-list-entries (ecef--downloads-entries))
  (tabulated-list-print t))

;;;###autoload
(defun ecef-downloads ()
  "Display the `*ecef-downloads*' buffer."
  (interactive)
  (let ((buf (get-buffer-create ecef--downloads-buffer-name)))
    (with-current-buffer buf
      (unless (derived-mode-p 'ecef-downloads-mode)
        (ecef-downloads-mode))
      (ecef--downloads-refresh))
    (pop-to-buffer buf)))

(provide 'ecef-media)
;;; ecef-media.el ends here
