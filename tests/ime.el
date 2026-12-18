;;; ime.el --- input method (fcitx5 + chewing) E2E test -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Run: tests/ime-run.sh            (private fcitx5 + chewing)
;;      ECEF_TEST_IME_NO_SERVER=1 tests/ime-run.sh

(require 'ecef-test-lib)

(declare-function ecef-module-stats "ecef-module" ())
(declare-function ecef-scroll-line-down "ecef-scroll" (&optional n))

(defvar ecef-test-ime-dir
  (file-name-as-directory (expand-file-name "ime" ecef-test-out-dir)))
(make-directory ecef-test-ime-dir t)

(defvar ecef-test-ime-no-server
  (let ((v (getenv "ECEF_TEST_IME_NO_SERVER")))
    (and v (not (string-empty-p v)) (not (equal v "0")))))

(with-temp-file (expand-file-name "index.html" ecef-test-ime-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>ECEF IME</title></head>
<body style='background:#eef;font-size:24px;margin:20px'>
<p>ime test</p>
<input id='q' style='font-size:24px;width:600px'><br><br>
<textarea id='t' style='font-size:24px;width:600px;height:120px'></textarea>
<script>
window.evlog = [];
for (const id of ['q', 't']) {
  const el = document.getElementById(id);
  for (const ev of ['compositionstart', 'compositionupdate', 'compositionend', 'keydown', 'keypress', 'beforeinput', 'input'])
    el.addEventListener(ev, function (e) {
      var detail = e.data !== undefined ? e.data : (e.key + (e.ctrlKey?'+C':'') + (e.altKey?'+M':'') + (e.isComposing?'+IME':'') + (e.defaultPrevented?'+DP':''));
      window.evlog.push(e.type + ':' + id + ':' + detail);
    });
}
</script></body></html>"))

(defun ecef-test-ime--remote (&rest args)
  "Call fcitx5-remote with ARGS and return trimmed stdout."
  (string-trim (apply #'ecef-test-call "fcitx5-remote" args)))

(defun ecef-test-ime--has-cjk (s)
  "Return non-nil if S contains at least one CJK unified ideograph."
  (and (stringp s) (string-match-p "[\u4e00-\u9fff]" s)))

(defun ecef-test-ime--evlog-has (log prefix)
  "Return non-nil if any entry in LOG starts with PREFIX."
  (cl-some (lambda (e) (string-prefix-p prefix e)) log))

(defmacro ecef-test-ime--click-elt (vid xid elt)
  "Click element ELT inside view VID/XID."
  `(let* ((r (ecef-test-js ,vid
                          (format "(function(){var r=document.getElementById('%s').getBoundingClientRect();
                                   var s=window.devicePixelRatio;
                                   return [Math.round((r.left+20)*s),Math.round((r.top+Math.min(20,r.height/2))*s)];})()"
                                  ,elt)
                          0))
          (info (ecef-test-x-info ,xid))
          (ax (+ (plist-get info :abs-x) (nth 0 r)))
          (ay (+ (plist-get info :abs-y) (nth 1 r))))
     (ecef-test-xdotool "mousemove" "--sync" (number-to-string ax) (number-to-string ay)
                       "click" "1")))

(ecef-test-deftest
  (let* ((srv (ecef-test-http-start ecef-test-ime-dir))
         (url (format "http://127.0.0.1:%d/index.html" (cdr srv)))
         (t0 (float-time))
         (buf (ecef-test-open url 20))
         (vid (buffer-local-value 'ecef--id buf))
         (vxid (buffer-local-value 'ecef--xid buf)))
    (ecef-test-report "ime-page-loaded"
                     (and (buffer-live-p buf) (integerp vxid) (> vxid 0))
                     (format "%.1fs xid=%S" (- (float-time) t0) vxid))

    (when (and (buffer-live-p buf) (integerp vxid) (> vxid 0))
      (ecef-test-await-geom vxid (selected-window) 8)
      ;; Click into <input id=q>
    (ecef-test-ime--click-elt vid vxid "q")
    (ecef-test-report "ime-click-focuses"
                     (ecef-test-await (buffer-local-value 'ecef--insert buf) 5)
                     (format "active=%S" (ecef-test-js vid "document.activeElement.id" 0)))
    (ecef-test-sleep 0.3)

    ;; 1. IM off: plain ASCII typing is untouched.
    (ecef-test-xdotool "type" "--delay" "50" "abc")
    (ecef-test-sleep 0.5)
    (let ((v (ecef-test-js vid "document.getElementById('q').value" 0)))
      (ecef-test-report "ime-ascii-im-off" (equal v "abc") (format "value=%S" v)))

    (if ecef-test-ime-no-server
        (progn
          ;; No server: Ctrl+Space and keys must not stall or get stuck.
          (ecef-test-xdotool "key" "ctrl+space")
          (ecef-test-xdotool "type" "--delay" "50" "xyz")
          (ecef-test-sleep 0.5)
          (let ((v (ecef-test-js vid "document.getElementById('q').value" 0)))
            (ecef-test-report "ime-no-server-typing" (equal v "abcxyz") (format "value=%S" v))))

      ;; 2. Toggle chewing with ctrl+space, compose and commit CJK.
      (ecef-test-xdotool "key" "ctrl+space")
      (ecef-test-sleep 0.4)
      (let ((st (ecef-test-ime--remote))
            (cur (ecef-test-ime--remote "-n")))
        (ecef-test-report "ime-trigger-key-activates" (equal st "2")
                         (format "fcitx5-remote=%s current=%s" st cur)))
      (ecef-test-js vid "window.evlog = []; 1" 0)
      ;; su3 = 你, cl3 = 好 (Dachen layout)
      (ecef-test-xdotool "type" "--delay" "100" "su3cl3")
      (ecef-test-sleep 0.5)
      (ecef-test-xdotool "key" "Return")
      (ecef-test-sleep 0.6)
      (let ((v (ecef-test-js vid "document.getElementById('q').value" 0))
            (log (ecef-test-js vid "window.evlog" 0)))
        (ecef-test-report "ime-chewing-commit-input"
                         (and (stringp v) (string-match-p "abc你好" v))
                         (format "value=%S" v))
        (ecef-test-report "ime-composition-events"
                         (and (listp log)
                              (ecef-test-ime--evlog-has log "compositionstart:q")
                              (ecef-test-ime--evlog-has log "compositionend:q"))
                         (format "evlog=%S" log)))

      ;; 2b. Buffer switch mid-composition (C-x b) must NOT commit raw preedit.
      (let ((scratch (get-buffer-create "*scratch*")))
        (switch-to-buffer scratch)
        (switch-to-buffer buf)
        (ecef-test-await-geom vxid (selected-window) 5)
        (ecef-test-ime--click-elt vid vxid "q")
        (ecef-test-await (buffer-local-value 'ecef--insert buf) 5)
        (ecef-test-ime--remote "-o")
        (ecef-test-sleep 0.3)
        (let ((before (ecef-test-js vid "document.getElementById('q').value" 0)))
          ;; Type partial chewing syllable ("su") so preedit is active & uncommitted.
          (ecef-test-xdotool "type" "--delay" "80" "su")
          (ecef-test-sleep 0.4)
          (ecef-test-xdotool "key" "--delay" "40" "ctrl+x" "b" "Return")
          (let ((switched (ecef-test-await (eq (window-buffer (selected-window)) scratch) 5)))
            (ecef-test-sleep 0.3)
            (switch-to-buffer buf)
            (ecef-test-await-geom vxid (selected-window) 5)
            (let ((after (ecef-test-js vid "document.getElementById('q').value" 0)))
              (ecef-test-report "ime-mid-composition-buffer-switch"
                               (and switched
                                    (not (buffer-local-value 'ecef--insert buf))
                                    (equal after before))
                               (format "switched=%S insert=%S before=%S after=%S"
                                       switched (buffer-local-value 'ecef--insert buf)
                                       before after))))))

      ;; 3. Textarea: click into it, compose and commit CJK.
      (ecef-test-js vid "window.evlog = []; 1" 0)
      (ecef-test-ime--click-elt vid vxid "t")
      (ecef-test-await (buffer-local-value 'ecef--insert buf) 5)
      (ecef-test-sleep 0.3)
      (ecef-test-ime--remote "-o")
      (ecef-test-sleep 0.3)
      (ecef-test-xdotool "type" "--delay" "100" "su3cl3")
      (ecef-test-sleep 0.4)
      (ecef-test-xdotool "key" "Return")
      (ecef-test-sleep 0.6)
      (let ((v (ecef-test-js vid "document.getElementById('t').value" 0))
            (a (ecef-test-js vid "document.activeElement.id" 0)))
        (ecef-test-report "ime-chewing-commit-textarea"
                         (ecef-test-ime--has-cjk v)
                         (format "value=%S active=%S" v a)))

      ;; 4. IM off again: toggle via Ctrl+Space and verify ASCII goes straight through.
      (ecef-test-xdotool "key" "ctrl+space")
      (ecef-test-await (equal (ecef-test-ime--remote) "1") 5)
      (ecef-test-sleep 0.3)
      (ecef-test-js vid "window.evlog = []; 1" 0)
      (ecef-test-xdotool "type" "--delay" "50" "ok")
      (ecef-test-sleep 0.5)
      (let ((v (ecef-test-js vid "document.getElementById('t').value" 0))
            (log (ecef-test-js vid "window.evlog" 0)))
        (ecef-test-report "ime-ascii-after-close"
                         (and (stringp v) (string-suffix-p "ok" v))
                         (format "value=%S evlog=%S" v log)))

      ;; 5. C-g unfocuses back to Emacs.
      (ecef-test-xdotool "key" "ctrl+g")
      (ecef-test-report "ime-cg-unfocuses"
                       (ecef-test-await (not (buffer-local-value 'ecef--insert buf)) 5))

      ;; 6. Refocus from Emacs (`ecef-insert-mode'): field keeps DOM focus and IM works.
      (with-current-buffer buf (ecef-insert-mode))
      (ecef-test-await (buffer-local-value 'ecef--insert buf) 5)
      (ecef-test-sleep 0.3)
      (ecef-test-ime--remote "-o")
      (ecef-test-sleep 0.3)
      (ecef-test-js vid "document.getElementById('t').value=''; 1" 0)
      (ecef-test-xdotool "type" "--delay" "100" "cl3")
      (ecef-test-sleep 0.4)
      (ecef-test-xdotool "key" "Return")
      (ecef-test-sleep 0.6)
      (let ((v (ecef-test-js vid "document.getElementById('t').value" 0)))
        (ecef-test-report "ime-refocus-from-emacs"
                         (and (stringp v) (string-match-p "好" v))
                         (format "value=%S" v)))

      ;; 7. Escape while composing cancels preedit; second Escape unfocuses.
      (ecef-test-xdotool "type" "--delay" "100" "su3")
      (ecef-test-sleep 0.4)
      (ecef-test-xdotool "key" "Escape")
      (ecef-test-sleep 0.5)
      (let ((v (ecef-test-js vid "document.getElementById('t').value" 0))
            (ins (buffer-local-value 'ecef--insert buf)))
        (ecef-test-report "ime-escape-cancels-preedit"
                         (and ins (stringp v) (not (string-match-p "你" v)))
                         (format "insert=%S value=%S" ins v)))
      (when (buffer-local-value 'ecef--insert buf)
        (ecef-test-xdotool "key" "Escape"))
      (ecef-test-report "ime-escape-unfocuses-after"
                       (ecef-test-await (not (buffer-local-value 'ecef--insert buf)) 5))

      ;; 8. Second view side-by-side: independent input context.
      (let* ((w2 (split-window-right))
             (buf2 (progn (select-window w2) (ecef-test-open url 20)))
             (vid2 (buffer-local-value 'ecef--id buf2))
             (vx2 (buffer-local-value 'ecef--xid buf2)))
        (ecef-test-await-geom vx2 w2 8)
        (ecef-test-ime--click-elt vid2 vx2 "q")
        (ecef-test-await (buffer-local-value 'ecef--insert buf2) 5)
        (ecef-test-sleep 0.3)
        (ecef-test-ime--remote "-o")
        (ecef-test-sleep 0.3)
        (ecef-test-xdotool "type" "--delay" "100" "su3")
        (ecef-test-sleep 0.4)
        (ecef-test-xdotool "key" "Return")
        (ecef-test-sleep 0.6)
        (let ((a (ecef-test-js vid2 "document.getElementById('q').value" 0))
              (b (ecef-test-js vid "document.getElementById('q').value" 0)))
          (ecef-test-report "ime-second-view"
                           (and (equal a "你") (equal b "abc你好"))
                           (format "view2=%S view1=%S" a b)))
        (ecef-test-ime--remote "-c")
        (ecef-test-xdotool "key" "ctrl+g")
        (ecef-test-await (not (buffer-local-value 'ecef--insert buf2)) 5)
        (kill-buffer buf2))

      ;; 9. C-x 5 0 frame deletion under XIM must not wedge Emacs keyboard input.
      (delete-other-windows)
      (let ((f1 (selected-frame))
            (scratch (get-buffer-create "*scratch*"))
            (keys-ok t)
            (fail-cycle nil)
            (got-key nil)
            (ynp-ans nil))
        (switch-to-buffer scratch)
        (ecef-test-sleep 0.2)
        (select-frame f1)
        (ecef-test-xdotool "windowfocus" "--sync" (number-to-string (ecef-test-frame-outer-xid f1)))
        (dotimes (i 6)
          (when keys-ok
            (ecef-test-xdotool "key" "ctrl+x")
            (ecef-test-sleep 0.05)
            (ecef-test-xdotool "key" "5")
            (ecef-test-sleep 0.05)
            (ecef-test-xdotool "key" "2")
            (ecef-test-await (> (length (frame-list)) 1) 5)
            (let ((f2 (cl-find-if (lambda (fr) (not (eq fr f1))) (frame-list))))
              (select-frame f2)
              (ecef-test-xdotool "windowfocus" "--sync" (number-to-string (ecef-test-frame-outer-xid f2)))
              (switch-to-buffer buf)
              (ecef-test-sleep 0.3)
              (let ((dly (number-to-string (nth (mod i 3) '(12 3 25)))))
                (ecef-test-xdotool "key" "ctrl+x")
                (ecef-test-sleep 0.05)
                (ecef-test-xdotool "key" "5")
                (ecef-test-sleep 0.05)
                (ecef-test-xdotool "key" "--delay" dly "0")))
            (ecef-test-await (= (length (frame-list)) 1) 5)
            (ecef-test-sleep 0.2)
            (select-frame f1)
            (ecef-test-xdotool "windowfocus" "--sync" (number-to-string (ecef-test-frame-outer-xid f1)))
            (setq got-key nil)
            (let ((fn (lambda () (setq got-key last-command-event))))
              (add-hook 'pre-command-hook fn)
              (unwind-protect
                  (progn
                    (ecef-test-xdotool "key" "--clearmodifiers" "a")
                    (ecef-test-await got-key 2))
                (remove-hook 'pre-command-hook fn)))
            (unless got-key
              (setq keys-ok nil fail-cycle i))))
        (ecef-test-report "ime-delete-frame-keyboard-alive" keys-ok
                         (if keys-ok "6/6 C-x 5 0 cycles kept X11 keyboard alive"
                           (format "keyboard dead after cycle %d" fail-cycle)))

        (switch-to-buffer buf)
        (ecef-test-sleep 0.3)
        (select-frame f1)
        (ecef-test-xdotool "windowfocus" "--sync" (number-to-string (ecef-test-frame-outer-xid f1)))
        (setq got-key nil)
        (let ((fn (lambda () (setq got-key this-command))))
          (add-hook 'pre-command-hook fn)
          (unwind-protect
              (progn
                (ecef-test-xdotool "key" "--clearmodifiers" "j")
                (ecef-test-await got-key 2))
            (remove-hook 'pre-command-hook fn)))
        (run-at-time 0.2 nil (lambda ()
                               (start-process "xdo-y" nil "xdotool" "key" "--clearmodifiers" "y")))
        (setq ynp-ans (with-timeout (3 'timeout) (y-or-n-p "ecef test? ")))
        (ecef-test-report "ime-delete-frame-page-and-minibuffer"
                         (and (eq got-key 'ecef-scroll-down) (eq ynp-ans t))
                         (format "page-cmd=%S y-or-n-p=%S" got-key ynp-ans)))))

    (when (buffer-live-p buf)
      (kill-buffer buf))))

(provide 'ime)
;;; ime.el ends here
