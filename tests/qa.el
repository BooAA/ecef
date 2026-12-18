;;; qa.el --- Production QA suite for ecef (loader)  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;
;;   ECEF_TEST_DISPLAY=:150 ECEF_TEST_WM=xfwm4 ECEF_TEST_QA_PART=sites|multi|perf|heap \
;;     ECEF_TEST_TIMEOUT=700 tests/run-test.sh qa         (or tests/qa-run.sh)
;;
;; The suite itself is in qa-impl.el (see its commentary for what it
;; covers and the knobs).  It is byte-compiled before it runs: the test is
;; one big generator, and interpreted generator closures cons so much
;; (Emacs re-analyses each closure's body when it is created) that GC
;; pauses of the *test* would show up as main-loop stalls of up to 1.5s.

(require 'ecef-test-lib)
(require 'bytecomp)

(let* ((src (expand-file-name "qa-impl.el" (file-name-directory (or load-file-name buffer-file-name))))
       (dir (file-name-as-directory (expand-file-name "qa-elc" ecef-test-out-dir)))
       (tmp (expand-file-name "qa-impl.el" dir))
       (load-path (cons (file-name-directory src) load-path)))
  (make-directory dir t)
  (copy-file src tmp t)
  (let ((byte-compile-warnings nil) (inhibit-message t))
    (if (condition-case err (byte-compile-file tmp)
          (error (ecef-test-log "qa: byte-compile error %S" err) nil))
        (load (concat tmp "c") t t)
      (ecef-test-log "qa: byte-compiling %s failed; running it interpreted; log: %s" src
                    (and (get-buffer "*Compile-Log*")
                         (with-current-buffer "*Compile-Log*" (buffer-string))))
      (condition-case err (load src nil t)
        (error (ecef-test-report "qa-load" nil (format "cannot load %s: %S" src err))
               (kill-emacs 1))))))

;;; qa.el ends here
