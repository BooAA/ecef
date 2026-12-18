;;; test-ecef-widevine.el --- ERT tests for Widevine CDM option -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(add-to-list 'load-path (expand-file-name ".." (file-name-directory (or load-file-name buffer-file-name))))
(require 'ecef)
(require 'ecef-report)

(defun test-ecef-wv--make-fake-cdm (dir)
  "Create a minimal fake WidevineCdm layout in DIR."
  (let ((sub (expand-file-name "_platform_specific/linux_x64" dir)))
    (make-directory sub t)
    (with-temp-file (expand-file-name "manifest.json" dir)
      (insert "{\"version\":\"4.10.0.0\"}\n"))
    (with-temp-file (expand-file-name "libwidevinecdm.so" sub)
      (insert "fake"))))

(ert-deftest test-ecef-widevine-disabled-passes-none ()
  (let ((ecef-widevine-cdm-path nil)
        (ecef-host-log-file nil)
        (ecef-host-args nil)
        (ecef-allow-no-sandbox nil))
    (should (member "--widevine-cdm-path=none" (ecef--host-start-args)))))

(ert-deftest test-ecef-widevine-explicit-path ()
  (let* ((tmp (make-temp-file "ecef-wv-ert-" t))
         (ecef-widevine-cdm-path tmp)
         (ecef-host-log-file nil)
         (ecef-host-args nil)
         (ecef-allow-no-sandbox nil))
    (unwind-protect
        (should (member (concat "--widevine-cdm-path=" (expand-file-name tmp))
                        (ecef--host-start-args)))
      (delete-directory tmp t))))

(ert-deftest test-ecef-widevine-auto-prefers-xdg-user-path ()
  (let* ((tmp (make-temp-file "ecef-wv-auto-" t))
         (xdg-dir (expand-file-name "xdg" tmp))
         (user-cdm (expand-file-name "ecef/WidevineCdm" xdg-dir))
         (host-dir (expand-file-name "build/host" tmp))
         (local-cdm (expand-file-name "WidevineCdm" host-dir))
         (root-cdm (expand-file-name "WidevineCdm" tmp))
         (ecef-widevine-cdm-path 'auto)
         (ecef-host-program (expand-file-name "ecef-host" host-dir))
         (ecef--dir (expand-file-name "lisp" tmp))
         (process-environment
          (append (list (concat "XDG_DATA_HOME=" xdg-dir)
                        "ECEF_WIDEVINE_CDM_PATH=")
                  process-environment)))
    (unwind-protect
        (progn
          (test-ecef-wv--make-fake-cdm user-cdm)
          (test-ecef-wv--make-fake-cdm local-cdm)
          (test-ecef-wv--make-fake-cdm root-cdm)
          (should (equal (ecef--resolve-widevine-cdm-path) user-cdm))
          (delete-directory user-cdm t)
          (should (equal (ecef--resolve-widevine-cdm-path) local-cdm))
          (delete-directory local-cdm t)
          (should (equal (ecef--resolve-widevine-cdm-path) root-cdm)))
      (delete-directory tmp t))))

(ert-deftest test-ecef-widevine-auto-defers-to-env-override ()
  (let* ((tmp (make-temp-file "ecef-wv-env-" t))
         (xdg-dir (expand-file-name "xdg" tmp))
         (user-cdm (expand-file-name "ecef/WidevineCdm" xdg-dir))
         (ecef-widevine-cdm-path 'auto)
         (process-environment
          (append (list (concat "XDG_DATA_HOME=" xdg-dir)
                        "ECEF_WIDEVINE_CDM_PATH=/custom/env/WidevineCdm")
                  process-environment)))
    (unwind-protect
        (progn
          (test-ecef-wv--make-fake-cdm user-cdm)
          ;; When ECEF_WIDEVINE_CDM_PATH is set, Lisp does not pass
          ;; --widevine-cdm-path so ecef-host honors the env var directly.
          (should (null (ecef--resolve-widevine-cdm-path))))
      (delete-directory tmp t))))

(ert-deftest test-ecef-widevine-report-format-diag ()
  (let ((enabled-str
         (ecef--report-format-diag
          '(:widevine (:enabled t :version "4.10.3112.0"
                       :path "/home/user/.local/share/ecef/WidevineCdm"))))
        (disabled-str
         (ecef--report-format-diag
          '(:widevine (:enabled :false :version "" :path "")))))
    (should (string-match-p
             "Widevine CDM: enabled (version 4\\.10\\.3112\\.0, path /home/user/\\.local/share/ecef/WidevineCdm)"
             enabled-str))
    (should (string-match-p "Widevine CDM: disabled" disabled-str))))

;;; test-ecef-widevine.el ends here
