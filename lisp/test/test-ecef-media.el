;;; test-ecef-media.el --- ERT tests for media sniffer, downloader, and *ecef-downloads* -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ecef contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Hermetic unit tests for `ecef-media.el': filename sanitization, candidate
;; and variant formatting, refusal messages (DRM, live, missing ffmpeg),
;; non-clobbering paths, `*ecef-downloads*' UI (progress, cancel, open file,
;; open directory), and ffmpeg `-protocol_whitelist file,crypto' enforcement.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'subr-x)

(defconst ecef-media-test--dir
  (file-name-directory (or load-file-name buffer-file-name)))

(add-to-list 'load-path (expand-file-name ".." ecef-media-test--dir))
(require 'ecef)

(ert-deftest ecef-test-media-sanitize-filename ()
  "Sanitize untrusted titles and prevent path traversal."
  (should (equal (ecef--media-sanitize-filename "../../etc/passwd" ".mp4")
                 "etc_passwd.mp4"))
  (should (equal (ecef--media-sanitize-filename "..." ".mp4")
                 "media.mp4"))
  (should (equal (ecef--media-sanitize-filename "already.mp4" ".mp4")
                 "already.mp4"))
  (let ((s (ecef--media-sanitize-filename "My Video: 1080p / Test?\n\t" ".mp4")))
    (should-not (string-match-p "[/:?\\]" s))
    (should (string-suffix-p ".mp4" s))))

(ert-deftest ecef-test-media-format-candidate-and-variant ()
  "Format completing-read candidates with title, type, resolution, bitrate, size."
  (let* ((master-item
          '(:url "https://example.com/hls/master.m3u8"
            :kind "hls"
            :type "HLS"
            :title "Sample Talk"
            :size -1
            :hls_status "master"
            :variants [(:url "https://example.com/hls/720p.m3u8"
                        :width 1280 :height 720 :bandwidth 3500000
                        :audio_url "https://example.com/hls/audio.m3u8"
                        :audio_name "English")
                       (:url "https://example.com/hls/360p.m3u8"
                        :width 640 :height 360 :bandwidth 800000)]))
         (cand (ecef--media-format-candidate master-item 1))
         (var-str (ecef--media-format-variant (aref (plist-get master-item :variants) 0))))
    (should (string-match-p "Sample Talk" cand))
    (should (string-match-p "\\[HLS\\]" cand))
    (should (string-match-p "720p 3\\.5 Mbps" cand))
    (should (string-match-p "360p 800 kbps" cand))
    (should (string-match-p "1280x720 (720p)" var-str))
    (should (string-match-p "3\\.5 Mbps" var-str))
    (should (string-match-p "\\+ audio (English)" var-str)))
  (let* ((mp4-item '(:url "https://example.com/clip.mp4"
                     :kind "video" :type "MP4" :title "Direct Clip"
                     :size 2097152))
         (cand (ecef--media-format-candidate mp4-item 2)))
    (should (string-match-p "Direct Clip" cand))
    (should (string-match-p "\\[MP4\\]" cand))
    (should (string-match-p "2\\.0 MiB" cand))))

(ert-deftest ecef-test-media-refusals-and-ffmpeg-missing ()
  "Refuse DRM, live, and missing ffmpeg for HLS; allow direct MP4 without ffmpeg."
  (let ((sent nil)
        (msgs nil)
        (tmp (make-temp-file "ecef-media-ert-" t)))
    (unwind-protect
        (let ((ecef-media-download-directory tmp)
              (ecef--downloads nil))
          (cl-letf (((symbol-function 'ecef--send)
                     (lambda (vid type &optional data _serial _flags)
                       (push (list vid type data) sent)))
                    ((symbol-function 'message)
                     (lambda (fmt &rest args)
                       (push (apply #'format fmt args) msgs))))
            ;; DRM refused
            (should-not
             (ecef-media-start-download
              1 '(:url "https://example.com/drm.m3u8" :kind "hls" :type "HLS"
                  :hls_status "drm" :hls_error "DRM-protected stream (SAMPLE-AES) is not supported")))
            (should (string-match-p "DRM-protected" (car msgs)))
            (should (null sent))

            ;; Live refused
            (should-not
             (ecef-media-start-download
              1 '(:url "https://example.com/live.m3u8" :kind "hls" :type "HLS"
                  :hls_status "live" :hls_error "Live HLS streams are not supported")))
            (should (string-match-p "Live HLS" (car msgs)))
            (should (null sent))

            ;; Missing ffmpeg refused for HLS with clear message
            (let ((ecef-media-ffmpeg-program "ecef-nonexistent-ffmpeg-binary-xyz"))
              (should-not
               (ecef-media-start-download
                1 '(:url "https://example.com/vod.m3u8" :kind "hls" :type "HLS"
                    :title "Movie" :hls_status "vod")))
              (should (string-match-p "ffmpeg is required" (car msgs)))
              (should (null sent))

              ;; Direct MP4 STILL succeeds even when ffmpeg is missing
              (should
               (ecef-media-start-download
                1 '(:url "https://example.com/direct.mp4" :kind "video" :type "MP4"
                    :title "DirectVideo")))
              (should (= (length sent) 1))
              (let ((req (car sent)))
                (should (= (nth 1 req) ecef--cmd-media-download))
                (should (equal (plist-get (nth 2 req) :kind) "direct"))
                (should (string-suffix-p "DirectVideo.mp4"
                                         (plist-get (nth 2 req) :path)))))))
      (delete-directory tmp t))))

(ert-deftest ecef-test-media-downloads-buffer-and-actions ()
  "Verify `*ecef-downloads*' displays progress, cancels with temp cleanup, and opens files/dirs."
  (let* ((tmp (make-temp-file "ecef-dl-buf-" t))
         (fake-temp-dir (make-temp-file "/tmp/ecef-media-ert-" t))
         (done-file (expand-file-name "finished.mp4" tmp))
         (ecef--downloads nil)
         (actions nil)
         (opened-files nil)
         (opened-dirs nil)
         (goto-files nil))
    (unwind-protect
        (progn
          (with-temp-file done-file (insert "mp4data"))
          (cl-letf (((symbol-function 'ecef--download-action)
                     (lambda (vid id action &optional _path)
                       (push (list vid id action) actions)))
                    ((symbol-function 'browse-url-xdg-open)
                     (lambda (p &optional _) (push p opened-files)))
                    ((symbol-function 'dired)
                     (lambda (d &optional _) (push d opened-dirs)))
                    ((symbol-function 'dired-goto-file)
                     (lambda (p) (push p goto-files))))
            ;; Seed an active HLS download and a completed direct download
            (ecef--handle-download
             1 `(:id 10 :kind "hls" :state "progress"
                 :filename "stream.mp4" :path ,(expand-file-name "stream.mp4" tmp)
                 :segments_done 3 :segments_total 10
                 :received 1048576 :speed 524288))
            (plist-put (alist-get 10 ecef--downloads) :temp-dir fake-temp-dir)
            (ecef--handle-download
             1 `(:id 11 :kind "direct" :state "progress"
                 :filename "finished.mp4" :path ,done-file
                 :received 100 :total 100))
            (ecef--handle-download
             1 `(:id 11 :state "completed" :path ,done-file))

            (ecef-downloads)
            (with-current-buffer "*ecef-downloads*"
              (should (derived-mode-p 'ecef-downloads-mode))
              (let ((txt (buffer-string)))
                (should (string-match-p "stream\\.mp4" txt))
                (should (string-match-p "3/10 segs" txt))
                (should (string-match-p "512\\.0 KiB/s" txt))
                (should (string-match-p "finished\\.mp4" txt))
                (should (string-match-p "completed" txt)))

              ;; Open completed file (#11) and its directory
              (goto-char (point-min))
              (while (and (not (eobp)) (not (eql (tabulated-list-get-id) 11)))
                (forward-line 1))
              (should (eql (tabulated-list-get-id) 11))
              (ecef-downloads-open-file)
              (should (equal opened-files (list done-file)))
              (ecef-downloads-open-directory)
              (should (equal goto-files (list done-file)))
              (should (equal (mapcar #'directory-file-name opened-dirs)
                             (list (directory-file-name tmp))))

              ;; Cancel active HLS download (#10) -> cleans temp dir & sends cancel
              (goto-char (point-min))
              (while (and (not (eobp)) (not (eql (tabulated-list-get-id) 10)))
                (forward-line 1))
              (should (eql (tabulated-list-get-id) 10))
              (ecef-downloads-cancel)
              (should (eq (plist-get (alist-get 10 ecef--downloads) :state) 'cancelled))
              (should-not (file-exists-p fake-temp-dir))
              (should (equal (car actions) '(1 10 "cancel"))))))
      (when (get-buffer "*ecef-downloads*")
        (kill-buffer "*ecef-downloads*"))
      (when (file-exists-p fake-temp-dir)
        (delete-directory fake-temp-dir t))
      (delete-directory tmp t))))

(ert-deftest ecef-test-media-ffmpeg-protocol-whitelist ()
  "Verify ffmpeg invocation enforces `-protocol_whitelist file,crypto' and rejects remote URIs."
  (let ((args (ecef--media-build-ffmpeg-args "/tmp/a.m3u8" "/tmp/b.m3u8" "/tmp/out.mp4")))
    (should (member "-nostdin" args))
    (should (member "-protocol_whitelist" args))
    (should (member "file,crypto" args))
    (should (member "-allowed_extensions" args))
    (should (member "ALL" args))
    (should (member "-map" args)))
  ;; When ffmpeg is available, prove a playlist containing an http:// URI fails
  ;; under `-protocol_whitelist file,crypto' instead of fetching.
  (when-let* ((ffmpeg (executable-find "ffmpeg")))
    (let* ((tmp (make-temp-file "ecef-ff-wl-" t))
           (pl (expand-file-name "bad.m3u8" tmp))
           (out (expand-file-name "out.mp4" tmp)))
      (unwind-protect
          (progn
            (with-temp-file pl
              (insert "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:2\n"
                      "#EXTINF:2.0,\nhttp://127.0.0.1:1/should-not-fetch.ts\n"
                      "#EXT-X-ENDLIST\n"))
            (let* ((argv (ecef--media-build-ffmpeg-args pl nil out))
                   (rc (apply #'call-process ffmpeg nil nil nil argv)))
              (should-not (= rc 0))
              (should-not (file-exists-p out))))
        (delete-directory tmp t)))))

(ert-deftest ecef-test-media-dangling-symlink-and-staged-path ()
  "Verify unique-path and staged-path avoid dangling symlinks and stay in dest dir."
  (let* ((tmp (make-temp-file "ecef-sym-" t))
         (link (expand-file-name "video.mp4" tmp)))
    (unwind-protect
        (progn
          (make-symbolic-link "/nonexistent/target/file" link)
          (should (file-symlink-p link))
          (should-not (file-exists-p link))
          (let ((u (ecef--download-unique-path "video.mp4" tmp)))
            (should-not (equal u link))
            (should (equal (file-name-nondirectory u) "video-1.mp4")))
          (let ((st (ecef--media-make-staged-path tmp "video.mp4" 42)))
            (should (equal (directory-file-name (file-name-directory st))
                           (directory-file-name tmp)))
            (should (string-prefix-p "." (file-name-nondirectory st)))
            (should (string-suffix-p ".ecef-part.mp4" st))))
      (delete-directory tmp t))))

(ert-deftest ecef-test-media-rename-error-cleanup ()
  "Verify rename-file failure in ffmpeg sentinel cleans temp/staged files and marks failed."
  (let* ((dest-dir (make-temp-file "ecef-ren-dest-" t))
         (tdir (make-temp-file "/tmp/ecef-media-ren-" t))
         (pl (expand-file-name "local.m3u8" tdir))
         (target (expand-file-name "out.mp4" dest-dir))
         (ecef--downloads nil)
         (actions nil)
         (sentinel-fn nil)
         (staged-captured nil))
    (unwind-protect
        (progn
          (with-temp-file pl (insert "#EXTM3U\n#EXT-X-ENDLIST\n"))
          (let ((entry (list :id 55 :view 1 :url "http://x/a.m3u8"
                             :filename "out.mp4" :path target :kind "hls"
                             :state 'downloading)))
            (push (cons 55 entry) ecef--downloads)
            (cl-letf (((symbol-function 'ecef--media-ffmpeg-executable)
                       (lambda () "/usr/bin/true"))
                      ((symbol-function 'ecef--download-action)
                       (lambda (vid id act &optional _) (push (list vid id act) actions)))
                      ((symbol-function 'make-process)
                       (lambda (&rest args)
                         (setq sentinel-fn (plist-get args :sentinel))
                         (let ((cmd (plist-get args :command)))
                           (setq staged-captured (car (last cmd)))
                           (with-temp-file staged-captured (insert "fake-mp4")))
                         'fake-proc))
                      ((symbol-function 'process-status) (lambda (_) 'exit))
                      ((symbol-function 'process-exit-status) (lambda (_) 0))
                      ((symbol-function 'rename-file)
                       (lambda (&rest _) (error "Simulated ENOSPC"))))
              (ecef--media-start-ffmpeg-merge
               entry `(:temp_dir ,tdir :playlist_path ,pl :path ,target))
              (should (functionp sentinel-fn))
              (should (stringp staged-captured))
              (should (file-exists-p staged-captured))
              (funcall sentinel-fn 'fake-proc "finished\n")
              (should (eq (plist-get entry :state) 'failed))
              (should (string-match-p "ENOSPC" (or (plist-get entry :error) "")))
              (should-not (file-exists-p staged-captured))
              (should-not (file-exists-p tdir))
              (should (equal (car actions) '(1 55 "cleanup"))))))
      (when (file-exists-p tdir) (delete-directory tdir t))
      (delete-directory dest-dir t))))

(ert-deftest ecef-test-media-host-down-exit-and-modeline ()
  "Verify host-down & exit cleanup, merging active check, and HLS mode-line %."
  (let* ((dest-dir (make-temp-file "ecef-hd-dest-" t))
         (tdir1 (make-temp-file "/tmp/ecef-media-hd1-" t))
         (tdir2 (make-temp-file "/tmp/ecef-media-hd2-" t))
         (staged1 (expand-file-name ".a.1.ecef-part.mp4" dest-dir))
         (staged2 (expand-file-name ".b.2.ecef-part.mp4" dest-dir))
         (ecef--downloads nil)
         (ecef--media-pending-lists (make-hash-table :test 'eql))
         (killed nil))
    (unwind-protect
        (progn
          (with-temp-file staged1 (insert "part1"))
          (with-temp-file staged2 (insert "part2"))
          (puthash 99 (lambda (_) nil) ecef--media-pending-lists)
          (push (cons 1 (list :id 1 :view 7 :filename "a.mp4" :kind "hls"
                              :state 'downloading :segments-done 3 :segments-total 10
                              :received 1000 :total 0 :temp-dir tdir1 :staged-path staged1
                              :ffmpeg-proc 'fake-p1))
                ecef--downloads)
          ;; Mode-line indicator shows HLS segment percentage
          (should (equal (ecef--active-download-indicator) "[dl 30%]"))
          ;; Merging counts as active download for view close deferral
          (plist-put (alist-get 1 ecef--downloads) :state 'merging)
          (should (ecef--view-has-active-downloads-p 7))

          ;; Host down cleans pending lists, kills ffmpeg, removes temp & staged, marks failed
          (cl-letf (((symbol-function 'process-live-p) (lambda (_) t))
                    ((symbol-function 'delete-process) (lambda (p) (push p killed))))
            (ecef--media-handle-host-down "host died")
            (should (= (hash-table-count ecef--media-pending-lists) 0))
            (should (equal killed '(fake-p1)))
            (should (eq (plist-get (alist-get 1 ecef--downloads) :state) 'failed))
            (should-not (file-exists-p tdir1))
            (should-not (file-exists-p staged1))

            ;; Exit hook cleans up any remaining active temp/staged/proc
            (push (cons 2 (list :id 2 :view 8 :filename "b.mp4" :kind "hls"
                                :state 'merging :temp-dir tdir2 :staged-path staged2
                                :ffmpeg-proc 'fake-p2))
                  ecef--downloads)
            (ecef--media-cleanup-on-exit)
            (should (member 'fake-p2 killed))
            (should-not (file-exists-p tdir2))
            (should-not (file-exists-p staged2))))
      (when (file-exists-p tdir1) (delete-directory tdir1 t))
      (when (file-exists-p tdir2) (delete-directory tdir2 t))
      (delete-directory dest-dir t))))

(ert-deftest ecef-test-media-standalone-load-and-exit ()
  "Loading `ecef-media' without `ecef' exits cleanly via `kill-emacs-hook'."
  (let* ((lisp-dir (expand-file-name ".." ecef-media-test--dir))
         (emacs-bin (expand-file-name invocation-name invocation-directory))
         (rc (call-process emacs-bin nil nil nil
                           "-Q" "--batch" "-L" lisp-dir
                           "-l" "ecef-media"
                           "--eval" "(kill-emacs 0)")))
    (should (= rc 0))))

(provide 'test-ecef-media)
;;; test-ecef-media.el ends here
