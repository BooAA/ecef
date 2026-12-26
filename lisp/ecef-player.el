;;; ecef-player.el --- Play local video files in ecef -*- lexical-binding: t; -*-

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
;; `ecef-play-video' opens a local video (or audio) file in a new ecef
;; buffer using the bundled player page `ecef-player.html': a
;; full-window <video> with native controls and keys (SPC play/pause,
;; left/right seek, up/down volume, f fullscreen, m mute, [ ] speed).
;; The buffer enters insert mode when the page has loaded, so those keys
;; reach the page; C-g returns to normal mode as usual.
;;
;; File access (ADR-025): the player page and the video are both file://
;; URLs, and a file:// document may play file:// media in a <video>
;; element with Chromium's defaults, so no web permission is widened for
;; any page.  Subtitles cannot be fetched that way (<track> loads are
;; CORS-checked), so a sibling FILE.vtt or FILE.srt is read here, turned
;; into WebVTT text, and handed to the page, which plays it from a blob:
;; URL of its own origin.
;;
;; `ecef-dired-play-video' plays the file at point in Dired.  This file
;; adds no hooks, key bindings, advice, `auto-mode-alist' or
;; `file-name-handler-alist' entries: users bind the commands themselves.

;;; Code:

(require 'ecef)
(require 'json)
(require 'subr-x)
(require 'url-util)

(declare-function dired-get-file-for-visit "dired" ())

(defconst ecef-player--page
  (expand-file-name "ecef-player.html" ecef--dir)
  "The bundled player page.")

(defconst ecef-player--subtitle-max-size (* 512 1024)
  "Largest subtitle file, in bytes, that is loaded automatically.")

(defcustom ecef-dired-video-extensions
  '("mp4" "m4v" "webm" "mkv" "mov" "ogv" "mp3" "m4a" "ogg" "oga" "opus"
    "flac" "wav")
  "File name extensions `ecef-dired-play-video' accepts as video or audio.
Matching is case-insensitive."
  :type '(repeat string)
  :group 'ecef)

(defvar-local ecef-player--file nil
  "Local file played in this buffer.")

(defvar-local ecef-player--subtitles nil
  "Pending subtitles for this buffer: (LABEL . WEBVTT-TEXT), or nil.")

(defvar-local ecef-player--loaded nil
  "Non-nil once the player page has finished loading in this buffer.")

(defvar ecef-player--pending (make-hash-table :test 'eql)
  "Pending top-level player state keyed by view ID: (FILE SUBS LOADED-P).")

;;;; URLs

(defun ecef-player--file-url (file)
  "Return the percent-encoded file:// URL of local FILE."
  ;; `url-hexify-string' encodes everything outside the unreserved set
  ;; (spaces, `#', `?', `%', non-ASCII as UTF-8); keep `/' literal.
  (concat "file://"
          (replace-regexp-in-string
           "%2F" "/" (url-hexify-string (expand-file-name file)) t t)))

(defun ecef-player--url (file)
  "Return the player page URL that plays local FILE."
  (concat (ecef-player--file-url ecef-player--page)
          "#src=" (url-hexify-string (ecef-player--file-url file))))

;;;; Subtitles

(defun ecef-player--srt-to-vtt (text)
  "Convert SubRip TEXT to WebVTT, or return nil if it does not look like SRT."
  (let ((text (replace-regexp-in-string
               "\r" "" (string-remove-prefix "\ufeff" text) t t))
        (stamp "\\([0-9]+:[0-9]\\{2\\}:[0-9]\\{2\\}\\),\\([0-9]\\{3\\}\\)"))
    (when (string-match-p (concat "^" stamp " --> " stamp) text)
      (concat "WEBVTT\n\n"
              (replace-regexp-in-string stamp "\\1.\\2" text t)))))

(defun ecef-player--subtitles (file)
  "Return (LABEL . WEBVTT-TEXT) for a small sibling subtitle file of FILE.
Look for FILE's name with a .vtt or .srt extension; skip files larger
than `ecef-player--subtitle-max-size' or not in a simple format."
  (let ((base (file-name-sans-extension file)))
    (seq-some
     (lambda (ext)
       (let ((sub (concat base "." ext)))
         (when (and (file-regular-p sub)
                    (file-readable-p sub)
                    (<= (or (file-attribute-size (file-attributes sub)) 0)
                        ecef-player--subtitle-max-size))
           (let* ((text (with-temp-buffer
                          (let ((coding-system-for-read 'utf-8))
                            (insert-file-contents sub))
                          (buffer-string)))
                  (vtt (if (equal ext "srt")
                           (ecef-player--srt-to-vtt text)
                         (and (string-prefix-p
                               "WEBVTT" (string-remove-prefix "\ufeff" text))
                              (string-remove-prefix "\ufeff" text)))))
             (and vtt (cons (file-name-nondirectory sub) vtt))))))
     '("vtt" "srt"))))

(defun ecef-player--inject-subtitles (view-id subs &optional tries)
  "Add SUBS (LABEL . WEBVTT-TEXT) to the player in VIEW-ID.
Retry for a few seconds until the page's <video> exists, up to TRIES."
  (let ((tries (or tries 25)))
    (ecef--eval-js
     view-id
     (format "(function (text, label) {
  var v = document.getElementById('v');
  if (!v || location.protocol !== 'file:'
      || !/ecef-player\\.html$/.test(location.pathname)) return 'wait';
  var t = document.createElement('track');
  t.kind = 'subtitles'; t.label = label; t.srclang = 'und'; t.default = true;
  t.src = URL.createObjectURL(new Blob([text], {type: 'text/vtt'}));
  v.appendChild(t);
  t.track.mode = 'showing';
  return 'ok';
})(%s, %s)" (json-encode (cdr subs)) (json-encode (car subs)))
     (lambda (value _err)
       (when (and (equal value "wait") (> tries 1))
         (run-with-timer 0.2 nil #'ecef-player--inject-subtitles
                         view-id subs (1- tries)))))))

;;;; Buffer hooks

(defun ecef-player--staging-p ()
  "Return non-nil if the current buffer is an unpaired top-level staging buffer."
  (and ecef--toplevel (not (bound-and-true-p ecef-page-mode))))

(defun ecef-player--on-load ()
  "Set up the player once its page has loaded in the current buffer."
  (if (ecef-player--staging-p)
      ;; Top-level view finished loading before WM pairing; record it so
      ;; `ecef-player--on-pair' runs setup on the paired WM buffer.
      (when-let* ((entry (gethash ecef--id ecef-player--pending)))
        (setcar (nthcdr 2 entry) t))
    (unless ecef-player--loaded
      (setq ecef-player--loaded t)
      (when ecef-player--subtitles
        (ecef-player--inject-subtitles ecef--id ecef-player--subtitles)
        (setq ecef-player--subtitles nil))
      ;; Give the page the keyboard so its player keys work, but only when
      ;; the user is looking at it.
      (when (or ecef--toplevel
                (eq (window-buffer (selected-window)) (current-buffer)))
        (ecef-insert-mode)))))

(defun ecef-player--on-title (title)
  "Report a playback error announced by the player page TITLE."
  (when (and (not (ecef-player--staging-p))
             (stringp title)
             (string-prefix-p "Cannot play " title))
    (message "ecef: %s" title)))

(defun ecef-player--on-pair ()
  "Transfer player state and hooks onto a newly paired top-level WM buffer."
  (when-let* ((id ecef--id)
              (entry (gethash id ecef-player--pending)))
    (remhash id ecef-player--pending)
    (when (= (hash-table-count ecef-player--pending) 0)
      (remove-hook 'ecef-new-hook #'ecef-player--on-pair))
    (setq ecef-player--file (nth 0 entry)
          ecef-player--subtitles (nth 1 entry))
    (add-hook 'ecef-load-finished-hook #'ecef-player--on-load nil t)
    (add-hook 'ecef-title-changed-functions #'ecef-player--on-title nil t)
    (when (and (stringp ecef--title) (string-prefix-p "Cannot play " ecef--title))
      (ecef-player--on-title ecef--title))
    (when (or (nth 2 entry) (eql ecef--progress 100))
      (ecef-player--on-load))))

(defun ecef-player--forget (id)
  "Drop pending top-level player state for view ID unless it was paired.
Run when a staging buffer dies; pairing moves the view to another buffer."
  (let ((owner (gethash id ecef--views)))
    (unless (and (buffer-live-p owner) (not (eq owner (current-buffer))))
      (remhash id ecef-player--pending)
      (when (= (hash-table-count ecef-player--pending) 0)
        (remove-hook 'ecef-new-hook #'ecef-player--on-pair)))))

(defun ecef-player-command (command)
  "Send COMMAND to the player in the current buffer.
COMMAND is one of the strings \"toggle\", \"back\", \"forward\",
\"louder\", \"quieter\", \"mute\", \"faster\" or \"slower\"."
  (ecef--eval-js
   ecef--id
   (format "document.dispatchEvent(new CustomEvent('ecef-player', {detail: %s}))"
           (json-encode command))))

;;;; Commands

;;;###autoload
(defun ecef-play-video (file)
  "Play the local video or audio FILE in a new `ecef' buffer.
Formats are those Chromium plays (for example MP4/H.264, WebM/VP9,
AV1, MP3, Ogg, M4A); unsupported files show an error in the page and
the echo area.  A small FILE.vtt or FILE.srt next to FILE is shown as
subtitles.  Return the new buffer, or nil if the native bundle must
be installed first (playback then starts once it is installed)."
  (interactive (list (read-file-name "Play video: " nil nil t)))
  (setq file (expand-file-name file))
  (when (file-remote-p file)
    (user-error "ecef: Remote files cannot be played: %s" file))
  (when (file-directory-p file)
    (user-error "ecef: %s is a directory" file))
  (unless (file-readable-p file)
    (user-error "ecef: Cannot read %s" file))
  (when (ecef-native-ensure (lambda () (ecef-play-video file)))
    (let ((subs (ecef-player--subtitles file))
          (buf (ecef-new (ecef-player--url file))))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (setq ecef-player--file file
                ecef-player--subtitles subs)
          (add-hook 'ecef-load-finished-hook #'ecef-player--on-load nil t)
          (add-hook 'ecef-title-changed-functions #'ecef-player--on-title nil t)
          (when (ecef-player--staging-p)
            (puthash ecef--id (list file subs nil) ecef-player--pending)
            (add-hook 'ecef-new-hook #'ecef-player--on-pair)
            (let ((id ecef--id))
              (add-hook 'kill-buffer-hook
                        (lambda () (ecef-player--forget id)) nil t)))))
      buf)))

;;;; Dired

(defun ecef-player--video-file-p (file)
  "Return non-nil if FILE has one of `ecef-dired-video-extensions'."
  (let ((ext (file-name-extension file)))
    (and ext (member-ignore-case ext ecef-dired-video-extensions) t)))

;;;###autoload
(defun ecef-dired-play-video ()
  "Play the file at point in Dired with `ecef-play-video'.
The file must have one of `ecef-dired-video-extensions'.  ecef adds
no Dired key binding; bind this command in `dired-mode-map' yourself,
for example to \"V\" with `keymap-set'."
  (interactive)
  (let ((file (dired-get-file-for-visit)))
    (unless (and (file-regular-p file) (ecef-player--video-file-p file))
      (user-error "ecef: Not a video or audio file (see `ecef-dired-video-extensions'): %s"
                  (file-name-nondirectory file)))
    (ecef-play-video file)))

(provide 'ecef-player)
;;; ecef-player.el ends here
