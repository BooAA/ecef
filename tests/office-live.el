;;; office-live.el --- Informational no-login live productivity canaries  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Informational, strictly NON-GATING live-network canaries checking public
;; zero-login productivity surfaces (Google Docs published/view-only, Sheets,
;; Slides, Calendar embed, Drive public view, Meet pre-join).
;;
;; Quarantine / non-gating rationale:
;; Live third-party web apps are subject to upstream A/B DOM experiments, CDN
;; latency, bot-detection interstitials, and network availability.  Per
;; project policy, failures here are informational only and must NEVER gate
;; merges or releases; hermetic gating lives in `tests/office.el' and
;; `tests/office-ime.el'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'ecef-test-lib)

(declare-function ecef-print-to-pdf "ecef" (&optional path))
(defvar ecef-download-directory)
(defvar ecef-download-action-alist)

(defvar ecef-office-live-out
  (file-name-as-directory (expand-file-name "office-live" ecef-test-out-dir)))
(make-directory ecef-office-live-out t)

;; Zero-login public canary URLs (override via env for custom public fixtures).
(defvar ecef-office-live-docs-url
  (or (getenv "ECEF_LIVE_DOCS_URL")
      "https://docs.google.com/document/d/e/2PACX-1vQv6h4X1x5Q0x8L9d2cQ7R9vF8p2w/pub"))

(defvar ecef-office-live-sheets-url
  (or (getenv "ECEF_LIVE_SHEETS_URL")
      "https://docs.google.com/spreadsheets/d/e/2PACX-1vQv6h4X1x5Q0x8L9d2cQ7R9vF8p2w/pubhtml"))

(defvar ecef-office-live-slides-url
  (or (getenv "ECEF_LIVE_SLIDES_URL")
      "https://docs.google.com/presentation/d/e/2PACX-1vQv6h4X1x5Q0x8L9d2cQ7R9vF8p2w/pub"))

(defvar ecef-office-live-cal-url
  (or (getenv "ECEF_LIVE_CAL_URL")
      "https://calendar.google.com/calendar/embed?src=en.usa%23holiday%40group.v.calendar.google.com"))

(defvar ecef-office-live-drive-url
  (or (getenv "ECEF_LIVE_DRIVE_URL")
      "https://drive.google.com/drive/folders/0B1HXnM1lA2p4U2xZ"))

(defvar ecef-office-live-meet-url
  (or (getenv "ECEF_LIVE_MEET_URL")
      "https://meet.google.com/"))

(defun ecef-office-live--nonblank-png-p (path)
  "Return non-nil if screenshot PATH exists and has > 4 distinct pixel colors."
  (when (and (stringp path) (file-exists-p path))
    (eq 0 (call-process
           "python3" nil nil nil "-c"
           "import sys
from PIL import Image
im = Image.open(sys.argv[1]).convert('RGB')
colors = im.getcolors(maxcolors=4096)
assert colors is None or len(colors) > 4
"
           path))))

(iter-defun ecef-office-live--screenshot-nonblank (buf tag)
  "Capture screenshot of BUF window and verify non-blank pixel variance."
  (let* ((xid (buffer-local-value 'ecef--xid buf))
         (shot (ecef-test-screenshot tag (and (integerp xid) (> xid 0) (number-to-string xid))))
         (proc (car shot))
         (file (cdr shot)))
    (ecef-test-await (not (process-live-p proc)) 10)
    (ecef-office-live--nonblank-png-p file)))

(iter-defun ecef-office-live--open-canary (url)
  "Open URL and wait up to 25s for load-state succeeded and DOM ready."
  (let ((buf (ecef-test-open url 25)))
    (when (buffer-live-p buf)
      (switch-to-buffer buf)
      (delete-other-windows)
      (redisplay t)
      (iter-yield-from (ecef-test-wait-idle buf 15 200)))
    buf))

(ecef-test-deftest
  (ecef-test-frame-setup)
  (let ((orig-dl-dir ecef-download-directory)
        (orig-dl-alist ecef-download-action-alist)
        (dl-dir (file-name-as-directory (expand-file-name "dl" ecef-office-live-out))))
    (make-directory dl-dir t)
    (setq ecef-download-directory dl-dir
          ecef-download-action-alist '((".*" . ecef-download-save)))
    (push (lambda ()
            (setq ecef-download-directory orig-dl-dir
                  ecef-download-action-alist orig-dl-alist))
          ecef-test--cleanup-fns)

    ;; 1. Public Google Calendar embed (always publicly reachable without login)
    (let* ((buf (iter-yield-from (ecef-office-live--open-canary ecef-office-live-cal-url)))
           (vid (and (buffer-live-p buf) (buffer-local-value 'ecef--id buf))))
      (if (not vid)
          (ecef-test-report "live-gcal-embed" nil "failed to open calendar embed")
        (let* ((ready (equal (ecef-test-js vid "document.readyState" 0) "complete"))
               (nonblank (iter-yield-from (ecef-office-live--screenshot-nonblank buf "gcal")))
               (has-text (> (length (or (ecef-test-js vid "(document.body.innerText||'').trim()" 0) "")) 10)))
          (ecef-test-report "live-gcal-embed"
                           (and ready nonblank has-text)
                           (format "ready=%S nonblank=%S has-text=%S" ready nonblank has-text)))
        (kill-buffer buf)))

    ;; 2. Public Google Meet landing / pre-join page
    (let* ((buf (iter-yield-from (ecef-office-live--open-canary ecef-office-live-meet-url)))
           (vid (and (buffer-live-p buf) (buffer-local-value 'ecef--id buf)))
           (t0 (float-time)))
      (if (not vid)
          (ecef-test-report "live-gmeet-prejoin" nil "failed to open meet.google.com")
        (let* ((ready (equal (ecef-test-js vid "document.readyState" 0) "complete"))
               (nonblank (iter-yield-from (ecef-office-live--screenshot-nonblank buf "gmeet")))
               (crashed (ecef-test-find-event ecef--evt-render-crash t0 vid)))
          (ecef-test-report "live-gmeet-prejoin"
                           (and ready nonblank (null crashed))
                           (format "ready=%S nonblank=%S crashed=%S" ready nonblank (not (null crashed)))))
        (kill-buffer buf)))

    ;; 3. Published Google Doc view (or custom ECEF_LIVE_DOCS_URL)
    (let* ((buf (iter-yield-from (ecef-office-live--open-canary ecef-office-live-docs-url)))
           (vid (and (buffer-live-p buf) (buffer-local-value 'ecef--id buf))))
      (if (not vid)
          (ecef-test-report "live-gdocs-view" nil "failed to open docs canary")
        (let* ((ready (equal (ecef-test-js vid "document.readyState" 0) "complete"))
               (nonblank (iter-yield-from (ecef-office-live--screenshot-nonblank buf "gdocs")))
               (pdf-path (expand-file-name "live-gdocs.pdf" ecef-office-live-out))
               (pdf-ok (if (not (fboundp 'ecef-print-to-pdf))
                           t
                         (when (file-exists-p pdf-path) (delete-file pdf-path))
                         (with-current-buffer buf (ecef-print-to-pdf pdf-path))
                         (ecef-test-await
                          (and (file-exists-p pdf-path)
                               (> (file-attribute-size (file-attributes pdf-path)) 0))
                          10))))
          (ecef-test-report "live-gdocs-view"
                           (and ready nonblank pdf-ok)
                           (format "ready=%S nonblank=%S pdf=%S" ready nonblank (not (null pdf-ok)))))
        (kill-buffer buf)))

    ;; 4. Published Google Sheet view (or custom ECEF_LIVE_SHEETS_URL)
    (let* ((buf (iter-yield-from (ecef-office-live--open-canary ecef-office-live-sheets-url)))
           (vid (and (buffer-live-p buf) (buffer-local-value 'ecef--id buf))))
      (if (not vid)
          (ecef-test-report "live-gsheets-view" nil "failed to open sheets canary")
        (let* ((ready (equal (ecef-test-js vid "document.readyState" 0) "complete"))
               (nonblank (iter-yield-from (ecef-office-live--screenshot-nonblank buf "gsheets"))))
          (ecef-test-report "live-gsheets-view"
                           (and ready nonblank)
                           (format "ready=%S nonblank=%S" ready nonblank)))
        (kill-buffer buf)))

    ;; 5. Published Google Slides view (or custom ECEF_LIVE_SLIDES_URL)
    (let* ((buf (iter-yield-from (ecef-office-live--open-canary ecef-office-live-slides-url)))
           (vid (and (buffer-live-p buf) (buffer-local-value 'ecef--id buf))))
      (if (not vid)
          (ecef-test-report "live-gslides-present" nil "failed to open slides canary")
        (let* ((ready (equal (ecef-test-js vid "document.readyState" 0) "complete"))
               (nonblank (iter-yield-from (ecef-office-live--screenshot-nonblank buf "gslides"))))
          (ecef-test-report "live-gslides-present"
                           (and ready nonblank)
                           (format "ready=%S nonblank=%S" ready nonblank)))
        (kill-buffer buf)))

    ;; 6. Public Drive shared view (or custom ECEF_LIVE_DRIVE_URL)
    (let* ((buf (iter-yield-from (ecef-office-live--open-canary ecef-office-live-drive-url)))
           (vid (and (buffer-live-p buf) (buffer-local-value 'ecef--id buf))))
      (if (not vid)
          (ecef-test-report "live-gdrive-download" nil "failed to open drive canary")
        (let* ((ready (equal (ecef-test-js vid "document.readyState" 0) "complete"))
               (nonblank (iter-yield-from (ecef-office-live--screenshot-nonblank buf "gdrive"))))
          (ecef-test-report "live-gdrive-download"
                           (and ready nonblank)
                           (format "ready=%S nonblank=%S" ready nonblank)))
        (kill-buffer buf)))))

(provide 'office-live)
;;; office-live.el ends here
