;;; ime-restart.el --- fcitx5 SIGKILL+restart & SIGSTOP resilience -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Run: ECEF_TEST_IME_RESTART=1 tests/ime-run.sh ime-restart

(require 'ecef-test-lib)

(declare-function ecef-module-stats "ecef-module" ())

(defvar ecef-test-ir-home (getenv "ECEF_TEST_IME_HOME"))
(defvar ecef-test-ir-dir
  (file-name-as-directory (expand-file-name "ime-restart" ecef-test-out-dir)))
(make-directory ecef-test-ir-dir t)

(with-temp-file (expand-file-name "index.html" ecef-test-ir-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>IR</title></head>
<body style='background:#eef;font-size:24px;margin:20px'>
<p>ime restart</p>
<input id='q' style='font-size:24px;width:600px'><br><br>
<input id='q2' style='font-size:24px;width:600px'>
<div id='a' style='width:40px;height:40px'></div>
<script>
window.maxgap = 0; var last = 0, n = 0, a = document.getElementById('a');
function step(t) {
  if (last && t - last > window.maxgap) window.maxgap = t - last;
  last = t; n++;
  a.style.background = 'hsl(' + (n * 7 % 360) + ',80%,50%)';
  requestAnimationFrame(step);
}
requestAnimationFrame(step);
</script></body></html>"))

(defmacro ecef-test-ir--input-point (vid elt)
  "Return screen (X Y) point inside element ELT of view VID."
  `(ecef-test-js ,vid (format "(function(){var r=document.getElementById('%s').getBoundingClientRect();
                              var s=window.devicePixelRatio;
                              return [Math.round((r.left+20)*s),Math.round((r.top+r.height/2)*s)];})()" ,elt) 0))

(defmacro ecef-test-ir--click (vxid pt)
  "Click at window-relative point PT inside X window VXID."
  `(let ((info (ecef-test-x-info ,vxid)))
     (ecef-test-xdotool "mousemove" "--sync"
                       (number-to-string (+ (plist-get info :abs-x) (nth 0 ,pt)))
                       (number-to-string (+ (plist-get info :abs-y) (nth 1 ,pt)))
                       "click" "1")))

(defun ecef-test-ir--fcitx-pids ()
  "Return PIDs of fcitx5 processes using our private IM home."
  (seq-filter
   (lambda (pid)
     (let ((a (ignore-errors (process-attributes pid))))
       (and (equal (alist-get 'comm a) "fcitx5")
            (equal (alist-get 'user a) (user-login-name))
            (let ((env (ignore-errors
                         (with-temp-buffer
                           (insert-file-contents-literally (format "/proc/%d/environ" pid))
                           (buffer-string)))))
              (and env ecef-test-ir-home
                   (string-match-p (regexp-quote (concat "HOME=" ecef-test-ir-home)) env))))))
   (list-system-processes)))

(defun ecef-test-ir--start-fcitx ()
  "Start a private fcitx5 instance using `ecef-test-ir-home'."
  (let ((default-directory "/")
        (process-environment
         (append (list (concat "HOME=" ecef-test-ir-home)
                       (concat "XDG_CONFIG_HOME=" ecef-test-ir-home "/config")
                       (concat "XDG_DATA_HOME=" ecef-test-ir-home "/data")
                       (concat "XDG_CACHE_HOME=" ecef-test-ir-home "/cache"))
                 process-environment)))
    (ecef-test-start-proc "fcitx5" "--disable=wayland,waylandim,kimpanel,notificationitem")))

(ecef-test-deftest
  (if (not (and ecef-test-ir-home (getenv "ECEF_TEST_IME_RESTART")))
      (ecef-test-report "ime-restart-setup" nil
                        "needs ECEF_TEST_IME_RESTART=1 tests/ime-run.sh ime-restart")
    (let* ((srv (ecef-test-http-start ecef-test-ir-dir))
           (url (format "http://127.0.0.1:%d/index.html" (cdr srv)))
           (buf (ecef-test-open url 20))
           (vid (buffer-local-value 'ecef--id buf))
           (vxid (buffer-local-value 'ecef--xid buf))
           (pid0 (plist-get (ecef-module-stats) :host-pid))
           (fcitx-proc nil))
      (switch-to-buffer buf)
      (ecef-test-await-geom vxid (selected-window) 8)
      (ecef-test-await
       (ecef-test-truthy
        (ecef-test-js vid "performance.getEntriesByName('first-contentful-paint').length > 0" 0))
       5)
      (ecef-test-sleep 0.25)
      (ecef-test-report "ime-restart-loaded"
                       (and (buffer-live-p buf) (integerp vxid) (> vxid 0)))
      (push (lambda ()
              (dolist (pid (ecef-test-ir--fcitx-pids))
                (ignore-errors (signal-process pid 'SIGTERM)))
              (when (and fcitx-proc (process-live-p fcitx-proc))
                (ignore-errors (delete-process fcitx-proc))))
            ecef-test--cleanup-fns)
      (let ((p1 (ecef-test-ir--input-point vid "q"))
            (p2 (ecef-test-ir--input-point vid "q2"))
            (max-gap 0)
            (worst nil))
        (ecef-test-ir--click vxid p1)
        (ecef-test-report "ime-restart-focused"
                         (ecef-test-await (buffer-local-value 'ecef--insert buf) 5))
        (ecef-test-sleep 0.3)
        (dotimes (round 3)
          (ecef-test-ir--click vxid p1)
          (ecef-test-sleep 0.2)
          (ecef-test-call "fcitx5-remote" "-o")
          (ecef-test-sleep 0.2)
          (ecef-test-xdotool "type" "--delay" "40" "su")
          (ecef-test-sleep 0.3)
          (ecef-test-js vid "window.maxgap = 0; 1" 0)
          (dolist (pid (ecef-test-ir--fcitx-pids))
            (signal-process pid 'SIGKILL))
          (ecef-test-ir--click vxid p2)
          (ecef-test-xdotool "type" "--delay" "25" "abcdefgh")
          (ecef-test-sleep 0.8)
          (let ((g (round (or (ecef-test-js vid "window.maxgap" 0) 0))))
            (ecef-test-log "round %d: maxgap=%d ms, q2=%S" round g
                          (ecef-test-js vid "document.getElementById('q2').value" 0))
            (when (> g max-gap) (setq max-gap g worst round)))
          (setq fcitx-proc (ecef-test-ir--start-fcitx))
          (ecef-test-await (string-match-p "@server=fcitx"
                                          (ecef-test-call "xprop" "-root" "XIM_SERVERS"))
                          10)
          (ecef-test-await (string-match-p "^[12]$"
                                          (string-trim (ecef-test-call "fcitx5-remote")))
                          10)
          (ecef-test-sleep 0.5))
        (ecef-test-report "ime-restart-no-freeze" (< max-gap 250)
                         (format "longest frame gap %d ms (round %S)" max-gap worst))
        (let ((pid1 (plist-get (ecef-module-stats) :host-pid))
              (restarts (or (plist-get (ecef-module-stats) :restarts) 0)))
          (ecef-test-report "ime-restart-host-kept"
                           (and pid0 (eql pid0 pid1) (= restarts 0))
                           (format "pid0=%S pid1=%S restarts=%d" pid0 pid1 restarts)))

        ;; Verify the restarted fcitx5 reconnects and commits CJK again.
        (ecef-test-js vid "document.getElementById('q2').value = ''; 1" 0)
        (ecef-test-call "fcitx5-remote" "-o")
        (ecef-test-sleep 0.3)
        (ecef-test-xdotool "type" "--delay" "100" "su3")
        (ecef-test-sleep 0.4)
        (ecef-test-xdotool "key" "Return")
        (ecef-test-sleep 0.6)
        (let ((v (ecef-test-js vid "document.getElementById('q2').value" 0)))
          (ecef-test-report "ime-restart-im-back"
                           (and (stringp v) (string-match-p "你" v))
                           (format "value=%S" v))))
      (kill-buffer buf))))

(provide 'ime-restart)
;;; ime-restart.el ends here
