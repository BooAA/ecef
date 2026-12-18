;;; gpu-required.el --- ecef is GPU-only: refusal and GPU failure handling  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;
;; Run via tests/gpu-required.sh (one Emacs per mode, ECEF_TEST_GPU_MODE):
;;   software  LIBGL_ALWAYS_SOFTWARE=1: `ecef-new' refuses software OpenGL
;;             with a clear user-error and no host keeps restarting
;;   runtime   runtime GPU_FAILED across restarts -> past restart limit,
;;             views close and later `ecef-new' calls signal GPU failure
;;   none      real GPU path without failures or restarts

(require 'ecef-test-lib)

(declare-function ecef-module-stats "ecef-module" ())
(declare-function ecef-module-configure "ecef-module" (plist))

(defconst gr-html
  "<html><head><style>
html,body{margin:0;height:100%;overflow:hidden;background:#22aa44;}
#c{position:absolute;left:8px;top:8px;width:24px;height:24px;background:#118833;
   animation:m 0.5s linear infinite alternate;}
@keyframes m{from{left:8px}to{left:200px}}
</style></head><body><div id=c></div></body></html>")

(defun gr-host-alive-p ()
  "Non-nil if an ecef-host (or test host) child of this Emacs is running."
  (let ((pid (plist-get (ecef-module-stats) :host-pid)))
    (and (integerp pid) (> pid 0)
         (memq (plist-get (ecef-module-stats) :state) '(starting running restarting)))))

(defun gr-try-new ()
  "Call `ecef-new'; return (ERROR-SYMBOL MESSAGE SECONDS), or (nil BUFFER SECONDS)."
  (let ((t0 (float-time)))
    (condition-case err
        (let ((b (ecef-new "about:blank")))
          (list nil b (- (float-time) t0)))
      (error (list (car err) (error-message-string err) (- (float-time) t0))))))

(defun gr-live-ecef-buffers ()
  "Return live `ecef' buffers."
  (seq-filter #'buffer-live-p (bound-and-true-p ecef--buffers)))

(defvar gr-runtime-host
  (expand-file-name "gpu-fail-host.py" ecef-test-out-dir))

(with-temp-file gr-runtime-host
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
view_created = False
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
            rep = json.dumps({'version':1,'ok':True,'backend':'cef','platform':'xcb','hw_accel':True,'vaapi_requested':False,'pipewire':True,'error':''}).encode()
            send_frame(2, 2, 0, serial, rep)
        elif mtype == 3:  # PING
            send_frame(4, 3, 0, serial, payload)
        elif mtype == 100 and not view_created:  # CREATE_VIEW
            view_created = True
            send_frame(516, 2, vid, 0, json.dumps({'reason':'simulated GPU sceneGraphError','code':1}).encode())
            time.sleep(0.05)
            sys.exit(1)
        elif mtype == 5:  # SHUTDOWN
            sys.exit(0)
"))
(set-file-modes gr-runtime-host #o755)

(ecef-test-deftest
  (let* ((mode (or (getenv "ECEF_TEST_GPU_MODE") "none"))
         (restarts 0)
         (abort-msgs nil))
    (advice-add 'ecef--abort-gpu-unavailable :before
                (lambda (reason &optional _stop) (push reason abort-msgs)))
    (advice-add 'ecef--dispatch :before
                (lambda (type _vid _ser _data)
                  (when (= type ecef--evt-host-restarted)
                    (setq restarts (1+ restarts)))))
    (pcase mode
      ("software"
       (let* ((r0 (gr-try-new))
              (early (or (eq (nth 0 r0) 'user-error)
                         (ecef-test-await
                          (and (null (gr-live-ecef-buffers))
                               (seq-find (lambda (m)
                                           (string-match-p "GPU acceleration unavailable: software OpenGL" m))
                                         abort-msgs))
                          20)))
              (r1 (gr-try-new))
              (r2 (gr-try-new)))
         (ecef-test-report "gpu-required-software-first-page-refused"
                           early
                           (format "r0=%S aborts=%S" (nth 0 r0) abort-msgs))
         (ecef-test-report "gpu-required-software-user-error"
                           (and (eq (nth 0 r1) 'user-error)
                                (string-match-p "GPU acceleration unavailable: software OpenGL"
                                                (nth 1 r1)))
                           (format "%S %S (%.2fs)" (nth 0 r1) (nth 1 r1) (nth 2 r1)))
         (ecef-test-report "gpu-required-software-reason"
                           (and (stringp (nth 1 r1))
                                (string-match-p "llvmpipe\\|softpipe\\|swrast" (nth 1 r1)))
                           (format "%S" (nth 1 r1)))
         (ecef-test-report "gpu-required-software-again-at-once"
                           (and (eq (nth 0 r2) 'user-error) (< (nth 2 r2) 1.0))
                           (format "%S (%.3fs)" (nth 0 r2) (nth 2 r2)))
         (ecef-test-sleep 1.5)
         (ecef-test-report "gpu-required-software-no-restart-loop"
                           (and (not (gr-host-alive-p)) (= restarts 0) (null (gr-live-ecef-buffers)))
                           (format "host-alive=%S restarts=%d buffers=%S"
                                   (gr-host-alive-p) restarts (gr-live-ecef-buffers)))))
      ("runtime"
       (let* ((f (expand-file-name "gpu-required.html" ecef-test-out-dir))
              (_ (with-temp-file f (insert gr-html)))
              (ecef-host-program gr-runtime-host)
              (ecef-host-args nil)
              (buf (ecef-new (concat "file://" f)))
              (t0 (float-time))
              (closed nil)
              r)
         (ecef-module-configure '(:restart-backoff-ms 50 :restart-max 3))
         (ecef-test-report "gpu-required-runtime-initial-gpu"
                           (ecef-test-await (plist-get ecef--hello-info :hw_accel) 10)
                           (format "hello=%S" ecef--hello-info))
         (setq closed (ecef-test-await (not (buffer-live-p buf)) 25))
         (ecef-test-report "gpu-required-runtime-restarted-on-gpu-then-gave-up"
                           (and closed (<= 1 restarts 4)
                                (seq-find (lambda (m)
                                            (string-match-p "GPU acceleration unavailable: " m))
                                          abort-msgs))
                           (format "closed=%S after %.1fs restarts=%d aborts=%S"
                                   (and closed t) (- (float-time) t0) restarts abort-msgs))
         (setq r (gr-try-new))
         (ecef-test-report "gpu-required-runtime-reason-shown"
                           (and (eq (nth 0 r) 'user-error)
                                (string-match-p "GPU acceleration unavailable: " (nth 1 r)))
                           (format "%S %S" (nth 0 r) (nth 1 r)))
         (ecef-test-sleep 1.0)
         (ecef-test-report "gpu-required-runtime-no-restart-loop"
                           (and (not (gr-host-alive-p)) (<= restarts 4))
                           (format "host-alive=%S restarts=%d" (gr-host-alive-p) restarts))))
      (_
       (let* ((f (expand-file-name "gpu-required.html" ecef-test-out-dir))
              (_ (with-temp-file f (insert gr-html)))
              (buf (ecef-test-open (concat "file://" f) 25))
              (vid (buffer-local-value 'ecef--id buf))
              (xid (buffer-local-value 'ecef--xid buf)))
         (ecef-test-await-geom xid (selected-window) 8)
         (let ((diag (let ((done nil) (res nil))
                       (ecef--request-diag (lambda (d) (setq res d done t)))
                       (when (ecef-test-await done 10) res))))
           (ecef-test-report "gpu-required-none-gpu-path"
                             (and (eq (plist-get ecef--hello-info :hw_accel) t)
                                  (eq (plist-get ecef--hello-info :ok) t)
                                  diag
                                  (stringp (plist-get (plist-get diag :gl) :renderer))
                                  (not (string-match-p "llvmpipe\\|softpipe\\|swrast"
                                                       (downcase (plist-get (plist-get diag :gl) :renderer)))))
                             (format "hello=%S gl=%S" ecef--hello-info (plist-get diag :gl)))
           (ecef-test-sleep 0.5)
           (ecef-test-report "gpu-required-none-unchanged"
                             (and (eql (ecef-test-js vid "1+1" 0) 2)
                                  (= restarts 0)
                                  (null ecef--gpu-failed-reason))
                             (format "restarts=%d gpu-failed=%S" restarts ecef--gpu-failed-reason))))))))

;;; gpu-required.el ends here
