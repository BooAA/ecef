;;; test-ecef-module.el --- Hermetic batch tests for ecef-module.so -*- lexical-binding: t; -*-
;; Copyright (C) 2026 ecef contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'cl-lib)

(defvar ecef-test-module-path
  (expand-file-name "../build/ecef-module.so"
                    (file-name-directory (or load-file-name buffer-file-name))))
(defvar ecef-test-host-path
  (expand-file-name "../build/dummy-host"
                    (file-name-directory (or load-file-name buffer-file-name))))

;; Message type constants (matching protocol/ecef_proto.h)
(defconst ecef-msg-hello-reply     2)
(defconst ecef-cmd-ui-reply      131)
(defconst ecef-evt-load-progress 502)
(defconst ecef-evt-ui-request    511)
(defconst ecef-evt-host-ready    900)
(defconst ecef-evt-host-died     901)
(defconst ecef-evt-host-restarted 902)
(defconst ecef-evt-host-failed   903)
(defconst ecef-evt-host-stopped  904)
(defconst ecef-msg-echo         1000)
(defconst ecef-msg-hang-ack     1001)
(defconst ecef-msg-flood-item   1002)
(defconst ecef-msg-flood-done   1003)
(defconst ecef-msg-ui-ack       1010)
(defconst ecef-flag-essential      2)

;; Pipe parser state
(defvar ecef-test--buf "")
(defvar ecef-test--events nil)

(defun ecef-test--filter (_proc chunk)
  "Parse NUL-delimited 4-field records: TYPE\\0VIEW_ID\\0SERIAL\\0PAYLOAD\\0."
  (setq ecef-test--buf (concat ecef-test--buf chunk))
  (let ((pos 0)
        (len (length ecef-test--buf))
        (continue t))
    (while continue
      (let* ((z1 (string-search "\0" ecef-test--buf pos))
             (z2 (and z1 (string-search "\0" ecef-test--buf (1+ z1))))
             (z3 (and z2 (string-search "\0" ecef-test--buf (1+ z2))))
             (z4 (and z3 (string-search "\0" ecef-test--buf (1+ z3)))))
        (if z4
            (let ((type    (string-to-number (substring ecef-test--buf pos z1)))
                  (view-id (string-to-number (substring ecef-test--buf (1+ z1) z2)))
                  (serial  (string-to-number (substring ecef-test--buf (1+ z2) z3)))
                  (payload (substring ecef-test--buf (1+ z3) z4)))
              (push (list type view-id serial payload) ecef-test--events)
              (setq pos (1+ z4)))
          (setq continue nil))))
    (when (> pos 0)
      (setq ecef-test--buf (if (= pos len) "" (substring ecef-test--buf pos))))))

(defun ecef-test--take-events ()
  (let ((evs (nreverse ecef-test--events)))
    (setq ecef-test--events nil)
    evs))

(defun ecef-test--wait-until (proc pred timeout-sec)
  "Pump PROC until (funcall PRED) returns non-nil or TIMEOUT-SEC elapses."
  (let ((deadline (+ (float-time) timeout-sec))
        (result nil))
    (while (and (not (setq result (funcall pred)))
                (< (float-time) deadline))
      (accept-process-output proc 0.02))
    result))

(defun ecef-test--pid-alive-p (pid)
  "Return non-nil if PID still exists (and is not a zombie)."
  (and (> pid 0)
       (file-exists-p (format "/proc/%d/stat" pid))
       (with-temp-buffer
         (condition-case nil
             (progn
               (insert-file-contents (format "/proc/%d/stat" pid))
               (let ((s (buffer-string)))
                 (not (string-match-p ") Z " s))))
           (file-error nil)))))

(defun ecef-test--assert (cond fmt &rest args)
  (unless cond
    (error "ASSERTION FAILED: %s" (apply #'format fmt args))))

(defun ecef-test-run-all ()
  (message "=== Loading ecef-module from %s ===" ecef-test-module-path)
  (module-load ecef-test-module-path)
  (ecef-test--assert (featurep 'ecef-module) "ecef-module feature not provided")

  (let ((st (ecef-module-stats)))
    (ecef-test--assert (plist-get st :thread-alive) "worker thread not alive after module_init")
    (ecef-test--assert (eq (plist-get st :state) 'idle) "expected idle state, got %S" st))

  ;; 1. Pipe setup
  (let* ((read-process-output-max (* 64 1024))
         (proc (make-pipe-process :name "ecef-ipc"
                                  :buffer nil
                                  :coding 'utf-8-unix
                                  :filter #'ecef-test--filter
                                  :noquery t))
         (pfd (ecef-module-set-pipe proc)))
    (ecef-test--assert (and (integerp pfd) (>= pfd 0)) "invalid pipe fd: %S" pfd)
    (ecef-test--assert (eql pfd (ecef-module-pipe-fd)) "ecef-module-pipe-fd mismatch")
    (message "[PASS] 1. Module loaded, worker thread alive, pipe attached (fd=%d)" pfd)

    ;; Fast watchdog settings for hermetic testing
    (ecef-module-configure '(:ping-interval-ms 80
                            :ping-miss-max 3
                            :restart-backoff-ms 50
                            :restart-max 4))

    ;; 2. Start dummy host with extra args
    (ecef-test--assert (ecef-module-start ecef-test-host-path '("--extra" "foo"))
                      "ecef-module-start failed")
    (let ((ready nil)
          (hello nil))
      (ecef-test--assert
       (ecef-test--wait-until
        proc
        (lambda ()
          (dolist (ev (ecef-test--take-events))
            (cond
             ((= (nth 0 ev) ecef-evt-host-ready) (setq ready ev))
             ((= (nth 0 ev) ecef-msg-hello-reply) (setq hello ev))))
          (and ready hello))
        3.0)
       "Timed out waiting for HOST_READY + HELLO_REPLY")
      (let* ((hj (json-parse-string (nth 3 hello) :object-type 'alist))
             (pid (alist-get 'pid hj)))
        (ecef-test--assert (equal (alist-get 'backend hj) "dummy") "bad backend: %S" hj)
        (ecef-test--assert (eql (alist-get 'extra_args hj) 2) "extra_args mismatch: %S" hj)
        (ecef-test--assert (ecef-test--pid-alive-p pid) "host pid %d not alive" pid)
        (message "[PASS] 2. Host started (pid=%d, extra_args=2)" pid)))

    ;; 3. Round-trip 10,000 messages
    (let* ((total 10000)
           (t0 (float-time))
           (received 0)
           (bad-order 0))
      (dotimes (i total)
        (let ((view (1+ (mod i 10)))
              (serial (1+ i))
              (json (format "{\"i\":%d}" i)))
          (ecef-test--assert (ecef-module-send view ecef-msg-echo json serial)
                            "send failed at %d" i)))
      (let ((send-ms (* 1000.0 (- (float-time) t0))))
        (ecef-test--assert
         (ecef-test--wait-until
          proc
          (lambda ()
            (dolist (ev (ecef-test--take-events))
              (when (= (nth 0 ev) ecef-msg-echo)
                (let ((expected-view (1+ (mod received 10)))
                      (expected-serial (1+ received))
                      (expected-json (format "{\"i\":%d}" received)))
                  (unless (and (= (nth 1 ev) expected-view)
                               (= (nth 2 ev) expected-serial)
                               (string= (nth 3 ev) expected-json))
                    (setq bad-order (1+ bad-order))))
                (setq received (1+ received))))
            (= received total))
          10.0)
         "Only received %d/%d echoed messages" received total)
        (ecef-test--assert (= bad-order 0) "%d messages had mismatched order/content" bad-order)
        (let ((rt-ms (* 1000.0 (- (float-time) t0))))
          (message "[PASS] 3. Round-tripped %d messages in %.1f ms (enqueue %.1f ms)"
                   total rt-ms send-ms))))

    ;; 4. Serial-numbered UI request/reply
    (ecef-module-send 7 ecef-msg-echo "{\"cmd\":\"ui_request\"}")
    (let ((req nil))
      (ecef-test--assert
       (ecef-test--wait-until
        proc
        (lambda ()
          (dolist (ev (ecef-test--take-events))
            (when (= (nth 0 ev) ecef-evt-ui-request)
              (setq req ev)))
          req)
        3.0)
       "Timed out waiting for UI_REQUEST")
      (let* ((view (nth 1 req))
             (serial (nth 2 req))
             (j (json-parse-string (nth 3 req) :object-type 'alist)))
        (ecef-test--assert (and (= view 7) (> serial 0)) "bad ui_request header: %S" req)
        (ecef-test--assert (equal (alist-get 'kind j) "permission") "bad ui_request payload: %S" j)
        (ecef-module-send view ecef-cmd-ui-reply "{\"accepted\":true}" serial ecef-flag-essential)
        (let ((ack nil))
          (ecef-test--assert
           (ecef-test--wait-until
            proc
            (lambda ()
              (dolist (ev (ecef-test--take-events))
                (when (= (nth 0 ev) ecef-msg-ui-ack)
                  (setq ack ev)))
              ack)
            3.0)
           "Timed out waiting for UI_REPLY ack")
          (ecef-test--assert (= (nth 2 ack) serial) "UI ack serial mismatch: %S vs %d" ack serial)
          (message "[PASS] 4. Serial-numbered UI request/reply round-trip (serial=%d)" serial))))

    ;; 5. Non-blocking under a stalled Lisp (coalescing + bounded backpressure)
    (ecef-module-configure '(:max-pipe-pending 262144)) ; 256 KiB cap

    ;; 5a: Coalescable flood while Lisp sleeps
    (ecef-module-send 2 ecef-msg-echo "{\"cmd\":\"flood\",\"count\":5000,\"size\":128,\"coalescable\":true}")
    ;; Stall Emacs main thread without calling accept-process-output
    (sleep-for 0.3)
    ;; Verify ecef-module-send still returns immediately without blocking
    (let ((t0 (float-time)))
      (ecef-test--assert (ecef-module-send 2 ecef-msg-echo "{\"after_stall\":1}" 777)
                        "send failed after stall")
      (let ((dt-ms (* 1000.0 (- (float-time) t0))))
        (ecef-test--assert (< dt-ms 50.0) "ecef-module-send blocked (%.1f ms)!" dt-ms)))
    (let ((got-done nil)
          (got-after nil))
      (ecef-test--assert
       (ecef-test--wait-until
        proc
        (lambda ()
          (dolist (ev (ecef-test--take-events))
            (cond
             ((= (nth 0 ev) ecef-msg-flood-done) (setq got-done ev))
             ((and (= (nth 0 ev) ecef-msg-echo) (= (nth 2 ev) 777)) (setq got-after ev))))
          (and got-done got-after))
        5.0)
       "Timed out draining coalescable flood (done=%S after=%S)" got-done got-after)
      (let ((coal (plist-get (ecef-module-stats) :coalesced-pipe)))
        (ecef-test--assert (> coal 0) "expected coalesced events > 0, got %d" coal)
        (message "[PASS] 5a. Stalled Lisp coalescable flood non-blocking (coalesced=%d)" coal)))

    ;; 5b: Non-coalescable flood exceeding 256 KiB cap while Lisp sleeps
    (ecef-module-send 3 ecef-msg-echo "{\"cmd\":\"flood\",\"count\":3000,\"size\":1024,\"coalescable\":false}")
    (sleep-for 0.35)
    (let ((t0 (float-time)))
      (ecef-test--assert (ecef-module-send 3 ecef-msg-echo "{\"after_drop\":1}" 778 ecef-flag-essential)
                        "send failed after non-coalescable flood")
      (let ((dt-ms (* 1000.0 (- (float-time) t0))))
        (ecef-test--assert (< dt-ms 50.0) "ecef-module-send blocked (%.1f ms)!" dt-ms)))
    (let ((got-done nil)
          (got-after nil))
      (ecef-test--assert
       (ecef-test--wait-until
        proc
        (lambda ()
          (dolist (ev (ecef-test--take-events))
            (cond
             ((= (nth 0 ev) ecef-msg-flood-done) (setq got-done ev))
             ((and (= (nth 0 ev) ecef-msg-echo) (= (nth 2 ev) 778)) (setq got-after ev))))
          (and got-done got-after))
        5.0)
       "Timed out draining non-coalescable flood (done=%S after=%S)" got-done got-after)
      (let ((dropped (plist-get (ecef-module-stats) :dropped-pipe)))
        (ecef-test--assert (> dropped 0) "expected dropped-pipe > 0 under 3 MiB flood / 256 KiB cap")
        (message "[PASS] 5b. Stalled Lisp bounded backpressure non-blocking (dropped=%d, essential delivered)"
                 dropped)))

    (ecef-module-configure (list :max-pipe-pending (* 8 1024 1024)))

    ;; 6. Watchdog kill & restart when host stops answering pings
    (let ((old-pid (plist-get (ecef-module-stats) :host-pid))
          (died nil)
          (restarted nil))
      (ecef-test--assert (> old-pid 0) "no active host pid")
      (ecef-module-send 0 ecef-msg-echo "{\"cmd\":\"hang\"}")
      (ecef-test--assert
       (ecef-test--wait-until
        proc
        (lambda ()
          (dolist (ev (ecef-test--take-events))
            (cond
             ((= (nth 0 ev) ecef-evt-host-died) (setq died ev))
             ((= (nth 0 ev) ecef-evt-host-restarted) (setq restarted ev))))
          (and died restarted))
        5.0)
       "Timed out waiting for watchdog restart (died=%S restarted=%S)" died restarted)
      (let* ((dj (json-parse-string (nth 3 died) :object-type 'alist))
             (rj (json-parse-string (nth 3 restarted) :object-type 'alist))
             (new-pid (alist-get 'pid rj)))
        (ecef-test--assert (equal (alist-get 'reason dj) "hung") "expected reason hung, got %S" dj)
        (ecef-test--assert (eq (alist-get 'restarting dj) t) "expected restarting=true, got %S" dj)
        (ecef-test--assert (and (> new-pid 0) (/= new-pid old-pid))
                          "expected new pid != %d, got %d" old-pid new-pid)
        (ecef-test--assert (not (ecef-test--pid-alive-p old-pid))
                          "old hung host pid %d still alive!" old-pid)
        ;; Verify echo works on the restarted host
        (ecef-module-send 1 ecef-msg-echo "{\"post_watchdog\":true}" 888)
        (let ((echoed nil))
          (ecef-test--assert
           (ecef-test--wait-until
            proc
            (lambda ()
              (dolist (ev (ecef-test--take-events))
                (when (and (= (nth 0 ev) ecef-msg-echo) (= (nth 2 ev) 888))
                  (setq echoed ev)))
              echoed)
            3.0)
           "Restarted host did not answer echo")
          (message "[PASS] 6. Watchdog killed hung host (pid %d -> %d) and recovered"
                   old-pid new-pid))))

    ;; 7. Host crash (pidfd detection) & restart
    (let ((old-pid (plist-get (ecef-module-stats) :host-pid))
          (died nil)
          (restarted nil))
      (ecef-module-send 0 ecef-msg-echo "{\"cmd\":\"crash\"}")
      (ecef-test--assert
       (ecef-test--wait-until
        proc
        (lambda ()
          (dolist (ev (ecef-test--take-events))
            (cond
             ((= (nth 0 ev) ecef-evt-host-died) (setq died ev))
             ((= (nth 0 ev) ecef-evt-host-restarted) (setq restarted ev))))
          (and died restarted))
        5.0)
       "Timed out waiting for crash restart (died=%S restarted=%S)" died restarted)
      (let* ((dj (json-parse-string (nth 3 died) :object-type 'alist))
             (rj (json-parse-string (nth 3 restarted) :object-type 'alist))
             (dead-pid (alist-get 'pid dj))
             (new-pid (alist-get 'pid rj)))
        (ecef-test--assert (eql dead-pid old-pid)
                          "HOST_DIED reported pid %S instead of %d (payload=%S)" dead-pid old-pid dj)
        (ecef-test--assert (and (> new-pid 0) (/= new-pid old-pid))
                          "expected new pid != %d, got %d" old-pid new-pid)
        (ecef-test--assert (not (ecef-test--pid-alive-p old-pid))
                          "crashed host pid %d still alive!" old-pid)
        (message "[PASS] 7. Crash detected (pid=%d, reason=%s) and host restarted (pid %d -> %d)"
                 dead-pid (alist-get 'reason dj) old-pid new-pid)))

    ;; 8. Clean shutdown
    (let ((old-pid (plist-get (ecef-module-stats) :host-pid))
          (stopped nil))
      (ecef-test--assert (ecef-module-stop t) "ecef-module-stop timed out")
      (ecef-test--assert
       (ecef-test--wait-until
        proc
        (lambda ()
          (dolist (ev (ecef-test--take-events))
            (when (= (nth 0 ev) ecef-evt-host-stopped)
              (setq stopped ev)))
          stopped)
        2.0)
       "Did not receive HOST_STOPPED event")
      (let ((st (ecef-module-stats)))
        (ecef-test--assert (eq (plist-get st :state) 'idle) "expected idle after stop, got %S" st)
        (ecef-test--assert (= (plist-get st :host-pid) 0) "expected host-pid 0 after stop, got %S" st)
        (ecef-test--assert (not (ecef-test--pid-alive-p old-pid))
                          "stopped host pid %d still alive!" old-pid)
        (message "[PASS] 8. Clean shutdown verified (pid %d reaped, state=idle)" old-pid)))

    ;; 9. Regression: slow startup (2 s HELLO_REPLY) with short ping watchdog (120 ms * 3 = 360 ms)
    ;;    must NOT trigger a false watchdog kill/restart.
    (let ((restarts-before (plist-get (ecef-module-stats) :restarts))
          (died nil)
          (ready nil)
          (hello nil))
      (ecef-module-configure '(:startup-timeout-ms 5000
                              :ping-interval-ms 120
                              :ping-miss-max 3
                              :restart-backoff-ms 50
                              :restart-max 4))
      (ecef-test--assert (ecef-module-start ecef-test-host-path '("--delay-hello-ms" "2000"))
                        "slow-startup start failed")
      (ecef-test--assert
       (ecef-test--wait-until
        proc
        (lambda ()
          (dolist (ev (ecef-test--take-events))
            (cond
             ((= (nth 0 ev) ecef-evt-host-died) (setq died ev))
             ((= (nth 0 ev) ecef-evt-host-ready) (setq ready ev))
             ((= (nth 0 ev) ecef-msg-hello-reply) (setq hello ev))))
          (and ready hello))
        4.5)
       "Timed out waiting for slow-startup HOST_READY (died=%S)" died)
      (ecef-test--assert (null died) "Slow startup falsely killed host: %S" died)
      (ecef-test--assert (= (plist-get (ecef-module-stats) :restarts) restarts-before)
                        "Expected 0 restarts during slow startup, got %d -> %d"
                        restarts-before (plist-get (ecef-module-stats) :restarts))
      ;; Verify ping watchdog IS active after HELLO_REPLY
      (let ((old-pid (plist-get (ecef-module-stats) :host-pid))
            (restarted nil))
        (ecef-module-send 1 ecef-msg-echo "{\"cmd\":\"hang\"}")
        (ecef-test--assert
         (ecef-test--wait-until
          proc
          (lambda ()
            (dolist (ev (ecef-test--take-events))
              (cond
               ((= (nth 0 ev) ecef-evt-host-died) (setq died ev))
               ((= (nth 0 ev) ecef-evt-host-restarted) (setq restarted ev))))
            (and died restarted))
          5.0)
         "Ping watchdog did not trigger after slow startup completed")
        (ecef-test--assert (ecef-module-stop t) "stop after slow-startup test failed")
        (ecef-test--wait-until proc (lambda () (ecef-test--take-events) nil) 0.05)
        (message "[PASS] 9. Slow startup (2s HELLO_REPLY, 120ms ping): 0 restarts, then watchdog active (pid %d killed)"
                 old-pid)))

    ;; 10. Regression: startup timeout expiration kills host and reports startup timeout
    (let ((died nil)
          (failed nil))
      (ecef-module-configure '(:startup-timeout-ms 250
                              :ping-interval-ms 120
                              :ping-miss-max 3
                              :restart-max 0))
      (ecef-test--assert (ecef-module-start ecef-test-host-path '("--delay-hello-ms" "5000"))
                        "startup-timeout start failed")
      (ecef-test--assert
       (ecef-test--wait-until
        proc
        (lambda ()
          (dolist (ev (ecef-test--take-events))
            (cond
             ((= (nth 0 ev) ecef-evt-host-died) (setq died ev))
             ((= (nth 0 ev) ecef-evt-host-failed) (setq failed ev))))
          (and died failed))
        2.0)
       "Timed out waiting for startup timeout failure (died=%S failed=%S)" died failed)
      (let ((dj (json-parse-string (nth 3 died) :object-type 'alist)))
        (ecef-test--assert (equal (alist-get 'reason dj) "startup timeout")
                          "expected reason 'startup timeout', got %S" dj)
        (ecef-test--assert (not (ecef-test--pid-alive-p (alist-get 'pid dj)))
                          "timed-out host still alive!")
        (message "[PASS] 10. Startup timeout expired cleanly (reason=%s, HOST_FAILED emitted)"
                 (alist-get 'reason dj))))

    ;; 11. Regression: SIGKILL + concurrent configure race recovers in <= 3s with real dead pid
    (ecef-module-configure '(:startup-timeout-ms 5000
                            :ping-interval-ms 80
                            :ping-miss-max 3
                            :restart-backoff-ms 50
                            :restart-max 6))
    (ecef-test--assert (ecef-module-start ecef-test-host-path nil)
                      "sigkill-race start failed")
    (let ((ready nil))
      (ecef-test--assert
       (ecef-test--wait-until
        proc
        (lambda ()
          (dolist (ev (ecef-test--take-events))
            (when (= (nth 0 ev) ecef-evt-host-ready) (setq ready ev)))
          ready)
        3.0)
       "Timed out waiting for HOST_READY in test 11"))
    (let* ((old-pid (plist-get (ecef-module-stats) :host-pid))
           (restarts-before (plist-get (ecef-module-stats) :restarts))
           (t0 (float-time))
           (died nil)
           (restarted nil))
      (ecef-test--assert (> old-pid 0) "expected live host pid in test 11")
      ;; Concurrent configure right before SIGKILL exercises epoll batching
      (ecef-module-configure '(:ping-interval-ms 200 :ping-miss-max 4))
      (signal-process old-pid 'SIGKILL)
      (ecef-test--assert
       (ecef-test--wait-until
        proc
        (lambda ()
          (dolist (ev (ecef-test--take-events))
            (cond
             ((= (nth 0 ev) ecef-evt-host-died) (setq died ev))
             ((= (nth 0 ev) ecef-evt-host-restarted) (setq restarted ev))))
          (and died restarted))
        3.0)
       "SIGKILL recovery exceeded 3s (died=%S restarted=%S)" died restarted)
      (let* ((elapsed (- (float-time) t0))
             (dj (json-parse-string (nth 3 died) :object-type 'alist))
             (rj (json-parse-string (nth 3 restarted) :object-type 'alist))
             (dead-pid (alist-get 'pid dj))
             (new-pid (alist-get 'pid rj)))
        (ecef-test--assert (<= elapsed 3.0) "Recovery took %.3fs (> 3.0s)" elapsed)
        (ecef-test--assert (eql dead-pid old-pid)
                          "HOST_DIED pid mismatch: got %S expected %d" dead-pid old-pid)
        (ecef-test--assert (and (> new-pid 0) (/= new-pid old-pid))
                          "expected new pid != %d, got %d" old-pid new-pid)
        (ecef-test--assert (= (plist-get (ecef-module-stats) :restarts) (1+ restarts-before))
                          "expected exactly 1 restart, got %d -> %d"
                          restarts-before (plist-get (ecef-module-stats) :restarts))
        (ecef-test--assert (ecef-module-stop t) "stop after test 11 failed")
        (message "[PASS] 11. SIGKILL + configure race recovered in %.3fs (pid %d -> %d, reason=%s)"
                 elapsed old-pid new-pid (alist-get 'reason dj))))

    ;; 12. :max-stall-ms reporting and reset
    (let* ((st1 (ecef-module-stats))
           (m1 (plist-get st1 :max-stall-ms))
           (st2 (ecef-module-stats t))
           (m2 (plist-get st2 :max-stall-ms))
           (st3 (ecef-module-stats))
           (m3 (plist-get st3 :max-stall-ms)))
      (ecef-test--assert (and (numberp m1) (>= m1 0.0))
                        "expected numeric :max-stall-ms >= 0, got %S" m1)
      (ecef-test--assert (and (numberp m2) (>= m2 0.0))
                        "expected numeric :max-stall-ms from reset call, got %S" m2)
      (ecef-test--assert (and (numberp m3) (= m3 0.0))
                        "expected :max-stall-ms == 0.0 after reset, got %S" m3)
      (message "[PASS] 12. :max-stall-ms reported (%.3fms) and reset cleanly" m1))

    (delete-process proc)
    (message "=== ALL TESTS PASSED ===")))

(ecef-test-run-all)
;;; test-ecef-module.el ends here
