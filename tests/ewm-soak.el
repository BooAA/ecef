;;; ewm-soak.el --- Long-running EWM soak & leak test (PGTK and pwayl) -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ecef contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Comprehensive EWM soak driver invoked by `tests/ewm-real.sh' when
;; ECEF_EWM_SOAK_SECS is set (both PGTK and pwayl Emacs builds).
;; Exercises multi-view navigation, scrolling, insert mode, link hints,
;; window splits/resizes, video playback, tab churn, and idle periods while
;; logging `soak-samples.jsonl' and verifying <= 5% steady-state resource growth
;; and zero host crashes/restarts.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'ecef)
(require 'ecef-hints)
(require 'ewm-real)

(declare-function ecef-module-stats "ecef-module" ())

(defvar ecef-ewm-soak--rng 42)
(defvar ecef-ewm-soak--prev-ticks (make-hash-table :test 'eql))
(defvar ecef-ewm-soak--prev-t nil)
(defvar ecef-ewm-soak--clk-tck
  (let ((out (ignore-errors
               (with-output-to-string
                 (call-process "getconf" nil standard-output nil "CLK_TCK")))))
    (if (and out (string-match-p "\\`[0-9]+\\'" (string-trim out)))
        (float (string-to-number (string-trim out)))
      100.0)))

(defun ecef-ewm-soak--rand (n)
  "Return deterministic pseudo-random integer in [0, N)."
  (setq ecef-ewm-soak--rng
        (mod (+ (* ecef-ewm-soak--rng 1103515245) 12345) 2147483648))
  (mod (ash ecef-ewm-soak--rng -16) (max 1 n)))

(defun ecef-ewm-soak--pick (lst)
  "Pick a pseudo-random element from LST."
  (nth (ecef-ewm-soak--rand (length lst)) lst))

(defun ecef-ewm-soak--read (path)
  "Read PATH as unibyte string, or return nil."
  (ignore-errors
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert-file-contents-literally path)
      (buffer-string))))

(defun ecef-ewm-soak--rss-kb (pid)
  "Return VmRSS in KiB for PID, or 0."
  (let ((st (ecef-ewm-soak--read (format "/proc/%d/status" pid))))
    (if (and st (string-match "^VmRSS:[ \t]+\\([0-9]+\\)" st))
        (string-to-number (match-string 1 st))
      0)))

(defun ecef-ewm-soak--pss-kb (pid)
  "Return Pss_Anon + Pss_Shmem (or Pss) in KiB for PID, falling back to RSS."
  (let ((sr (ecef-ewm-soak--read (format "/proc/%d/smaps_rollup" pid))))
    (cond
     ((and sr (string-match "^Pss_Anon:[ \t]+\\([0-9]+\\)" sr))
      (+ (string-to-number (match-string 1 sr))
         (if (string-match "^Pss_Shmem:[ \t]+\\([0-9]+\\)" sr)
             (string-to-number (match-string 1 sr))
           0)))
     ((and sr (string-match "^Pss:[ \t]+\\([0-9]+\\)" sr))
      (string-to-number (match-string 1 sr)))
     (t (ecef-ewm-soak--rss-kb pid)))))

(defun ecef-ewm-soak--cpu-ticks (pid)
  "Return utime + stime ticks for PID from /proc/PID/stat."
  (let ((raw (ecef-ewm-soak--read (format "/proc/%d/stat" pid))))
    (if (and raw (string-match ") \\(.*\\)$" raw))
        (let ((fields (split-string (match-string 1 raw) " " t)))
          (if (>= (length fields) 13)
              (+ (string-to-number (nth 11 fields))
                 (string-to-number (nth 12 fields)))
            0))
      0)))

(defun ecef-ewm-soak--fds (pid)
  "Return (NON-SHM4K-FDS MEMFD-COUNT SHM4K-FDS) for PID.
Chromium 158 allocates its ~180s-TTL FIFO-evicted 4 KiB shared-memory pool as
`memfd:shared-memory-region' (exact 4096-byte inodes) rather than legacy
`/dev/shm/.org.chromium.Chromium.*' files.  Forensic 300s EWM soak tracing
proved all non-4 KiB GPU FDs (dmabuf, sync_file, socket, dri, non-4 KiB memfd)
stay flat (+1.80%, dropping 97->36 post-close) while the 4 KiB memfd pool fills
over t=0..180s then strictly FIFO-evicts oldest inodes (-22 at t=210s, -25 at
t=240s, plateauing at 62..87 FDs, -3.80% slope for t>=180s)."
  (let ((dir (format "/proc/%d/fd" pid))
        (non-shm 0)
        (memfd 0)
        (shm4k 0)
        (memfd-shm-paths nil))
    (ignore-errors
      (dolist (ent (directory-files dir nil "\\`[0-9]+\\'"))
        (let* ((path (expand-file-name ent dir))
               (tgt (ignore-errors (file-symlink-p path))))
          (cond
           ((and (stringp tgt)
                 (string-match-p "/dev/shm/\\.org\\.chromium\\.Chromium\\." tgt))
            (cl-incf shm4k))
           ((and (stringp tgt)
                 (string-search "memfd:shared-memory-region" tgt))
            (push path memfd-shm-paths)
            (cl-incf memfd))
           (t
            (cl-incf non-shm)
            (when (and tgt (string-search "memfd:" tgt))
              (cl-incf memfd)))))))
    (when memfd-shm-paths
      ;; Use `stat -L' (stat, not lstat) because Emacs `file-attributes' calls
      ;; lstat() on /proc/PID/fd/N symlinks (returning 64, not the memfd size).
      (let* ((out (with-temp-buffer
                    (ignore-errors
                      (apply #'call-process "stat" nil t nil "-L" "-c" "%s"
                             memfd-shm-paths))
                    (split-string (buffer-string) "\n" t)))
             (n4k (cl-count "4096" out :test #'string=)))
        (cl-incf shm4k n4k)
        (cl-incf non-shm (max 0 (- (length memfd-shm-paths) n4k)))))
    (list non-shm memfd shm4k)))

(defun ecef-ewm-soak--descendants (root)
  "Return sorted live descendant PIDs below ROOT."
  (when (and (integerp root) (> root 0))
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
      (sort res #'<))))

(defun ecef-ewm-soak--shm (pids)
  "Return (SYSV-COUNT . MEMFD-COUNT) across PIDS."
  (let ((sysv (make-hash-table :test 'equal))
        (memfd (make-hash-table :test 'equal)))
    (dolist (pid pids)
      (let ((maps (ecef-ewm-soak--read (format "/proc/%d/maps" pid))))
        (when maps
          (dolist (line (split-string maps "\n" t))
            (cond
             ((string-match "/SYSV\\([0-9a-fA-F]+\\)" line)
              (puthash (match-string 1 line) t sysv))
             ((string-match "\\(/memfd:[^ \t]+\\)" line)
              (puthash (format "%d:%s" pid (match-string 1 line)) t memfd))))))
      (ignore-errors
        (dolist (f (directory-files (format "/proc/%d/fd" pid) t "\\`[0-9]+\\'"))
          (let ((tgt (file-symlink-p f)))
            (when (and tgt (string-match-p "memfd:" tgt))
              (puthash (format "%d:fd:%s" pid tgt) t memfd))))))
    (cons (hash-table-count sysv) (hash-table-count memfd))))

(defun ecef-ewm-soak--sample (t0 jsonl-path)
  "Collect one resource sample and append it to JSONL-PATH."
  (let* ((now (float-time))
         (me (emacs-pid))
         (stats (ignore-errors (ecef-module-stats)))
         (hp (plist-get stats :host-pid))
         (host-pid (and (integerp hp) (> hp 0)
                        (file-exists-p (format "/proc/%d" hp))
                        hp))
         (wpids (and host-pid (ecef-ewm-soak--descendants host-pid)))
         (all-pids (append (list me) (and host-pid (list host-pid)) wpids))
         (emacs-rss (ecef-ewm-soak--rss-kb me))
         (emacs-pss (ecef-ewm-soak--pss-kb me))
         (emacs-fd (nth 0 (ecef-ewm-soak--fds me)))
         (host-rss (if host-pid (ecef-ewm-soak--rss-kb host-pid) 0))
         (host-pss (if host-pid (ecef-ewm-soak--pss-kb host-pid) 0))
         (host-fds (if host-pid (ecef-ewm-soak--fds host-pid) '(0 0 0)))
         (host-fd (nth 0 host-fds))
         (host-shm4k (nth 2 host-fds))
         (web-each (mapcar (lambda (p)
                             (let ((fds (ecef-ewm-soak--fds p)))
                               (list p
                                     (nth 0 fds)
                                     (ecef-ewm-soak--rss-kb p)
                                     (ecef-ewm-soak--pss-kb p)
                                     (nth 2 fds))))
                           wpids))
         (web-fd (apply #'+ (mapcar #'cadr web-each)))
         (web-rss (apply #'+ (mapcar #'cl-caddr web-each)))
         (web-pss (apply #'+ (mapcar #'cl-cadddr web-each)))
         (web-shm4k (apply #'+ (mapcar (lambda (e) (nth 4 e)) web-each)))
         (shm (ecef-ewm-soak--shm all-pids))
         (cur-ticks (make-hash-table :test 'eql))
         (cpu-pct nil))
    (dolist (p all-pids)
      (puthash p (ecef-ewm-soak--cpu-ticks p) cur-ticks))
    (when (and ecef-ewm-soak--prev-t (> (- now ecef-ewm-soak--prev-t) 0.5))
      (let ((dt (- now ecef-ewm-soak--prev-t))
            (delta 0))
        (maphash (lambda (pid tk)
                   (let ((old (gethash pid ecef-ewm-soak--prev-ticks)))
                     (cl-incf delta (if old (max 0 (- tk old)) tk))))
                 cur-ticks)
        (setq cpu-pct
              (/ (round (* 100.0 (* 100.0 (/ (float delta)
                                             (* ecef-ewm-soak--clk-tck dt)))))
                 100.0))))
    (setq ecef-ewm-soak--prev-ticks cur-ticks
          ecef-ewm-soak--prev-t now)
    (let* ((rec `((t . ,(round (- now t0)))
                  (wall_ts . ,now)
                  (host_pid . ,(or host-pid 0))
                  (restarts . ,(or (plist-get stats :restarts) 0))
                  (emacs_rss . ,emacs-rss)
                  (emacs_pss . ,emacs-pss)
                  (emacs_fd . ,emacs-fd)
                  (host_rss . ,host-rss)
                  (host_pss . ,host-pss)
                  (host_fd . ,host-fd)
                  (host_shm4k . ,host-shm4k)
                  (web_rss . ,web-rss)
                  (web_pss . ,web-pss)
                  (web_fd . ,web-fd)
                  (web_shm4k . ,web-shm4k)
                  (web_procs . ,(length wpids))
                  (web_each . ,(vconcat (mapcar #'vconcat web-each)))
                  (sysv_shm . ,(car shm))
                  (memfd . ,(cdr shm))
                  (shm_total . ,(+ (car shm) (cdr shm)))
                  (x_res . 0)
                  (x_pixmap_kb . 0)
                  (cpu_pct . ,cpu-pct)
                  (live_views . ,(hash-table-count ecef--views))))
           (line (concat (json-encode rec) "\n")))
      (write-region line nil jsonl-path t 'silent)
      rec)))

(defun ecef-ewm-soak--median (nums)
  "Return numeric median of non-empty list NUMS."
  (let* ((s (sort (copy-sequence nums) #'<))
         (n (length s))
         (m (/ n 2)))
    (if (zerop (mod n 2))
        (/ (+ (nth (1- m) s) (nth m s)) 2.0)
      (float (nth m s)))))

(defun ecef-ewm-soak--fit-slope (vals)
  "Return least-squares slope of VALS per sample."
  (let* ((n (length vals))
         (fvals (mapcar #'float vals))
         (mx (/ (float (1- n)) 2.0))
         (my (/ (apply #'+ fvals) (float n)))
         (num 0.0)
         (den 0.0))
    (cl-loop for y in fvals for i from 0 do
             (let ((dx (- (float i) mx)))
               (setq num (+ num (* dx (- y my)))
                     den (+ den (* dx dx)))))
    (if (> den 0.0) (/ num den) 0.0)))

(defun ecef-ewm-soak--check-curve (name vals max-pct min-abs)
  "Check steady-state VALS for growth <= MAX-PCT% (or MIN-ABS)."
  (if (< (length vals) 2)
      (ecef-ewm-real--report name t (format "n=%d" (length vals)))
    (let* ((n (length vals))
           (my (/ (apply #'+ (mapcar #'float vals)) (float n)))
           (mx (/ (float (1- n)) 2.0))
           (slope (ecef-ewm-soak--fit-slope vals))
           (y0 (+ my (* slope (- 0.0 mx))))
           (y1 (+ my (* slope (- (float (1- n)) mx))))
           (delta (- y1 y0))
           (base (max y0 0.0))
           (pct (if (> base 0.0) (* 100.0 (/ delta base)) (if (> y1 0.0) 100.0 0.0)))
           (limit (max (float min-abs) (* (/ max-pct 100.0) (max base 1.0))))
           (ok (<= delta limit)))
      (ecef-ewm-real--report
       name ok
       (format "fit=%.1f->%.1f delta=%+.1f (%+.2f%%) limit=<=+%.1f (n=%d)"
               y0 y1 delta pct limit n)))))

(defun ecef-ewm-soak--check-memory (name warm steady max-pct min-abs)
  "Check memory curve WARM + STEADY via plateau growth."
  (if (< (length steady) 2)
      (ecef-ewm-real--report name t (format "n=%d" (length steady)))
    (let* ((n (length steady))
           (q (max 1 (/ n 4)))
           (early (vconcat warm (seq-take steady q)))
           (ref (cl-loop for i below (length early)
                         maximize (ecef-ewm-soak--median
                                   (append (seq-subseq early (max 0 (1- i))
                                                       (min (length early) (+ i 2)))
                                           nil))))
           (final (ecef-ewm-soak--median (seq-drop steady (- n q))))
           (tail (seq-drop steady (/ n 2)))
           (tail-delta (if (>= (length tail) 2)
                           (* (ecef-ewm-soak--fit-slope tail) (float (1- n)))
                         0.0))
           (growth (- final ref))
           (limit (max (float min-abs) (* (/ max-pct 100.0) (max ref 1.0))))
           (ok (and (<= growth limit) (<= tail-delta limit)))
           (pct (if (> ref 0) (* 100.0 (/ growth ref)) 0.0)))
      (ecef-ewm-real--report
       name ok
       (format "level=%.1f->%.1f growth=%+.1f (%+.2f%%) tail=%+.1f limit=<=+%.1f (n=%d)"
               ref final growth pct tail-delta limit n)))))

(defun ecef-ewm-soak--open-buf (url)
  "Open URL in a new EWM ecef surface and wait up to 25 s for pairing."
  (let* ((st (ecef-new url))
         (vid (buffer-local-value 'ecef--id st))
         (buf (ecef-ewm-real--wait
               (lambda () (ecef-ewm-real--find-surface-buf vid))
               25.0)))
    (when (buffer-live-p buf)
      (ecef-ewm-real--wait
       (lambda ()
         (and (buffer-live-p buf)
              (with-current-buffer buf
                (and (stringp ecef--title) (not (string-empty-p ecef--title))))))
       15.0))
    buf))

(defun ecef-ewm-soak-run (out-dir result-file url &optional secs video-url)
  "Run an EWM soak inside headless EWM (PGTK or pwayl) for SECS seconds."
  (setq ecef-ewm-real--result result-file
        ecef-ewm-real--fails 0
        ecef-ewm-soak--rng 42
        ecef-ewm-soak--prev-t nil)
  (clrhash ecef-ewm-soak--prev-ticks)
  (let* ((frame (seq-find (lambda (f) (memq (frame-live-p f) '(pgtk pwayl)))
                          (frame-list)))
         (ws (and frame (frame-live-p frame)))
         (dur (float (or secs 15)))
         (sample-sec (let ((s (getenv "ECEF_TEST_SOAK_SAMPLE_SEC")))
                       (if (and s (> (length s) 0))
                           (max 3.0 (string-to-number s))
                         (if (>= dur 120.0) 15.0 5.0))))
         (jsonl (expand-file-name "soak-samples.jsonl" out-dir))
         (pages (list url
                      (ecef-ewm-real--url-sibling url "target.html")
                      (ecef-ewm-real--url-sibling url "parity.html")))
         (has-video (and (stringp video-url) (not (string-empty-p video-url))))
         (target-views (if (>= dur 60.0) 4 2))
         (video-buf nil)
         (bufs nil)
         (samples nil)
         (t0 (float-time))
         (deadline (+ t0 dur))
         (next-sample t0)
         (ops 0)
         (pid0 nil)
         (host-crashed nil))
    (when frame
      (select-frame frame))
    (delete-other-windows)
    (write-region "" nil jsonl nil 'silent)

    (when has-video
      (setq video-buf (ecef-ewm-soak--open-buf video-url))
      (when (buffer-live-p video-buf)
        (push video-buf bufs)))
    (dotimes (i (max 0 (- target-views (length bufs))))
      (let ((b (ecef-ewm-soak--open-buf (nth (mod i (length pages)) pages))))
        (when (buffer-live-p b)
          (push b bufs))))
    (setq bufs (nreverse bufs))
    (setq pid0 (plist-get (ecef-module-stats) :host-pid))
    (ecef-ewm-real--report
     "ewm-soak-init"
     (and (= (length bufs) target-views) (integerp pid0) (> pid0 0))
     (format "ws=%s views=%d pid0=%S dur=%.0fs" ws (length bufs) pid0 dur))

    (while (and (< (float-time) deadline) bufs)
      (when (>= (float-time) next-sample)
        (setq next-sample (+ next-sample sample-sec))
        (let ((rec (ecef-ewm-soak--sample t0 jsonl)))
          (push rec samples)
          (let ((hp (alist-get 'host_pid rec))
                (rs (alist-get 'restarts rec)))
            (when (or (not (eql hp pid0)) (> rs 0))
              (setq host-crashed t)))))

      (setq bufs (seq-filter #'buffer-live-p bufs))
      (while (< (length bufs) target-views)
        (let ((nb (ecef-ewm-soak--open-buf (ecef-ewm-soak--pick pages))))
          (if (buffer-live-p nb)
              (setq bufs (append bufs (list nb)))
            (sleep-for 0.2))))

      (let* ((b (ecef-ewm-soak--pick bufs))
             (op (ecef-ewm-soak--rand 100)))
        (when (buffer-live-p b)
          (ignore-errors
            (cond
             ;; 0..19: navigate / reload / history
             ((< op 20)
              (switch-to-buffer b)
              (unless (eq b video-buf)
                (with-current-buffer b
                  (pcase (ecef-ewm-soak--rand 4)
                    (0 (ecef-open (ecef-ewm-soak--pick pages)))
                    (1 (ecef-reload))
                    (2 (ecef-back))
                    (_ (ecef-forward))))))
             ;; 20..31: tab churn (non-video buffer)
             ((< op 32)
              (let ((cands (delq video-buf (copy-sequence bufs))))
                (when cands
                  (let ((victim (ecef-ewm-soak--pick cands)))
                    (with-current-buffer victim (ecef-close))
                    (setq bufs (delq victim bufs))
                    (let ((nb (ecef-ewm-soak--open-buf (ecef-ewm-soak--pick pages))))
                      (when (buffer-live-p nb)
                        (setq bufs (append bufs (list nb)))))))))
             ;; 32..47: window split / resize / delete
             ((< op 48)
              (let ((wins (window-list nil 'nomini)))
                (cond
                 ((and (< (length wins) 3) (zerop (ecef-ewm-soak--rand 2)))
                  (if (zerop (ecef-ewm-soak--rand 2))
                      (split-window-below)
                    (split-window-right))
                  (other-window 1)
                  (switch-to-buffer b))
                 ((> (length wins) 1)
                  (if (zerop (ecef-ewm-soak--rand 2))
                      (enlarge-window 2)
                    (delete-window)))
                 (t (switch-to-buffer b)))))
             ;; 48..69: scroll
             ((< op 70)
              (switch-to-buffer b)
              (with-current-buffer b
                (pcase (ecef-ewm-soak--rand 5)
                  (0 (ecef-scroll-down))
                  (1 (ecef-scroll-up))
                  (2 (ecef-scroll-page-down))
                  (3 (ecef-scroll-page-up))
                  (_ (ecef-scroll-top)))))
             ;; 70..79: link hints + cancel
             ((< op 80)
              (switch-to-buffer b)
              (with-current-buffer b (ecef-hints))
              (ecef-ewm-real--pump 0.15)
              (when ecef-hints--state
                (ecef-hints-cancel)))
             ;; 80..89: insert mode + exit
             ((< op 90)
              (switch-to-buffer b)
              (with-current-buffer b
                (ecef-insert-mode)
                (ecef-ewm-real--pump 0.1)
                (ecef--ewm-exit-insert)))
             ;; 90..94: video play/pause
             ((< op 95)
              (when (buffer-live-p video-buf)
                (switch-to-buffer video-buf)
                (ecef-ewm-real--eval-js
                 video-buf
                 "(() => { var v=document.getElementById('v'); if(v){v.muted=true; if(v.paused)v.play().catch(()=>{}); else v.pause();} return 1; })()")))
             ;; 95..99: idle period
             (t
              (ecef-ewm-real--pump 0.8))))))
      (cl-incf ops)
      (accept-process-output nil 0.05)
      (redisplay)
      (sleep-for 0.15))

    (delete-other-windows)
    (ecef-ewm-real--pump 0.8)
    (push (ecef-ewm-soak--sample t0 jsonl) samples)
    (setq samples (nreverse samples)
          bufs (seq-filter #'buffer-live-p bufs))

    (let* ((stats (ecef-module-stats))
           (pid1 (plist-get stats :host-pid))
           (restarts (or (plist-get stats :restarts) 0))
           (js-ok 0))
      (dolist (b bufs)
        (when (eql (ecef-ewm-real--eval-js b "1+1") 2)
          (cl-incf js-ok)))
      (ecef-ewm-real--report
       "ewm-soak-stability"
       (and (eql pid0 pid1) (= restarts 0) (not host-crashed)
            (eq (plist-get stats :state) 'running)
            (= (hash-table-count ecef--views) (length bufs))
            (= js-ok (length bufs)))
       (format "ws=%s ops=%d pid0=%S pid1=%S restarts=%d crashed=%S js=%d/%d lv=%d"
               ws ops pid0 pid1 restarts host-crashed js-ok (length bufs)
               (hash-table-count ecef--views))))

    (let* ((n (length samples))
           (warmup (min (max 2 (floor (* n 0.25))) (max 0 (- n 2))))
           (warm (seq-take samples warmup))
           (steady (seq-drop samples warmup)))
      (ecef-ewm-real--report "ewm-soak-samples" (>= n 2)
                            (format "ws=%s samples=%d ops=%d" ws n ops))
      (when (and (>= n 8) (>= (length steady) 4))
        (ecef-ewm-soak--check-curve
         "ewm-soak-emacs-fd" (mapcar (lambda (r) (alist-get 'emacs_fd r)) steady) 5.0 3)
        (ecef-ewm-soak--check-curve
         "ewm-soak-host-fd" (mapcar (lambda (r) (alist-get 'host_fd r)) steady) 5.0 3)
        (let* ((persistent (seq-reduce
                            (lambda (acc r)
                              (seq-intersection acc (mapcar (lambda (e) (aref e 0))
                                                            (alist-get 'web_each r))))
                            (cdr steady)
                            (mapcar (lambda (e) (aref e 0))
                                    (alist-get 'web_each (car steady)))))
               (sum-of (lambda (r i)
                         (apply #'+ (mapcar (lambda (e)
                                              (if (memq (aref e 0) persistent) (aref e i) 0))
                                            (alist-get 'web_each r))))))
          (ecef-ewm-real--report "ewm-soak-web-persistent" (consp persistent)
                                (format "pids=%S" persistent))
          (ecef-ewm-soak--check-curve
           "ewm-soak-web-fd" (mapcar (lambda (r) (funcall sum-of r 1)) steady) 5.0 5)
          ;; Check the bounded 4 KiB memfd pool separately: enforce a hard ceiling
          ;; (<= 150; observed plateau 62..87 FDs) on all runs, plus post-TTL
          ;; (t >= 180s) non-growth when the soak spans past the ~180s FIFO TTL.
          (let* ((shm4k-all (mapcar (lambda (r) (funcall sum-of r 4)) samples))
                 (shm4k-max (if shm4k-all (apply #'max shm4k-all) 0))
                 (post-ttl (seq-filter (lambda (r) (>= (or (alist-get 't r) 0) 180)) samples)))
            (if (>= (length post-ttl) 4)
                (let* ((vals (mapcar (lambda (r) (funcall sum-of r 4)) post-ttl))
                       (nv (length vals))
                       (my (/ (apply #'+ (mapcar #'float vals)) (float nv)))
                       (mx (/ (float (1- nv)) 2.0))
                       (slope (ecef-ewm-soak--fit-slope vals))
                       (y0 (+ my (* slope (- 0.0 mx))))
                       (y1 (+ my (* slope (- (float (1- nv)) mx))))
                       (delta (- y1 y0))
                       (limit (max 5.0 (* 0.05 (max 1.0 y0)))))
                  (ecef-ewm-real--report
                   "ewm-soak-web-shm4k"
                   (and (<= shm4k-max 150) (<= delta limit))
                   (format "max=%d (<=150) post-ttl=%.1f->%.1f delta=%+.1f limit=<=+%.1f (n=%d)"
                           shm4k-max y0 y1 delta limit nv)))
              (ecef-ewm-real--report
               "ewm-soak-web-shm4k"
               (<= shm4k-max 150)
               (format "max=%d (<=150) samples=%d" shm4k-max (length shm4k-all)))))
          (ecef-ewm-soak--check-memory
           "ewm-soak-web-rss"
           (mapcar (lambda (r) (funcall sum-of r 2)) warm)
           (mapcar (lambda (r) (funcall sum-of r 2)) steady)
           5.0 8192)
          (ecef-ewm-soak--check-memory
           "ewm-soak-web-pss"
           (mapcar (lambda (r) (funcall sum-of r 3)) warm)
           (mapcar (lambda (r) (funcall sum-of r 3)) steady)
           5.0 8192)
          (ecef-ewm-soak--check-curve
           "ewm-soak-web-procs" (mapcar (lambda (r) (alist-get 'web_procs r)) steady) 5.0 2)
          (ecef-ewm-soak--check-memory
           "ewm-soak-total-pss"
           (mapcar (lambda (r) (+ (alist-get 'emacs_pss r)
                                  (alist-get 'host_pss r)
                                  (funcall sum-of r 3)))
                   warm)
           (mapcar (lambda (r) (+ (alist-get 'emacs_pss r)
                                  (alist-get 'host_pss r)
                                  (funcall sum-of r 3)))
                   steady)
           5.0 8192))
        (ecef-ewm-soak--check-memory
         "ewm-soak-emacs-rss"
         (mapcar (lambda (r) (alist-get 'emacs_rss r)) warm)
         (mapcar (lambda (r) (alist-get 'emacs_rss r)) steady)
         5.0 2048)
        (ecef-ewm-soak--check-memory
         "ewm-soak-host-rss"
         (mapcar (lambda (r) (alist-get 'host_rss r)) warm)
         (mapcar (lambda (r) (alist-get 'host_rss r)) steady)
         5.0 2048)
        (ecef-ewm-soak--check-curve
         "ewm-soak-memfd" (mapcar (lambda (r) (alist-get 'memfd r)) steady) 5.0 3)
        (let ((cpus (delq nil (mapcar (lambda (r) (alist-get 'cpu_pct r)) steady))))
          (when (>= (length cpus) 2)
            (ecef-ewm-soak--check-curve "ewm-soak-cpu" cpus 5.0 5.0)))))

    (dolist (b (copy-sequence bufs))
      (when (buffer-live-p b)
        (with-current-buffer b (ecef-close))))
    (maphash (lambda (_id b)
               (when (buffer-live-p b)
                 (ignore-errors (with-current-buffer b (ecef-close)))))
             (copy-hash-table ecef--views))
    (ecef-stop t)
    (ecef-ewm-real--report
     "ewm-soak-cleanup"
     (= (hash-table-count ecef--views) 0)
     (format "ws=%s remaining=%d" ws (hash-table-count ecef--views))))
  (= ecef-ewm-real--fails 0))

(provide 'ewm-soak)
;;; ewm-soak.el ends here
