;;; test-ecef-player.el --- ERT tests for ecef-player -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ecef contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Hermetic batch unit tests (no GPU, no host process) for `ecef-player.el':
;; - file:// URL and fragment encoding (spaces, Unicode, #, ?, %)
;; - SRT -> WebVTT conversion (CRLF, UTF-8 BOM, comma milliseconds, invalid)
;; - Sibling subtitle discovery (.vtt preference, .srt fallback, size cap,
;;   invalid format rejection)
;; - `ecef-play-video' argument validation and buffer-local hook installation
;; - `ecef-player--on-load', `ecef-player--on-title', and `ecef-player-command'
;; - Zero global side effects on load (`find-file-hook', `auto-mode-alist',
;;   `file-name-handler-alist', `dired-mode-map', and advice)
;; - `ecef-dired-play-video' on video vs non-video files in Dired

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'dired)
(require 'url-util)

;; When Emacs was started with LD_PRELOAD (ASan/TSan for ecef-module.so),
;; avoid propagating LD_PRELOAD to subprocesses (sh, tar, sha256sum, curl,
;; python3, emacs); /bin/sh crashes under libtsan.
(when (getenv "ECEF_TEST_SAN")
  (setenv "LD_PRELOAD" nil))

(defconst ecef-player-test--dir
  (file-name-directory (or load-file-name buffer-file-name)))

(add-to-list 'load-path (expand-file-name ".." ecef-player-test--dir))
(require 'ecef-player)

;;;; URL encoding

(ert-deftest ecef-test-player-file-url-encoding ()
  "Encode spaces, Unicode, `#', `?', and `%' while keeping `/' literal."
  (let* ((path "/tmp/dir with spaces/café #1?100%.mp4")
         (url (ecef-player--file-url path)))
    (should (string-prefix-p "file:///tmp/" url))
    (should-not (string-match-p " " url))
    (should-not (string-match-p "#" url))
    (should-not (string-match-p "\\?" url))
    (should (string-match-p "%20" url))
    (should (string-match-p "%23" url))
    (should (string-match-p "%3F" url))
    (should (string-match-p "%25" url))
    ;; Slashes stay unencoded so Chromium resolves the path hierarchy.
    (should-not (string-match-p "%2F" url))
    ;; Round-trip back to UTF-8 path.
    (should (equal (decode-coding-string
                    (url-unhex-string (string-remove-prefix "file://" url))
                    'utf-8)
                   path))))

(ert-deftest ecef-test-player-page-url-fragment ()
  "Construct player page URL with percent-encoded file:// URL in `#src='."
  (let* ((path "/tmp/a b/c#d?e%f.mp4")
         (page-url (ecef-player--url path)))
    (should (string-match "\\`file://.*ecef-player\\.html#src=\\(.*\\)\\'" page-url))
    (let ((decoded (url-unhex-string (match-string 1 page-url))))
      (should (equal decoded (ecef-player--file-url path))))))

;;;; SRT -> WebVTT conversion

(ert-deftest ecef-test-player-srt-to-vtt ()
  "Convert SRT with BOM, CRLF, and comma timestamps to WebVTT."
  (let* ((srt "\ufeff1\r\n00:00:01,500 --> 00:00:03,250\r\nHello, world!\r\n\r\n2\r\n00:00:04,000 --> 00:00:05,750\r\nLine two\r\n")
         (vtt (ecef-player--srt-to-vtt srt)))
    (should (stringp vtt))
    (should (string-prefix-p "WEBVTT\n\n" vtt))
    (should-not (string-match-p "\r" vtt))
    (should-not (string-match-p "\ufeff" vtt))
    (should (string-match-p "00:00:01\\.500 --> 00:00:03\\.250" vtt))
    (should (string-match-p "00:00:04\\.000 --> 00:00:05\\.750" vtt))
    ;; Text commas must be preserved.
    (should (string-match-p "Hello, world!" vtt)))
  ;; Non-SRT input is rejected.
  (should-not (ecef-player--srt-to-vtt "just some plain text\nno cues here\n"))
  (should-not (ecef-player--srt-to-vtt "")))

;;;; Sibling subtitle discovery

(ert-deftest ecef-test-player-subtitles-discovery ()
  "Prefer .vtt over .srt, fall back to .srt, skip oversize and non-simple files."
  (let ((tmp (make-temp-file "ecef-player-sub-" t)))
    (unwind-protect
        (let ((video (expand-file-name "clip.mp4" tmp))
              (vtt (expand-file-name "clip.vtt" tmp))
              (srt (expand-file-name "clip.srt" tmp)))
          (with-temp-file video (insert "fake"))

          ;; Neither present -> nil.
          (should-not (ecef-player--subtitles video))

          ;; .srt only -> converted to WebVTT.
          (with-temp-file srt
            (insert "1\n00:00:00,100 --> 00:00:01,000\nFrom SRT\n"))
          (let ((res (ecef-player--subtitles video)))
            (should (consp res))
            (should (equal (car res) "clip.srt"))
            (should (string-prefix-p "WEBVTT\n\n" (cdr res)))
            (should (string-match-p "From SRT" (cdr res))))

          ;; Both .vtt and .srt present -> .vtt preferred (BOM stripped).
          (with-temp-file vtt
            (insert "\ufeffWEBVTT\n\n00:00:00.200 --> 00:00:01.200\nFrom VTT\n"))
          (let ((res (ecef-player--subtitles video)))
            (should (consp res))
            (should (equal (car res) "clip.vtt"))
            (should (string-prefix-p "WEBVTT\n" (cdr res)))
            (should (string-match-p "From VTT" (cdr res))))

          ;; Invalid .vtt (non-simple / missing WEBVTT header) falls back to .srt.
          (with-temp-file vtt (insert "NOT A VALID VTT FILE\n"))
          (let ((res (ecef-player--subtitles video)))
            (should (consp res))
            (should (equal (car res) "clip.srt")))

          ;; Oversize .vtt (> ecef-player--subtitle-max-size) is skipped.
          (with-temp-file vtt
            (insert "WEBVTT\n\n" (make-string (1+ ecef-player--subtitle-max-size) ?x)))
          (let ((res (ecef-player--subtitles video)))
            (should (consp res))
            (should (equal (car res) "clip.srt")))

          ;; Oversize .srt is also skipped -> nil.
          (with-temp-file srt
            (insert "1\n00:00:00,100 --> 00:00:01,000\n"
                    (make-string (1+ ecef-player--subtitle-max-size) ?y)))
          (should-not (ecef-player--subtitles video))

          ;; Non-simple .srt (e.g. ASS/SSA style text without SRT cue line) -> nil.
          (delete-file vtt)
          (with-temp-file srt
            (insert "[Script Info]\nTitle: Not SRT\n"))
          (should-not (ecef-player--subtitles video)))
      (delete-directory tmp t))))

;;;; ecef-play-video validation, hooks, and callbacks

(ert-deftest ecef-test-player-play-video-errors ()
  "Reject directories and unreadable/missing files with `user-error'."
  (let ((tmp (make-temp-file "ecef-player-err-" t)))
    (unwind-protect
        (progn
          (should-error (ecef-play-video tmp) :type 'user-error)
          (should-error (ecef-play-video (expand-file-name "no-such-file.mp4" tmp))
                        :type 'user-error))
      (delete-directory tmp t))))

(ert-deftest ecef-test-player-play-video-hooks-and-callbacks ()
  "Install buffer-local player hooks with `ecef-new' stubbed and verify callbacks."
  (let ((tmp (make-temp-file "ecef-player-hooks-" t))
        (opened-url nil)
        (fake-buf nil)
        (eval-calls nil)
        (insert-called 0)
        (msgs nil))
    (unwind-protect
        (let ((video (expand-file-name "demo.mp4" tmp))
              (srt (expand-file-name "demo.srt" tmp)))
          (with-temp-file video (insert "mp4"))
          (with-temp-file srt
            (insert "1\n00:00:00,000 --> 00:00:01,000\nHi\n"))
          (setq fake-buf (generate-new-buffer " *ecef-player-stub*"))
          (with-current-buffer fake-buf
            (setq-local ecef--id 77)
            (setq-local ecef--toplevel nil))
          (cl-letf (((symbol-function 'ecef-native-ensure) (lambda (_cb) t))
                    ((symbol-function 'ecef-new)
                     (lambda (url)
                       (setq opened-url url)
                       fake-buf))
                    ((symbol-function 'ecef--eval-js)
                     (lambda (vid code &optional cb _world)
                       (push (list vid code) eval-calls)
                       (when cb (funcall cb "ok" nil))))
                    ((symbol-function 'ecef-insert-mode)
                     (lambda () (cl-incf insert-called)))
                    ((symbol-function 'message)
                     (lambda (fmt &rest args)
                       (push (apply #'format fmt args) msgs))))
            (let ((ret (ecef-play-video video)))
              (should (eq ret fake-buf))
              (should (equal opened-url (ecef-player--url video)))
              (with-current-buffer fake-buf
                (should (equal ecef-player--file video))
                (should (equal (car ecef-player--subtitles) "demo.srt"))
                (should (memq #'ecef-player--on-load ecef-load-finished-hook))
                (should (local-variable-p 'ecef-load-finished-hook))
                (should (memq #'ecef-player--on-title ecef-title-changed-functions))
                (should (local-variable-p 'ecef-title-changed-functions))

                ;; Title callback messages only on "Cannot play " prefix.
                (ecef-player--on-title "demo.mp4")
                (should (null msgs))
                (ecef-player--on-title "Cannot play demo.mp4: unsupported container or codec")
                (should (equal (car msgs)
                               "ecef: Cannot play demo.mp4: unsupported container or codec"))

                ;; Load callback injects subtitles and enters insert mode when visible.
                (cl-letf (((symbol-function 'window-buffer) (lambda (&optional _) fake-buf)))
                  (ecef-player--on-load))
                (should ecef-player--loaded)
                (should (null ecef-player--subtitles))
                (should (= insert-called 1))
                (should (= (length eval-calls) 1))
                (should (eql (caar eval-calls) 77))
                (should (string-match-p "text/vtt" (cadar eval-calls)))

                ;; Second on-load call is a no-op.
                (ecef-player--on-load)
                (should (= insert-called 1))
                (should (= (length eval-calls) 1))

                ;; `ecef-player-command' dispatches CustomEvent with JSON detail.
                (ecef-player-command "toggle")
                (should (= (length eval-calls) 2))
                (should (string-match-p "CustomEvent('ecef-player'" (cadar eval-calls)))
                (should (string-match-p "\"toggle\"" (cadar eval-calls)))))))
      (when (buffer-live-p fake-buf) (kill-buffer fake-buf))
      (delete-directory tmp t))))

(ert-deftest ecef-test-player-toplevel-pairing-transfer ()
  "Transfer player state, subtitles, error title, and insert mode on WM pairing."
  (let ((tmp (make-temp-file "ecef-player-pair-" t))
        (staging nil)
        (wm-buf nil)
        (eval-calls nil)
        (insert-called 0)
        (msgs nil)
        (ecef-new-hook nil))
    (unwind-protect
        (let ((video (expand-file-name "clip.mp4" tmp))
              (srt (expand-file-name "clip.srt" tmp)))
          (with-temp-file video (insert "mp4"))
          (with-temp-file srt
            (insert "1\n00:00:00,000 --> 00:00:01,000\nPaired cue\n"))
          (setq staging (generate-new-buffer " *ecef-pending*")
                wm-buf (generate-new-buffer "*ewm-surface*"))
          (with-current-buffer staging
            (setq-local ecef--id 91)
            (setq-local ecef--toplevel t))
          (cl-letf (((symbol-function 'ecef-native-ensure) (lambda (_cb) t))
                    ((symbol-function 'ecef-new) (lambda (_url) staging))
                    ((symbol-function 'ecef--eval-js)
                     (lambda (vid code &optional cb _world)
                       (push (list vid code) eval-calls)
                       (when cb (funcall cb "ok" nil))))
                    ((symbol-function 'ecef-insert-mode)
                     (lambda () (cl-incf insert-called)))
                    ((symbol-function 'message)
                     (lambda (fmt &rest args)
                       (push (apply #'format fmt args) msgs))))
            (ecef-play-video video)
            (should (memq #'ecef-player--on-pair ecef-new-hook))
            ;; Simulate load finishing on staging BEFORE WM pairing: must defer.
            (with-current-buffer staging
              (ecef-player--on-load)
              (ecef-player--on-title "Cannot play clip.mp4: err"))
            (should (= insert-called 0))
            (should (null eval-calls))
            (should (null msgs))

            ;; Simulate WM pairing onto wm-buf (ecef--pair-toplevel-buffer runs ecef-new-hook).
            (with-current-buffer wm-buf
              (setq-local ecef--id 91)
              (setq-local ecef--toplevel t)
              (setq-local ecef-page-mode t)
              (setq-local ecef--title "Cannot play clip.mp4: err")
              (run-hooks 'ecef-new-hook))
            ;; Setup ran on wm-buf: subtitles injected, insert mode entered, error messaged.
            (should (= insert-called 1))
            (should (= (length eval-calls) 1))
            (should (eql (caar eval-calls) 91))
            (should (equal (car msgs) "ecef: Cannot play clip.mp4: err"))
            ;; Hook removed once pending table is empty.
            (should-not (memq #'ecef-player--on-pair ecef-new-hook))
            (should (= (hash-table-count ecef-player--pending) 0))))
      (clrhash ecef-player--pending)
      (when (buffer-live-p staging) (kill-buffer staging))
      (when (buffer-live-p wm-buf) (kill-buffer wm-buf))
      (delete-directory tmp t))))

;;;; Dired integration & zero side-effects on load

(ert-deftest ecef-test-player-no-global-side-effects ()
  "Requiring `ecef-player' adds no hooks, key bindings, alists, or advice."
  (let* ((lisp-dir (expand-file-name ".." ecef-player-test--dir))
         (emacs-bin (expand-file-name invocation-name invocation-directory))
         (probe
          "(progn
             (require 'dired)
             (require 'nadvice)
             (let* ((advice-of (lambda (sym)
                                 (let (res)
                                   (advice-mapc (lambda (fn props) (push (cons fn props) res)) sym)
                                   (nreverse res))))
                    (snap (lambda ()
                            (list (copy-sequence find-file-hook)
                                  (copy-sequence file-name-handler-alist)
                                  (copy-sequence auto-mode-alist)
                                  (copy-tree dired-mode-map)
                                  (funcall advice-of 'find-file-noselect)
                                  (funcall advice-of 'find-file)
                                  (funcall advice-of 'dired-find-file))))
                    (before (funcall snap)))
               (require 'ecef-player)
               (let ((after (funcall snap)))
                 (unless (equal before after)
                   (princ (format \"MISMATCH\\nbefore=%S\\nafter=%S\\n\" before after))
                   (kill-emacs 1)))
               (kill-emacs 0)))")
         (out-buf (generate-new-buffer " *ecef-player-probe*")))
    (unwind-protect
        (let ((rc (call-process emacs-bin nil out-buf nil
                                "-Q" "--batch" "-L" lisp-dir
                                "--eval" probe)))
          (should (eql rc 0)))
      (kill-buffer out-buf))))

(ert-deftest ecef-test-player-dired-play-video ()
  "Verify `ecef-dired-play-video' plays video files and rejects non-videos."
  (let ((tmp (make-temp-file "ecef-player-dired-" t))
        (dbuf nil)
        (played nil))
    (unwind-protect
        (let ((mp4 (expand-file-name "clip.mp4" tmp))
              (upper (expand-file-name "CLIP2.MP4" tmp))
              (txt (expand-file-name "notes.txt" tmp))
              (subdir (expand-file-name "trick.mp4" tmp)))
          (with-temp-file mp4 (insert "mp4"))
          (with-temp-file upper (insert "mp4"))
          (with-temp-file txt (insert "hello"))
          (make-directory subdir)

          (setq dbuf (dired-noselect tmp))
          (with-current-buffer dbuf
            (cl-letf (((symbol-function 'ecef-play-video)
                       (lambda (f) (push f played))))
              ;; .mp4 -> ecef-play-video called with that file.
              (dired-goto-file mp4)
              (ecef-dired-play-video)
              (should (equal played (list mp4)))

              ;; Case-insensitive .MP4 -> ecef-play-video called.
              (dired-goto-file upper)
              (ecef-dired-play-video)
              (should (equal (car played) upper))

              ;; .txt -> user-error, no call.
              (dired-goto-file txt)
              (should-error (ecef-dired-play-video) :type 'user-error)
              (should (= (length played) 2))

              ;; Directory ending in .mp4 -> user-error, no call.
              (dired-goto-file subdir)
              (should-error (ecef-dired-play-video) :type 'user-error)
              (should (= (length played) 2)))))
      (when (buffer-live-p dbuf) (kill-buffer dbuf))
      (delete-directory tmp t))))

(provide 'test-ecef-player)
;;; test-ecef-player.el ends here
