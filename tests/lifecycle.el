;;; lifecycle.el --- Startup, crash, hang, and restart lifecycle tests -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ecef-test-lib)
(declare-function ecef-module-stats "ecef-module" ())
(declare-function ecef-module-configure "ecef-module" (plist))

(defvar ecef-test-lc-dir
  (file-name-as-directory (expand-file-name "lifecycle" ecef-test-out-dir)))
(make-directory ecef-test-lc-dir t)

(with-temp-file (expand-file-name "page.html" ecef-test-lc-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>Lifecycle Page</title></head>"
          "<body><h1 id='h'>Hello Lifecycle</h1></body></html>"))

(with-temp-file (expand-file-name "other.html" ecef-test-lc-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>Other Page</title></head>"
          "<body><h1 id='o'>Other View</h1></body></html>"))

(with-temp-file (expand-file-name "raf.html" ecef-test-lc-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>RAF Page</title></head>"
          "<body><canvas id='c' width='320' height='240'></canvas>"
          "<video id='v' autoplay muted playsinline width='160' height='120'></video>"
          "<script>"
          "window.__frames = 0;"
          "var c = document.getElementById('c'), ctx = c.getContext('2d');"
          "function draw() { window.__frames++; ctx.fillStyle = (window.__frames % 2) ? '#c0392b' : '#2980b9'; ctx.fillRect(0, 0, c.width, c.height); requestAnimationFrame(draw); }"
          "requestAnimationFrame(draw);"
          "try { var v = document.getElementById('v'); if (c.captureStream) { v.srcObject = c.captureStream(30); } } catch (e) {}"
          "</script></body></html>"))

;; Wrapper around the real ecef-host with a short renderer heartbeat so the
;; renderer-hang test completes quickly without changing production defaults.
(defvar ecef-test-fast-hb-host
  (expand-file-name "fast-hb-host.sh" ecef-test-lc-dir))

(defun ecef-test-lc--busy-renderer-pid (host-pid)
  "Return the PID of the `--type=renderer' child of HOST-PID burning CPU, or nil."
  (let* ((py (concat
              "import os, sys, time\n"
              "root = int(sys.argv[1])\n"
              "def tree(p):\n"
              "    seen, st = set(), [p]\n"
              "    while st:\n"
              "        cur = st.pop()\n"
              "        if cur in seen or not os.path.exists(f'/proc/{cur}/stat'): continue\n"
              "        seen.add(cur)\n"
              "        try:\n"
              "            for tid in os.listdir(f'/proc/{cur}/task'):\n"
              "                try:\n"
              "                    for tok in open(f'/proc/{cur}/task/{tid}/children').read().split():\n"
              "                        st.append(int(tok))\n"
              "                except OSError: pass\n"
              "        except OSError: pass\n"
              "    return seen\n"
              "def cpu(p):\n"
              "    try:\n"
              "        s = open(f'/proc/{p}/stat').read()\n"
              "        f = s[s.rfind(')')+2:].split()\n"
              "        return int(f[11]) + int(f[12])\n"
              "    except OSError: return -1\n"
              "cands = []\n"
              "for p in tree(root):\n"
              "    try:\n"
              "        cmd = open(f'/proc/{p}/cmdline', 'rb').read()\n"
              "    except OSError: continue\n"
              "    if b'--type=renderer' in cmd:\n"
              "        cands.append(p)\n"
              "t0 = {p: cpu(p) for p in cands}\n"
              "time.sleep(0.15)\n"
              "best_p, best_d = 0, 0\n"
              "for p in cands:\n"
              "    c1 = cpu(p)\n"
              "    if t0[p] >= 0 and c1 >= 0 and (c1 - t0[p]) > best_d:\n"
              "        best_d, best_p = c1 - t0[p], p\n"
              "if best_p:\n"
              "    print(best_p)\n"))
         (out (string-trim (ecef-test-call "python3" "-c" py (number-to-string host-pid)))))
    (when (string-match-p "^[0-9]+$" out)
      (string-to-number out))))

;; Minimal fake host that completes HELLO, answers first PING, then hangs on
;; subsequent PINGs so the module watchdog detects "hung" and restarts it.
(defvar ecef-test-hang-host
  (expand-file-name "hang-host.py" ecef-test-lc-dir))

(with-temp-file ecef-test-hang-host
  (insert "#!/usr/bin/env python3
import argparse, json, os, select, struct, sys, time

ap = argparse.ArgumentParser()
ap.add_argument('--fd', type=int, required=True)
ap.add_argument('--ppid', type=int, default=0)
args, _ = ap.parse_known_args()
fd = args.fd

def send_frame(mtype, flags, vid, serial, payload):
    hdr = struct.pack('<IHHII', len(payload), mtype, flags, vid, serial)
    os.write(fd, hdr + payload)

buf = bytearray()
pings = 0
while True:
    r, _, _ = select.select([fd], [], [], 0.2)
    if not r:
        continue
    chunk = os.read(fd, 65536)
    if not chunk:
        break
    buf.extend(chunk)
    while len(buf) >= 16:
        plen, mtype, flags, vid, serial = struct.unpack('<IHHII', buf[:16])
        if len(buf) < 16 + plen:
            break
        payload = bytes(buf[16:16+plen])
        del buf[:16+plen]
        if mtype == 1:  # HELLO
            rep = json.dumps({'version':1,'ok':True,'backend':'hang-test','hw_accel':True,'error':''}).encode()
            send_frame(2, 2, 0, serial, rep)
        elif mtype == 3:  # PING
            pings += 1
            if pings <= 1:
                send_frame(4, 3, 0, serial, payload)
            else:
                # Hang forever (do not reply to PING; stay in S/R state, not T)
                while True:
                    time.sleep(10)
        elif mtype == 5:  # SHUTDOWN
            sys.exit(0)
"))
(set-file-modes ecef-test-hang-host #o755)

(ecef-test-deftest
  (let* ((srv (ecef-test-http-start ecef-test-lc-dir))
         (url (format "http://127.0.0.1:%d/page.html" (cdr srv)))
         (buf (ecef-test-open url 25))
         (vid (buffer-local-value 'ecef--id buf))
         (stats (ecef-module-stats))
         (pid1 (plist-get stats :host-pid)))

    ;; 1. Startup & host ready
    (ecef-test-report "host-ready"
                     (and ecef--host-ready
                          (integerp pid1) (> pid1 0)
                          (eq (plist-get stats :state) 'running))
                     (format "stats=%S" stats))

    (let ((h (ecef-test-js vid "document.getElementById('h').textContent")))
      (ecef-test-report "initial-view-js" (equal h "Hello Lifecycle")
                       (format "got=%S" h)))

    ;; 2. SIGSTOP must NOT trigger false watchdog kill (gdb/suspend safety)
    (ecef-module-configure '(:ping-interval-ms 120 :ping-miss-max 3 :restart-backoff-ms 100 :restart-max 6))
    (signal-process pid1 'SIGSTOP)
    (ecef-test-sleep 0.7)
    (let ((pid-during-stop (plist-get (ecef-module-stats) :host-pid)))
      (signal-process pid1 'SIGCONT)
      (ecef-test-sleep 0.3)
      (let ((h2 (ecef-test-js vid "document.getElementById('h').textContent")))
        (ecef-test-report "sigstop-no-false-kill"
                         (and (eql pid-during-stop pid1) (equal h2 "Hello Lifecycle"))
                         (format "pid1=%S during=%S js=%S" pid1 pid-during-stop h2))))

    ;; 3. Host crash (SIGKILL) -> HOST_DIED (restores fullscreen) -> HOST_RESTARTED -> view recreated
    ;; Restore normal watchdog timeout so ecef-host cold restart is not killed mid-init.
    (ecef-module-configure '(:ping-interval-ms 500 :ping-miss-max 6 :restart-backoff-ms 100 :restart-max 6))
    (let* ((frame (selected-frame))
           (pre-ml (buffer-local-value 'mode-line-format buf))
           (pre-fs (frame-parameter frame 'fullscreen))
           (_ (with-current-buffer buf (ecef--handle-fullscreen t)))
           (fs-entered (not (null (buffer-local-value 'ecef--fullscreen-state buf))))
           (t-kill (float-time)))
      (signal-process pid1 'SIGKILL)
      (let* ((died (ecef-test-await (ecef-test-find-event ecef--evt-host-died t-kill) 10))
             (fs-cleared (null (buffer-local-value 'ecef--fullscreen-state buf)))
             (ml-restored (equal (buffer-local-value 'mode-line-format buf) pre-ml))
             (fs-param-restored (equal (frame-parameter frame 'fullscreen) pre-fs))
             (restarted (ecef-test-await (ecef-test-find-event ecef--evt-host-restarted t-kill) 15))
             (pid2 (plist-get (ecef-module-stats) :host-pid)))
        (ecef-test-report "crash-host-died" (not (null died))
                         (format "died=%S" (nth 4 died)))
        (ecef-test-report "crash-host-died-restores-fullscreen"
                         (and fs-entered died fs-cleared ml-restored fs-param-restored)
                         (format "entered=%S cleared=%S ml=%S fs=%S"
                                 fs-entered fs-cleared ml-restored fs-param-restored))
        (ecef-test-report "crash-host-restarted"
                         (and restarted (integerp pid2) (> pid2 0) (not (eql pid1 pid2)))
                         (format "old=%S new=%S" pid1 pid2))
        ;; Wait for recreated view to finish loading and run JS
        (let ((loaded (ecef-test-await
                       (ecef-test-find-event ecef--evt-load-state t-kill vid
                                            (lambda (d) (equal (plist-get d :state) "succeeded")))
                       20)))
          (when (and restarted (ecef--toplevel-p))
            (setq buf (or (ecef-test-await
                           (let ((b (gethash vid ecef--views)))
                             (and (buffer-live-p b)
                                  (with-current-buffer b
                                    (bound-and-true-p ecef-page-mode))
                                  b))
                           10)
                          (gethash vid ecef--views)
                          buf)))
          (ecef-test-sleep 0.2)
          (let ((h3 (and loaded (ecef-test-js vid "document.getElementById('h').textContent"))))
            (ecef-test-report "crash-view-recreated"
                             (and loaded (equal h3 "Hello Lifecycle"))
                             (format "loaded=%S js=%S url=%S"
                                     (not (null loaded)) h3
                                     (and (buffer-live-p buf)
                                          (buffer-local-value 'ecef--url buf))))))))

    ;; 4. Renderer crash (SIGKILL on renderer process) -> ECEF_EVT_RENDER_CRASH
    ;;    -> pending JS callback failed, insert reset, auto-reload <= 3 s,
    ;;    other view unaffected.
    (let* ((other-url (format "http://localhost:%d/other.html" (cdr srv)))
           (buf2 (ecef-test-open other-url 20))
           (vid2 (buffer-local-value 'ecef--id buf2))
           (pid2 (plist-get (ecef-module-stats) :host-pid)))
      (ecef-test-js vid2 "window.__keep = 42; window.__keep")
      (switch-to-buffer buf)
      (ecef-test-await-geom (buffer-local-value 'ecef--xid buf) (selected-window) 8)
      (ecef--set-buffer-focus buf t)
      (ecef-test-sleep 0.1)
      (let ((crash-js-err nil)
            (rpid nil))
        (ecef--eval-js vid "while(true){}" (lambda (_v err) (setq crash-js-err err)))
        (setq rpid (ecef-test-await (ecef-test-lc--busy-renderer-pid pid2) 5))
        (let* ((frame (selected-frame))
               (pre-ml (buffer-local-value 'mode-line-format buf))
               (pre-fs (frame-parameter frame 'fullscreen))
               (_ (with-current-buffer buf (ecef--handle-fullscreen t)))
               (fs-entered (not (null (buffer-local-value 'ecef--fullscreen-state buf))))
               (t-rcrash (float-time)))
          (when rpid
            (signal-process rpid 'SIGKILL))
          (let* ((ev (and rpid
                          (ecef-test-await
                           (ecef-test-find-event ecef--evt-render-crash t-rcrash vid)
                           8)))
                 (fs-cleared (null (buffer-local-value 'ecef--fullscreen-state buf)))
                 (ml-restored (equal (buffer-local-value 'mode-line-format buf) pre-ml))
                 (fs-param-restored (equal (frame-parameter frame 'fullscreen) pre-fs))
                 (loaded (and ev
                              (ecef-test-await
                               (ecef-test-find-event
                                ecef--evt-load-state t-rcrash vid
                                (lambda (d) (equal (plist-get d :state) "succeeded")))
                               10)))
                 (reload-s (and loaded (- (car loaded) t-rcrash)))
                 (remaining-after-crash (hash-table-count ecef--js-callbacks))
                 (insert-after-crash (buffer-local-value 'ecef--insert buf))
                 (h4 (and loaded (ecef-test-js vid "document.getElementById('h').textContent")))
                 (other-crashed (ecef-test-find-event ecef--evt-render-crash t-rcrash vid2)))
            (ecef-test-report "render-crash-auto-reload"
                             (and rpid ev loaded (<= reload-s 3.0)
                                  (equal h4 "Hello Lifecycle"))
                             (format "rpid=%S status=%S reload=%.2fs js=%S"
                                     rpid (and ev (plist-get (nth 4 ev) :status))
                                     (or reload-s -1.0) h4))
            (ecef-test-report "render-crash-js-cb-and-focus"
                             (and (stringp crash-js-err)
                                  (string-match-p "renderer " crash-js-err)
                                  (= remaining-after-crash 0)
                                  (null insert-after-crash))
                             (format "err=%S remaining=%d insert=%S"
                                     crash-js-err remaining-after-crash
                                     insert-after-crash))
            (ecef-test-report "render-crash-restores-fullscreen"
                             (and fs-entered ev fs-cleared ml-restored fs-param-restored)
                             (format "entered=%S cleared=%S ml=%S fs=%S"
                                     fs-entered fs-cleared ml-restored fs-param-restored))
            (switch-to-buffer buf2)
            (ecef-test-await-geom (buffer-local-value 'ecef--xid buf2) (selected-window) 8)
            (let ((keep (ecef-test-js vid2 "window.__keep")))
              (ecef-test-report "render-crash-other-view-unaffected"
                               (and (null other-crashed) (eql keep 42))
                               (format "other-crashed=%S keep=%S"
                                       (not (null other-crashed)) keep))))))
      (kill-buffer buf2))

    ;; 5. Renderer hang (infinite JS loop with short ECEF_RENDER_HEARTBEAT_MS)
    ;;    -> host kills unresponsive renderer -> ECEF_EVT_RENDER_CRASH (unresponsive)
    ;;    -> auto-reload -> JS works again.
    (kill-buffer buf)
    (ecef-stop t)
    (ecef-test-sleep 0.2)
    (let ((real-host ecef-host-program))
      (with-temp-file ecef-test-fast-hb-host
        (insert (format "#!/bin/sh\nexport ECEF_RENDER_HEARTBEAT_MS=200\nexport ECEF_RENDER_HEARTBEAT_MISS=2\nexec %s \"$@\"\n"
                        (shell-quote-argument real-host))))
      (set-file-modes ecef-test-fast-hb-host #o755))
    (let* ((ecef-host-program ecef-test-fast-hb-host)
           (buf-hang (ecef-test-open url 25))
           (vid-hang (buffer-local-value 'ecef--id buf-hang))
           (hang-js-err nil))
      (ecef--set-buffer-focus buf-hang t)
      (ecef-test-sleep 0.1)
      (let ((t-rhang (float-time)))
        (ecef--eval-js vid-hang "while(true){}" (lambda (_v err) (setq hang-js-err err)))
        (let* ((ev (ecef-test-await
                    (ecef-test-find-event ecef--evt-render-crash t-rhang vid-hang)
                    10))
               (status (and ev (plist-get (nth 4 ev) :status)))
               (t-crash (if ev (car ev) (float-time)))
               (loaded (and ev
                            (ecef-test-await
                             (ecef-test-find-event
                              ecef--evt-load-state t-crash vid-hang
                              (lambda (d) (equal (plist-get d :state) "succeeded")))
                             10)))
               (reload-s (and loaded (- (car loaded) t-crash)))
               (h5 (and loaded (ecef-test-js vid-hang "document.getElementById('h').textContent"))))
          (ecef-test-report "render-hang-unresponsive-reload"
                           (and ev (equal status "unresponsive")
                                loaded (<= reload-s 3.0)
                                (equal h5 "Hello Lifecycle"))
                           (format "status=%S reload=%.2fs js=%S"
                                   status (or reload-s -1.0) h5))
          (ecef-test-report "render-hang-js-cb-and-focus"
                           (and (equal hang-js-err "renderer unresponsive")
                                (= (hash-table-count ecef--js-callbacks) 0)
                                (null (buffer-local-value 'ecef--insert buf-hang)))
                           (format "err=%S remaining=%d insert=%S"
                                   hang-js-err (hash-table-count ecef--js-callbacks)
                                   (buffer-local-value 'ecef--insert buf-hang)))))
      (kill-buffer buf-hang))

    ;; 5b. kill-buffer immediately followed by delete-frame on active Canvas/WebRTC/rAF view
    ;;     (last view closing -> must park X11 container before frame destruction so GPU does not hang)
    (ecef-stop t)
    (ecef-test-sleep 0.2)
    (let* ((f1 (selected-frame))
           (f2 (make-frame '((width . 80) (height . 28))))
           (raf-url (format "http://127.0.0.1:%d/raf.html" (cdr srv)))
           (buf-raf nil)
           (buf-after nil))
      (unwind-protect
          (progn
            (select-frame-set-input-focus f2)
            (setq buf-raf (ecef-test-open raf-url 25))
            (let ((vid-raf (buffer-local-value 'ecef--id buf-raf)))
              (ecef-test-await-geom (buffer-local-value 'ecef--xid buf-raf)
                                    (frame-selected-window f2) 8)
              (ecef-test-await
               (let ((n (ignore-errors (ecef-test-js vid-raf "window.__frames"))))
                 (and (integerp n) (>= n 10)))
               10)
              (let* ((st-before (ecef-module-stats))
                     (pid-before (plist-get st-before :host-pid))
                     (restarts-before (or (plist-get st-before :restarts) 0))
                     (toplevel-p (buffer-local-value 'ecef--toplevel buf-raf))
                     (views-before (hash-table-count ecef--views))
                     (evacs-after-kill nil))
                ;; Immediately kill-buffer then delete-frame (<1ms gap)
                (kill-buffer buf-raf)
                (setq evacs-after-kill (copy-sequence ecef--pending-destroy-evacs))
                (delete-frame f2)
                (select-frame-set-input-focus f1)
                (setq buf-after (ecef-test-open url 25))
                (let* ((vid-after (buffer-local-value 'ecef--id buf-after))
                       (h-after (ecef-test-js vid-after "document.getElementById('h').textContent"))
                       (st-after (ecef-module-stats))
                       (pid-after (plist-get st-after :host-pid))
                       (restarts-after (or (plist-get st-after :restarts) 0))
                       (restarts-delta (- restarts-after restarts-before))
                       (evac-ok (if toplevel-p
                                    (null evacs-after-kill)
                                  (and (= views-before 1)
                                       (assq f2 evacs-after-kill)))))
                  (ecef-test-report "kill-buffer-delete-frame-evac"
                                   (and evac-ok
                                        (integerp pid-before) (> pid-before 0)
                                        (eql pid-before pid-after)
                                        (= restarts-delta 0)
                                        (equal h-after "Hello Lifecycle"))
                                   (format "toplevel=%S views=%d evacs=%d pid=%S->%S restarts=%d js=%S"
                                           toplevel-p views-before (length evacs-after-kill)
                                           pid-before pid-after
                                           restarts-delta h-after))))))
        (when (buffer-live-p buf-after) (kill-buffer buf-after))
        (when (buffer-live-p buf-raf) (kill-buffer buf-raf))
        (when (frame-live-p f2) (ignore-errors (delete-frame f2)))
        (when (frame-live-p f1) (select-frame-set-input-focus f1))))

    ;; 6. Host hang detection -> watchdog kills hung host and restarts it
    (ecef-stop t)
    (ecef-test-sleep 0.2)
    (let ((ecef-host-program ecef-test-hang-host)
          (ecef-host-args nil)
          (t-hang (float-time)))
      (ecef--ensure)
      (ecef-module-configure '(:ping-interval-ms 100 :ping-miss-max 3 :restart-backoff-ms 80 :restart-max 4))
      (let* ((ready (ecef-test-await (ecef-test-find-event ecef--evt-host-ready t-hang) 8))
             (pending-err nil)
             (_ (when ready
                  (ecef--eval-js 1 "1+1" (lambda (_v err) (setq pending-err err)))))
             (died (ecef-test-await (ecef-test-find-event ecef--evt-host-died t-hang) 10))
             (restarted (ecef-test-await (ecef-test-find-event ecef--evt-host-restarted t-hang) 10))
             (reason (and died (plist-get (nth 4 died) :reason))))
        (ecef-test-report "hang-detected-and-restarted"
                         (and ready died restarted (equal reason "hung"))
                         (format "ready=%S reason=%S restarted=%S"
                                 (not (null ready)) reason (not (null restarted))))
        (ecef-test-report "pending-js-failed-on-host-died"
                         (and (stringp pending-err)
                              (string-match-p "host died" pending-err)
                              (= (hash-table-count ecef--js-callbacks) 0))
                         (format "err=%S remaining=%d"
                                 pending-err (hash-table-count ecef--js-callbacks)))))
    (ecef-stop t)))
