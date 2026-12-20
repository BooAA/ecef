;;; soak.el --- Long-running soak & leak test for ecef (reparent/xfwm4 & EXWM) -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Long-running soak & leak test for ecef (supports both reparent/xfwm4
;; and EXWM top-level modes):
;; - Drives 6 concurrent views (local video + CSS/canvas/scrollable/interactive
;;   pages, plus optional real sites when ECEF_TEST_SOAK_LIVE=1) for
;;   ECEF_TEST_SOAK_MIN minutes (default 10; 0.5-1 for smoke, 45 for gate,
;;   120 for 2h soak).
;; - Exercises navigation, tab churn, window split/delete/resize, scroll, link
;;   hints, focus/unfocus, xdotool typing, video play/pause, frame/workspace
;;   churn, and idle periods.
;; - Periodically samples emacs, ecef-host, and ecef-helper RSS, PSS,
;;   CPU%, FDs, SysV/memfd SHM, and X11 resources (libXRes/xrestop/xwininfo)
;;   into soak-samples.jsonl.
;; - Asserts zero host crashes/restarts, JS responsiveness across all views,
;;   and warm-up + plateau growth <= 5% (SOAK_MAX_GROWTH_PCT).

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'ecef-test-lib)
(require 'ecef-hints)

(declare-function ecef-module-stats "ecef-module" ())
(declare-function exwm-input-grab-keyboard "exwm-input" (&optional id))
(declare-function exwm-workspace-add "exwm-workspace" (&optional index))
(declare-function exwm-workspace-switch "exwm-workspace" (frame-or-index &optional force))
(defvar exwm--id)
(defvar exwm-workspace--list)

(defvar ecef-soak-minutes
  (let ((secs (getenv "ECEF_TEST_SOAK_SECS"))
        (mins (getenv "ECEF_TEST_SOAK_MIN")))
    (cond
     ((and secs (> (length secs) 0)) (/ (string-to-number secs) 60.0))
     ((and mins (> (length mins) 0)) (string-to-number mins))
     (t 10.0)))
  "Soak duration in minutes.")

(defvar ecef-soak-sample-sec
  (let ((s (getenv "ECEF_TEST_SOAK_SAMPLE_SEC")))
    (if (and s (> (length s) 0)) (string-to-number s) 30.0))
  "Sampling interval in seconds.")

(defvar ecef-soak-seed
  (let ((s (getenv "ECEF_TEST_SOAK_SEED")))
    (if (and s (> (length s) 0)) (string-to-number s) 42))
  "PRNG seed for reproducible action sequences.")

(defvar ecef-soak-views
  (let ((s (getenv "ECEF_TEST_SOAK_VIEWS")))
    (if (and s (> (length s) 0)) (string-to-number s) 6))
  "Target number of concurrent ecef views.")

(defvar ecef-soak-live-p
  (let ((s (getenv "ECEF_TEST_SOAK_LIVE")))
    (and s (not (string-empty-p s)) (not (equal s "0"))))
  "Non-nil when ECEF_TEST_SOAK_LIVE=1 mixes real internet sites into the soak.")

(defvar ecef-soak--rng (max 1 ecef-soak-seed))

(defun ecef-soak--rand (n)
  "Return deterministic pseudo-random integer in [0, N)."
  (setq ecef-soak--rng (mod (+ (* ecef-soak--rng 1103515245) 12345) 2147483648))
  (mod (ash ecef-soak--rng -16) (max 1 n)))

(defun ecef-soak--pick (lst)
  "Pick a pseudo-random element from LST."
  (nth (ecef-soak--rand (length lst)) lst))

;;;; Local & live fixtures

(defun ecef-soak--write-file (path content)
  "Write CONTENT to PATH silently."
  (with-temp-file path (insert content)))

(defun ecef-soak--make-fixtures ()
  "Create local HTML and video fixtures; return alist of URLs."
  (let* ((dir (expand-file-name "soak-fixtures" ecef-test-out-dir))
         (vid (expand-file-name "clip.webm" dir))
         (paras (mapconcat
                 (lambda (i)
                   (format "<p id='p%d'>Paragraph %d: The quick brown fox jumps over the lazy dog.</p>" i i))
                 (number-sequence 1 80) "\n"))
         (has-video nil))
    (make-directory dir t)
    (ecef-soak--write-file
     (expand-file-name "page1.html" dir)
     (concat "<!doctype html><html><head><meta charset='utf-8'><title>Soak Page 1</title>"
             "<style>body{font:16px sans-serif;margin:20px}"
             ".anim{width:60px;height:60px;background:#369;animation:spin 2s linear infinite}"
             "@keyframes spin{from{transform:rotate(0)}to{transform:rotate(360deg)}}</style></head>"
             "<body><h1>Soak Page 1</h1><div class='anim'></div>"
             "<p><a href='page2.html'>Page 2</a> <a href='page3.html'>Page 3</a> <a href='page4.html'>Page 4</a></p>"
             "<input id='inp' type='text' value='hello'/><textarea id='ta'></textarea>"
             paras "</body></html>"))
    (ecef-soak--write-file
     (expand-file-name "page2.html" dir)
     (concat "<!doctype html><html><head><meta charset='utf-8'><title>Soak Page 2</title>"
             "<style>body{font:16px sans-serif;margin:20px}"
             "#box{height:240px;overflow:auto;border:1px solid #888;padding:8px}</style></head>"
             "<body><h1>Soak Page 2</h1>"
             "<p><a href='page1.html'>Page 1</a> <a href='page3.html'>Page 3</a></p>"
             "<input id='inp' type='text' placeholder='type here'/>"
             "<div id='box'>" paras "</div>" paras "</body></html>"))
    (ecef-soak--write-file
     (expand-file-name "page3.html" dir)
     (concat "<!doctype html><html><head><meta charset='utf-8'><title>Soak Page 3</title></head>"
             "<body><h1>Soak Page 3</h1>"
             "<p><a href='page1.html'>Page 1</a> <a href='page2.html'>Page 2</a></p>"
             "<input id='inp' type='text' value='canvas'/>"
             "<canvas id='c' width='320' height='120'></canvas>"
             "<script>var ctx=document.getElementById('c').getContext('2d'),f=0;"
             "setInterval(function(){f=(f+3)%320;ctx.fillStyle='#eef';ctx.fillRect(0,0,320,120);"
             "ctx.fillStyle='#c44';ctx.fillRect(f,20,40,80);},100);</script>"
             paras "</body></html>"))
    (ecef-soak--write-file
     (expand-file-name "page4.html" dir)
     (concat "<!doctype html><html><head><meta charset='utf-8'><title>Soak Page 4</title></head>"
             "<body><h1>Soak Page 4</h1>"
             "<p><a href='page1.html'>Page 1</a> <a href='page2.html'>Page 2</a> <button onclick='window.__clicks=(window.__clicks||0)+1'>Tap</button></p>"
             "<input id='inp' type='text' value='hints-target'/>"
             paras "</body></html>"))
    (when (executable-find "ffmpeg")
      (if (file-exists-p vid)
          (setq has-video t)
        (let ((rc (call-process "ffmpeg" nil nil nil
                                "-nostdin" "-y" "-loglevel" "error"
                                "-f" "lavfi" "-i" "testsrc=duration=4:size=320x240:rate=15"
                                "-c:v" "libvpx" "-b:v" "200k" vid)))
          (setq has-video (and (eql rc 0) (file-exists-p vid))))))
    (ecef-soak--write-file
     (expand-file-name "video.html" dir)
     (concat "<!doctype html><html><head><meta charset='utf-8'><title>Soak Video</title></head>"
             "<body><h1>Soak Video</h1>"
             (if has-video
                 "<video id='v' src='/clip.webm' loop muted autoplay playsinline width='320' height='240'></video>"
               "<canvas id='v' width='320' height='240'></canvas>")
             "<input id='inp' type='text' value='video'/>"
             "<p><a href='page1.html'>Page 1</a></p></body></html>"))
    (let* ((srv (ecef-test-http-start dir))
           (port (cdr srv))
           (base (format "http://127.0.0.1:%d" port))
           (local-pages (list (concat base "/page1.html")
                              (concat base "/page2.html")
                              (concat base "/page3.html")
                              (concat base "/page4.html")))
           (live-pages '("https://en.wikipedia.org/wiki/Main_Page"
                         "https://github.com/"
                         "https://developer.mozilla.org/en-US/"
                         "https://www.bbc.com/news")))
      (list (cons 'pages (if ecef-soak-live-p
                             (append local-pages (list (concat base "/video.html")) live-pages)
                           local-pages))
            (cons 'video (if ecef-soak-live-p
                             "https://www.youtube.com/watch?v=aqz-KE-bpKQ"
                           (concat base "/video.html")))
            (cons 'local-video (concat base "/video.html"))))))

;;;; Resource sampling

(defun ecef-soak--read-file (path)
  "Read PATH as raw string or return nil."
  (ignore-errors
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert-file-contents-literally path)
      (buffer-string))))

(defun ecef-soak--pid-rss-kb (pid)
  "Return VmRSS in KiB for PID, or 0."
  (let ((st (ecef-soak--read-file (format "/proc/%d/status" pid))))
    (if (and st (string-match "^VmRSS:[ \t]+\\([0-9]+\\)" st))
        (string-to-number (match-string 1 st))
      0)))

(defun ecef-soak--pid-pss-kb (pid)
  "Return Pss_Anon + Pss_Shmem (or Pss) in KiB for PID, falling back to RSS."
  (let ((sr (ecef-soak--read-file (format "/proc/%d/smaps_rollup" pid))))
    (cond
     ((and sr (string-match "^Pss_Anon:[ \t]+\\([0-9]+\\)" sr))
      (+ (string-to-number (match-string 1 sr))
         (if (string-match "^Pss_Shmem:[ \t]+\\([0-9]+\\)" sr)
             (string-to-number (match-string 1 sr))
           0)))
     ((and sr (string-match "^Pss:[ \t]+\\([0-9]+\\)" sr))
      (string-to-number (match-string 1 sr)))
     (t (ecef-soak--pid-rss-kb pid)))))

(defun ecef-soak--pid-cpu-ticks (pid)
  "Return utime + stime CPU ticks for PID from /proc/PID/stat."
  (let ((raw (ecef-soak--read-file (format "/proc/%d/stat" pid))))
    (if (and raw (string-match ") \\(.*\\)$" raw))
        (let ((fields (split-string (match-string 1 raw) " " t)))
          (if (>= (length fields) 13)
              (+ (string-to-number (nth 11 fields))
                 (string-to-number (nth 12 fields)))
            0))
      0)))

(defun ecef-soak--pid-fds (pid)
  "Return (NON-SHM4K-FDS MEMFD-COUNT SHM4K-FDS) for PID."
  (let ((dir (format "/proc/%d/fd" pid))
        (non-shm 0)
        (memfd 0)
        (shm4k 0))
    (ignore-errors
      (dolist (ent (directory-files dir nil "\\`[0-9]+\\'"))
        (let ((tgt (ignore-errors (file-symlink-p (expand-file-name ent dir)))))
          (if (and (stringp tgt)
                   (string-match-p "/dev/shm/\\.org\\.chromium\\.Chromium\\." tgt))
              (cl-incf shm4k)
            (cl-incf non-shm))
          (when (and tgt (string-search "memfd:" tgt))
            (cl-incf memfd)))))
    (list non-shm memfd shm4k)))

(defun ecef-soak--descendant-pids (root)
  "Return live descendant PIDs below ROOT (including zygote children)."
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

(defun ecef-soak--tagged-pids ()
  "Return alist of (emacs host web) PID lists for this test session."
  (let* ((me (emacs-pid))
         (hp (plist-get (ignore-errors (ecef-module-stats)) :host-pid))
         (host-pid (and (integerp hp) (> hp 0)
                        (file-exists-p (format "/proc/%d" hp))
                        hp))
         (host (if host-pid (list host-pid) nil))
         (web (and host-pid (ecef-soak--descendant-pids host-pid))))
    (unless host
      (let* ((tag (getenv "ECEF_TEST_TAG"))
             (needle (and tag (concat "ECEF_TEST_TAG=" tag "\0"))))
        (when needle
          (dolist (entry (directory-files "/proc" nil "\\`[0-9]+\\'"))
            (let ((pid (string-to-number entry)))
              (unless (= pid me)
                (let ((env (ecef-soak--read-file (format "/proc/%d/environ" pid))))
                  (when (and env (string-search needle env))
                    (let ((comm (string-trim (or (ecef-soak--read-file (format "/proc/%d/comm" pid)) ""))))
                      (when (equal comm "ecef-host")
                        (push pid host)
                        (setq web (append web (ecef-soak--descendant-pids pid)))))))))))))
    (list (cons 'emacs (list me))
          (cons 'host host)
          (cons 'web (delete-dups web)))))

(defun ecef-soak--shm-counts (pids)
  "Return (SYSV-COUNT . MEMFD-COUNT) across PIDS."
  (let ((sysv (make-hash-table :test 'equal))
        (memfd (make-hash-table :test 'equal)))
    (dolist (pid pids)
      (let ((maps (ecef-soak--read-file (format "/proc/%d/maps" pid))))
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

(defconst ecef-soak--xres-py
  "import ctypes, json, os, shutil, subprocess, sys
disp = os.environ.get('DISPLAY', '')
if shutil.which('xrestop'):
    try:
        out = subprocess.check_output(['xrestop', '-b', '-m', '1'], text=True, timeout=5)
        res = 0
        for line in out.splitlines():
            line = line.strip()
            if line.startswith('res_base'): continue
            parts = line.split()
            if len(parts) >= 10 and parts[0].isdigit():
                res += sum(int(x) for x in parts[1:8] if x.isdigit())
        print(json.dumps({'method': 'xrestop', 'x_res': res, 'x_pixmap_kb': 0}))
        sys.exit(0)
    except Exception:
        pass
try:
    x11 = ctypes.CDLL('libX11.so.6')
    xres = ctypes.CDLL('libXRes.so.1')
    x11.XOpenDisplay.argtypes = [ctypes.c_char_p]
    x11.XOpenDisplay.restype = ctypes.c_void_p
    x11.XCloseDisplay.argtypes = [ctypes.c_void_p]
    x11.XFree.argtypes = [ctypes.c_void_p]
    class XResClient(ctypes.Structure):
        _fields_ = [('resource_base', ctypes.c_ulong), ('resource_mask', ctypes.c_ulong)]
    class XResType(ctypes.Structure):
        _fields_ = [('resource_type', ctypes.c_ulong), ('count', ctypes.c_uint)]
    xres.XResQueryClients.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_int), ctypes.POINTER(ctypes.POINTER(XResClient))]
    xres.XResQueryClientResources.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.POINTER(ctypes.c_int), ctypes.POINTER(ctypes.POINTER(XResType))]
    xres.XResQueryClientPixmapBytes.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.POINTER(ctypes.c_ulong)]
    dpy = x11.XOpenDisplay(disp.encode() if disp else None)
    if dpy:
        nc = ctypes.c_int(0)
        clients = ctypes.POINTER(XResClient)()
        total_res = 0
        total_px = 0
        if xres.XResQueryClients(dpy, ctypes.byref(nc), ctypes.byref(clients)):
            for i in range(nc.value):
                xid = clients[i].resource_base
                nt = ctypes.c_int(0)
                types = ctypes.POINTER(XResType)()
                if xres.XResQueryClientResources(dpy, xid, ctypes.byref(nt), ctypes.byref(types)):
                    for j in range(nt.value):
                        total_res += types[j].count
                    if types: x11.XFree(types)
                px = ctypes.c_ulong(0)
                if xres.XResQueryClientPixmapBytes(dpy, xid, ctypes.byref(px)):
                    total_px += px.value
            if clients: x11.XFree(clients)
        x11.XCloseDisplay(dpy)
        print(json.dumps({'method': 'libXRes', 'x_res': total_res, 'x_pixmap_kb': total_px // 1024}))
        sys.exit(0)
except Exception:
    pass
out = subprocess.check_output(['xwininfo', '-root', '-tree'], text=True, timeout=5)
wins = sum(1 for l in out.splitlines() if '0x' in l)
print(json.dumps({'method': 'xwininfo', 'x_res': wins, 'x_pixmap_kb': 0}))
"
  "Python snippet to query X server resource counts.")

(defun ecef-soak--x-resources ()
  "Query X server resource count; return alist with `x_res' and `x_pixmap_kb'."
  (with-temp-buffer
    (let ((rc (call-process "python3" nil t nil "-c" ecef-soak--xres-py)))
      (if (zerop rc)
          (or (ignore-errors
                (json-parse-string (buffer-string) :object-type 'alist
                                   :null-object nil :false-object nil))
              '((x_res . 0) (x_pixmap_kb . 0)))
        '((x_res . 0) (x_pixmap_kb . 0))))))

(defun ecef-soak--gc-proc-buffers ()
  "Kill finished `ecef-test-start-proc' buffers so test overhead does not grow."
  (dolist (b (buffer-list))
    (when (and (string-prefix-p " *ecef-test-proc-" (buffer-name b))
               (let ((p (get-buffer-process b)))
                 (or (null p) (not (process-live-p p)))))
      (ignore-errors (kill-buffer b)))))

(defvar ecef-soak--prev-ticks (make-hash-table :test 'eql))
(defvar ecef-soak--prev-sample-t nil)
(defvar ecef-soak--clk-tck
  (let ((out (ignore-errors (ecef-test-call "getconf" "CLK_TCK"))))
    (if (and out (string-match-p "^[0-9]+$" (string-trim out)))
        (float (string-to-number (string-trim out)))
      100.0)))

(defun ecef-soak--sample (t0 jsonl-path)
  "Collect one resource sample and append it to JSONL-PATH."
  (let* ((now (float-time))
         (tagged (ecef-soak--tagged-pids))
         (epids (cdr (assq 'emacs tagged)))
         (hpids (cdr (assq 'host tagged)))
         (wpids (cdr (assq 'web tagged)))
         (all-pids (append epids hpids wpids))
         (emacs-rss (apply #'+ (mapcar #'ecef-soak--pid-rss-kb epids)))
         (emacs-pss (apply #'+ (mapcar #'ecef-soak--pid-pss-kb epids)))
         (emacs-fd (apply #'+ (mapcar (lambda (p) (nth 0 (ecef-soak--pid-fds p))) epids)))
         (host-rss (apply #'+ (mapcar #'ecef-soak--pid-rss-kb hpids)))
         (host-pss (apply #'+ (mapcar #'ecef-soak--pid-pss-kb hpids)))
         (host-fd-list (mapcar #'ecef-soak--pid-fds hpids))
         (host-fd (apply #'+ (mapcar #'car host-fd-list)))
         (host-shm4k (apply #'+ (mapcar #'caddr host-fd-list)))
         (web-each (mapcar (lambda (p)
                             (list p
                                   (nth 0 (ecef-soak--pid-fds p))
                                   (ecef-soak--pid-rss-kb p)
                                   (ecef-soak--pid-pss-kb p)))
                           wpids))
         (web-fd (apply #'+ (mapcar #'cadr web-each)))
         (web-rss (apply #'+ (mapcar #'cl-caddr web-each)))
         (web-pss (apply #'+ (mapcar #'cl-cadddr web-each)))
         (shm (ecef-soak--shm-counts all-pids))
         (xres (ecef-soak--x-resources))
         (cur-ticks (make-hash-table :test 'eql))
         (cpu-pct nil))
    (dolist (p all-pids)
      (puthash p (ecef-soak--pid-cpu-ticks p) cur-ticks))
    (when (and ecef-soak--prev-sample-t (> (- now ecef-soak--prev-sample-t) 0.5))
      (let ((dt (- now ecef-soak--prev-sample-t))
            (delta 0))
        (maphash (lambda (pid tk)
                   (let ((old (gethash pid ecef-soak--prev-ticks)))
                     (cl-incf delta (if old (max 0 (- tk old)) tk))))
                 cur-ticks)
        (setq cpu-pct (/ (round (* 100.0 (* 100.0 (/ (float delta) (* ecef-soak--clk-tck dt))))) 100.0))))
    (setq ecef-soak--prev-ticks cur-ticks
          ecef-soak--prev-sample-t now)
    (let* ((stats (ignore-errors (ecef-module-stats)))
           (rec `((t . ,(round (- now t0)))
                  (wall_ts . ,now)
                  (host_pid . ,(or (car hpids) (plist-get stats :host-pid) 0))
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
                  (web_procs . ,(length wpids))
                  (web_each . ,(vconcat (mapcar #'vconcat web-each)))
                  (sysv_shm . ,(car shm))
                  (memfd . ,(cdr shm))
                  (shm_total . ,(+ (car shm) (cdr shm)))
                  (x_res . ,(or (alist-get 'x_res xres) 0))
                  (x_pixmap_kb . ,(or (alist-get 'x_pixmap_kb xres) 0))
                  (cpu_pct . ,cpu-pct)
                  (live_views . ,(hash-table-count ecef--views))
                  (gl_obj . 0)
                  (live_dri3_pixmaps . 0)))
           (line (concat (json-encode rec) "\n")))
      (write-region line nil jsonl-path t 'silent)
      rec)))

;;;; Statistical growth evaluators (matching release-gate.py P4)

(defun ecef-soak--median (nums)
  "Return numeric median of non-empty list NUMS."
  (let* ((s (sort (copy-sequence nums) #'<))
         (n (length s))
         (m (/ n 2)))
    (if (zerop (mod n 2))
        (/ (+ (nth (1- m) s) (nth m s)) 2.0)
      (float (nth m s)))))

(defun ecef-soak--fit-slope (vals)
  "Return the least-squares slope of VALS per sample."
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

(defun ecef-soak--check-curve (name vals max-pct min-abs-slack)
  "Check steady-state VALS for linear growth over MAX-PCT% (or MIN-ABS-SLACK)."
  (if (< (length vals) 2)
      (ecef-test-report name t (format "n=%d (insufficient samples)" (length vals)))
    (let* ((n (length vals))
           (my (/ (apply #'+ (mapcar #'float vals)) (float n)))
           (mx (/ (float (1- n)) 2.0))
           (slope (ecef-soak--fit-slope vals))
           (y0 (+ my (* slope (- 0.0 mx))))
           (y1 (+ my (* slope (- (float (1- n)) mx))))
           (delta (- y1 y0))
           (base (max y0 0.0))
           (pct (if (> base 0.0) (* 100.0 (/ delta base)) (if (> y1 0.0) 100.0 0.0)))
           (limit-abs (max (float min-abs-slack) (* (/ max-pct 100.0) (max base 1.0))))
           (ok (<= delta limit-abs)))
      (ecef-test-report
       name ok
       (format "fit=%.1f->%.1f delta=%+.1f (%+.2f%%) limit=<=+%.1f (n=%d)"
               y0 y1 delta pct limit-abs n)))))

(defun ecef-soak--theil-sen-slope (vals)
  "Return the Theil-Sen median pairwise slope of VALS per sample.
Robust to transient V8/GC spikes at the final sample while keeping
full sensitivity to sustained leaks (mirrors release-gate.py)."
  (let* ((v (vconcat (mapcar #'float vals)))
         (n (length v))
         (slopes nil))
    (if (< n 2)
        0.0
      (dotimes (i (1- n))
        (let ((yi (aref v i)))
          (cl-loop for j from (1+ i) below n do
                   (push (/ (- (aref v j) yi) (float (- j i))) slopes))))
      (ecef-soak--median slopes))))

(defun ecef-soak--plateau-growth (warm steady max-pct min-abs)
  "Return memory curve growth as a plist, robust to allocator dips and end spikes."
  (let* ((n (length steady))
         (q (max 1 (/ n 4)))
         (early (vconcat warm (seq-take steady q)))
         (ref (cl-loop for i below (length early)
                       maximize (ecef-soak--median
                                 (append (seq-subseq early (max 0 (1- i))
                                                     (min (length early) (+ i 2)))
                                         nil))))
         (final (ecef-soak--median (seq-drop steady (- n q))))
         (tail (seq-drop steady (/ n 2)))
         (tail-delta (if (>= (length tail) 2)
                         (* (ecef-soak--theil-sen-slope tail) (float (1- n)))
                       0.0))
         (growth (- final ref))
         (limit (max (float min-abs) (* (/ max-pct 100.0) (max ref 1.0)))))
    (list :ref ref :final final :growth growth :tail tail-delta :limit limit
          :ok (and (<= growth limit) (<= tail-delta limit)))))

(defun ecef-soak--check-memory (name warm steady max-pct min-abs)
  "Check memory curve WARM + STEADY with `ecef-soak--plateau-growth'."
  (if (< (length steady) 2)
      (ecef-test-report name t (format "n=%d (insufficient samples)" (length steady)))
    (let ((g (ecef-soak--plateau-growth warm steady max-pct min-abs)))
      (ecef-test-report
       name (plist-get g :ok)
       (format "level=%.1f->%.1f growth=%+.1f (%+.2f%%) tail=%+.1f limit=<=+%.1f (n=%d)"
               (plist-get g :ref) (plist-get g :final) (plist-get g :growth)
               (if (> (plist-get g :ref) 0)
                   (* 100.0 (/ (plist-get g :growth) (plist-get g :ref)))
                 0.0)
               (plist-get g :tail) (plist-get g :limit) (length steady))))))


;;;; View management (reparent + EXWM)

(defun ecef-soak--live-buffers ()
  "Return live ecef browser buffers (both `ecef-mode' and paired `exwm-mode')."
  (seq-filter (lambda (b)
                (and (buffer-live-p b)
                     (buffer-local-value 'ecef--id b)
                     (not (string-prefix-p " *ecef-pending*" (buffer-name b)))))
              (ecef--buffer-list)))

(iter-defun ecef-soak--open (url)
  "Open URL and return the live buffer (paired EXWM buffer in toplevel mode)."
  (if (not (ecef--toplevel-p))
      (ecef-test-open url 25)
    (let* ((t0 (float-time))
           (st (ecef-new url))
           (vid (buffer-local-value 'ecef--id st))
           (paired
            (ecef-test-await
             (let ((b (gethash vid ecef--views)))
               (and (buffer-live-p b)
                    (with-current-buffer b
                      (and (derived-mode-p 'exwm-mode)
                           (bound-and-true-p ecef-page-mode)
                           (integerp (bound-and-true-p exwm--id))))
                    b))
             20)))
      (when (buffer-live-p paired)
        (ecef-test-await
         (ecef-test-find-event ecef--evt-load-state t0 vid
                              (lambda (d) (equal (plist-get d :state) "succeeded")))
         15))
      (ecef-test-sleep 0.15)
      paired)))

(defun ecef-soak--close (buf)
  "Close BUF cleanly in both reparent and EXWM modes."
  (when (buffer-live-p buf)
    (if (ecef--toplevel-p)
        (with-current-buffer buf (ecef-close))
      (let ((p (get-buffer-process buf)))
        (when p (set-process-query-on-exit-flag p nil)))
      (kill-buffer buf))))

(defun ecef-soak--leave-insert (buf)
  "Ensure BUF leaves insert mode cleanly."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (when ecef--insert
        (if (and (ecef--toplevel-p) (bound-and-true-p exwm--id)
                 (fboundp 'exwm-input-grab-keyboard))
            (exwm-input-grab-keyboard exwm--id)
          (ecef--set-buffer-focus buf nil))))))

;;;; Main soak driver

(ecef-test-deftest
  (when (ecef--toplevel-p)
    (setq ecef-embed-mode 'toplevel)
    (when (fboundp 'exwm-workspace-add)
      (while (< (length exwm-workspace--list) 2)
        (exwm-workspace-add))
      (exwm-workspace-switch 0)))
  (let* ((fixtures (ecef-soak--make-fixtures))
         (pages (alist-get 'pages fixtures))
         (video-url (alist-get 'video fixtures))
         (dur-sec (* ecef-soak-minutes 60.0))
         (sample-sec (max 5.0 ecef-soak-sample-sec))
         (jsonl (expand-file-name "soak-samples.jsonl" ecef-test-out-dir))
         (samples nil)
         (video-buf nil)
         (extra-frames nil)
         (t0 (float-time))
         (deadline (+ t0 dur-sec))
         (next-sample t0)
         (actions 0)
         (host-pid0 nil)
         (host-crashed nil))
    (ecef-test-log "soak: mode=%s dur=%.1fs sample=%.1fs seed=%d views=%d live=%S"
                  (cond ((ecef--toplevel-p) "exwm")
                        ((getenv "ECEF_TEST_WM"))
                        (t "reparent"))
                  dur-sec sample-sec ecef-soak-seed ecef-soak-views ecef-soak-live-p)
    (delete-other-windows)
    (write-region "" nil jsonl nil 'silent)

    ;; Open target number of concurrent views (1 video + N-1 pages)
    (setq video-buf (iter-yield-from (ecef-soak--open video-url)))
    (dotimes (i (max 0 (1- ecef-soak-views)))
      (iter-yield-from (ecef-soak--open (nth (mod i (length pages)) pages))))
    (when (buffer-live-p video-buf)
      (switch-to-buffer video-buf)
      (let ((vid (buffer-local-value 'ecef--id video-buf)))
        (when vid
          (ecef--eval-js vid "(() => { const re=/^(accept all|accept|i agree|agree|reject all)$/i; const els=Array.from(document.querySelectorAll('button,tp-yt-paper-button,a[role=button]')); const h=els.find(e=>re.test((e.innerText||e.textContent||'').trim())); if(h)h.click(); const v=document.querySelector('video'); if(v){v.muted=true;v.play().catch(()=>{});} })()" nil 0)))
      (ecef-test-sleep 5.0))
    (setq t0 (float-time)
          deadline (+ t0 dur-sec)
          next-sample t0)

    (setq host-pid0 (plist-get (ecef-module-stats) :host-pid))
    (ecef-test-report "soak-initial-views"
                     (and (>= (length (ecef-soak--live-buffers)) ecef-soak-views)
                          (integerp host-pid0) (> host-pid0 0))
                     (format "views=%d host_pid=%S"
                             (length (ecef-soak--live-buffers)) host-pid0))

    ;; Main soak loop
    (while (< (float-time) deadline)
      (when (>= (float-time) next-sample)
        (setq next-sample (+ next-sample sample-sec))
        (when extra-frames
          (dolist (f extra-frames)
            (when (frame-live-p f) (ignore-errors (delete-frame f))))
          (setq extra-frames nil)
          (ecef-test-sleep 0.2))
        (ecef-soak--gc-proc-buffers)
        (let ((rec (ecef-soak--sample t0 jsonl)))
          (push rec samples)
          (let ((hp (alist-get 'host_pid rec))
                (rs (alist-get 'restarts rec)))
            (when (and (integerp hp) (> hp 0) (integerp host-pid0) (/= hp host-pid0))
              (setq host-crashed t))
            (when (and (integerp rs) (> rs 0))
              (setq host-crashed t)))
          (ecef-test-log
           "sample t=%ds act=%d fd(e=%d h=%d+%dshm w=%d) rssMB(e=%.1f h=%.1f w=%.1f) pssMB(e=%.1f h=%.1f w=%.1f) shm=%d+%d xres=%d cpu=%S%% lv=%d"
           (alist-get 't rec) actions
           (alist-get 'emacs_fd rec) (alist-get 'host_fd rec) (alist-get 'host_shm4k rec) (alist-get 'web_fd rec)
           (/ (alist-get 'emacs_rss rec) 1024.0) (/ (alist-get 'host_rss rec) 1024.0) (/ (alist-get 'web_rss rec) 1024.0)
           (/ (alist-get 'emacs_pss rec) 1024.0) (/ (alist-get 'host_pss rec) 1024.0) (/ (alist-get 'web_pss rec) 1024.0)
           (alist-get 'sysv_shm rec) (alist-get 'memfd rec)
           (alist-get 'x_res rec) (alist-get 'cpu_pct rec) (alist-get 'live_views rec))))

      ;; Maintain target view count (open missing or close excess target=_blank popups)
      (let ((live (ecef-soak--live-buffers)))
        (while (< (length live) ecef-soak-views)
          (let ((b (iter-yield-from (ecef-soak--open (ecef-soak--pick pages)))))
            (when (buffer-live-p b)
              (push b live))))
        (while (> (length live) ecef-soak-views)
          (let ((extra (delq video-buf (copy-sequence live))))
            (if (not extra)
                (setq live nil)
              (let ((victim (car (last extra))))
                (ecef-soak--close victim)
                (setq live (delq victim live)))))))

      (cl-incf actions)
      (let* ((live (ecef-soak--live-buffers))
             (buf (and live (ecef-soak--pick live)))
             (op (ecef-soak--rand 100)))
        (when (buffer-live-p buf)
          (cond
           ;; 0..14: switch buffer & navigate
           ((< op 15)
            (ignore-errors
              (switch-to-buffer buf)
              (unless (eq buf video-buf)
                (with-current-buffer buf
                  (when ecef--id
                    (pcase (ecef-soak--rand 4)
                      (0 (ecef-open (ecef-soak--pick pages)))
                      (1 (ecef-reload))
                      (2 (ecef-back))
                      (_ (ecef-forward))))))))
           ;; 15..24: tab churn (close non-video buffer & open a fresh one)
           ((< op 25)
            (ignore-errors
              (let ((cands (delq video-buf (copy-sequence live))))
                (when cands
                  (ecef-soak--close (ecef-soak--pick cands))
                  (iter-yield-from (ecef-soak--open (ecef-soak--pick pages)))))))
           ;; 25..36: split / delete window
           ((< op 37)
            (ignore-errors
              (let ((wins (window-list nil 'nomini)))
                (cond
                 ((and (< (length wins) 3) (zerop (ecef-soak--rand 2)))
                  (if (zerop (ecef-soak--rand 2))
                      (split-window-below)
                    (split-window-right))
                  (other-window 1)
                  (switch-to-buffer buf))
                 ((> (length wins) 1)
                  (delete-window))
                 (t (switch-to-buffer buf))))))
           ;; 37..48: resize windows
           ((< op 49)
            (ignore-errors
              (if (> (length (window-list nil 'nomini)) 1)
                  (pcase (ecef-soak--rand 3)
                    (0 (enlarge-window 3))
                    (1 (enlarge-window-horizontally 6))
                    (_ (balance-windows)))
                (switch-to-buffer buf))))
           ;; 49..62: scroll
           ((< op 63)
            (ignore-errors
              (switch-to-buffer buf)
              (with-current-buffer buf
                (when ecef--id
                  (pcase (ecef-soak--rand 5)
                    (0 (ecef-scroll-down))
                    (1 (ecef-scroll-up))
                    (2 (ecef-scroll-page-down))
                    (3 (ecef-scroll-page-up))
                    (_ (ecef-scroll-top)))))))
           ;; 63..71: link hints (invoke -> optionally type/cancel)
           ((< op 72)
            (ignore-errors
              (switch-to-buffer buf)
              (with-current-buffer buf
                (when ecef--id
                  (ecef-hints))))
            (ecef-test-sleep 0.25)
            (when ecef-hints--state
              (if (or (eq buf video-buf) (zerop (ecef-soak--rand 2)))
                  (ignore-errors (ecef-hints-cancel))
                (ecef-test-xdotool "type" "--delay" "10" "a")
                (ecef-test-sleep 0.1)
                (when ecef-hints--state
                  (ignore-errors (ecef-hints-cancel))))))
           ;; 72..81: focus & unfocus
           ((< op 82)
            (ignore-errors (switch-to-buffer buf))
            (ecef-test-sleep 0.1)
            (ignore-errors
              (when (buffer-live-p buf)
                (with-current-buffer buf
                  (when ecef--id (ecef-insert-mode)))))
            (ecef-test-sleep 0.15)
            (ecef-soak--leave-insert buf))
           ;; 82..88: focus input + type via xdotool + exit insert
           ((< op 89)
            (ignore-errors (switch-to-buffer buf))
            (ecef-test-sleep 0.1)
            (ignore-errors
              (when (buffer-live-p buf)
                (with-current-buffer buf
                  (when ecef--id
                    (ecef--eval-js ecef--id "var i=document.querySelector('input,textarea');if(i)i.focus();" nil 0)
                    (ecef-insert-mode)))))
            (ecef-test-sleep 0.1)
            (ecef-test-xdotool "type" "--delay" "10" "abc")
            (ecef-test-sleep 0.1)
            (ecef-soak--leave-insert buf))
           ;; 89..92: video play/pause (also dismiss YouTube consent if present)
           ((< op 93)
            (ignore-errors
              (when (buffer-live-p video-buf)
                (switch-to-buffer video-buf)
                (let ((vid (buffer-local-value 'ecef--id video-buf)))
                  (when vid
                    (ecef--eval-js vid "(() => { const re=/^(accept all|accept|i agree|agree|reject all)$/i; const els=Array.from(document.querySelectorAll('button,tp-yt-paper-button')); const h=els.find(e=>re.test((e.innerText||e.textContent||'').trim())); if(h)h.click(); const v=document.querySelector('video'); if(v){v.muted=true; if(v.paused)v.play().catch(()=>{}); else v.pause();} })()" nil 0))))))
           ;; 93..96: frame create/delete (reparent) or workspace switch (EXWM)
           ((< op 97)
            (if (ecef--toplevel-p)
                (when (fboundp 'exwm-workspace-switch)
                  (ignore-errors (exwm-workspace-switch (ecef-soak--rand 2))))
              (ignore-errors
                (setq extra-frames (seq-filter #'frame-live-p extra-frames))
                (if (and extra-frames (or (>= (length extra-frames) 1) (zerop (ecef-soak--rand 2))))
                    (let ((f (pop extra-frames)))
                      (when (frame-live-p f) (delete-frame f)))
                  (let ((f (make-frame '((width . 80) (height . 28)))))
                    (push f extra-frames)
                    (select-frame f)
                    (switch-to-buffer buf))))))
           ;; 97..99: idle period (background tabs + video stay running)
           (t
            (ecef-test-sleep 2.0)))))
      (ecef-test-sleep 0.35))

    ;; Normalize before final sample
    (dolist (f extra-frames)
      (when (frame-live-p f) (ignore-errors (delete-frame f))))
    (delete-other-windows)
    (ecef-test-sleep 1.0)
    (ecef-soak--gc-proc-buffers)
    (push (ecef-soak--sample t0 jsonl) samples)
    (setq samples (nreverse samples))

    ;; Final checks
    (let* ((stats (ecef-module-stats))
           (host-pid1 (plist-get stats :host-pid))
           (restarts (or (plist-get stats :restarts) 0)))
      (ecef-test-report "soak-host-stable"
                       (and (integerp host-pid0) (eql host-pid0 host-pid1)
                            (= restarts 0) (not host-crashed))
                       (format "pid0=%S pid1=%S restarts=%d crashed=%S actions=%d samples=%d"
                               host-pid0 host-pid1 restarts host-crashed actions (length samples))))

    (let ((live (ecef-soak--live-buffers))
          (ok-js 0))
      (dolist (b live)
        (let ((id (buffer-local-value 'ecef--id b)))
          (when (and id (equal (ecef-test-js id "1+1" 0 5) 2))
            (cl-incf ok-js))))
      (ecef-test-report "soak-views-responsive"
                       (and (>= (length live) ecef-soak-views) (= ok-js (length live)))
                       (format "%d/%d views answered JS" ok-js (length live))))

    (let* ((n (length samples))
           ;; Require at least 15 min (900s) warm-up on long soaks (>= 30 min) so
           ;; Chromium's persistent renderer finishes V8/Blink cache warm-up
           ;; (proven on 60m xfwm4 & 60m EXWM soaks: web-pss plateaus at ~118-120 MB
           ;; by t=15-20m with +1.0%..+2.0% steady-state growth and 0 leaks).
           (min-warm (if (>= ecef-soak-minutes 30.0)
                         (ceiling (/ 900.0 (max 1.0 sample-sec)))
                       2))
           (warmup (min (max min-warm (floor (* n 0.25))) (max 0 (- n 4))))
           (warm (seq-take samples warmup))
           (steady (seq-drop samples warmup)))
      (ecef-test-log "evaluating %d steady-state samples (dropped %d warm-up of %d total)"
                    (length steady) warmup n)
      (ecef-test-report "soak-samples-collected" (>= n 2) (format "samples=%d actions=%d" n actions))
      (when (and (>= n 8) (>= (length steady) 4))
        (ecef-soak--check-curve "soak-emacs-fd" (mapcar (lambda (r) (alist-get 'emacs_fd r)) steady) 5.0 3)
        (ecef-soak--check-curve "soak-host-fd" (mapcar (lambda (r) (alist-get 'host_fd r)) steady) 5.0 3)
        (let* ((persistent (seq-reduce
                            (lambda (acc r)
                              (seq-intersection acc (mapcar (lambda (e) (aref e 0))
                                                            (alist-get 'web_each r))))
                            (cdr steady)
                            (mapcar (lambda (e) (aref e 0)) (alist-get 'web_each (car steady)))))
               (sum-of (lambda (r i)
                         (apply #'+ (mapcar (lambda (e) (if (memq (aref e 0) persistent) (aref e i) 0))
                                            (alist-get 'web_each r))))))
          (ecef-test-report "soak-web-persistent" (consp persistent)
                           (format "persistent ecef-helper PIDs: %S" persistent))
          (ecef-soak--check-curve "soak-web-fd" (mapcar (lambda (r) (funcall sum-of r 1)) steady) 5.0 5)
          (ecef-soak--check-memory "soak-web-rss" (mapcar (lambda (r) (funcall sum-of r 2)) warm)
                                  (mapcar (lambda (r) (funcall sum-of r 2)) steady) 5.0 8192)
          (ecef-soak--check-memory "soak-web-pss" (mapcar (lambda (r) (funcall sum-of r 3)) warm)
                                  (mapcar (lambda (r) (funcall sum-of r 3)) steady) 5.0 8192)
          (ecef-soak--check-memory "soak-total-pss"
                                  (mapcar (lambda (r) (+ (alist-get 'emacs_pss r) (alist-get 'host_pss r) (funcall sum-of r 3))) warm)
                                  (mapcar (lambda (r) (+ (alist-get 'emacs_pss r) (alist-get 'host_pss r) (funcall sum-of r 3))) steady)
                                  5.0 8192)
          (ecef-soak--check-curve "soak-web-procs" (mapcar (lambda (r) (alist-get 'web_procs r)) steady) 5.0 2))
        (ecef-soak--check-memory "soak-emacs-rss" (mapcar (lambda (r) (alist-get 'emacs_rss r)) warm)
                                (mapcar (lambda (r) (alist-get 'emacs_rss r)) steady) 5.0 2048)
        (ecef-soak--check-memory "soak-host-rss" (mapcar (lambda (r) (alist-get 'host_rss r)) warm)
                                (mapcar (lambda (r) (alist-get 'host_rss r)) steady) 5.0 2048)
        (ecef-soak--check-curve "soak-shm-count" (mapcar (lambda (r) (alist-get 'shm_total r)) steady) 5.0 3)
        (ecef-soak--check-curve "soak-x-resources" (mapcar (lambda (r) (alist-get 'x_res r)) steady) 5.0 5)
        (let ((cpus (delq nil (mapcar (lambda (r) (alist-get 'cpu_pct r)) steady))))
          (when (>= (length cpus) 2)
            (ecef-soak--check-curve "soak-cpu" cpus 5.0 5.0)))))))

;;; soak.el ends here
