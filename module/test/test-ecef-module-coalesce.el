;;; test-ecef-module-coalesce.el --- Module pipe_enqueue coalescing tests -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ecef contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'cl-lib)

(defvar ecef-test-module-path nil)
(defvar ecef-test-host-path nil)

(defconst ecef-evt-download 513)
(defconst ecef-flag-essential 2)
(defconst ecef-flag-coalescable 4)

(defvar ecef-ct--buf "")
(defvar ecef-ct--events nil)

(defun ecef-ct--filter (_proc chunk)
  (setq ecef-ct--buf (concat ecef-ct--buf chunk))
  (let ((parts (split-string ecef-ct--buf "\0"))
        (out nil))
    (while (>= (length parts) 5)
      (let ((type (string-to-number (nth 0 parts)))
            (view (string-to-number (nth 1 parts)))
            (ser  (string-to-number (nth 2 parts)))
            (pay  (nth 3 parts)))
        (push (list type view ser pay) out)
        (setq parts (nthcdr 4 parts))))
    (setq ecef-ct--buf (mapconcat #'identity parts "\0"))
    (setq ecef-ct--events (nconc ecef-ct--events (nreverse out)))))

(defun ecef-ct--assert (cond fmt &rest args)
  (unless cond
    (error "ASSERTION FAILED: %s" (apply #'format fmt args))))

(defun ecef-ct--wait (proc pred timeout)
  (let ((deadline (+ (float-time) timeout)))
    (while (and (not (funcall pred)) (< (float-time) deadline))
      (accept-process-output proc 0.02))
    (funcall pred)))

(defun ecef-ct-run ()
  (module-load ecef-test-module-path)
  (let* ((read-process-output-max (* 64 1024))
         (proc (make-pipe-process :name "ecef-ct-ipc" :buffer nil
                                  :coding 'utf-8-unix :filter #'ecef-ct--filter
                                  :noquery t)))
    (ecef-module-set-pipe proc)
    (ecef-module-configure '(:ping-interval-ms 200 :ping-miss-max 3))
    (ecef-ct--assert (ecef-module-start ecef-test-host-path nil) "start failed")
    (ecef-ct--assert
     (ecef-ct--wait proc (lambda () (cl-some (lambda (e) (= (nth 0 e) 900)) ecef-ct--events)) 3.0)
     "host ready timeout")
    (setq ecef-ct--events nil)

    ;; Flood pipe with enough data while Lisp is NOT reading (no accept-process-output)
    ;; so pipe_enqueue queues nodes in g_pipe and exercises coalescing:
    ;; - dl1 (serial=1) progress x50 (coalescable)
    ;; - dl2 (serial=2) progress x50 (coalescable)
    ;; - dl1 requested (essential, serial=1) must NOT be overwritten by dl1 progress
    ;; - dl1 completed (essential, serial=0) must NOT be overwritten
    (let ((pad (make-string 2000 ?x)))
      ;; Fill OS pipe buffer (~64 KiB) with non-download filler so subsequent frames queue in g_pipe
      (dotimes (i 50)
        (ecef-module-send 1 1000 (format "{\"fill\":%d,\"p\":\"%s\"}" i pad) 0 0))
      ;; Now enqueue download requested (essential), concurrent progress (dl1 & dl2), and completed
      (ecef-module-send 1 ecef-evt-download "{\"id\":1,\"state\":\"requested\"}" 1 ecef-flag-essential)
      (dotimes (i 20)
        (ecef-module-send 1 ecef-evt-download
                         (format "{\"id\":1,\"state\":\"progress\",\"n\":%d}" i)
                         1 ecef-flag-coalescable)
        (ecef-module-send 1 ecef-evt-download
                         (format "{\"id\":2,\"state\":\"progress\",\"n\":%d}" i)
                         2 ecef-flag-coalescable))
      (ecef-module-send 1 ecef-evt-download "{\"id\":1,\"state\":\"completed\"}" 0 ecef-flag-essential))

    ;; Let worker thread read all echoed frames from dummy-host into g_pipe while Lisp stalls
    (sleep-for 0.25)

    ;; Now drain everything
    (ecef-ct--assert
     (ecef-ct--wait
      proc
      (lambda ()
        (cl-some (lambda (e)
                   (and (= (nth 0 e) ecef-evt-download)
                        (string-match-p "\"completed\"" (nth 3 e))))
                 ecef-ct--events))
      5.0)
     "timed out waiting for completed download event")

    (let* ((dls (cl-remove-if-not (lambda (e) (= (nth 0 e) ecef-evt-download)) ecef-ct--events))
           (dl1-req (cl-some (lambda (e) (string-match-p "\"requested\"" (nth 3 e))) dls))
           (dl1-prog (cl-remove-if-not
                      (lambda (e) (and (= (nth 2 e) 1)
                                       (string-match-p "\"progress\"" (nth 3 e))))
                      dls))
           (dl2-prog (cl-remove-if-not
                      (lambda (e) (and (= (nth 2 e) 2)
                                       (string-match-p "\"progress\"" (nth 3 e))))
                      dls))
           (dl1-done (cl-some (lambda (e) (string-match-p "\"completed\"" (nth 3 e))) dls)))
      (ecef-ct--assert dl1-req "dl1 requested was clobbered by coalescing! dls=%S" dls)
      (ecef-ct--assert dl1-prog "dl1 progress missing! dls=%S" dls)
      (ecef-ct--assert dl2-prog "dl2 progress was clobbered by dl1! dls=%S" dls)
      (ecef-ct--assert dl1-done "dl1 completed missing! dls=%S" dls)
      (ecef-ct--assert (string-match-p "\"n\":19" (nth 3 (car (last dl1-prog))))
                      "dl1 latest progress not 19: %S" dl1-prog)
      (ecef-ct--assert (string-match-p "\"n\":19" (nth 3 (car (last dl2-prog))))
                      "dl2 latest progress not 19: %S" dl2-prog)
      (message "[PASS] module coalescing: dl1-req=t dl1-prog=%d dl2-prog=%d dl1-done=t (no cross-download clobber)"
               (length dl1-prog) (length dl2-prog)))

    (ecef-module-stop t)
    (delete-process proc)))

(ecef-ct-run)
;;; test-ecef-module-coalesce.el ends here
