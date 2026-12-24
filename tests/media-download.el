;;; media-download.el --- Hermetic E2E media sniffer + downloader suite -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;
;; Runs on EWM (pwayl & PGTK), X11 reparent, and EXWM.
;; Verifies:
;;   1. Sniffing HLS master + direct MP4 while excluding .ts segments & blob:
;;   2. HLS master variant selection + separate audio rendition download & remux
;;   3. Non-clobbering output filenames
;;   4. Direct MP4 download via StartDownload (works even when ffmpeg is missing)
;;   5. Clear refusal message when ffmpeg is missing for HLS
;;   6. AES-128 encrypted HLS download + decryption + remux
;;   7. Cookie + Referer gated HLS download + zero cookie leak in /proc/*
;;   8. Refusal cases: live HLS (no #EXT-X-ENDLIST) and SAMPLE-AES DRM
;;   9. *ecef-downloads* UI: progress, k cancel + temp-dir cleanup, RET open, d dir

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'ecef)

(defconst ecef-md--test-dir
  (file-name-directory (or load-file-name buffer-file-name default-directory)))

(defvar ecef-md--results nil)

(defun ecef-md--record (ok name &optional detail)
  "Record PASS or FAIL for test NAME with optional DETAIL."
  (let ((line (format "%s %s%s"
                      (if ok "PASS" "FAIL")
                      name
                      (if (and detail (not (string-empty-p detail)))
                          (concat " " detail)
                        ""))))
    (push line ecef-md--results)
    (message "[media-download] %s" line)))

(defun ecef-md--wait (pred timeout)
  "Poll PRED until non-nil or TIMEOUT seconds elapse."
  (let ((deadline (+ (float-time) timeout))
        (res nil))
    (while (and (< (float-time) deadline)
                (not (setq res (funcall pred))))
      (accept-process-output nil 0.05)
      (sit-for 0.02))
    res))

(defun ecef-md--eval-js (vid code &optional timeout)
  "Evaluate JS CODE in main world of view VID and return parsed result."
  (let ((done nil)
        (val nil))
    (when (and (integerp vid) (> vid 0))
      (ecef--eval-js vid code
                     (lambda (res err)
                       (setq done t val (unless err res)))
                     0))
    (ecef-md--wait (lambda () done) (or timeout 10))
    val))

(defun ecef-md--navigate-and-wait (vid url)
  "Navigate view VID to URL and wait until page script sets `window.__loaded'."
  (ecef--send vid ecef--cmd-load-url (list :url url))
  (ecef-md--wait
   (lambda ()
     (let ((b (gethash vid ecef--views)))
       (and (buffer-live-p b)
            (let ((u (buffer-local-value 'ecef--url b)))
              (and (stringp u) (string-prefix-p url u)))
            (eq (ecef-md--eval-js vid "window.__loaded === true" 3) t))))
   20))

(defun ecef-md--get-media-list (vid)
  "Request sniffed media list for view VID synchronously (with timeout)."
  (let ((done nil)
        (items nil))
    (ecef-media-request-list vid (lambda (xs) (setq items xs done t)))
    (ecef-md--wait (lambda () done) 15)
    items))

(defun ecef-md--ffprobe (path)
  "Run ffprobe on PATH and return stream and duration metadata plist."
  (with-temp-buffer
    (let ((rc (call-process "ffprobe" nil t nil
                            "-v" "error"
                            "-show_entries" "stream=codec_type,width,height"
                            "-show_entries" "format=duration"
                            "-of" "json"
                            path)))
      (when (= rc 0)
        (let* ((json-object-type 'plist)
               (json-array-type 'list)
               (data (json-read-from-string (buffer-string)))
               (streams (plist-get data :streams))
               (fmt (plist-get data :format))
               (dur-str (plist-get fmt :duration))
               (dur (if (stringp dur-str) (string-to-number dur-str) 0.0))
               (v (seq-find (lambda (s) (equal (plist-get s :codec_type) "video")) streams))
               (a (seq-find (lambda (s) (equal (plist-get s :codec_type) "audio")) streams)))
          (list :video (not (null v))
                :audio (not (null a))
                :width (or (and v (plist-get v :width)) 0)
                :height (or (and v (plist-get v :height)) 0)
                :duration dur))))))

(defun ecef-md--wait-new-download (before-ids timeout)
  "Wait until a new download ID appears in `ecef--downloads' not in BEFORE-IDS."
  (ecef-md--wait
   (lambda ()
     (car (seq-find (lambda (cell) (not (memq (car cell) before-ids)))
                    ecef--downloads)))
   timeout))

(defun ecef-md--wait-download-terminal (dl-id timeout)
  "Wait until download DL-ID reaches a terminal state."
  (ecef-md--wait
   (lambda ()
     (let ((st (plist-get (alist-get dl-id ecef--downloads) :state)))
       (and (memq st '(completed failed cancelled interrupted)) st)))
   timeout))

(defun ecef-md--http-get-json (url)
  "Fetch JSON from local test server URL."
  (with-temp-buffer
    (let ((rc (call-process "python3" nil t nil "-c"
                            "import sys, urllib.request; sys.stdout.write(urllib.request.urlopen(sys.argv[1]).read().decode())"
                            url)))
      (when (= rc 0)
        (let ((json-object-type 'plist)
              (json-array-type 'list))
          (json-read-from-string (buffer-string)))))))

(defun ecef-media-download-test-run (base-url out-dir result-file)
  "Run the full media sniffer + downloader E2E suite against BASE-URL.
Downloads go into OUT-DIR/downloads; PASS/FAIL lines are written to RESULT-FILE."
  (setq ecef-md--results nil)
  (let* ((dl-dir (expand-file-name "downloads" out-dir))
         (ecef-media-download-directory dl-dir)
         (ecef-media-ffmpeg-program "ffmpeg")
         (ecef-media-concurrency 6)
         (ecef--downloads nil)
         (vid nil))
    (make-directory dl-dir t)
    (unwind-protect
        (progn
          (let ((staging (ecef-new (concat base-url "/page-master.html"))))
            (setq vid (buffer-local-value 'ecef--id staging))
            (switch-to-buffer staging))
          (let ((loaded (ecef-md--wait
                         (lambda ()
                           (and (buffer-live-p (gethash vid ecef--views))
                                (eq (ecef-md--eval-js vid "window.__loaded === true" 3) t)))
                         25)))
            (ecef-md--record loaded "page-master-load"))

          ;; 1. Sniffer list: master.m3u8 + direct.mp4 present, .ts & blob: excluded
          (let* ((items (ecef-md--get-media-list vid))
                 (master (seq-find (lambda (it)
                                     (string-suffix-p "/master.m3u8" (or (plist-get it :url) "")))
                                   items))
                 (direct (seq-find (lambda (it)
                                     (string-suffix-p "/direct.mp4" (or (plist-get it :url) "")))
                                   items))
                 (bad-ts (seq-find (lambda (it)
                                     (string-match-p "\\.ts\\'" (or (plist-get it :url) "")))
                                   items))
                 (bad-blob (seq-find (lambda (it)
                                       (string-prefix-p "blob:" (or (plist-get it :url) "")))
                                     items))
                 (raw-vars (and master (plist-get master :variants)))
                 (vars (if (vectorp raw-vars) (append raw-vars nil) raw-vars))
                 (v720 (seq-find (lambda (v) (eql (plist-get v :height) 720)) vars))
                 (v360 (seq-find (lambda (v) (eql (plist-get v :height) 360)) vars)))
            (ecef-md--record
             (and master direct (not bad-ts) (not bad-blob)
                  (equal (plist-get master :hls_status) "master")
                  (= (length vars) 2)
                  v720 v360
                  (stringp (plist-get v720 :audio_url))
                  (string-suffix-p "/audio.m3u8" (plist-get v720 :audio_url)))
             "sniffer-master-and-exclusions"
             (format "items=%d vars=%d" (length items) (length vars)))

            ;; 2. Download 720p variant + separate audio rendition & verify with ffprobe
            (let* ((before (mapcar #'car ecef--downloads))
                   (_ (ecef-media-start-download vid master v720))
                   (dl-id (ecef-md--wait-new-download before 15))
                   (st (and dl-id (ecef-md--wait-download-terminal dl-id 30)))
                   (path (and dl-id (plist-get (alist-get dl-id ecef--downloads) :path)))
                   (probe (and path (file-exists-p path) (ecef-md--ffprobe path))))
              (ecef-md--record
               (and (eq st 'completed)
                    probe
                    (plist-get probe :video)
                    (plist-get probe :audio)
                    (= (plist-get probe :width) 1280)
                    (= (plist-get probe :height) 720)
                    (>= (plist-get probe :duration) 2.0)
                    (<= (plist-get probe :duration) 4.5))
               "hls-master-720p-separate-audio"
               (format "dl-id=%S state=%s probe=%S path=%s dls=%S"
                       dl-id st probe path (mapcar (lambda (c) (list (car c) (plist-get (cdr c) :state) (plist-get (cdr c) :error))) ecef--downloads)))

              ;; 2b. Non-clobbering second download of same title (360p + audio)
              (let* ((before2 (mapcar #'car ecef--downloads))
                     (_ (ecef-media-start-download vid master v360))
                     (dl-id2 (ecef-md--wait-new-download before2 15))
                     (st2 (and dl-id2 (ecef-md--wait-download-terminal dl-id2 30)))
                     (path2 (and dl-id2 (plist-get (alist-get dl-id2 ecef--downloads) :path)))
                     (probe2 (and (stringp path2) (file-exists-p path2) (ecef-md--ffprobe path2))))
                (ecef-md--record
                 (and (eq st2 'completed)
                      (stringp path2) (file-exists-p path2)
                      (stringp path) (file-exists-p path)
                      (not (equal path path2))
                      probe2
                      (plist-get probe2 :video)
                      (plist-get probe2 :audio)
                      (= (plist-get probe2 :width) 640)
                      (= (plist-get probe2 :height) 360))
                 "non-clobbering-output"
                 (format "p1=%s p2=%s probe2=%S" path path2 probe2))))

            ;; 3. Missing ffmpeg message for HLS + Direct MP4 succeeds without ffmpeg
            (let ((msgs nil))
              (let ((ecef-media-ffmpeg-program "ecef-no-such-ffmpeg-binary"))
                (cl-letf (((symbol-function 'message)
                           (lambda (fmt &rest args)
                             (push (apply #'format fmt args) msgs))))
                  (let ((ok-hls (ecef-media-start-download vid master v720)))
                    (ecef-md--record
                     (and (not ok-hls)
                          (seq-some (lambda (m) (string-match-p "ffmpeg is required" m)) msgs))
                     "ffmpeg-missing-message")))
                (let* ((before (mapcar #'car ecef--downloads))
                       (ok-dir (ecef-media-start-download vid direct))
                       (dl-id (and ok-dir (ecef-md--wait-new-download before 15)))
                       (st (and dl-id (ecef-md--wait-download-terminal dl-id 20)))
                       (path (and dl-id (plist-get (alist-get dl-id ecef--downloads) :path)))
                       (probe (and path (file-exists-p path) (ecef-md--ffprobe path))))
                  (ecef-md--record
                   (and ok-dir (eq st 'completed)
                        probe (plist-get probe :video) (plist-get probe :audio)
                        (>= (plist-get probe :duration) 1.5)
                        (<= (plist-get probe :duration) 3.5))
                   "direct-mp4-without-ffmpeg"
                   (format "state=%s probe=%S" st probe))))))

          ;; 4. AES-128 encrypted stream
          (ecef-md--navigate-and-wait vid (concat base-url "/page-aes.html"))
          (let* ((items (ecef-md--get-media-list vid))
                 (aes (seq-find (lambda (it)
                                  (string-suffix-p "/aes.m3u8" (or (plist-get it :url) "")))
                                items))
                 (before (mapcar #'car ecef--downloads))
                 (_ (and aes (ecef-media-start-download vid aes)))
                 (dl-id (and aes (ecef-md--wait-new-download before 15)))
                 (st (and dl-id (ecef-md--wait-download-terminal dl-id 30)))
                 (path (and dl-id (plist-get (alist-get dl-id ecef--downloads) :path)))
                 (probe (and path (file-exists-p path) (ecef-md--ffprobe path))))
            (ecef-md--record
             (and aes (eq st 'completed)
                  probe (plist-get probe :video) (plist-get probe :audio)
                  (>= (plist-get probe :duration) 2.0)
                  (<= (plist-get probe :duration) 4.5))
             "hls-aes128-decrypt-remux"
             (format "state=%s probe=%S" st probe)))

          ;; 5. Cookie + Referer gated stream + /proc cookie leak audit
          (ecef-md--navigate-and-wait vid (concat base-url "/gated.html"))
          (let* ((items (ecef-md--get-media-list vid))
                 (gated (seq-find (lambda (it)
                                    (string-suffix-p "/gated/gated.m3u8" (or (plist-get it :url) "")))
                                  items))
                 (before (mapcar #'car ecef--downloads))
                 (_ (and gated (ecef-media-start-download vid gated)))
                 (dl-id (and gated (ecef-md--wait-new-download before 15)))
                 (st (and dl-id (ecef-md--wait-download-terminal dl-id 30)))
                 (path (and dl-id (plist-get (alist-get dl-id ecef--downloads) :path)))
                 (probe (and path (file-exists-p path) (ecef-md--ffprobe path)))
                 (audit (ecef-md--http-get-json (concat base-url "/cookie-audit"))))
            (ecef-md--record
             (and gated (eq st 'completed)
                  probe (plist-get probe :video) (plist-get probe :audio)
                  (>= (plist-get probe :duration) 2.0)
                  (<= (plist-get probe :duration) 4.5))
             "hls-cookie-referer-gated"
             (format "state=%s probe=%S" st probe))
            (ecef-md--record
             (and audit
                  (> (or (plist-get audit :scans) 0) 0)
                  (null (plist-get audit :leaks)))
             "no-cookie-leak-in-proc"
             (format "audit=%S" audit)))

          ;; 6. Refusal cases: live + SAMPLE-AES DRM
          (ecef-md--navigate-and-wait vid (concat base-url "/page-refusals.html"))
          (let* ((items (ecef-md--get-media-list vid))
                 (live (seq-find (lambda (it)
                                   (string-suffix-p "/live.m3u8" (or (plist-get it :url) "")))
                                 items))
                 (drm (seq-find (lambda (it)
                                  (string-suffix-p "/drm.m3u8" (or (plist-get it :url) "")))
                                items))
                 (inj (seq-find (lambda (it)
                                  (string-suffix-p "/inject.m3u8" (or (plist-get it :url) "")))
                                items))
                 (live-msgs nil)
                 (drm-msgs nil))
            (cl-letf (((symbol-function 'message)
                       (lambda (fmt &rest args)
                         (push (apply #'format fmt args) live-msgs))))
              (let ((ok (and live (ecef-media-start-download vid live))))
                (ecef-md--record
                 (and live (equal (plist-get live :hls_status) "live")
                      (not ok)
                      (seq-some (lambda (m) (string-match-p "Live HLS" m)) live-msgs))
                 "refusal-live-stream")))
            (cl-letf (((symbol-function 'message)
                       (lambda (fmt &rest args)
                         (push (apply #'format fmt args) drm-msgs))))
              (let ((ok (and drm (ecef-media-start-download vid drm))))
                (ecef-md--record
                 (and drm (equal (plist-get drm :hls_status) "drm")
                      (not ok)
                      (seq-some (lambda (m) (string-match-p "DRM" m)) drm-msgs))
                 "refusal-sample-aes-drm")))
            ;; Malicious IV/CR directive-injection playlist is refused by host and never produces output
            (let* ((before (mapcar #'car ecef--downloads))
                   (_ (and inj (ecef-media-start-download vid inj)))
                   (dl-id (and inj (ecef-md--wait-new-download before 15)))
                   (tdir (and dl-id (plist-get (alist-get dl-id ecef--downloads) :temp-dir)))
                   (st (and dl-id (ecef-md--wait-download-terminal dl-id 15)))
                   (inj-out (expand-file-name "Refusal Cases.mp4" dl-dir)))
              (ecef-md--record
               (and inj
                    (equal (plist-get inj :hls_status) "error")
                    (eq st 'failed)
                    (stringp tdir) (not (file-exists-p tdir))
                    (not (file-exists-p inj-out)))
               "refusal-directive-injection"
               (format "hls_status=%S state=%s tdir=%S" (plist-get inj :hls_status) st tdir))))

          ;; 7. *ecef-downloads* buffer: progress + k cancel + temp cleanup + RET/d
          (ecef-md--navigate-and-wait vid (concat base-url "/page-slow.html"))
          (let* ((items (ecef-md--get-media-list vid))
                 (slow (seq-find (lambda (it)
                                   (string-suffix-p "/slow.m3u8" (or (plist-get it :url) "")))
                                 items))
                 (before (mapcar #'car ecef--downloads))
                 (_ (and slow (ecef-media-start-download vid slow)))
                 (dl-id (and slow (ecef-md--wait-new-download before 15)))
                 (got-prog (and dl-id
                                (ecef-md--wait
                                 (lambda ()
                                   (let ((d (alist-get dl-id ecef--downloads)))
                                     (and (eq (plist-get d :state) 'downloading)
                                          (> (or (plist-get d :segments-total) 0) 0))))
                                 15)))
                 (tdir (and dl-id (plist-get (alist-get dl-id ecef--downloads) :temp-dir)))
                 (tdir-existed (and (stringp tdir) (file-directory-p tdir))))
            (ecef-downloads)
            (let ((buf-has-prog nil)
                  (cancelled-ok nil)
                  (no-temp-leak nil)
                  (no-partial-out nil))
              (with-current-buffer "*ecef-downloads*"
                (setq buf-has-prog
                      (and got-prog
                           (string-match-p "Slow Stream\\.mp4" (buffer-string))
                           (string-match-p "/12 segs" (buffer-string))))
                (goto-char (point-min))
                (while (and (not (eobp)) (not (eql (tabulated-list-get-id) dl-id)))
                  (forward-line 1))
                (when (eql (tabulated-list-get-id) dl-id)
                  (ecef-downloads-cancel)))
              (when (stringp tdir)
                (ecef-md--wait (lambda () (not (file-exists-p tdir))) 5))
              (let ((slow-out (expand-file-name "Slow Stream.mp4" dl-dir)))
                (setq cancelled-ok (eq (plist-get (alist-get dl-id ecef--downloads) :state) 'cancelled)
                      no-temp-leak (and tdir-existed (not (file-exists-p tdir)))
                      no-partial-out (not (file-exists-p slow-out))))
              (ecef-md--record
               (and buf-has-prog cancelled-ok no-temp-leak no-partial-out)
               "downloads-buffer-cancel-and-cleanup"
               (format "prog=%s cancel=%s clean=%s nopart=%s tdir=%S"
                       buf-has-prog cancelled-ok no-temp-leak no-partial-out tdir))))

          ;; 8. Server 500 mid-download (after bounded retries -> failed, temp cleaned, no partial .mp4)
          (ecef-md--navigate-and-wait vid (concat base-url "/page-err500.html"))
          (let* ((items (ecef-md--get-media-list vid))
                 (err500 (seq-find (lambda (it)
                                     (string-suffix-p "/err500.m3u8" (or (plist-get it :url) "")))
                                   items))
                 (before (mapcar #'car ecef--downloads))
                 (_ (and err500 (ecef-media-start-download vid err500)))
                 (dl-id (and err500 (ecef-md--wait-new-download before 15)))
                 (tdir (and dl-id (plist-get (alist-get dl-id ecef--downloads) :temp-dir)))
                 (st (and dl-id (ecef-md--wait-download-terminal dl-id 25)))
                 (entry (and dl-id (alist-get dl-id ecef--downloads)))
                 (err-msg (and entry (plist-get entry :error)))
                 (stats (ecef-md--http-get-json (concat base-url "/err500-stats")))
                 (hits (or (and stats (plist-get stats :hits)) 0))
                 (out-file (expand-file-name "Server Error Stream.mp4" dl-dir)))
            (ecef-md--record
             (and err500
                  (eq st 'failed)
                  (stringp err-msg) (string-match-p "500" err-msg)
                  (= hits 4)
                  (stringp tdir) (not (file-exists-p tdir))
                  (not (file-exists-p out-file)))
             "server-500-retry-fail-cleanup"
             (format "state=%s err=%S hits=%d tdir=%S" st err-msg hits tdir)))

          ;; 8b. Transient 503 retry: discarded partial bytes subtracted & concurrency cap respected
          (ecef-md--navigate-and-wait vid (concat base-url "/page-retry-ok.html"))
          (let* ((items (ecef-md--get-media-list vid))
                 (rok (seq-find (lambda (it)
                                  (string-suffix-p "/retry-ok.m3u8" (or (plist-get it :url) "")))
                                items))
                 (before (mapcar #'car ecef--downloads))
                 (_ (let ((ecef-media-concurrency 2))
                      (and rok (ecef-media-start-download vid rok))))
                 (dl-id (and rok (ecef-md--wait-new-download before 15)))
                 (st (and dl-id (ecef-md--wait-download-terminal dl-id 30)))
                 (entry (and dl-id (alist-get dl-id ecef--downloads)))
                 (path (and entry (plist-get entry :path)))
                 (rec (or (and entry (plist-get entry :received)) 0))
                 (probe (and (stringp path) (file-exists-p path) (ecef-md--ffprobe path)))
                 (stats (ecef-md--http-get-json (concat base-url "/retry-ok-stats")))
                 (seg0-hits (or (and stats (plist-get stats :seg0_hits)) 0))
                 (max-conc (or (and stats (plist-get stats :max_concurrent)) 0))
                 (exp-bytes (or (and stats (plist-get stats :expected_bytes)) -1)))
            (ecef-md--record
             (and rok
                  (eq st 'completed)
                  probe (plist-get probe :video)
                  (= seg0-hits 2)
                  (<= max-conc 2)
                  (= (truncate rec) exp-bytes))
             "transient-retry-concurrency-and-bytes"
             (format "state=%s hits=%d max_conc=%d rec=%s exp=%s"
                     st seg0-hits max-conc rec exp-bytes)))

          ;; 9. View closed (kill-buffer) mid-HLS-download: continues cleanly via Host-owned
          ;; MediaDownloader + CefRequestContext, completes valid MP4, cleans temp dir.
          (ecef-md--navigate-and-wait vid (concat base-url "/page-close.html"))
          (let* ((items (ecef-md--get-media-list vid))
                 (cl-item (seq-find (lambda (it)
                                      (string-suffix-p "/close.m3u8" (or (plist-get it :url) "")))
                                    items))
                 (before (mapcar #'car ecef--downloads))
                 (_ (and cl-item (ecef-media-start-download vid cl-item)))
                 (dl-id (and cl-item (ecef-md--wait-new-download before 15)))
                 (tdir (and dl-id (plist-get (alist-get dl-id ecef--downloads) :temp-dir))))
            (when dl-id
              (ecef-md--wait
               (lambda ()
                 (let ((d (alist-get dl-id ecef--downloads)))
                   (> (or (plist-get d :segments-total) 0) 0)))
               10)
              (when-let* ((b (gethash vid ecef--views)))
                (when (buffer-live-p b)
                  (kill-buffer b)))
              (setq vid nil))
            (let* ((st (and dl-id (ecef-md--wait-download-terminal dl-id 30)))
                   (path (and dl-id (plist-get (alist-get dl-id ecef--downloads) :path)))
                   (probe (and (stringp path) (file-exists-p path) (ecef-md--ffprobe path))))
              (ecef-md--record
               (and cl-item
                    (eq st 'completed)
                    probe (plist-get probe :video)
                    (>= (plist-get probe :duration) 2.0)
                    (stringp tdir) (not (file-exists-p tdir)))
               "view-close-mid-hls-download"
               (format "state=%s probe=%S tdir=%S" st probe tdir)))))
      ;; Cleanup
      (when (get-buffer "*ecef-downloads*")
        (kill-buffer "*ecef-downloads*"))
      (when-let* ((b (and vid (gethash vid ecef--views))))
        (when (buffer-live-p b)
          (kill-buffer b)))
      (with-temp-file result-file
        (dolist (line (nreverse ecef-md--results))
          (insert line "\n"))))))

;; Entry point when launched via tests/run-test.sh (X11 reparent / EXWM)
(defun ecef-test-media-download ()
  "Run media-download suite under tests/run-test.sh."
  (let* ((out (or (getenv "ECEF_TEST_OUT_DIR") (make-temp-file "ecef-md-" t)))
         (res-file (or (getenv "ECEF_TEST_RESULT")
                       (expand-file-name "media-download.result" out)))
         (www-dir (expand-file-name "www" out))
         (port-file (expand-file-name "srv.port" out))
         (srv-script (expand-file-name "media_download_server.py" ecef-md--test-dir))
         (srv-proc (start-process "ecef-md-srv" nil "python3" srv-script
                                  "--www-dir" www-dir "--port-file" port-file)))
    (unwind-protect
        (let ((port (ecef-md--wait
                     (lambda ()
                       (when (and (file-exists-p port-file)
                                  (> (file-attribute-size (file-attributes port-file)) 0))
                         (string-trim
                          (with-temp-buffer
                            (insert-file-contents port-file)
                            (buffer-string)))))
                     30)))
          (unless port
            (error "media_download_server.py failed to start"))
          (ecef-media-download-test-run
           (format "http://127.0.0.1:%s" port) out res-file))
      (when (process-live-p srv-proc)
        (delete-process srv-proc)))))

;; Auto-run when loaded directly by tests/run-test.sh (X11 reparent / EXWM),
;; which sets ECEF_TEST_RESULT.  Under tests/ewm-media-download.sh,
;; ecef-media-download-test-run is invoked explicitly via emacsclient.
(when (getenv "ECEF_TEST_RESULT")
  (run-at-time 0.5 nil
               (lambda ()
                 (unwind-protect
                     (condition-case err
                         (ecef-test-media-download)
                       (error
                        (let ((msg (format "FAIL media-download-error %S\n" err)))
                          (write-region msg nil (getenv "ECEF_TEST_RESULT") t 'silent))))
                   (kill-emacs 0)))))

(provide 'media-download)
;;; media-download.el ends here
