;;; perm-edge.el --- permission edge cases & Pointer Lock  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;
;; Permission edge cases (item #9):
;;  1. Stray click into the page while a permission prompt is open must keep
;;     the prompt alive and return X focus to Emacs so typing 'y' succeeds.
;;  2. navigator.clipboard.readText() right after answering 'y' to the
;;     minibuffer permission prompt succeeds (no NotAllowedError, document
;;     retains focus), and remembered allow/deny decisions work without re-prompting.
;;  3. navigator.mediaDevices.getDisplayMedia({video:true}) triggers a
;;     desktop_media / screen permission prompt and cancels cleanly on C-g.
;;  4. Pointer Lock (requestPointerLock): deny, allow, relative mousemove
;;     (movementX/movementY), Escape unlock, M-x unlock, C-g unlock.
;;     (Tested under click-to-focus WM xfwm4 when installed.)

(require 'ecef-test-lib)

(defvar ecef-permission-memory)
(defvar ecef--cmd-clipboard)
(declare-function ecef--send "ecef" (view-id type payload &optional serial flags))

(defvar ecef-test-pe-dir
  (file-name-as-directory (expand-file-name "perm-edge" ecef-test-out-dir)))
(make-directory ecef-test-pe-dir t)

(with-temp-file (expand-file-name "edge.html" ecef-test-pe-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>PERM-EDGE</title></head>
<body style='margin:0;padding:12px;font-family:sans-serif'>
<button id='stray' style='width:180px;height:60px'>Stray</button>
<button id='cb' style='width:180px;height:60px'>ReadClip</button>
<button id='dm' style='width:180px;height:60px'>ShareScreen</button>
<br>
<button id='pl' style='width:180px;height:60px'>PointerLock</button>
<script>
window.__notif = 'idle';
function askNotif() {
  window.__notif = 'pending';
  Notification.requestPermission().then(function(p) { window.__notif = p; });
}

window.__cb = 'idle';
window.__cb_foc = null;
window.__cb_blurs = 0;
window.addEventListener('blur', function() { window.__cb_blurs++; });
document.getElementById('cb').addEventListener('click', function() {
  window.__cb = 'pending';
  window.__cb_foc = null;
  if (!navigator.clipboard || !navigator.clipboard.readText) {
    window.__cb = 'no-api';
    return;
  }
  navigator.clipboard.readText().then(
    function(t) { window.__cb_foc = document.hasFocus(); window.__cb = 'ok:' + t; },
    function(e) { window.__cb_foc = document.hasFocus(); window.__cb = 'err:' + (e ? e.name : 'unknown'); }
  );
});

window.__dm = 'idle';
document.getElementById('dm').addEventListener('click', function() {
  window.__dm = 'pending';
  if (!navigator.mediaDevices || !navigator.mediaDevices.getDisplayMedia) {
    window.__dm = 'no-api';
    return;
  }
  navigator.mediaDevices.getDisplayMedia({video: true}).then(
    function(s) {
      window.__dm = 'ok:' + s.getTracks().length;
      s.getTracks().forEach(function(t) { t.stop(); });
    },
    function(e) { window.__dm = 'err:' + (e ? e.name : 'unknown'); }
  );
});

window.__pl = 'idle';
window.__pl_dx = 0;
window.__pl_dy = 0;
window.__pl_moves = 0;
window.__pl_neg = 0;
document.addEventListener('mousemove', function(e) {
  if (document.pointerLockElement) {
    window.__pl_dx += e.movementX;
    window.__pl_dy += e.movementY;
    window.__pl_moves++;
    if (e.movementX < 0 || e.movementY < 0) window.__pl_neg++;
  }
});
document.addEventListener('pointerlockchange', function() {
  window.__pl = document.pointerLockElement ? 'locked' : 'unlocked';
});
document.addEventListener('pointerlockerror', function() {
  window.__pl = 'error';
});
document.getElementById('pl').addEventListener('click', function() {
  window.__pl = 'pending';
  var el = document.getElementById('pl');
  if (!el.requestPointerLock) { window.__pl = 'no-api'; return; }
  try {
    var r = el.requestPointerLock();
    if (r && r.catch) r.catch(function(e) { window.__pl = 'err:' + (e ? e.name : 'unknown'); });
  } catch (e) { window.__pl = 'err:' + e.name; }
});
</script></body></html>"))

(defun ecef-test-pe--prompt ()
  "Return the active minibuffer prompt string, or nil."
  (let ((w (active-minibuffer-window)))
    (and w (with-current-buffer (window-buffer w) (minibuffer-prompt)))))

(defmacro ecef-test-pe--js-settled-p (vid expr)
  "Return non-nil when EXPR in VID evaluates to a non-`pending' string."
  (let ((v (make-symbol "v")))
    `(let ((,v (ecef-test-js ,vid ,expr 0 3)))
       (and (stringp ,v) (not (equal ,v "pending"))))))

(defun ecef-test-pe--pointer-free-p ()
  "Return non-nil if X11 pointer can be grabbed (not currently grabbed)."
  (let ((out (string-trim
              (ecef-test-call
               "python3" "-c"
               "import ctypes, os
x = ctypes.CDLL('libX11.so.6')
x.XOpenDisplay.restype = ctypes.c_void_p
x.XOpenDisplay.argtypes = [ctypes.c_char_p]
x.XDefaultRootWindow.restype = ctypes.c_ulong
x.XDefaultRootWindow.argtypes = [ctypes.c_void_p]
x.XGrabPointer.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.c_int, ctypes.c_uint, ctypes.c_int, ctypes.c_int, ctypes.c_ulong, ctypes.c_ulong, ctypes.c_ulong]
x.XGrabPointer.restype = ctypes.c_int
x.XUngrabPointer.argtypes = [ctypes.c_void_p, ctypes.c_ulong]
x.XCloseDisplay.argtypes = [ctypes.c_void_p]
d = x.XOpenDisplay(os.environ['DISPLAY'].encode())
r = x.XDefaultRootWindow(d)
st = x.XGrabPointer(d, r, 0, 0, 1, 1, 0, 0, 0)
if st == 0:
    x.XUngrabPointer(d, 0)
x.XCloseDisplay(d)
print(st)"))))
    (equal out "0")))

(iter-defun ecef-test-pe--click-sel (buf vid sel)
  "Move mouse to element matching SEL in BUF/VID and click button 1."
  (let* ((xid (buffer-local-value 'ecef--xid buf))
         (info (ecef-test-x-info xid))
         (ax (plist-get info :abs-x))
         (ay (plist-get info :abs-y))
         (rect (ecef-test-js vid
                            (format "(function(){var r=document.querySelector(%S).getBoundingClientRect();return [Math.round(r.left+r.width/2),Math.round(r.top+r.height/2)];})()" sel)
                            1 4)))
    (when (and (listp rect) (= (length rect) 2))
      ;; Nudge 1px before --sync: xdotool mousemove --sync stalls ~15s if the
      ;; pointer is already at the exact target coordinates.
      (let ((tx (+ ax (nth 0 rect)))
            (ty (+ ay (nth 1 rect))))
        (ecef-test-xdotool "mousemove" (number-to-string (max 0 (1- tx))) (number-to-string ty)
                          "mousemove" "--sync" (number-to-string tx) (number-to-string ty)
                          "click" "1")))))

(ecef-test-deftest
  (let ((wm-proc nil))
    (when (and (executable-find "xfwm4")
               (let ((w (getenv "ECEF_TEST_WM"))) (or (null w) (string-empty-p w) (equal w "none"))))
      (setq wm-proc (start-process "ecef-test-pe-xfwm4" nil "xfwm4" "--compositor=off"))
      (ecef-test-sleep 0.6))
    (unwind-protect
        (let* ((srv (ecef-test-http-start ecef-test-pe-dir))
               (port (cdr srv))
               (url-ip (format "http://127.0.0.1:%d/edge.html" port))
               (url-lh (format "http://localhost:%d/edge.html" port))
               (buf (ecef-test-open url-ip 25))
               (vid (buffer-local-value 'ecef--id buf))
               (xid (buffer-local-value 'ecef--xid buf)))
          (ecef-test-await-geom xid (selected-window) 8)
          (if (hash-table-p ecef-permission-memory)
              (clrhash ecef-permission-memory)
            (setq ecef-permission-memory nil))
          (ecef-test-sleep 0.25)

          ;; 1. Stray click into page while a permission prompt is open must
          ;; keep the prompt alive and allow typing 'y' to grant it.
          (ecef-test-js vid "askNotif(); 1" 0 4)
          (let ((p-before (ecef-test-await (ecef-test-pe--prompt) 8)))
            (iter-yield-from (ecef-test-pe--click-sel buf vid "#stray"))
            (ecef-test-sleep 0.25)
            (let* ((p-after (ecef-test-pe--prompt))
                   (still-pending (equal (ecef-test-js vid "window.__notif" 0 3) "pending"))
                   (not-ins (not (buffer-local-value 'ecef--insert buf))))
              (when p-after
                (ecef-test-xdotool "type" "y"))
              (let ((val (ecef-test-await
                          (let ((v (ecef-test-js vid "window.__notif" 0 3)))
                            (and (not (equal v "pending")) v))
                          8)))
                (ecef-test-await (not (active-minibuffer-window)) 3)
                (ecef-test-report "perm-stray-click-keeps-prompt"
                                 (and p-before p-after still-pending not-ins
                                      (equal val "granted"))
                                 (format "before=%S after=%S pending=%S notIns=%S val=%S"
                                         p-before p-after still-pending not-ins val)))))

          ;; 2. Clipboard readText: deny on 127.0.0.1, then remembered denial
          (ecef--send vid ecef--cmd-clipboard (list :text "secret-clip-text" :paste :false))
          (ecef-test-sleep 0.15)
          (iter-yield-from (ecef-test-pe--click-sel buf vid "#cb"))
          (let ((p-cb-deny (ecef-test-await
                            (or (ecef-test-pe--prompt)
                                (ecef-test-pe--js-settled-p vid "window.__cb"))
                            8)))
            (when (stringp p-cb-deny)
              (ecef-test-xdotool "windowfocus"
                                (number-to-string (ecef-test-frame-outer-xid)))
              (select-frame-set-input-focus (selected-frame))
              (ecef-test-xdotool "type" "n"))
            (let ((val (ecef-test-await
                        (let ((v (ecef-test-js vid "window.__cb" 0 3)))
                          (and (not (equal v "pending")) v))
                        8)))
              (ecef-test-await (not (active-minibuffer-window)) 3)
              (ecef-test-report "perm-clipboard-denied"
                               (and (stringp p-cb-deny)
                                    (stringp val) (string-match-p "^err:NotAllowedError$" val))
                               (format "prompt=%S val=%S" p-cb-deny val))))

          ;; 2b. Pointer Lock deny on 127.0.0.1
          (with-current-buffer buf (ecef-insert-mode))
          (ecef-test-await (buffer-local-value 'ecef--insert buf) 4)
          (iter-yield-from (ecef-test-pe--click-sel buf vid "#pl"))
          (let ((p-pl-deny (ecef-test-await
                            (or (ecef-test-pe--prompt)
                                (ecef-test-pe--js-settled-p vid "window.__pl"))
                            8)))
            (when (stringp p-pl-deny)
              (ecef-test-xdotool "windowfocus"
                                (number-to-string (ecef-test-frame-outer-xid)))
              (select-frame-set-input-focus (selected-frame))
              (ecef-test-xdotool "type" "n"))
            (let ((val (ecef-test-await
                        (let ((v (ecef-test-js vid "window.__pl" 0 3)))
                          (and (not (equal v "pending")) v))
                        8)))
              (ecef-test-await (not (active-minibuffer-window)) 3)
              (ecef-test-report "perm-pointer-lock-denied"
                               (and (stringp p-pl-deny)
                                    (stringp val) (string-match-p "^\\(error\\|err:\\)" val))
                               (format "prompt=%S val=%S" p-pl-deny val))))

          ;; 3. Clipboard readText: allow on localhost (retaining focus, 0 blurs) + remembered
          (let ((t-nav (float-time)))
            (with-current-buffer buf (ecef-open url-lh))
            (ecef-test-await
             (ecef-test-find-event ecef--evt-load-state t-nav vid
                                  (lambda (d) (equal (plist-get d :state) "succeeded")))
             12))
          (ecef-test-sleep 0.25)
          (ecef--send vid ecef--cmd-clipboard (list :text "secret-clip-text" :paste :false))
          (ecef-test-sleep 0.15)
          (ecef-test-js vid "window.__cb_blurs = 0; 1" 0 3)
          (iter-yield-from (ecef-test-pe--click-sel buf vid "#cb"))
          (let ((p-cb (ecef-test-await
                       (or (ecef-test-pe--prompt)
                           (ecef-test-pe--js-settled-p vid "window.__cb"))
                       8)))
            (when (stringp p-cb)
              ;; Let WM FocusOut settle before answering 'y'
              (ecef-test-sleep 0.25)
              (ecef-test-xdotool "windowfocus"
                                (number-to-string (ecef-test-frame-outer-xid)))
              (select-frame-set-input-focus (selected-frame))
              (ecef-test-xdotool "type" "y"))
            (let* ((val (ecef-test-await
                         (let ((v (ecef-test-js vid "window.__cb" 0 3)))
                           (and (not (equal v "pending")) v))
                         8))
                   (foc (ecef-test-js vid "window.__cb_foc" 0 3))
                   (blurs (ecef-test-js vid "window.__cb_blurs" 0 3)))
              (ecef-test-await (not (active-minibuffer-window)) 3)
              (ecef-test-report "perm-clipboard-allowed"
                               (and (stringp p-cb)
                                    (equal val "ok:secret-clip-text")
                                    (eq foc t)
                                    (eql blurs 0))
                               (format "prompt=%S val=%S foc=%S blurs=%S" p-cb val foc blurs))))
          ;; Second click must succeed without prompting
          (ecef-test-js vid "window.__cb = 'pending'; 1" 0 3)
          (iter-yield-from (ecef-test-pe--click-sel buf vid "#cb"))
          (let ((val2 (ecef-test-await
                       (let ((v (ecef-test-js vid "window.__cb" 0 3)))
                         (and (not (equal v "pending")) v))
                       6))
                (p2 (ecef-test-pe--prompt)))
            (ecef-test-report "perm-clipboard-remembered"
                             (and (null p2) (equal val2 "ok:secret-clip-text"))
                             (format "prompt=%S val=%S" p2 val2)))

          ;; 4. getDisplayMedia prompt & clean cancel on C-g
          (iter-yield-from (ecef-test-pe--click-sel buf vid "#dm"))
          (let ((p-dm (ecef-test-await
                       (or (ecef-test-pe--prompt)
                           (ecef-test-pe--js-settled-p vid "window.__dm"))
                       8)))
            (when (stringp p-dm)
              (ecef-test-xdotool "windowfocus"
                                (number-to-string (ecef-test-frame-outer-xid)))
              (select-frame-set-input-focus (selected-frame))
              (ecef-test-xdotool "key" "ctrl+g"))
            (let ((val (ecef-test-await
                        (let ((v (ecef-test-js vid "window.__dm" 0 3)))
                          (and (not (equal v "pending")) v))
                        8)))
              (ecef-test-await (not (active-minibuffer-window)) 3)
              (ecef-test-report "perm-getdisplaymedia-prompt-cancel"
                               (and (stringp p-dm)
                                    (not (active-minibuffer-window))
                                    (stringp val) (string-match-p "^err:" val))
                               (format "prompt=%S val=%S" p-dm val))))

          ;; 5. Pointer Lock: allow, confine + relative motion, Escape, M-x, C-g release
          (ecef-test-js vid "window.__pl = 'pending'; 1" 0 3)
          (iter-yield-from (ecef-test-pe--click-sel buf vid "#pl"))
          (let ((p-pl (ecef-test-await
                       (or (ecef-test-pe--prompt)
                           (ecef-test-pe--js-settled-p vid "window.__pl"))
                       8)))
            (when (stringp p-pl)
              (ecef-test-xdotool "windowfocus"
                                (number-to-string (ecef-test-frame-outer-xid)))
              (select-frame-set-input-focus (selected-frame))
              (ecef-test-xdotool "type" "y"))
            (let ((val (ecef-test-await
                        (let ((v (ecef-test-js vid "window.__pl" 0 3)))
                          (and (not (equal v "pending")) v))
                        6)))
              (ecef-test-await (not (active-minibuffer-window)) 3)
              (ecef-test-report "perm-pointer-lock-allowed"
                               (and (stringp p-pl) (equal val "locked"))
                               (format "prompt=%S val=%S" p-pl val))
              (when (equal val "locked")
                (let ((grabbed (ecef-test-await (not (ecef-test-pe--pointer-free-p)) 3)))
                  (ecef-test-js vid "window.__pl_dx=0; window.__pl_dy=0; window.__pl_moves=0; window.__pl_neg=0; 1" 0 3)
                  (ecef-test-xdotool "mousemove_relative" "--" "25" "15")
                  (ecef-test-sleep 0.06)
                  (ecef-test-xdotool "mousemove_relative" "--" "400" "0")
                  (ecef-test-sleep 0.06)
                  (ecef-test-xdotool "mousemove_relative" "--" "30" "20")
                  (ecef-test-await (>= (or (ecef-test-js vid "window.__pl_moves" 0 3) 0) 3) 3)
                  (ecef-test-sleep 0.08)
                  (let ((dx (ecef-test-js vid "window.__pl_dx" 0 3))
                        (dy (ecef-test-js vid "window.__pl_dy" 0 3))
                        (moves (ecef-test-js vid "window.__pl_moves" 0 3))
                        (neg (ecef-test-js vid "window.__pl_neg" 0 3)))
                    (ecef-test-report "perm-pointer-lock-relative-motion"
                                     (and grabbed
                                          (numberp dx) (> dx 40) (numberp dy) (> dy 20)
                                          (numberp moves) (>= moves 3) (equal neg 0))
                                     (format "grabbed=%S dx=%S dy=%S moves=%S neg=%S"
                                             grabbed dx dy moves neg))))
                (ecef-test-xdotool "key" "Escape")
                (let ((unlk (ecef-test-await
                             (equal (ecef-test-js vid "window.__pl" 0 3) "unlocked")
                             5))
                      (free (ecef-test-await (ecef-test-pe--pointer-free-p) 3))
                      (still-ins (buffer-local-value 'ecef--insert buf)))
                  (ecef-test-report "perm-pointer-lock-escape" (and unlk free still-ins)
                                   (format "state=%S free=%S ins=%S"
                                           (ecef-test-js vid "window.__pl" 0 3) free still-ins)))
                ;; Re-lock (remembered within page) then M-x forwards & unlocks
                (ecef-test-js vid "window.__pl = 'pending'; 1" 0 3)
                (iter-yield-from (ecef-test-pe--click-sel buf vid "#pl"))
                (let ((lk-rem (ecef-test-await (equal (ecef-test-js vid "window.__pl" 0 3) "locked") 5))
                      (p-rem (ecef-test-pe--prompt)))
                  (ecef-test-report "perm-pointer-lock-remembered"
                                   (and (null p-rem) lk-rem)
                                   (format "prompt=%S locked=%S" p-rem lk-rem))
                  (ecef-test-xdotool "key" "alt+x")
                  (let* ((mb (ecef-test-await (active-minibuffer-window) 4))
                         (unfoc (ecef-test-await (not (buffer-local-value 'ecef--insert buf)) 3))
                         (unlk (ecef-test-await (equal (ecef-test-js vid "window.__pl" 0 3) "unlocked") 5))
                         (free (ecef-test-await (ecef-test-pe--pointer-free-p) 3)))
                    (when (active-minibuffer-window)
                      (ecef-test-xdotool "windowfocus"
                                        (number-to-string (ecef-test-frame-outer-xid)))
                      (select-frame-set-input-focus (selected-frame))
                      (ecef-test-xdotool "key" "ctrl+g")
                      (unless (ecef-test-await (not (active-minibuffer-window)) 3)
                        (abort-minibuffers)
                        (ecef-test-await (not (active-minibuffer-window)) 2)))
                    (ecef-test-report "perm-pointer-lock-emacs-forward"
                                     (and mb unfoc unlk free)
                                     (format "mb=%S unfoc=%S state=%S free=%S"
                                             mb unfoc (ecef-test-js vid "window.__pl" 0 3) free))))
                ;; Re-lock then C-g unfocuses and unlocks
                (ecef-test-js vid "window.__pl = 'pending'; 1" 0 3)
                (iter-yield-from (ecef-test-pe--click-sel buf vid "#pl"))
                (let ((lk2 (ecef-test-await
                            (and (equal (ecef-test-js vid "window.__pl" 0 3) "locked")
                                 (buffer-local-value 'ecef--insert buf))
                            5)))
                  (ecef-test-xdotool "key" "ctrl+g")
                  (let ((unlk2 (ecef-test-await (equal (ecef-test-js vid "window.__pl" 0 3) "unlocked") 5))
                        (unfoc2 (ecef-test-await (not (buffer-local-value 'ecef--insert buf)) 4))
                        (free2 (ecef-test-await (ecef-test-pe--pointer-free-p) 3)))
                    (ecef-test-report "perm-pointer-lock-unfocus-cg"
                                     (and lk2 unlk2 unfoc2 free2)
                                     (format "lk2=%S unlk2=%S unfoc2=%S free2=%S"
                                             lk2 unlk2 unfoc2 free2)))))))

          (kill-buffer buf))
      (when (and wm-proc (process-live-p wm-proc))
        (ignore-errors (delete-process wm-proc))))))

(provide 'perm-edge)
;;; perm-edge.el ends here
