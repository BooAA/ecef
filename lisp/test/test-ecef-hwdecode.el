;;; test-ecef-hwdecode.el --- ERT tests for hardware video decode option and bug-report diagnostics -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ecef contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Hermetic Emacs --batch ERT tests for:
;; 1. `ecef-hardware-video-decode' -> `ecef-host' argv (`--hw-video-decode'
;;    for `auto' (default) and t, not for nil).
;; 2. `ecef-host-log-file' -> `--log-file=' argv, and the bug report's host
;;    log tail.
;; 3. DIAG request/reply correlation and the report's diagnostics files.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'json)

(defconst ecef-hwdecode-test--dir
  (file-name-directory (or load-file-name buffer-file-name default-directory)))

(add-to-list 'load-path (expand-file-name ".." ecef-hwdecode-test--dir))
(require 'ecef)
(require 'ecef-report)

(ert-deftest ecef-test-hw-video-decode-args ()
  "Test that `auto' and t pass --hw-video-decode to the host, nil does not."
  (cl-letf (((symbol-function 'ecef--ewm-p) (lambda () nil))
            ((symbol-function 'ecef--resolve-widevine-cdm-path) (lambda () nil)))
    (let ((ecef-host-args '("--debug"))
          (ecef-host-log-file nil)
          (ecef-widevine-cdm-path 'auto))
      (let ((ecef-hardware-video-decode 'auto))
        (should (equal (ecef--host-start-args) '("--hw-video-decode" "--debug"))))
      (let ((ecef-hardware-video-decode nil))
        (should (equal (ecef--host-start-args) '("--debug"))))
      (let ((ecef-hardware-video-decode t))
        (should (equal (ecef--host-start-args) '("--hw-video-decode" "--debug")))))))

(ert-deftest ecef-test-host-start-args-log-and-wayland ()
  "Test --log-file= and --wayland ordering in the host argv."
  (cl-letf (((symbol-function 'ecef--ewm-p) (lambda () t))
            ((symbol-function 'ecef--resolve-widevine-cdm-path) (lambda () nil)))
    (let ((ecef-host-args nil)
          (ecef-hardware-video-decode 'auto)
          (ecef-host-log-file "/tmp/ecef-test-state/ecef/host.log")
          (ecef-widevine-cdm-path 'auto))
      (should (equal (ecef--host-start-args)
                     '("--wayland" "--hw-video-decode"
                       "--log-file=/tmp/ecef-test-state/ecef/host.log"))))
    (let ((ecef-host-args '("--wayland"))
          (ecef-hardware-video-decode nil)
          (ecef-host-log-file nil)
          (ecef-widevine-cdm-path 'auto))
      (should (equal (ecef--host-start-args) '("--wayland"))))))

(ert-deftest ecef-test-hw-video-decode-default-is-auto ()
  "Test that hardware decoding is on by default (`auto')."
  (should (eq (default-value 'ecef-hardware-video-decode) 'auto))
  (should (eq (default-value 'ecef-pdf-viewer) t))
  (should (string-match-p "ecef/host\\.log\\'" (default-value 'ecef-host-log-file))))

(ert-deftest ecef-test-pdf-viewer-args ()
  "Test that `ecef-pdf-viewer' nil passes --no-pdf-viewer and t omits it."
  (cl-letf (((symbol-function 'ecef--ewm-p) (lambda () nil))
            ((symbol-function 'ecef--resolve-widevine-cdm-path) (lambda () nil)))
    (let ((ecef-host-args '("--debug"))
          (ecef-hardware-video-decode nil)
          (ecef-host-log-file nil)
          (ecef-widevine-cdm-path 'auto))
      (let ((ecef-pdf-viewer t))
        (should (equal (ecef--host-start-args) '("--debug"))))
      (let ((ecef-pdf-viewer nil))
        (should (equal (ecef--host-start-args) '("--no-pdf-viewer" "--debug")))))))

(ert-deftest ecef-test-diag-request-correlation ()
  "Test that a DIAG reply reaches the callback registered for its serial."
  (let ((ecef--diag-callbacks (make-hash-table :test 'eql))
        (ecef--next-serial 41)
        (sent nil)
        (got nil))
    (cl-letf (((symbol-function 'ecef-module-send)
               (lambda (view type json serial flags)
                 (setq sent (list view type json serial flags))))
              ((symbol-function 'ecef--log-event) #'ignore))
      (let ((serial (ecef--request-diag (lambda (d) (setq got d)))))
        (should (= serial 41))
        (should (equal (nth 1 sent) ecef--cmd-diag))
        (should (= (nth 3 sent) 41))
        ;; A reply for another serial is ignored.
        (ecef--dispatch ecef--evt-diag 0 7 '(:gl (:vendor "X")))
        (should-not got)
        (ecef--dispatch ecef--evt-diag 0 41 '(:gl (:vendor "AMD")))
        (should (equal (plist-get (plist-get got :gl) :vendor) "AMD"))
        (should (= (hash-table-count ecef--diag-callbacks) 0))))))

(ert-deftest ecef-test-report-diag-and-host-log ()
  "Test diag.json, host-log.txt and the report.txt diagnostics summary."
  (let* ((tmp-root (make-temp-file "ecef-report-diag-" t))
         (name "20261215-000001")
         (dir (expand-file-name name tmp-root))
         (log (expand-file-name "host.log" tmp-root))
         (ecef-host-log-file log)
         (ecef-bug-report-host-log-lines 3)
         (ecef-hardware-video-decode t)
         (ecef--hello-info '(:backend "cef" :platform "xcb" :hw_accel t
                                     :vaapi_requested t :pipewire t))
         (ecef--host-ready t)
         (ecef--views (make-hash-table :test 'eql))
         (ecef--event-log nil)
         (diag '(:gl (:vendor "AMD" :renderer "Radeon Test (radeonsi)"
                              :version "4.6 Mesa 26.1.6")
                     :drm ((:node "/dev/dri/renderD128" :vendor "0x1002"
                                  :device "0x6981" :driver "amdgpu"))
                     :x11 (:vendor "The X.Org Foundation" :release 12401015
                                   :DRI3 t :XWAYLAND nil)
                     :chromium (:cef "158.0.7" :chromium "158.0.8127.108"
                                             :security_patch "144.0.7559.96"
                                             :flags "--disable-software-rasterizer")
                     :vaapi (:status "ok" :api "1.24"
                                     :vendor "Mesa Gallium driver"
                                     :decode_profiles ("VAProfileH264High")))))
    (unwind-protect
        (progn
          (make-directory dir t)
          (with-temp-file log
            (dotimes (i 10) (insert (format "line %d\n" i))))
          (cl-letf (((symbol-function 'make-process) (lambda (&rest _args) nil)))
            (ecef--report-finalize
             (list :name name :root tmp-root :dir dir :archive (concat dir ".tar.gz")
                   :description "diag" :git-rev "r" :crashes nil :stats nil :page nil
                   :diag diag)))
          (let ((report (with-temp-buffer
                          (insert-file-contents (expand-file-name "report.txt" dir))
                          (buffer-string)))
                (tail (with-temp-buffer
                        (insert-file-contents (expand-file-name "host-log.txt" dir))
                        (buffer-string)))
                (json (with-temp-buffer
                        (insert-file-contents (expand-file-name "diag.json" dir))
                        (json-parse-buffer :object-type 'plist :array-type 'list))))
            (should (string-match-p "Hardware video decode option: t" report))
            (should (string-match-p "GL: AMD | Radeon Test (radeonsi) | 4.6 Mesa 26.1.6" report))
            (should (string-match-p "DRM: /dev/dri/renderD128 vendor=0x1002 device=0x6981 driver=amdgpu" report))
            (should (string-match-p "VA-API: ok | Mesa Gallium driver | API 1.24" report))
            (should (string-match-p "DRI3=yes XWAYLAND=no" report))
            (should (string-match-p "Chromium 158.0.8127.108" report))
            (should (equal tail "line 7\nline 8\nline 9\n"))
            (should (equal (plist-get (car (plist-get json :drm)) :driver) "amdgpu"))
            (should (equal (plist-get (plist-get json :vaapi) :decode_profiles)
                           '("VAProfileH264High")))))
      (delete-directory tmp-root t))))

(ert-deftest ecef-test-info-hw-decode-disabled-and-active ()
  "Test `ecef-info' reports disabled safety-net reason, LINEAR VPP, and implicit paths."
  (let ((ecef--hello-info '(:backend "cef" :platform "xcb" :hw_accel t
                                     :vaapi_requested t :pipewire t))
        (ecef--host-ready nil)
        (ecef--last-diag nil)
        (ecef--diag-callbacks (make-hash-table :test 'eql))
        (ecef--views (make-hash-table :test 'eql))
        (ecef-hardware-video-decode 'auto))
    ;; Active without diag yet -> enabled.
    (should (string-match-p "Hardware video decode: enabled\\'" (ecef-info)))
    ;; LINEAR VPP active via canonical nested :vaapi in ECEF_EVT_DIAG.
    (ecef--dispatch ecef--evt-diag 0 1
                    '(:vaapi (:decode_path "hw + LINEAR" :vpp_modifier "0x0")))
    (let ((info (ecef-info)))
      (should (string-match-p "Hardware video decode: enabled (LINEAR VPP, hw \\+ LINEAR, modifier 0x0)" info)))
    ;; Implicit modifier active via ECEF_EVT_DIAG.
    (ecef--dispatch ecef--evt-diag 0 2
                    '(:vaapi (:decode_path "hw + implicit" :vpp_modifier "0xffffffffffffff")))
    (let ((info (ecef-info)))
      (should (string-match-p "Hardware video decode: enabled (hw \\+ implicit, modifier 0xffffffffffffff)" info)))
    ;; Native Wayland tiled modifier active via ECEF_EVT_DIAG.
    (ecef--dispatch ecef--evt-diag 0 3
                    '(:vaapi (:decode_path "hw + 0x100000000000009" :vpp_modifier "0x100000000000009")))
    (let ((info (ecef-info)))
      (should (string-match-p "Hardware video decode: enabled (hw \\+ 0x100000000000009, modifier 0x100000000000009)" info)))
    ;; Safety net tripped via ECEF_EVT_DIAG.
    (ecef--dispatch ecef--evt-diag 0 4
                    '(:vaapi (:hw_decode_disabled_reason "hw decode disabled: non-linear modifier 0x100000000000009"
                              :decode_path "sw-fallback"
                              :vpp_modifier "0x100000000000009")))
    (let ((info (ecef-info)))
      (should (string-match-p "Hardware video decode: disabled" info))
      (should (string-match-p "sw-fallback" info))
      (should (string-match-p "hw decode disabled: non-linear modifier 0x100000000000009" info)))))

(ert-deftest ecef-test-info-hw-decode-from-host-log ()
  "Test `ecef-info' falls back to current session in `ecef-host-log-file' when diag is nil."
  (let* ((tmp (make-temp-file "ecef-hwdec-log-"))
         (ecef-host-log-file tmp)
         (ecef--host-ready t)
         (ecef--last-diag nil)
         (ecef--hello-info '(:backend "cef" :platform "xcb" :hw_accel t
                                      :vaapi_requested t :pipewire t))
         (ecef--views (make-hash-table :test 'eql))
         (ecef-hardware-video-decode 'auto))
    (unwind-protect
        (progn
          ;; CreateSurfaces success alone must NOT claim hw + LINEAR.
          (with-temp-file tmp
            (insert "==== ecef-host 2026-12-19 01:00:00 pid=100 ====\n"
                    "ecef-vaapi: ARGB CreateSurfaces usage_hints=0x0 attrs=2 linear_req=1 status=0(success)\n"
                    "ecef-vaapi: VPP output: 1 LINEAR 1920x1080 surfaces\n"))
          (should-not (ecef--hw-decode-status-from-log))
          (should (string-match-p "Hardware video decode: enabled\\'" (ecef-info)))
          ;; Post-export modifier 0x0 -> hw + LINEAR (ignoring older session warning).
          (with-temp-file tmp
            (insert "==== ecef-host 2026-12-19 01:00:00 pid=100 ====\n"
                    "ecef-vaapi: hw decode disabled: non-linear modifier 0xdeadbeef\n"
                    "==== ecef-host 2026-12-19 02:00:00 pid=200 ====\n"
                    "ecef-vaapi: VPP output layout safe for X11 import (modifier 0x0)\n"))
          (let ((info (ecef-info)))
            (should (string-match-p "Hardware video decode: enabled (LINEAR VPP, hw \\+ LINEAR, modifier 0x0)" info)))
          ;; Post-export modifier 0xffffffffffffff -> hw + implicit.
          (with-temp-file tmp
            (insert "==== ecef-host 2026-12-19 02:30:00 pid=250 ====\n"
                    "ecef-vaapi: VPP output layout safe for X11 import (modifier 0xffffffffffffff)\n"))
          (let ((info (ecef-info)))
            (should (string-match-p "Hardware video decode: enabled (hw \\+ implicit, modifier 0xffffffffffffff)" info)))
          ;; Native Wayland tiled modifier -> hw + 0x100000000000009 (NOT forced linear, NOT sw-fallback).
          (with-temp-file tmp
            (insert "==== ecef-host 2026-12-19 02:45:00 pid=275 ====\n"
                    "ecef-vaapi: ARGB CreateSurfaces usage_hints=0x4 attrs=1 linear_req=0 status=0(success)\n"
                    "ecef-vaapi: VPP output layout native (modifier 0x100000000000009)\n"))
          (let ((info (ecef-info)))
            (should (string-match-p "Hardware video decode: enabled (hw \\+ 0x100000000000009, modifier 0x100000000000009)" info)))
          ;; X11 unsafe non-linear modifier -> sw-fallback.
          (with-temp-file tmp
            (insert "==== ecef-host 2026-12-19 03:00:00 pid=300 ====\n"
                    "ecef-vaapi: hw decode disabled: non-linear modifier 0x100000000000009\n"))
          (let ((info (ecef-info)))
            (should (string-match-p "Hardware video decode: disabled" info))
            (should (string-match-p "sw-fallback" info))
            (should (string-match-p "hw decode disabled: non-linear modifier 0x100000000000009" info)))
          ;; When `ecef-host-log-file' is nil (default), fall back to $XDG_STATE_HOME/ecef/host.log.
          (let* ((state-dir (make-temp-file "ecef-state-" t))
                 (def-log (expand-file-name "ecef/host.log" state-dir))
                 (ecef-host-log-file nil)
                 (process-environment (cons (concat "XDG_STATE_HOME=" state-dir)
                                            process-environment)))
            (unwind-protect
                (progn
                  (make-directory (file-name-directory def-log) t)
                  (with-temp-file def-log
                    (insert "==== ecef-host 2026-12-19 04:00:00 pid=400 ====\n"
                            "ecef-vaapi: VPP output layout safe for X11 import (modifier 0x0)\n"))
                  (let ((info (ecef-info)))
                    (should (string-match-p "Hardware video decode: enabled (LINEAR VPP, hw \\+ LINEAR, modifier 0x0)" info))))
              (delete-directory state-dir t))))
      (delete-file tmp))))

(ert-deftest ecef-test-wayland-flag-controls-implicit-vaapi-layout ()
  "Verify `--wayland' is passed iff running under EWM (`pwayl'/`pgtk').
X11 Emacs on Xorg or GNOME Wayland/Xwayland omits `--wayland' (so ecef-host
sets ECEF_VAAPI_IMPLICIT_LAYOUT_ONLY=1); EWM (`pwayl' and `pgtk') passes
`--wayland' (so ecef-host unsets ECEF_VAAPI_IMPLICIT_LAYOUT_ONLY)."
  (let ((ecef-host-args nil)
        (ecef-allow-no-sandbox nil))
    ;; 1. X11 Emacs on Xorg: not EWM, no WAYLAND_DISPLAY -> no --wayland.
    (let ((process-environment (cl-remove-if (lambda (s) (string-prefix-p "WAYLAND_DISPLAY=" s))
                                             process-environment)))
      (cl-letf (((symbol-function 'ecef--ewm-p) (lambda () nil)))
        (should-not (member "--wayland" (ecef--host-start-args)))))
    ;; 2. X11 Emacs on GNOME Wayland via Xwayland: WAYLAND_DISPLAY set, not EWM -> no --wayland.
    (let ((process-environment (cons "WAYLAND_DISPLAY=wayland-0" process-environment)))
      (cl-letf (((symbol-function 'ecef--ewm-p) (lambda () nil)))
        (should-not (member "--wayland" (ecef--host-start-args)))))
    ;; 3. pwayl + EWM -> --wayland passed.
    (let ((process-environment (cons "WAYLAND_DISPLAY=wayland-1" process-environment)))
      (cl-letf (((symbol-function 'ecef--ewm-p) (lambda () t)))
        (should (member "--wayland" (ecef--host-start-args)))))
    ;; 4. pgtk + EWM -> --wayland passed.
    (let ((process-environment (cons "WAYLAND_DISPLAY=wayland-1" process-environment)))
      (cl-letf (((symbol-function 'ecef--ewm-p) (lambda () t)))
        (should (member "--wayland" (ecef--host-start-args)))))))

(provide 'test-ecef-hwdecode)
;;; test-ecef-hwdecode.el ends here
