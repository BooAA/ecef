;;; exwm-switch.el --- Live EXWM switch-back repaint and ecef-close test -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ecef contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Verifies two EXWM top-level fixes:
;; 1. Switching back to a previously hidden `ecef' buffer at the same
;;    geometry (J/K, C-x b) repaints immediately instead of staying black.
;; 2. Closing an `ecef' buffer with `x' (`ecef-close') does not log
;;    `Selecting deleted buffer' errors in `exwm-layout--refresh'.

;;; Code:

(require 'ecef-test-lib)

(defvar ecef-test-exwm-dir
  (file-name-as-directory (expand-file-name "exwm-switch" ecef-test-out-dir)))
(make-directory ecef-test-exwm-dir t)

(with-temp-file (expand-file-name "green.html" ecef-test-exwm-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>EXWM Green</title>"
          "<style>html,body{margin:0;width:100%;height:100%;background:#00ee00;}</style></head>"
          "<body><h1 style='color:#00ee00'>Green</h1>"
          "<script>window.__freezeCount=0;document.addEventListener('freeze',function(){window.__freezeCount++;});</script>"
          "</body></html>"))

(with-temp-file (expand-file-name "red.html" ecef-test-exwm-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>EXWM Red</title>"
          "<style>html,body{margin:0;width:100%;height:100%;background:#ee0000;}</style></head>"
          "<body><h1 style='color:#ee0000'>Red</h1></body></html>"))

(defun ecef-test-exwm--load ()
  "Load EXWM from cached ELPA directory if present; return non-nil on success."
  (dolist (elpa (delq nil (list (getenv "ECEF_TEST_ELPA")
                                (expand-file-name "~/.cache/ecef-test-elpa"))))
    (when (file-directory-p elpa)
      (dolist (d (directory-files elpa t "\\`\\(xelb\\|exwm\\)-"))
        (when (file-directory-p d)
          (add-to-list 'load-path d)))))
  (require 'exwm nil t))

(defun ecef-test-exwm--green-frac (_xid)
  "Capture the display center via ffmpeg x11grab and return bright-green fraction."
  (let ((png (expand-file-name "shot.png" ecef-test-exwm-dir))
        (disp (or (getenv "DISPLAY") ":150")))
    (ignore-errors (delete-file png))
    (ecef-test-call "ffmpeg" "-nostdin" "-y" "-loglevel" "error"
                   "-f" "x11grab" "-video_size" "400x300"
                   "-i" (concat disp "+100,100")
                   "-frames:v" "1" png)
    (if (not (file-exists-p png))
        -1.0
      (let ((out (string-trim
                  (ecef-test-call
                   "python3" "-c"
                   "import sys; from PIL import Image; im=Image.open(sys.argv[1]).convert('RGB'); px=list(im.getdata()); g=sum(1 for r,g,b in px if g>180 and r<60 and b<60); print(f'{g/max(len(px),1):.3f}')"
                   png))))
        (string-to-number out)))))

(defun ecef-test-exwm--paired-buf (vid)
  "Return the paired `exwm-mode' buffer for view VID, or nil."
  (let ((b (gethash vid ecef--views)))
    (and (buffer-live-p b)
         (with-current-buffer b
           (and (derived-mode-p 'exwm-mode)
                (bound-and-true-p ecef-page-mode)))
         b)))

(ecef-test-deftest
  (if (not (ecef-test-exwm--load))
      (ecef-test-report "exwm-skip" t "EXWM not installed")
    (when (fboundp 'exwm-wm-mode)
      (exwm-wm-mode 1))
    (setq ecef-embed-mode 'toplevel)
    ;; Use a short freeze delay so we can verify EXWM UnmapNotify freezes hidden tabs.
    (let* ((real-host ecef-host-program)
           (fast-host (expand-file-name "exwm-fast-freeze-host.sh" ecef-test-exwm-dir)))
      (with-temp-file fast-host
        (insert (format "#!/bin/sh\nexport ECEF_FREEZE_DELAY_MS=200\nexec %s \"$@\"\n"
                        (shell-quote-argument real-host))))
      (set-file-modes fast-host #o755)
      (setq ecef-host-program fast-host))
    (let* ((srv (ecef-test-http-start ecef-test-exwm-dir))
           (gurl (format "http://127.0.0.1:%d/green.html" (cdr srv)))
           (rurl (format "http://127.0.0.1:%d/red.html" (cdr srv)))
           (gst (ecef-new gurl))
           (gvid (buffer-local-value 'ecef--id gst))
           (gbuf (ecef-test-await (ecef-test-exwm--paired-buf gvid) 20)))
      (when (buffer-live-p gbuf)
        (ecef-test-await (equal (buffer-local-value 'ecef--title gbuf) "EXWM Green") 15))
      (let* ((rst (ecef-new rurl))
             (rvid (buffer-local-value 'ecef--id rst))
             (rbuf (ecef-test-await (ecef-test-exwm--paired-buf rvid) 20)))
        (when (buffer-live-p rbuf)
          (ecef-test-await (equal (buffer-local-value 'ecef--title rbuf) "EXWM Red") 15))
        (ecef-test-report "exwm-pair-two-views"
                         (and (buffer-live-p gbuf) (buffer-live-p rbuf))
                         (format "gbuf=%S rbuf=%S" gbuf rbuf))
        (when (and (buffer-live-p gbuf) (buffer-live-p rbuf))
          ;; Stay on red for 1.5s while green is hidden/unmapped by EXWM
          (switch-to-buffer rbuf)
          (redisplay t)
          (ecef-test-sleep 1.5)
          ;; Capture 30fps frames across switch-back to verify no black flicker
          (let* ((disp (or (getenv "DISPLAY") ":150"))
                 (fdir (expand-file-name "frames" ecef-test-exwm-dir))
                 (fpat (expand-file-name "f_%03d.png" fdir)))
            (ignore-errors (delete-directory fdir t))
            (make-directory fdir t)
            (let ((rec (start-process
                        "exwm-flicker" nil
                        "ffmpeg" "-nostdin" "-y" "-loglevel" "error"
                        "-framerate" "30" "-f" "x11grab" "-video_size" "400x300"
                        "-i" (concat disp "+100,100") "-t" "1.0" fpat)))
              (ecef-test-sleep 0.15)
              ;; Switch back to green via J (ecef-previous-buffer) without resizing
              (with-current-buffer rbuf
                (ecef-previous-buffer))
              (redisplay t)
              (ecef-test-await (not (process-live-p rec)) 5))
            (let* ((shown-buf (window-buffer (selected-window)))
                   (analysis
                    (string-trim
                     (ecef-test-call
                      "python3" "-c"
                      "import glob, sys
from PIL import Image
files = sorted(glob.glob(sys.argv[1] + '/f_*.png'))
seen_green = False
black_after_green = 0
last_g = 0.0
for fn in files:
    im = Image.open(fn).convert('RGB')
    px = list(im.get_flattened_data() if hasattr(im, 'get_flattened_data') else im.getdata())
    n = max(len(px), 1)
    g = sum(1 for r,g,b in px if g>180 and r<60 and b<60) / n
    blk = sum(1 for r,g,b in px if r<15 and g<15 and b<15) / n
    if g > 0.5: seen_green = True
    elif seen_green and blk > 0.5: black_after_green += 1
    last_g = g
print(f'{len(files)} {1 if seen_green else 0} {black_after_green} {last_g:.3f}')"
                      fdir)))
                   (parts (split-string analysis))
                   (nframes (string-to-number (or (nth 0 parts) "0")))
                   (seen-g (equal (nth 1 parts) "1"))
                   (blk-after (string-to-number (or (nth 2 parts) "99")))
                   (last-g (string-to-number (or (nth 3 parts) "0"))))
              (ecef-test-report "exwm-switch-back-not-black"
                               (and (eq shown-buf gbuf)
                                    (>= nframes 5)
                                    seen-g
                                    (= blk-after 0)
                                    (> last-g 0.50))
                               (format "shown=%S frames=%d seen_green=%S black_after_green=%d last_green=%.3f"
                                       shown-buf nframes seen-g blk-after last-g)))
            ;; Verify EXWM hidden tab actually froze while unmapped (>200ms) and resumed Active
            (let ((fc (ecef-test-js gvid "window.__freezeCount" 0)))
              (ecef-test-report "exwm-hidden-tab-freezes-and-resumes"
                               (and (integerp fc) (>= fc 1))
                               (format "freezeCount=%S" fc))))

          ;; Close red buffer with `ecef-close' and check *Messages* for deleted-buffer errors
          (let ((msg-pos (with-current-buffer "*Messages*" (point-max))))
            (switch-to-buffer rbuf)
            (redisplay t)
            (ecef-close)
            (ecef-test-await (not (buffer-live-p rbuf)) 5)
            (redisplay t)
            (ecef-test-sleep 0.3)
            (let ((new-msgs (with-current-buffer "*Messages*"
                              (buffer-substring-no-properties msg-pos (point-max)))))
              (ecef-test-report "exwm-close-no-deleted-buffer-error"
                               (and (not (buffer-live-p rbuf))
                                    (not (string-match-p "Selecting deleted buffer" new-msgs)))
                               (format "alive=%S err=%S"
                                       (buffer-live-p rbuf)
                                       (string-match-p "Selecting deleted buffer" new-msgs)))))
          (when (buffer-live-p gbuf)
            (with-current-buffer gbuf (ecef-close))
            (ecef-test-await (not (buffer-live-p gbuf)) 5)))))))

(provide 'exwm-switch)
;;; exwm-switch.el ends here
