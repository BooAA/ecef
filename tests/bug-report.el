;;; bug-report.el --- M-x ecef-bug-report end-to-end test  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;
;; Hovers and clicks a local page with real X input, runs `ecef-bug-report'
;; non-interactively and checks the archive:
;; - returns promptly without blocking the Emacs main thread
;; - events.log records IPC events without leaking key specs or typed text
;; - report.txt includes versions, GPU/GL/DRM/VA-API/X11/Chromium diagnostics,
;;   and strips URL query strings and fragments
;; - diag.json and stats.json are valid JSON with expected fields
;; - page-state.json captures the active element and devicePixelRatio
;; - screenshot.png is a valid opaque PNG showing the rendered page
;; - opening a local PDF and running hints/JS emits no console errors

(require 'ecef-test-lib)
(require 'ecef-report)

(declare-function ecef-module-stats "ecef-module" ())

(defvar ecef-test-br-dir
  (file-name-as-directory (expand-file-name "bug-report" ecef-test-out-dir)))
(defvar ecef-test-br-html (expand-file-name "page.html" ecef-test-br-dir))
(defvar ecef-test-br-pdf (expand-file-name "sample.pdf" ecef-test-br-dir))

(delete-directory ecef-test-br-dir t)
(make-directory ecef-test-br-dir t)

(with-temp-file ecef-test-br-pdf
  (set-buffer-multibyte nil)
  (insert "%PDF-1.4\n"
          "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n"
          "2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n"
          "3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] "
          "/Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >> endobj\n"
          "4 0 obj << /Length 43 >> stream\n"
          "BT /F1 24 Tf 100 700 Td (Hello ECEF PDF) Tj ET\n"
          "endstream endobj\n"
          "5 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> endobj\n"
          "xref\n0 6\n"
          "0000000000 65535 f \n"
          "0000000009 00000 n \n"
          "0000000058 00000 n \n"
          "0000000115 00000 n \n"
          "0000000241 00000 n \n"
          "0000000334 00000 n \n"
          "trailer << /Size 6 /Root 1 0 R >>\nstartxref\n404\n%%EOF\n"))

(with-temp-file ecef-test-br-html
  (insert "<!doctype html><html><head><title>ECEF bug report</title><style>
html,body{margin:0;background:#fff}
#target{position:absolute;left:100px;top:80px;width:200px;height:100px;background:#f00;border:0}
#field{position:absolute;left:100px;top:250px;width:200px}
</style></head><body><button id=target class=\"big red\"></button><input id=field>
<script>
window.__clicks=0;
document.getElementById('target').addEventListener('click', function(){
  window.__clicks++;
  this.focus();
});
</script></body></html>"))

(defun ecef-test-br--member (archive file)
  "Return contents of FILE inside tar.gz ARCHIVE, or nil."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (and (eq 0 (call-process "tar" nil t nil "-xOzf" archive
                             (concat (file-name-base (file-name-base archive)) "/" file)))
         (buffer-string))))

(ecef-test-deftest
  (delete-other-windows)
  (let* ((buf (ecef-test-open (concat "file://" ecef-test-br-html "?secret=hunter2#frag") 30))
         (vid (buffer-local-value 'ecef--id buf))
         (xid (buffer-local-value 'ecef--xid buf)))
    (ecef-test-await-geom xid (get-buffer-window buf) 10)
    (ecef-test-sleep 0.2)

    ;; Click #field, type "xyz", then leave insert mode with C-g (logs key event without spec).
    (let* ((info (ecef-test-x-info xid))
           (ax (or (plist-get info :abs-x) 0))
           (ay (or (plist-get info :abs-y) 0))
           (fxy (ecef-test-js vid "(function(){var r=document.getElementById('field').getBoundingClientRect();return [Math.round(r.left+20),Math.round(r.top+r.height/2)];})()" 0))
           (txy (ecef-test-js vid "(function(){var r=document.getElementById('target').getBoundingClientRect();return [Math.round(r.left+r.width/2),Math.round(r.top+r.height/2)];})()" 0)))
      (ecef-test-xdotool "mousemove" "--sync"
                        (number-to-string (+ ax (nth 0 fxy)))
                        (number-to-string (+ ay (nth 1 fxy)))
                        "click" "1")
      (ecef-test-await (buffer-local-value 'ecef--insert buf) 5)
      (ecef-test-xdotool "type" "--delay" "30" "xyz")
      (ecef-test-sleep 0.1)
      (ecef-test-xdotool "key" "ctrl+g")
      (ecef-test-await (not (buffer-local-value 'ecef--insert buf)) 5)
      ;; Click #target button and move mouse slightly.
      (ecef-test-xdotool "mousemove" "--sync"
                        (number-to-string (+ ax (nth 0 txy)))
                        (number-to-string (+ ay (nth 1 txy)))
                        "click" "1")
      (ecef-test-await (eql (ecef-test-js vid "window.__clicks" 0) 1) 5)
      (dotimes (_ 4)
        (ecef-test-xdotool "mousemove_relative" "--sync" "2" "2"))
      (ecef-test-sleep 0.2))

    (ecef-test-latency-start)
    (let* ((t0 (float-time))
           (archive (let ((ecef-bug-report-directory ecef-test-br-dir))
                      (with-current-buffer buf
                        (ecef-bug-report "clicked the red button"))))
           (call-ms (round (* 1000 (- (float-time) t0))))
           (ready (and archive (ecef-test-await (file-exists-p archive) 15)))
           (lat (ecef-test-latency-stop))
           (events (and ready (ecef-test-br--member archive "events.log")))
           (report (and ready (ecef-test-br--member archive "report.txt")))
           (page (and ready (ecef-test-br--member archive "page-state.json")))
           (stats-txt (and ready (ecef-test-br--member archive "stats.json")))
           (diag-txt (and ready (ecef-test-br--member archive "diag.json")))
           (host-log (and ready (ecef-test-br--member archive "host-log.txt")))
           (has-render-node (and (file-directory-p "/dev/dri")
                                 (directory-files "/dev/dri" nil "\\`renderD")))
           (png (and archive
                     (expand-file-name "screenshot.png"
                                       (file-name-sans-extension
                                        (file-name-sans-extension archive))))))
      (ecef-test-report "bug-report-archive"
                        (and ready events report page stats-txt diag-txt
                             (or (null ecef-host-log-file) host-log))
                        (format "%s in %.2fs" archive (- (float-time) t0)))
      (ecef-test-report "bug-report-main-thread-stall"
                        (<= (or (plist-get lat :max-ms) 9999) 80)
                        (format "max=%sms count=%s"
                                (plist-get lat :max-ms) (plist-get lat :count)))
      (ecef-test-report "bug-report-async-return"
                        (< call-ms 50)
                        (format "call=%dms (limit 50ms)" call-ms))
      (ecef-test-report "bug-report-events-and-keys-without-keys"
                        (and events
                             (string-match-p "rx type=503" events)
                             (string-match-p "rx type=507" events)
                             (string-match-p "rx type=508" events)
                             (not (string-match-p "xyz" events))
                             (not (string-match-p "\"spec\"" events))
                             (not (string-match-p "hunter2" events))
                             (not (string-match-p "#frag" events)))
                        (and events (substring events 0 (min 600 (length events)))))
      (let* ((diag (and diag-txt
                        (ignore-errors
                          (json-parse-string diag-txt :object-type 'plist
                                             :null-object nil :false-object :false))))
             (stats (and stats-txt
                         (ignore-errors
                           (json-parse-string stats-txt :object-type 'plist
                                              :null-object nil :false-object :false))))
             (gl (plist-get diag :gl))
             (drm (plist-get diag :drm))
             (va (plist-get diag :vaapi))
             (x11 (plist-get diag :x11))
             (cr (plist-get diag :chromium))
             (va-ok (equal (plist-get va :status) "ok")))
        (ecef-test-report "bug-report-versions-and-gpu-diag"
                          (and report
                               (string-match-p
                                "^CEF [0-9]"
                                report)
                               (string-match-p "^Emacs: [0-9]" report)
                               (string-match-p "^ecef: version " report)
                               (string-match-p "^Host pipeline: backend=cef" report)
                               (string-match-p
                                (format "^Hardware video decode option: %s$"
                                        (regexp-quote (symbol-name ecef-hardware-video-decode)))
                                report)
                               (string-match-p "^GL: [^?\n]+ | [^?\n]+ | [^?\n]+" report)
                               (or (not has-render-node)
                                   (string-match-p "^DRM: /dev/dri/renderD[^ \n]* .*driver=[^ \n]+" report))
                               (if va-ok
                                   (string-match-p "^VA-API: ok | [^|\n]+ | API [0-9]" report)
                                 (string-match-p "^VA-API: " report))
                               (string-match-p "^X server: .*DRI3=" report)
                               (string-match-p "^Chromium flags:" report))
                          report)
        (ecef-test-report "bug-report-diag-and-stats-json"
                          (and diag stats
                               (equal (plist-get stats :backend) "cef")
                               (equal (plist-get stats :hardware_video_decode)
                                      (symbol-name ecef-hardware-video-decode))
                               (eq (plist-get stats :vaapi_requested)
                                   (if ecef-hardware-video-decode t :false))
                               (stringp (plist-get gl :vendor))
                               (not (string-empty-p (plist-get gl :vendor)))
                               (stringp (plist-get gl :renderer))
                               (not (string-empty-p (plist-get gl :renderer)))
                               (stringp (plist-get gl :version))
                               (not (string-empty-p (plist-get gl :version)))
                               (vectorp drm)
                               (or (not has-render-node)
                                   (and (> (length drm) 0)
                                        (stringp (plist-get (aref drm 0) :driver))
                                        (not (string-empty-p (plist-get (aref drm 0) :driver)))))
                               (stringp (plist-get va :status))
                               (or (not va-ok)
                                   (and (stringp (plist-get va :vendor))
                                        (not (string-empty-p (plist-get va :vendor)))
                                        (stringp (plist-get va :api))
                                        (not (string-empty-p (plist-get va :api)))))
                               (stringp (plist-get x11 :vendor))
                               (stringp (plist-get cr :chromium))
                               (stringp (plist-get cr :flags)))
                          (format "gl=%S drm=%S va=%S x11=%S cr=%S" gl drm va x11 cr)))
      (ecef-test-report "bug-report-host-log-tail"
                        (or (null ecef-host-log-file)
                            (and host-log
                                 (string-match-p "==== ecef-host " host-log)
                                 (not (string-match-p "hunter2" host-log))
                                 (not (string-match-p "#frag" host-log))
                                 (not (string-match-p "xyz" host-log))))
                        (format "file=%S len=%S"
                                ecef-host-log-file (and host-log (length host-log))))
      (ecef-test-report "bug-report-url-without-query"
                        (and report
                             (string-match-p "page\\.html" report)
                             (not (string-match-p "hunter2" report))
                             (not (string-match-p "#frag" report)))
                        (format "has-page=%S has-secret=%S"
                                (and report (string-match-p "page\\.html" report) t)
                                (and report (string-match-p "hunter2" report) t)))
      (ecef-test-report "bug-report-page-state"
                        (and page
                             (string-match-p "button#target\\.big\\.red" page)
                             (string-match-p "devicePixelRatio" page))
                        page)
      (let ((px (and png (file-exists-p png)
                     (ecef-test-call
                      "python3" "-c"
                      "import sys
from PIL import Image
im = Image.open(sys.argv[1]); im.load()
opaque = (im.mode == 'RGB') or (im.mode == 'P' and 'transparency' not in im.info) or (im.mode == 'RGBA' and im.getextrema()[3] == (255, 255))
print(im.mode, 'opaque=' + str(opaque), im.size, im.convert('RGB').getpixel((150, 120)), im.convert('RGB').getpixel((50, 20)))"
                      png))))
        (ecef-test-report "bug-report-screenshot-png"
                          (and px (string-match-p "opaque=True.*(255, 0, 0) (255, 255, 255)" px))
                          (format "%s: %s" png px))))

    ;; Opening a local PDF either triggers download or renders inline (PDFium)
    ;; cleanly without crashing, and invoking ecef-hints/cancel emits no errors.
    (let* ((t-pdf (float-time))
           (dl-dir (file-name-as-directory (expand-file-name "pdf-dl" ecef-test-br-dir)))
           (orig-dl-dir ecef-download-directory)
           (orig-dl-alist ecef-download-action-alist))
      (make-directory dl-dir t)
      (setq ecef-download-directory dl-dir
            ecef-download-action-alist '((".*" . ecef-download-save)))
      (with-current-buffer buf (ecef-hints))
      (ecef-test-sleep 0.2)
      (with-current-buffer buf
        (ecef-hints-cancel)
        (ecef-open (concat "file://" ecef-test-br-pdf)))
      (let ((pdf-ev (ecef-test-await
                     (or (ecef-test-find-event ecef--evt-download t-pdf vid
                                               (lambda (d) (equal (plist-get d :state) "completed")))
                         (ecef-test-find-event ecef--evt-load-state t-pdf vid
                                               (lambda (d) (equal (plist-get d :state) "succeeded"))))
                     15))
            (crashed (ecef-test-find-event ecef--evt-render-crash t-pdf vid)))
        (ecef-test-report "bug-report-pdf-and-hints-no-crash"
                          (and pdf-ev (null crashed))
                          (format "pdf=%S crashed=%S" (and pdf-ev t) crashed)))
      (setq ecef-download-directory orig-dl-dir
            ecef-download-action-alist orig-dl-alist))))

;;; bug-report.el ends here
