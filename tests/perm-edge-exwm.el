;;; perm-edge-exwm.el --- EXWM parity for permissions, clipboard, Pointer Lock, CSP sandbox  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Exercises EXWM (`exwm-mode' + `ecef-page-mode') parity with reparent mode:
;;  1. Stray click into page while a permission prompt is open keeps prompt
;;     alive and lets 'y' grant it.
;;  2. navigator.clipboard.readText(): deny, allow (from both line-mode and
;;     char-mode; document.hasFocus()=t, 0 blurs), remembered allow, and
;;     `ecef-permission-memory' clear/revoke re-prompts.
;;  3. getDisplayMedia prompt & clean cancel on C-g.
;;  4. Pointer Lock (`requestPointerLock'): deny, allow, X11 pointer grab
;;     confinement, relative mousemove deltas, Escape unlock, remembered lock,
;;     M-x forward + unlock, and C-g unfocus + unlock.
;;  5. Strict `Content-Security-Policy: default-src 'none'; sandbox':
;;     scroll, find, caret yank, copy-selection, and link hints in EXWM.

;;; Code:

(require 'ecef-test-lib)

(defvar exwm--id)
(defvar exwm--input-mode)
(defvar ecef-permission-memory)
(defvar ecef--cmd-clipboard)
(defvar ecef--isearch-overlay)
(defvar ecef-caret--state)
(declare-function exwm-wm-mode "exwm" (&optional arg))
(declare-function ecef-clear-permissions "ecef" (&optional origin))
(declare-function ecef--send "ecef" (view-id type payload &optional serial flags))

(defvar ecef-test-pex-dir
  (file-name-as-directory (expand-file-name "perm-edge-exwm" ecef-test-out-dir)))
(make-directory ecef-test-pex-dir t)

(defconst ecef-test-pex--server-py
  "import http.server, socketserver, sys
DIR = sys.argv[1]
CSP_HTML = b'''<!doctype html><html><head><meta charset='utf-8'><title>EXWM CSP</title></head>
<body>
<p id='top'>EXWM_CSP_LINE <a id='lnk' href='/csp-target'>Go Target</a></p>
<p>first cspneedle here</p><pre>''' + (b'\\n' * 80) + b'''</pre>
<p>second cspneedle here</p><pre>''' + (b'\\n' * 80) + b'''</pre>
<p>third cspneedle here</p><pre>''' + (b'\\n' * 80) + b'''</pre>
<p>bottom</p>
</body></html>'''
CSP_TARGET = b'''<!doctype html><html><head><title>EXWM CSP Target</title></head><body><p>Arrived</p></body></html>'''

class Srv(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True

class H(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *a, **kw):
        super().__init__(*a, directory=DIR, **kw)
    def log_message(self, *a): pass
    def end_headers(self):
        self.send_header('Cache-Control', 'no-store')
        super().end_headers()
    def do_GET(self):
        if self.path == '/csp-html':
            body = CSP_HTML
        elif self.path == '/csp-target':
            body = CSP_TARGET
        else:
            return super().do_GET()
        self.send_response(200)
        self.send_header('Content-Type', 'text/html; charset=utf-8')
        self.send_header('Content-Security-Policy', \"default-src 'none'; sandbox\")
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

srv = Srv(('127.0.0.1', 0), H)
print('PORT', srv.server_address[1], flush=True)
srv.serve_forever()
")

(with-temp-file (expand-file-name "edge.html" ecef-test-pex-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>EXWM-PERM-EDGE</title></head>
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
  navigator.clipboard.readText().then(
    function(t) { window.__cb_foc = document.hasFocus(); window.__cb = 'ok:' + t; },
    function(e) { window.__cb_foc = document.hasFocus(); window.__cb = 'err:' + (e ? e.name : 'unknown'); }
  );
});
window.__dm = 'idle';
document.getElementById('dm').addEventListener('click', function() {
  window.__dm = 'pending';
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
  try {
    var r = el.requestPointerLock();
    if (r && r.catch) r.catch(function(e) { window.__pl = 'err:' + (e ? e.name : 'unknown'); });
  } catch (e) { window.__pl = 'err:' + e.name; }
});
</script></body></html>"))

(defun ecef-test-pex--prompt ()
  "Return the active minibuffer prompt string, or nil."
  (let ((w (active-minibuffer-window)))
    (and w (with-current-buffer (window-buffer w) (minibuffer-prompt)))))

(defun ecef-test-pex--paired-buf (vid)
  "Return the paired `exwm-mode' buffer for view VID, or nil."
  (let ((b (gethash vid ecef--views)))
    (and (buffer-live-p b)
         (with-current-buffer b
           (and (derived-mode-p 'exwm-mode)
                (bound-and-true-p ecef-page-mode)
                (integerp (bound-and-true-p exwm--id))))
         b)))

(defun ecef-test-pex--xid-origin (xid)
  "Return (X . Y) root coordinates of X11 window XID."
  (let* ((geom (ecef-test-call "xdotool" "getwindowgeometry" "--shell" (number-to-string xid)))
         (fx (if (string-match "^X=\\(-?[0-9]+\\)" geom) (string-to-number (match-string 1 geom)) 0))
         (fy (if (string-match "^Y=\\(-?[0-9]+\\)" geom) (string-to-number (match-string 1 geom)) 0)))
    (cons fx fy)))

(defun ecef-test-pex--pointer-free-p ()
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

(iter-defun ecef-test-pex--click-sel (buf vid sel)
  "Move mouse to element matching SEL in EXWM BUF/VID and click button 1."
  (let* ((xid (buffer-local-value 'exwm--id buf))
         (orig (ecef-test-pex--xid-origin xid))
         (rect (ecef-test-js vid
                            (format "(function(){var r=document.querySelector(%S).getBoundingClientRect();return [Math.round(r.left+r.width/2),Math.round(r.top+r.height/2)];})()" sel)
                            1 4)))
    (when (and (listp rect) (= (length rect) 2))
      (let ((tx (+ (car orig) (nth 0 rect)))
            (ty (+ (cdr orig) (nth 1 rect))))
        (ecef-test-xdotool "mousemove" (number-to-string (max 0 (1- tx))) (number-to-string ty)
                          "mousemove" "--sync" (number-to-string tx) (number-to-string ty)
                          "click" "1")))))

(defun ecef-test-pex--load-exwm ()
  "Load EXWM if not already loaded."
  (unless (featurep 'exwm)
    (dolist (elpa (delq nil (list (getenv "ECEF_TEST_ELPA")
                                  (expand-file-name "~/.cache/ecef-test-elpa"))))
      (when (file-directory-p elpa)
        (dolist (d (directory-files elpa t "\\`\\(xelb\\|exwm\\)-"))
          (when (file-directory-p d)
            (add-to-list 'load-path d)))))
    (require 'exwm nil t))
  (when (and (featurep 'exwm) (fboundp 'exwm-wm-mode)
             (not (bound-and-true-p exwm-wm-mode)))
    (exwm-wm-mode 1))
  (featurep 'exwm))

(iter-defun ecef-test-pex--step-stray-click (buf vid)
  "Verify a stray page click keeps an open EXWM permission prompt alive."
  (ecef-test-js vid "askNotif(); 1" 0 4)
  (let ((p-before (ecef-test-await (ecef-test-pex--prompt) 8)))
    (iter-yield-from (ecef-test-pex--click-sel buf vid "#stray"))
    (ecef-test-sleep 0.25)
    (let* ((p-after (ecef-test-pex--prompt))
           (still-pending (equal (ecef-test-js vid "window.__notif" 0 3) "pending"))
           (not-ins (not (buffer-local-value 'ecef--insert buf))))
      (when p-after
        (ecef-test-xdotool "type" "y"))
      (let ((val (ecef-test-await
                  (let ((v (ecef-test-js vid "window.__notif" 0 3)))
                    (and (not (equal v "pending")) v))
                  8)))
        (ecef-test-await (not (active-minibuffer-window)) 3)
        (ecef-test-report "exwm-perm-stray-click-keeps-prompt"
                         (and p-before p-after still-pending not-ins
                              (equal val "granted"))
                         (format "before=%S after=%S pending=%S notIns=%S val=%S"
                                 p-before p-after still-pending not-ins val))))))

(iter-defun ecef-test-pex--step-deny (buf vid)
  "Verify clipboard and pointer-lock denials on 127.0.0.1 under EXWM."
  (ecef--send vid ecef--cmd-clipboard (list :text "secret-clip-text" :paste :false))
  (ecef-test-sleep 0.15)
  (iter-yield-from (ecef-test-pex--click-sel buf vid "#cb"))
  (let ((p-cb-deny (ecef-test-await
                    (or (ecef-test-pex--prompt)
                        (not (equal (ecef-test-js vid "window.__cb" 0 3) "pending")))
                    8)))
    (when (stringp p-cb-deny)
      (ecef-test-xdotool "type" "n"))
    (let ((val (ecef-test-await
                (let ((v (ecef-test-js vid "window.__cb" 0 3)))
                  (and (not (equal v "pending")) v))
                8)))
      (ecef-test-await (not (active-minibuffer-window)) 3)
      (ecef-test-report "exwm-perm-clipboard-denied"
                       (and (stringp p-cb-deny)
                            (equal val "err:NotAllowedError"))
                       (format "prompt=%S val=%S" p-cb-deny val))))
  (with-current-buffer buf (ecef-insert-mode))
  (ecef-test-await (buffer-local-value 'ecef--insert buf) 4)
  (iter-yield-from (ecef-test-pex--click-sel buf vid "#pl"))
  (let ((p-pl-deny (ecef-test-await
                    (or (ecef-test-pex--prompt)
                        (not (equal (ecef-test-js vid "window.__pl" 0 3) "pending")))
                    8)))
    (when (stringp p-pl-deny)
      (ecef-test-xdotool "type" "n"))
    (let ((val (ecef-test-await
                (let ((v (ecef-test-js vid "window.__pl" 0 3)))
                  (and (not (equal v "pending")) v))
                8)))
      (ecef-test-await (not (active-minibuffer-window)) 3)
      (ecef-test-report "exwm-perm-pointer-lock-denied"
                       (and (stringp p-pl-deny)
                            (stringp val) (string-match-p "^\\(error\\|err:\\)" val))
                       (format "prompt=%S val=%S" p-pl-deny val)))))

(iter-defun ecef-test-pex--step-clipboard (buf vid url-lh)
  "Verify clipboard allow, focus preservation, remember, and revoke on URL-LH."
  (let ((t-nav (float-time)))
    (with-current-buffer buf (ecef-open url-lh))
    (ecef-test-await
     (ecef-test-find-event ecef--evt-load-state t-nav vid
                          (lambda (d) (equal (plist-get d :state) "succeeded")))
     12))
  (ecef-test-sleep 0.25)
  (with-current-buffer buf (ecef-insert-mode))
  (ecef-test-await (eq (buffer-local-value 'exwm--input-mode buf) 'char-mode) 4)
  (ecef--send vid ecef--cmd-clipboard (list :text "secret-clip-text" :paste :false))
  (ecef-test-sleep 0.15)
  (ecef-test-js vid "window.__cb_blurs = 0; 1" 0 3)
  (iter-yield-from (ecef-test-pex--click-sel buf vid "#cb"))
  (let ((p-cb (ecef-test-await
               (or (ecef-test-pex--prompt)
                   (not (equal (ecef-test-js vid "window.__cb" 0 3) "pending")))
               8)))
    (when (stringp p-cb)
      (ecef-test-sleep 0.2)
      (ecef-test-xdotool "type" "y"))
    (let* ((val (ecef-test-await
                 (let ((v (ecef-test-js vid "window.__cb" 0 3)))
                   (and (not (equal v "pending")) v))
                 8))
           (foc (ecef-test-js vid "window.__cb_foc" 0 3))
           (blurs (ecef-test-js vid "window.__cb_blurs" 0 3)))
      (ecef-test-await (not (active-minibuffer-window)) 3)
      (ecef-test-report "exwm-perm-clipboard-allowed"
                       (and (stringp p-cb)
                            (equal val "ok:secret-clip-text")
                            (eq foc t)
                            (eql blurs 0))
                       (format "prompt=%S val=%S foc=%S blurs=%S" p-cb val foc blurs))))
  (when (buffer-local-value 'ecef--insert buf)
    (with-current-buffer buf (ecef--set-buffer-focus buf nil))
    (ecef-test-await (eq (buffer-local-value 'exwm--input-mode buf) 'line-mode) 3))
  (ecef-test-js vid "window.__cb = 'pending'; 1" 0 3)
  (iter-yield-from (ecef-test-pex--click-sel buf vid "#cb"))
  (let ((val2 (ecef-test-await
               (let ((v (ecef-test-js vid "window.__cb" 0 3)))
                 (and (not (equal v "pending")) v))
               6))
        (p2 (ecef-test-pex--prompt)))
    (ecef-test-report "exwm-perm-clipboard-remembered"
                     (and (null p2) (equal val2 "ok:secret-clip-text"))
                     (format "prompt=%S val=%S" p2 val2)))
  (ecef-clear-permissions)
  (ecef-test-js vid "window.__cb = 'pending'; 1" 0 3)
  (iter-yield-from (ecef-test-pex--click-sel buf vid "#cb"))
  (let ((p-rev (ecef-test-await (ecef-test-pex--prompt) 8)))
    (when (stringp p-rev)
      (ecef-test-xdotool "type" "y"))
    (let ((val-rev (ecef-test-await
                    (let ((v (ecef-test-js vid "window.__cb" 0 3)))
                      (and (not (equal v "pending")) v))
                    8)))
      (ecef-test-await (not (active-minibuffer-window)) 3)
      (ecef-test-report "exwm-perm-revoke-reprompts"
                       (and (stringp p-rev) (equal val-rev "ok:secret-clip-text"))
                       (format "prompt=%S val=%S" p-rev val-rev)))))

(iter-defun ecef-test-pex--step-getdisplaymedia (buf vid)
  "Verify getDisplayMedia prompt and clean cancel on C-g under EXWM."
  (iter-yield-from (ecef-test-pex--click-sel buf vid "#dm"))
  (let ((p-dm (ecef-test-await
               (or (ecef-test-pex--prompt)
                   (not (equal (ecef-test-js vid "window.__dm" 0 3) "pending")))
               8)))
    (when (stringp p-dm)
      (ecef-test-xdotool "key" "ctrl+g"))
    (let ((val (ecef-test-await
                (let ((v (ecef-test-js vid "window.__dm" 0 3)))
                  (and (not (equal v "pending")) v))
                8)))
      (ecef-test-await (not (active-minibuffer-window)) 3)
      (ecef-test-report "exwm-perm-getdisplaymedia-cancel"
                       (and (stringp p-dm)
                            (not (active-minibuffer-window))
                            (stringp val) (string-match-p "^err:" val))
                       (format "prompt=%S val=%S" p-dm val)))))

(iter-defun ecef-test-pex--step-pointer-lock (buf vid)
  "Verify Pointer Lock allow, confinement, relative motion, Esc, M-x, and C-g."
  (with-current-buffer buf (ecef-insert-mode))
  (ecef-test-await (eq (buffer-local-value 'exwm--input-mode buf) 'char-mode) 4)
  (ecef-test-js vid "window.__pl = 'pending'; 1" 0 3)
  (iter-yield-from (ecef-test-pex--click-sel buf vid "#pl"))
  (let ((p-pl (ecef-test-await
               (or (ecef-test-pex--prompt)
                   (not (equal (ecef-test-js vid "window.__pl" 0 3) "pending")))
               8)))
    (when (stringp p-pl)
      (ecef-test-xdotool "type" "y"))
    (let ((val (ecef-test-await
                (let ((v (ecef-test-js vid "window.__pl" 0 3)))
                  (and (not (equal v "pending")) v))
                6)))
      (ecef-test-await (not (active-minibuffer-window)) 3)
      (ecef-test-report "exwm-perm-pointer-lock-allowed"
                       (and (stringp p-pl) (equal val "locked"))
                       (format "prompt=%S val=%S" p-pl val))
      (when (equal val "locked")
        (let ((grabbed (ecef-test-await (not (ecef-test-pex--pointer-free-p)) 3)))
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
            (ecef-test-report "exwm-perm-pointer-lock-relative-motion"
                             (and grabbed
                                  (numberp dx) (> dx 40) (numberp dy) (> dy 20)
                                  (numberp moves) (>= moves 3) (equal neg 0))
                             (format "grabbed=%S dx=%S dy=%S moves=%S neg=%S"
                                     grabbed dx dy moves neg))))
        (ecef-test-xdotool "key" "Escape")
        (let ((unlk (ecef-test-await
                     (equal (ecef-test-js vid "window.__pl" 0 3) "unlocked")
                     5))
              (free (ecef-test-await (ecef-test-pex--pointer-free-p) 3))
              (still-char (eq (buffer-local-value 'exwm--input-mode buf) 'char-mode)))
          (ecef-test-report "exwm-perm-pointer-lock-escape" (and unlk free still-char)
                           (format "state=%S free=%S mode=%S"
                                   (ecef-test-js vid "window.__pl" 0 3) free
                                   (buffer-local-value 'exwm--input-mode buf))))
        (ecef-test-js vid "window.__pl = 'pending'; 1" 0 3)
        (iter-yield-from (ecef-test-pex--click-sel buf vid "#pl"))
        (ecef-test-await (equal (ecef-test-js vid "window.__pl" 0 3) "locked") 5)
        (ecef-test-xdotool "key" "alt+x")
        (let* ((mb (ecef-test-await (active-minibuffer-window) 4))
               (line (ecef-test-await (eq (buffer-local-value 'exwm--input-mode buf) 'line-mode) 4))
               (unlk (ecef-test-await (equal (ecef-test-js vid "window.__pl" 0 3) "unlocked") 5))
               (free (ecef-test-await (ecef-test-pex--pointer-free-p) 3)))
          (when (active-minibuffer-window)
            (ecef-test-xdotool "key" "ctrl+g")
            (ecef-test-await (not (active-minibuffer-window)) 3))
          (ecef-test-report "exwm-perm-pointer-lock-emacs-forward"
                           (and mb line unlk free)
                           (format "mb=%S mode=%S state=%S free=%S"
                                   mb (buffer-local-value 'exwm--input-mode buf)
                                   (ecef-test-js vid "window.__pl" 0 3) free)))
        (with-current-buffer buf (ecef-insert-mode))
        (ecef-test-await (eq (buffer-local-value 'exwm--input-mode buf) 'char-mode) 4)
        (ecef-test-js vid "window.__pl = 'pending'; 1" 0 3)
        (iter-yield-from (ecef-test-pex--click-sel buf vid "#pl"))
        (let ((lk2 (ecef-test-await (equal (ecef-test-js vid "window.__pl" 0 3) "locked") 5)))
          (ecef-test-xdotool "key" "ctrl+g")
          (let ((unlk2 (ecef-test-await (equal (ecef-test-js vid "window.__pl" 0 3) "unlocked") 5))
                (line2 (ecef-test-await (eq (buffer-local-value 'exwm--input-mode buf) 'line-mode) 4))
                (free2 (ecef-test-await (ecef-test-pex--pointer-free-p) 3)))
            (ecef-test-report "exwm-perm-pointer-lock-unfocus-cg"
                             (and lk2 unlk2 line2 free2)
                             (format "lk2=%S unlk2=%S line2=%S free2=%S"
                                     lk2 unlk2 line2 free2))))))))

(iter-defun ecef-test-pex--step-csp (buf vid base-lh)
  "Verify strict CSP sandbox scroll, find, caret, selection copy, and hints."
  (let ((t-csp (float-time)))
    (with-current-buffer buf (ecef-open (concat base-lh "/csp-html")))
    (ecef-test-await
     (ecef-test-find-event ecef--evt-load-state t-csp vid
                          (lambda (d) (equal (plist-get d :state) "succeeded")))
     12))
  (ecef-test-await
   (let ((h (ecef-test-js vid "document.documentElement ? document.documentElement.scrollHeight : 0" 1 3)))
     (and (numberp h) (> h 2000)))
   6)
  (when (buffer-local-value 'ecef--insert buf)
    (with-current-buffer buf (ecef--set-buffer-focus buf nil))
    (ecef-test-await (eq (buffer-local-value 'exwm--input-mode buf) 'line-mode) 3))
  (ecef-test-sleep 0.2)
  (ecef-test-xdotool "key" "G")
  (let ((y-G (ecef-test-await
              (let ((y (ecef-test-js vid "Math.round(window.scrollY)" 1 4)))
                (and (numberp y) (> y 1000) y))
              5)))
    (ecef-test-xdotool "key" "g" "g")
    (let ((y-gg (ecef-test-await
                 (let ((y (ecef-test-js vid "Math.round(window.scrollY)" 1 4)))
                   (and (numberp y) (= y 0) y))
                 5)))
      (ecef-test-report "exwm-csp-scroll" (and (numberp y-G) (> y-G 1000) (eql y-gg 0))
                       (format "yG=%S ygg=%S" y-G y-gg))))
  (ecef-test-xdotool "key" "slash")
  (ecef-test-await (active-minibuffer-window) 5)
  (ecef-test-xdotool "type" "--delay" "20" "cspneedle")
  (ecef-test-await
   (and (overlayp ecef--isearch-overlay)
        (string-match-p "/3\\]"
                        (or (overlay-get ecef--isearch-overlay 'after-string) "")))
   6)
  (let ((cnt (and (overlayp ecef--isearch-overlay)
                  (overlay-get ecef--isearch-overlay 'after-string))))
    (ecef-test-report "exwm-csp-isearch"
                     (and (stringp cnt) (string-match-p "\\[[0-9]+/3\\]" cnt))
                     (format "overlay=%S" cnt)))
  (ecef-test-xdotool "key" "ctrl+g")
  (ecef-test-await (not (active-minibuffer-window)) 5)
  (ecef-test-sleep 0.2)
  (setq kill-ring nil)
  (ecef-test-xdotool "key" "v")
  (ecef-test-await (bound-and-true-p ecef-caret--state) 5)
  (ecef-test-sleep 0.2)
  (ecef-test-xdotool "key" "V")
  (ecef-test-sleep 0.15)
  (ecef-test-xdotool "key" "y")
  (ecef-test-await (car kill-ring) 5)
  (ecef-test-report "exwm-csp-caret-yank"
                   (and (stringp (car kill-ring)) (> (length (car kill-ring)) 0))
                   (format "yanked=%S" (car kill-ring)))
  (setq kill-ring nil)
  (ecef-test-js vid
               "(function(){var r=document.createRange();r.selectNodeContents(document.getElementById('top'));var s=window.getSelection();s.removeAllRanges();s.addRange(r);return s.toString();})()"
               1 4)
  (ecef-test-xdotool "key" "alt+w")
  (let ((copied (ecef-test-await (car kill-ring) 5)))
    (ecef-test-report "exwm-csp-copy-selection"
                     (and (stringp copied) (string-match-p "EXWM_CSP_LINE" copied))
                     (format "copied=%S" copied)))
  (ecef-test-xdotool "key" "f")
  (let ((lbl (ecef-test-await
              (let ((s (ecef-test-js vid
                                    "(function(){var h=document.querySelector('[ecefhint=hint]');return h?h.textContent:null;})()"
                                    1 3)))
                (and (stringp s) (> (length s) 0) s))
              6)))
    (when (and (stringp lbl) (> (length lbl) 0))
      (ecef-test-xdotool "type" "--delay" "30" lbl))
    (let ((nav-ok (ecef-test-await
                   (equal (buffer-local-value 'ecef--url buf)
                          (concat base-lh "/csp-target"))
                   8)))
      (ecef-test-report "exwm-csp-hints-navigate"
                       (and (stringp lbl) nav-ok)
                       (format "lbl=%S url=%S" lbl (buffer-local-value 'ecef--url buf))))))

(ecef-test-deftest
  (if (not (ecef-test-pex--load-exwm))
      (ecef-test-skip "perm-edge-exwm" "exwm not installed in load-path")
    (setq ecef-embed-mode 'toplevel)
    (let* ((srv-script (expand-file-name "pex-server.py" ecef-test-pex-dir))
           (_ (with-temp-file srv-script (insert ecef-test-pex--server-py)))
           (srv-proc (ecef-test-start-proc "python3" "-u" srv-script ecef-test-pex-dir))
           (port nil))
      (push (lambda () (when (process-live-p srv-proc) (delete-process srv-proc)))
            ecef-test--cleanup-fns)
      (ecef-test-await
       (with-current-buffer (process-buffer srv-proc)
         (goto-char (point-min))
         (when (re-search-forward "^PORT \\([0-9]+\\)$" nil t)
           (setq port (string-to-number (match-string 1)))))
       10)
      (if (not (integerp port))
          (ecef-test-report "exwm-perm-server" nil "failed to start test HTTP server")
        (let* ((url-ip (format "http://127.0.0.1:%d/edge.html" port))
               (url-lh (format "http://localhost:%d/edge.html" port))
               (base-lh (format "http://localhost:%d" port))
               (st (ecef-new url-ip))
               (vid (buffer-local-value 'ecef--id st))
               (buf (ecef-test-await (ecef-test-pex--paired-buf vid) 20)))
          (if (not (buffer-live-p buf))
              (ecef-test-report "exwm-perm-pair" nil "EXWM buffer did not pair")
            (ecef-test-await (equal (buffer-local-value 'ecef--title buf) "EXWM-PERM-EDGE") 15)
            (switch-to-buffer buf)
            (if (hash-table-p ecef-permission-memory)
                (clrhash ecef-permission-memory)
              (setq ecef-permission-memory nil))
            (ecef-test-sleep 0.3)
            (iter-yield-from (ecef-test-pex--step-stray-click buf vid))
            (iter-yield-from (ecef-test-pex--step-deny buf vid))
            (iter-yield-from (ecef-test-pex--step-clipboard buf vid url-lh))
            (iter-yield-from (ecef-test-pex--step-getdisplaymedia buf vid))
            (iter-yield-from (ecef-test-pex--step-pointer-lock buf vid))
            (iter-yield-from (ecef-test-pex--step-csp buf vid base-lh))
            (kill-buffer buf)))))))

(provide 'perm-edge-exwm)
;;; perm-edge-exwm.el ends here
