;;; procs.el --- multi-site process/FD bounds & closed-tab leak  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Multi-site process/FD bounds & closed-tab leak checks for CEF/Chromium:
;;   - 10 distinct local origins (127.0.0.1..10), incl. cross-site navigation
;;   - ecef-helper count bounded across open views and after closing
;;   - Second open/close cycle over all 10 origins does not leak processes
;;   - Closed-tab residual CPU% across ecef-host + ecef-helper stays low
;;   - Hidden-view 10 ms setInterval throttled vs visible view
;;   - Same-site sharing (10 views on one origin) + bounded PSS per view
;;   - COOP + COEP makes page crossOriginIsolated
;;   - Per-view FD bounds (Emacs + host) and FD reclamation on close
;;
;; Run: ECEF_TEST_DISPLAY=:171 tests/run-test.sh procs

(require 'ecef-test-lib)
(declare-function ecef-module-stats "ecef-module" ())

(defconst procs--server-py
  "import http.server, socketserver, sys, threading
class Srv(socketserver.ThreadingMixIn, http.server.HTTPServer):
    allow_reuse_address = True
    daemon_threads = True
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        if self.path.startswith('/same/') or self.path == '/coop-coep':
            b = ('<!doctype html><title>same %s</title><p>%s</p>' % (self.path, self.path)).encode()
        else:
            b = ('<!doctype html><title>site %s</title><p>%s</p>'
                 '<script>window.n = 0; setInterval(() => { window.n++; }, 10);</script>'
                 % (self.server.server_address[0], self.path)).encode()
        self.send_response(200)
        self.send_header('Content-Type', 'text/html')
        self.send_header('Cache-Control', 'no-store')
        if self.path == '/coop-coep':
            self.send_header('Cross-Origin-Opener-Policy', 'same-origin')
            self.send_header('Cross-Origin-Embedder-Policy', 'require-corp')
        self.send_header('Content-Length', str(len(b)))
        self.end_headers()
        self.wfile.write(b)
srvs = [Srv(('127.0.0.%d' % n, 0), H) for n in range(1, 11)]
for s in srvs:
    threading.Thread(target=s.serve_forever, daemon=True).start()
print('PORTS:' + ','.join(str(s.server_address[1]) for s in srvs), flush=True)
threading.Event().wait()
"
  "Local HTTP servers on 127.0.0.1..10, one distinct origin each.")

(defun procs--read (file)
  "Read FILE as unibyte string, or nil on error."
  (ignore-errors
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert-file-contents-literally file)
      (buffer-string))))

(defun procs--ticks (pid)
  "Return utime+stime jiffies for PID from /proc/PID/stat."
  (let ((s (procs--read (format "/proc/%s/stat" pid))))
    (if (and s (string-match ") \\(.*\\)" s))
        (let ((f (split-string (match-string 1 s) " ")))
          (+ (string-to-number (nth 11 f)) (string-to-number (nth 12 f))))
      0)))

(defun procs--pss-mb (pid)
  "Return PSS in MiB for PID from /proc/PID/smaps_rollup."
  (let ((s (procs--read (format "/proc/%s/smaps_rollup" pid))))
    (if (and s (string-match "^Pss:[ \t]+\\([0-9]+\\) kB" s))
        (/ (string-to-number (match-string 1 s)) 1024.0)
      0.0)))

(defun procs--fd-counts (pid)
  "Return (TOTAL . NON-SHM4K) open FD counts for PID.
NON-SHM4K excludes 4 KiB /dev/shm/.org.chromium.*
FDs (documented in README Known Issues)."
  (let* ((dir (format "/proc/%d/fd" pid))
         (entries (ignore-errors (directory-files dir nil "^[0-9]+$")))
         (total (length entries))
         (non-shm 0))
    (dolist (e entries)
      (let ((tgt (ignore-errors (file-symlink-p (expand-file-name e dir)))))
        (unless (and (stringp tgt)
                     (string-match-p "/dev/shm/\\.org\\.chromium\\.Chromium\\." tgt))
          (cl-incf non-shm))))
    (cons total non-shm)))

(defun procs--host-pid ()
  "Return the live `ecef-host' PID for this Emacs, or nil."
  (let ((pid (plist-get (ignore-errors (ecef-module-stats)) :host-pid)))
    (if (and (integerp pid) (> pid 0) (file-exists-p (format "/proc/%d" pid)))
        pid
      (seq-find (lambda (p)
                  (let ((a (ignore-errors (process-attributes p))))
                    (and (equal (alist-get 'comm a) "ecef-host")
                         (eql (alist-get 'ppid a) (emacs-pid))
                         (not (member (alist-get 'state a) '("Z" "X"))))))
                (list-system-processes)))))

(defun procs--descendant-pids (root)
  "Return live descendant PIDs below ROOT (including zygote children)."
  (let ((by-ppid (make-hash-table :test 'eql))
        (res nil)
        (queue (list root)))
    (dolist (p (list-system-processes))
      (let ((a (ignore-errors (process-attributes p))))
        (when (and a (not (member (alist-get 'state a) '("Z" "X"))))
          (push p (gethash (alist-get 'ppid a) by-ppid)))))
    (while queue
      (let ((cur (pop queue)))
        (dolist (ch (gethash cur by-ppid))
          (push ch res)
          (push ch queue))))
    (sort res #'<)))

(defun procs--tree-ticks (host)
  "Return sum of CPU jiffies across HOST and all its descendants."
  (if (not host)
      0
    (cl-loop for p in (cons host (procs--descendant-pids host))
             sum (procs--ticks p))))

(defun procs--kill-views-only ()
  "Kill all `ecef-mode' buffers without stopping `ecef-host'."
  (dolist (buf (buffer-list))
    (when (and (buffer-live-p buf)
               (eq (buffer-local-value 'major-mode buf) 'ecef-mode))
      (ignore-errors (kill-buffer buf)))))

(defun procs--live-view-count ()
  "Return count of live `ecef-mode' buffers."
  (cl-count-if (lambda (b)
                 (and (buffer-live-p b)
                      (eq (buffer-local-value 'major-mode b) 'ecef-mode)))
               (buffer-list)))

(defmacro procs--await-title (id want)
  "Yield until view ID's `document.title' equals WANT (15 s)."
  `(let ((dl (+ (float-time) 15)) ok)
     (while (and (< (float-time) dl)
                 (not (setq ok (equal (ecef-test-js ,id "document.title" 0 3) ,want))))
       (ecef-test-sleep 0.15))
     ok))

(defmacro procs--await-settled (host)
  "Yield until 0 views are open and HOST's child PIDs settle (max 10 s)."
  `(let* ((start (float-time)) (dl (+ start 10.0)) (since start) last cur)
     (while (and (< (float-time) dl)
                 (or (> (procs--live-view-count) 0)
                     (< (- (float-time) start) 2.5)
                     (< (- (float-time) since) 2.0)))
       (ecef-test-sleep 0.3)
       (setq cur (and ,host (procs--descendant-pids ,host)))
       (unless (equal cur last)
         (setq last cur since (float-time))))
     last))

(defmacro procs--measure-cpu-pct (host secs)
  "Measure total CPU% across HOST + descendants over SECS."
  `(let ((t0 (float-time))
         (tk0 (procs--tree-ticks ,host)))
     (ecef-test-sleep ,secs)
     (let ((dt (max 0.1 (- (float-time) t0)))
           (tk1 (procs--tree-ticks ,host)))
       ;; Linux USER_HZ is 100 jiffies/sec -> 100% * dtk / (100 * dt) = dtk / dt.
       (/ (float (max 0 (- tk1 tk0))) dt))))

(ecef-test-deftest
  (let* (ports
         (srv (make-process
               :name "procs-http" :buffer nil :noquery t :connection-type 'pipe
               :command (list "python3" "-u" "-c" procs--server-py)
               :filter (lambda (_p out)
                         (when (and (not ports) (string-match "PORTS:\\([0-9,]+\\)" out))
                           (setq ports (mapcar #'string-to-number
                                               (split-string (match-string 1 out) ","))))))))
    (push (lambda () (when (process-live-p srv) (delete-process srv)))
          ecef-test--cleanup-fns)
    (ecef-test-await ports 10)
    (if (not ports)
        (ecef-test-report "procs-http-server" nil "failed to start 10-origin HTTP servers")
      (let* ((url (lambda (n &optional path)
                    (format "http://127.0.0.%d:%d%s" n (nth (1- n) ports) (or path "/"))))
             (loaded 0)
             first-id last-buf last-id host)
        ;; 1. Origin 1, then cross-site navigation to Origin 2 in the same view.
        (let* ((b1 (ecef-test-open (funcall url 1) 20))
               (id1 (buffer-local-value 'ecef--id b1)))
          (setq first-id id1)
          (when (procs--await-title id1 "site 127.0.0.1") (cl-incf loaded))
          (with-current-buffer b1 (ecef-open (funcall url 2)))
          (when (procs--await-title id1 "site 127.0.0.2") (cl-incf loaded)))

        ;; 2. Open 8 more distinct origins (127.0.0.3..10) -> 10 distinct origins visited.
        (dolist (n '(3 4 5 6 7 8 9 10))
          (let* ((b (ecef-test-open (funcall url n) 20))
                 (id (buffer-local-value 'ecef--id b))
                 (want (format "site 127.0.0.%d" n)))
            (setq last-buf b last-id id)
            (when (procs--await-title id want) (cl-incf loaded))))

        (ecef-test-report "procs-10-origins-loaded" (= loaded 10)
                         (format "%d/10" loaded))

        (switch-to-buffer last-buf)
        (redisplay t)
        (ecef-test-sleep 1.0)
        (setq host (procs--host-pid))
        (let* ((pids (and host (procs--descendant-pids host)))
               (nviews (procs--live-view-count))
               ;; 9 open views across 9 origins + 3 zygotes + GPU + Network +
               ;; Storage + 1 Chromium spare renderer (SpareRendererForSitePerProcess).
               (limit (+ nviews 7)))
          (ecef-test-report "procs-multi-origin-count-bounded"
                           (and host (<= 1 (length pids) limit))
                           (format "views=%d procs=%d limit=%d pids=%S"
                                   nviews (length pids) limit pids)))

        ;; 3. Hidden-view timer throttling (first-id hidden, last-id visible).
        (let ((h0 (ecef-test-js first-id "window.n" 0))
              (v0 (ecef-test-js last-id "window.n" 0))
              (t0 (float-time))
              h1 v1 dt)
          (ecef-test-sleep 2.5)
          (setq h1 (ecef-test-js first-id "window.n" 0)
                v1 (ecef-test-js last-id "window.n" 0)
                dt (max 0.1 (- (float-time) t0)))
          (let ((hr (and (numberp h0) (numberp h1) (/ (- h1 h0) dt)))
                (vr (and (numberp v0) (numberp v1) (/ (- v1 v0) dt))))
            (ecef-test-report "procs-hidden-view-throttled"
                             (and hr vr (<= hr 5.0) (>= vr 30.0))
                             (format "hidden=%S/s visible=%S/s" hr vr))))

        ;; 4. Close all views: check process count, PSS, and closed-tab residual CPU%.
        (procs--kill-views-only)
        (let* ((pids1 (procs--await-settled host))
               (pss1 (cl-loop for p in pids1 sum (procs--pss-mb p)))
               (cpu1 (procs--measure-cpu-pct host 2.0))
               (again 0))
          ;; After closing all views, Chromium keeps 3 zygotes + GPU + Network +
          ;; Storage + 1 spare renderer (<= 7).
          (ecef-test-report "procs-closed-bounded"
                           (and (= (procs--live-view-count) 0)
                                (<= (length pids1) 7)
                                (< pss1 (* 150.0 (max 1 (length pids1)))))
                           (format "procs=%d (<=7) pss_mb=%.1f pids=%S"
                                   (length pids1) pss1 pids1))
          (ecef-test-report "procs-closed-residual-cpu-low"
                           (< cpu1 8.0)
                           (format "cpu=%.2f%% (limit 8.0%%)" cpu1))

          ;; 5. Second cycle over all 10 origins, then close all: no process leak.
          (dolist (n '(1 2 3 4 5 6 7 8 9 10))
            (let* ((b (ecef-test-open (funcall url n) 20))
                   (id (buffer-local-value 'ecef--id b)))
              (when (procs--await-title id (format "site 127.0.0.%d" n))
                (cl-incf again))))
          (procs--kill-views-only)
          (let* ((pids2 (procs--await-settled host))
                 (cpu2 (procs--measure-cpu-pct host 2.0)))
            (ecef-test-report "procs-second-cycle-no-leak"
                             (and (= again 10) (<= (length pids2) (1+ (length pids1))))
                             (format "reloaded=%d/10 after1=%d after2=%d pids2=%S"
                                     again (length pids1) (length pids2) pids2))
            (ecef-test-report "procs-second-cycle-residual-cpu-low"
                             (< cpu2 8.0)
                             (format "cpu=%.2f%% (limit 8.0%%)" cpu2))

            ;; 6. Same-site sharing: 10 views on origin 1 stay bounded in processes + PSS.
            (let ((nviews 10)
                  (sloaded 0)
                  (pss0 (cl-loop for p in (cons host pids2) sum (procs--pss-mb p))))
              (dotimes (i nviews)
                (let* ((path (format "/same/%d" i))
                       (b (ecef-test-open (funcall url 1 path) 20))
                       (id (buffer-local-value 'ecef--id b)))
                  (when (procs--await-title id (format "same %s" path))
                    (cl-incf sloaded))))
              (ecef-test-sleep 1.0)
              (let* ((pids (and host (procs--descendant-pids host)))
                     (added (- (length pids) (length pids2)))
                     (pss-now (cl-loop for p in (cons host pids) sum (procs--pss-mb p)))
                     (per-view (/ (max 0.0 (- pss-now pss0)) (float nviews))))
                (ecef-test-report "procs-samesite-loaded" (= sloaded nviews)
                                 (format "%d/%d" sloaded nviews))
                (ecef-test-report "procs-samesite-procs-bounded"
                                 (and host (<= added (+ nviews 2)))
                                 (format "views=%d procs=%d (+%d over %d, limit +%d)"
                                         nviews (length pids) added (length pids2) (+ nviews 2)))
                (ecef-test-report "procs-samesite-pss-bounded"
                                 (<= per-view 150.0)
                                 (format "per_view_pss_mb=%.1f (limit 150)" per-view))))))

        ;; 7. COOP + COEP cross-origin isolation.
        (procs--kill-views-only)
        (let* ((b (ecef-test-open (funcall url 1 "/coop-coep") 20))
               (id (buffer-local-value 'ecef--id b))
               (ok (procs--await-title id "same /coop-coep"))
               (iso (and ok (ecef-test-js id "self.crossOriginIsolated" 0 5))))
          (ecef-test-report "procs-coop-coep-isolated" (eq iso t)
                           (format "loaded=%S crossOriginIsolated=%S" ok iso)))

        ;; 8. Per-view FD scaling & reclamation (12 views).
        (procs--kill-views-only)
        (procs--await-settled host)
        (let* ((e0 (car (procs--fd-counts (emacs-pid))))
               (hc0 (and host (procs--fd-counts host)))
               (h0 (car hc0))
               (h0-nonshm (cdr hc0))
               (nviews 12)
               (floaded 0))
          (dotimes (i nviews)
            (let* ((b (ecef-test-open (funcall url 1 (format "/fd-%d" i)) 20))
                   (id (buffer-local-value 'ecef--id b)))
              (when (procs--await-title id "site 127.0.0.1")
                (cl-incf floaded))))
          (ecef-test-sleep 0.5)
          (let* ((e1 (car (procs--fd-counts (emacs-pid))))
                 (hc1 (and host (procs--fd-counts host)))
                 (h1 (car hc1))
                 (ed (- e1 e0))
                 (hd (if (and h0 h1) (- h1 h0) 999)))
            (ecef-test-report "procs-fd-loaded" (= floaded nviews)
                             (format "%d/%d" floaded nviews))
            (ecef-test-report "procs-fd-emacs-bounded" (<= ed nviews)
                             (format "e0=%d e1=%d delta=%d limit=%d" e0 e1 ed nviews))
            (ecef-test-report "procs-fd-host-bounded" (<= hd (* 16 nviews))
                             (format "h0=%S h1=%S delta=%d limit=%d" h0 h1 hd (* 16 nviews))))
          (procs--kill-views-only)
          (procs--await-settled host)
          (let* ((ea (car (procs--fd-counts (emacs-pid))))
                 (hca (and host (procs--fd-counts host)))
                 (ha (car hca))
                 (ha-nonshm (cdr hca)))
            (ecef-test-report "procs-fd-emacs-reclaimed" (<= ea (+ e0 2))
                             (format "emacs=%d base=%d" ea e0))
            (ecef-test-report "procs-fd-host-reclaimed"
                             (and h0 ha h0-nonshm ha-nonshm
                                  (<= ha-nonshm (+ h0-nonshm 10))
                                  (<= ha (+ h0 nviews 10)))
                             (format "host_total=%S (base %S) non_shm4k=%S (base %S)"
                                     ha h0 ha-nonshm h0-nonshm))))))))

;;; procs.el ends here
