;;; hidden-resources-ewm.el --- Hidden-tab resource & freeze gate under real EWM -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Executed inside a live PGTK (or pwayl) Wayland Emacs session running real
;; headless EWM via `tests/hidden-resources-ewm.sh'.  Verifies hidden/background
;; resource usage (visibilityState, rAF/timer/network throttling, CPU%/GPU%,
;; LifecycleState::Frozen, clean resume, and audible/WebRTC exemptions) in EWM.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'json)
(require 'ecef)

(defvar ecef-hr-ewm--result nil)
(defvar ecef-hr-ewm--fails 0)

(declare-function ecef-module-stats "ecef-module" ())

(defun ecef-hr-ewm--report (name ok &optional detail)
  "Record PASS/FAIL line for check NAME with OK status and optional DETAIL."
  (let ((line (concat (if ok "PASS " "FAIL ") name
                      (if (and detail (not (string-empty-p detail)))
                          (concat " " detail)
                        "")
                      "\n")))
    (unless ok (cl-incf ecef-hr-ewm--fails))
    (when ecef-hr-ewm--result
      (write-region line nil ecef-hr-ewm--result t 'silent))))

(defun ecef-hr-ewm--wait (pred &optional timeout)
  "Pump Emacs events until PRED returns non-nil or TIMEOUT seconds elapse."
  (let ((deadline (+ (float-time) (or timeout 20.0)))
        (val nil))
    (while (and (not (setq val (funcall pred)))
                (< (float-time) deadline))
      (accept-process-output nil 0.05)
      (redisplay)
      (sleep-for 0.02))
    val))

(defun ecef-hr-ewm--sleep (secs)
  "Pump Emacs events for SECS seconds."
  (let ((deadline (+ (float-time) secs)))
    (while (< (float-time) deadline)
      (accept-process-output nil 0.03)
      (redisplay)
      (sleep-for 0.02))))

(defun ecef-hr-ewm--js (vid code &optional world)
  "Synchronously evaluate JS CODE in VIEW ID (WORLD default 0) and return value."
  (let ((done nil)
        (res nil))
    (ecef--eval-js vid code (lambda (v _e) (setq res v done t)) (or world 0))
    (ecef-hr-ewm--wait (lambda () done) 10.0)
    res))

(defun ecef-hr-ewm--find-surface-buf (vid)
  "Return the live `ewm-surface-mode' buffer paired to view VID, or nil."
  (let ((b (gethash vid ecef--views)))
    (and (buffer-live-p b)
         (with-current-buffer b
           (and (derived-mode-p 'ewm-surface-mode)
                (bound-and-true-p ecef-page-mode)))
         b)))

(defun ecef-hr-ewm--open (url title)
  "Open URL in EWM, wait for pairing and TITLE, and switch to its buffer."
  (let* ((st (ecef-new url))
         (vid (buffer-local-value 'ecef--id st))
         (buf (ecef-hr-ewm--wait
               (lambda () (ecef-hr-ewm--find-surface-buf vid))
               25.0)))
    (when (buffer-live-p buf)
      (switch-to-buffer buf)
      (redisplay t)
      (ecef-hr-ewm--wait
       (lambda () (equal (buffer-local-value 'ecef--title buf) title))
       20.0))
    buf))

(defun ecef-hr-ewm--get-count (base-url tag)
  "Fetch HTTP /ping count for TAG from server at BASE-URL."
  ;; WHY: Avoid Emacs `url-retrieve-synchronously' HTTP/1.0 EOF race (which can
  ;; return nil under parallel load and silently coerce to 0); read directly
  ;; over a dedicated `make-network-process' socket and signal on failure.
  (unless (string-match "\\`http://\\([^:/]+\\):\\([0-9]+\\)" base-url)
    (error "ecef-hr-ewm--get-count: invalid base-url %S" base-url))
  (let* ((host (match-string 1 base-url))
         (port (string-to-number (match-string 2 base-url)))
         (buf (generate-new-buffer " *hr-ewm-count*"))
         (proc (make-network-process
                :name "hr-ewm-count" :buffer buf
                :host host :service port
                :coding 'binary :noquery t :sentinel #'ignore))
         (deadline (+ (float-time) 5.0)))
    (unwind-protect
        (progn
          (process-send-string
           proc (format "GET /counts HTTP/1.0\r\nHost: %s\r\nConnection: close\r\n\r\n" host))
          (while (and (process-live-p proc) (< (float-time) deadline))
            (accept-process-output proc 0.05))
          (while (accept-process-output proc 0 1))
          (with-current-buffer buf
            (goto-char (point-min))
            (unless (re-search-forward "\r?\n\r?\n" nil t)
              (error "ecef-hr-ewm--get-count: missing headers (url=%s tag=%s raw=%S)"
                     base-url tag (buffer-string)))
            (let* ((body (buffer-substring-no-properties (point) (point-max)))
                   (tbl (json-parse-string body :object-type 'alist)))
              (or (alist-get (intern tag) tbl) 0))))
      (when (process-live-p proc) (delete-process proc))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(defun ecef-hr-ewm--probe-cpu (out host-pid dur)
  "Sample total/GPU/renderer CPU% for HOST-PID over DUR seconds."
  (let* ((script (expand-file-name "www/cpu_probe.py" out))
         (pbuf (generate-new-buffer " *hr-ewm-cpu*"))
         (proc (start-process "hr-ewm-cpu" pbuf "python3" script
                              (number-to-string host-pid)
                              (format "%.2f" dur))))
    (ecef-hr-ewm--wait (lambda () (not (process-live-p proc))) (+ dur 5.0))
    (let ((txt (with-current-buffer pbuf (string-trim (buffer-string)))))
      (kill-buffer pbuf)
      (mapcar #'string-to-number (split-string txt)))))

(defun ecef-hr-ewm-run (out result-file base-url)
  "Run the EWM hidden-resources gate test against BASE-URL, writing RESULT-FILE."
  (setq ecef-hr-ewm--result result-file
        ecef-hr-ewm--fails 0)
  (let* ((frame (seq-find (lambda (f) (memq (frame-live-p f) '(pgtk pwayl)))
                          (frame-list)))
         (ws (and frame (frame-live-p frame)))
         (scratch (get-buffer-create "*scratch*")))
    (when frame
      (select-frame frame))
    (ecef-hr-ewm--report
     "hr-ewm-backend"
     (and (bound-and-true-p ewm-mode)
          (memq ws '(pgtk pwayl))
          (ecef--ewm-p)
          (ecef--toplevel-p))
     (format "ws=%s ewm-mode=%s" ws (bound-and-true-p ewm-mode)))

    (let* ((buf (ecef-hr-ewm--open (concat base-url "/resource.html?tag=main") "HR Main"))
           (vid (and (buffer-live-p buf) (buffer-local-value 'ecef--id buf))))
      (when (buffer-live-p buf)
        ;; 1. Visible baseline
        (let ((vis (ecef-hr-ewm--js vid "document.visibilityState"))
              (r0 (ecef-hr-ewm--js vid "window.__raf"))
              (t0-js (ecef-hr-ewm--js vid "window.__timers"))
              (n0 (ecef-hr-ewm--get-count base-url "main"))
              (ts0 (float-time)))
          (ecef-hr-ewm--sleep 0.75)
          (let* ((dt (max 0.1 (- (float-time) ts0)))
                 (r1 (ecef-hr-ewm--js vid "window.__raf"))
                 (t1-js (ecef-hr-ewm--js vid "window.__timers"))
                 (n1 (ecef-hr-ewm--get-count base-url "main"))
                 (fc (ecef-hr-ewm--js vid "window.__freezeCount"))
                 (raf-hz (/ (- r1 r0) dt))
                 (tmr-hz (/ (- t1-js t0-js) dt))
                 (net-hz (/ (- n1 n0) dt)))
            (ecef-hr-ewm--report
             "hr-ewm-visible-baseline"
             (and (equal vis "visible")
                  (>= raf-hz 15.0)
                  (>= tmr-hz 15.0)
                  (>= net-hz 10.0)
                  (eql fc 0))
             (format "vis=%S raf=%.1f/s tmr=%.1f/s net=%.1f/s fc=%S"
                     vis raf-hz tmr-hz net-hz fc))))

        ;; 2. Hidden unfrozen (before 1.5s policy delay): visibilityState=hidden, rAF=0, throttled
        (switch-to-buffer scratch)
        (redisplay t)
        (ecef-hr-ewm--sleep 0.25)
        (let ((r0 (ecef-hr-ewm--js vid "window.__raf"))
              (t0-js (ecef-hr-ewm--js vid "window.__timers"))
              (n0 (ecef-hr-ewm--get-count base-url "main"))
              (ts0 (float-time)))
          (ecef-hr-ewm--sleep 0.85)
          (let* ((dt (max 0.1 (- (float-time) ts0)))
                 (r1 (ecef-hr-ewm--js vid "window.__raf"))
                 (t1-js (ecef-hr-ewm--js vid "window.__timers"))
                 (n1 (ecef-hr-ewm--get-count base-url "main"))
                 (vis (ecef-hr-ewm--js vid "document.visibilityState"))
                 (fc (ecef-hr-ewm--js vid "window.__freezeCount"))
                 (raf-d (- r1 r0))
                 (tmr-hz (/ (- t1-js t0-js) dt))
                 (net-hz (/ (- n1 n0) dt)))
            (ecef-hr-ewm--report
             "hr-ewm-hidden-unfrozen-throttled"
             (and (equal vis "hidden")
                  (eql raf-d 0)
                  (<= tmr-hz 4.0)
                  (<= net-hz 4.0)
                  (eql fc 0))
             (format "vis=%S raf_d=%d tmr=%.1f/s net=%.1f/s fc=%S"
                     vis raf-d tmr-hz net-hz fc))))

        ;; 3. Past 2.2s freeze delay: 0 network requests, near-0% host+GPU CPU
        (ecef-hr-ewm--sleep 1.4)
        (let* ((host-pid (plist-get (ecef-module-stats) :host-pid))
               (n0 (ecef-hr-ewm--get-count base-url "main"))
               (cpu (ecef-hr-ewm--probe-cpu out host-pid 1.5))
               (n1 (ecef-hr-ewm--get-count base-url "main"))
               (cpu-tot (or (nth 0 cpu) 999.0))
               (cpu-gpu (or (nth 1 cpu) 999.0))
               (cpu-ren (or (nth 2 cpu) 999.0))
               (net-d (- n1 n0)))
          (ecef-hr-ewm--report
           "hr-ewm-hidden-frozen-idle-resources"
           (and (= net-d 0) (< cpu-tot 8.0) (< cpu-gpu 3.0))
           (format "net_d=%d total_cpu=%.2f%% gpu_cpu=%.2f%% ren_cpu=%.2f%%"
                   net-d cpu-tot cpu-gpu cpu-ren)))

        ;; 4. Switch back: freeze & resume fired, 0 frozen ticks, surface preserved & active
        (switch-to-buffer buf)
        (redisplay t)
        (ecef-hr-ewm--sleep 0.2)
        (let ((fc (ecef-hr-ewm--js vid "window.__freezeCount"))
              (rc (ecef-hr-ewm--js vid "window.__resumeCount"))
              (vis (ecef-hr-ewm--js vid "document.visibilityState"))
              (tf (ecef-hr-ewm--js vid "window.__timersAtFreeze"))
              (tr (ecef-hr-ewm--js vid "window.__timersAtResume"))
              (rf (ecef-hr-ewm--js vid "window.__rafAtFreeze"))
              (rr (ecef-hr-ewm--js vid "window.__rafAtResume")))
          (ecef-hr-ewm--sleep 0.45)
          (let ((t-after (ecef-hr-ewm--js vid "window.__timers"))
                (r-after (ecef-hr-ewm--js vid "window.__raf")))
            (ecef-hr-ewm--report
             "hr-ewm-frozen-and-resume-clean"
             (and (eq (ecef-hr-ewm--find-surface-buf vid) buf)
                  (integerp fc) (>= fc 1)
                  (integerp rc) (>= rc 1)
                  (equal vis "visible")
                  (<= (- tr tf) 1)
                  (= (- rr rf) 0)
                  (> t-after (+ tr 3))
                  (> r-after (+ rr 3)))
             (format "fc=%S rc=%S vis=%S frozen_dt=%S frozen_dr=%S resumed_dt=%S"
                     fc rc vis (- tr tf) (- rr rf) (- t-after tr)))))
        (with-current-buffer buf (ecef-close)))

      ;; 5. Audible, muted video & WebRTC exemptions + freeze on stop/pause/close
      (let* ((aud-buf (ecef-hr-ewm--open (concat base-url "/audio.html") "HR Audio"))
             (aud-vid (buffer-local-value 'ecef--id aud-buf)))
        (ecef-hr-ewm--sleep 0.15)
        (ecef--send aud-vid ecef--cmd-click (list :x 60.0 :y 30.0))
        (let ((aud-on (ecef-hr-ewm--wait (lambda () (buffer-local-value 'ecef--audible aud-buf)) 8.0))
              (rtc-buf (ecef-hr-ewm--open (concat base-url "/webrtc.html") "HR WebRTC"))
              (rtc-vid nil)
              (mv-buf (ecef-hr-ewm--open (concat base-url "/muted-video.html") "HR Muted Video"))
              (mv-vid nil)
              (mv-t0 nil))
          (setq rtc-vid (buffer-local-value 'ecef--id rtc-buf)
                mv-vid (buffer-local-value 'ecef--id mv-buf))
          (with-current-buffer mv-buf
            (unless ecef--muted
              (ecef-toggle-mute)))
          (ecef-hr-ewm--wait
           (lambda () (eq (ecef-hr-ewm--js rtc-vid "window.__rtcConnected") t))
           8.0)
          (ecef-hr-ewm--wait
           (lambda ()
             (let ((ct (ecef-hr-ewm--js mv-vid "document.getElementById('mv').currentTime")))
               (and (numberp ct) (> ct 0.1))))
           8.0)
          (setq mv-t0 (ecef-hr-ewm--js mv-vid "document.getElementById('mv').currentTime"))
          (switch-to-buffer scratch)
          (redisplay t)
          (ecef-hr-ewm--sleep 2.6)

          (switch-to-buffer mv-buf)
          (redisplay t)
          (ecef-hr-ewm--sleep 0.15)
          (let ((mv-fc (ecef-hr-ewm--js mv-vid "window.__freezeCount"))
                (mv-t1 (ecef-hr-ewm--js mv-vid "document.getElementById('mv').currentTime"))
                (mv-paused (ecef-hr-ewm--js mv-vid "document.getElementById('mv').paused")))
            (ecef-hr-ewm--report
             "hr-ewm-muted-video-exempt-while-playing"
             (and (eql mv-fc 0) (not mv-paused)
                  (numberp mv-t0) (numberp mv-t1)
                  (> mv-t1 (+ mv-t0 1.0)))
             (format "fc=%S paused=%S ct=%.2f->%.2f"
                     mv-fc mv-paused (or mv-t0 0.0) (or mv-t1 0.0))))

          (switch-to-buffer aud-buf)
          (redisplay t)
          (ecef-hr-ewm--sleep 0.15)
          (let ((aud-fc (ecef-hr-ewm--js aud-vid "window.__freezeCount"))
                (aud-still (buffer-local-value 'ecef--audible aud-buf)))
            (ecef-hr-ewm--report
             "hr-ewm-audible-exempt-while-playing"
             (and aud-on aud-still (eql aud-fc 0))
             (format "aud_on=%S still=%S fc=%S" aud-on aud-still aud-fc)))

          (switch-to-buffer rtc-buf)
          (redisplay t)
          (ecef-hr-ewm--sleep 0.15)
          (let ((rtc-fc (ecef-hr-ewm--js rtc-vid "window.__freezeCount")))
            (ecef-hr-ewm--report
             "hr-ewm-webrtc-exempt-while-active"
             (eql rtc-fc 0)
             (format "fc=%S" rtc-fc)))

          (ecef-hr-ewm--js mv-vid "window.pauseVideo(); 1")
          (ecef-hr-ewm--js aud-vid "window.stopTone(); 1")
          (ecef-hr-ewm--js rtc-vid "window.closeRtc(); 1")
          (ecef-hr-ewm--wait
           (lambda () (not (buffer-local-value 'ecef--audible aud-buf)))
           6.0)
          (switch-to-buffer scratch)
          (redisplay t)
          (ecef-hr-ewm--sleep 2.6)

          (switch-to-buffer mv-buf)
          (redisplay t)
          (ecef-hr-ewm--sleep 0.15)
          (let ((mv-fc2 (ecef-hr-ewm--js mv-vid "window.__freezeCount")))
            (ecef-hr-ewm--report
             "hr-ewm-muted-video-freezes-after-pause"
             (and (integerp mv-fc2) (>= mv-fc2 1))
             (format "fc=%S" mv-fc2)))

          (switch-to-buffer aud-buf)
          (redisplay t)
          (ecef-hr-ewm--sleep 0.15)
          (let ((aud-fc2 (ecef-hr-ewm--js aud-vid "window.__freezeCount")))
            (ecef-hr-ewm--report
             "hr-ewm-audible-freezes-after-stop"
             (and (integerp aud-fc2) (>= aud-fc2 1))
             (format "fc=%S" aud-fc2)))

          (switch-to-buffer rtc-buf)
          (redisplay t)
          (ecef-hr-ewm--sleep 0.15)
          (let ((rtc-fc2 (ecef-hr-ewm--js rtc-vid "window.__freezeCount")))
            (ecef-hr-ewm--report
             "hr-ewm-webrtc-freezes-after-close"
             (and (integerp rtc-fc2) (>= rtc-fc2 1))
             (format "fc=%S" rtc-fc2)))

          (with-current-buffer mv-buf (ecef-close))
          (with-current-buffer aud-buf (ecef-close))
          (with-current-buffer rtc-buf (ecef-close))))

      (ecef-stop t)
      (ecef-hr-ewm--report
       "hr-ewm-cleanup"
       (= (hash-table-count ecef--views) 0)
       (format "remaining=%d" (hash-table-count ecef--views)))))
  (= ecef-hr-ewm--fails 0))

(provide 'hidden-resources-ewm)
;;; hidden-resources-ewm.el ends here