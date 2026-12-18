;;; focus.el --- Escape ARIA modal/menu, keyup modal, and out-of-band unfocus -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Faithful port of the focus.el scenarios missing from escape-modal.el / click-blur.el:
;; - ARIA [role=menu] Escape dismisses menu while keeping insert mode; second Escape unfocuses.
;; - Keyup-driven ARIA modal after exiting insert mode via Escape: FocusOut clears any
;;   swallowed Escape state so the first Escape delivers both keydown and keyup and closes
;;   the modal immediately while keeping insert mode; second Escape unfocuses.
;; - Out-of-band unfocus (`ECEF_CMD_SET_FOCUS' focused=false) on a non-owner view must not
;;   steal focus from the active view; C-g then unfocuses the active view cleanly.

;;; Code:

(require 'ecef-test-lib)

(defvar ecef-test-foc-dir
  (file-name-as-directory (expand-file-name "focus" ecef-test-out-dir)))
(make-directory ecef-test-foc-dir t)

(with-temp-file (expand-file-name "index.html" ecef-test-foc-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>ECEF Focus</title></head>
<body style='background:#ddeeff;font-size:20px'>
<input id='q' autofocus style='font-size:20px;width:80%'>
<div id='modal-keyup' role='dialog' aria-modal='true' style='display:none;position:fixed;inset:20px;background:#fff;padding:16px;border:2px solid #333'>
  <button id='mkbtn'>Keyup Modal Button</button>
</div>
<ul id='pmenu' role='menu' style='display:none;position:fixed;top:40px;left:40px;background:#fff;padding:8px;border:1px solid #333'>
  <li role='menuitem' tabindex='-1' id='mitem'>Item 1</li>
</ul>
<script>
window.escEvents = [];
document.addEventListener('keydown', function (e) {
  if (e.key === 'Escape') {
    window.escEvents.push('keydown');
    var pm = document.getElementById('pmenu');
    if (pm.style.display !== 'none') { pm.style.display = 'none'; e.preventDefault(); }
  }
}, true);
document.addEventListener('keyup', function (e) {
  if (e.key === 'Escape') {
    window.escEvents.push('keyup');
    var mk = document.getElementById('modal-keyup');
    if (mk.style.display !== 'none') { mk.style.display = 'none'; e.preventDefault(); }
  }
}, true);
</script></body></html>"))

(with-temp-file (expand-file-name "v2.html" ecef-test-foc-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>Focus V2</title></head>
<body><input id='q2' autofocus></body></html>"))

(with-temp-file (expand-file-name "spa.html" ecef-test-foc-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>ECEF SPA</title></head>
<body><div id='tick'>0</div>
<style>@keyframes spin{to{transform:rotate(360deg)}}#box{width:24px;height:24px;background:#36f;animation:spin .5s linear infinite}</style>
<div id='box'></div>
<script>
window._spaTicks = 0;
setInterval(function(){
  window._spaTicks++;
  document.title = 'ECEF SPA';
  history.replaceState(null, '', location.href);
  document.getElementById('tick').textContent = String(window._spaTicks);
}, 40);
</script></body></html>"))

(defun ecef-test-foc--x-focus ()
  "Return the currently focused X11 window ID using -f (exact child)."
  (let ((out (string-trim (ecef-test-call "xdotool" "getwindowfocus" "-f"))))
    (if (string-match-p "^[0-9]+$" out) (string-to-number out) 0)))

(defun ecef-test-foc--x-focus-in-p (vxid)
  "Return non-nil if current X11 focus is VXID or a descendant window of VXID."
  (let ((xf (ecef-test-foc--x-focus)))
    (and (integerp xf) (integerp vxid) (> xf 0)
         (or (eql xf vxid)
             (and (string-match-p
                   (format "\\b0x%x\\b" xf)
                   (ecef-test-call "xwininfo" "-tree" "-id" (format "0x%x" vxid)))
                  t)))))

(ecef-test-deftest
  (let* ((srv (ecef-test-http-start ecef-test-foc-dir))
         (url1 (format "http://127.0.0.1:%d/index.html" (cdr srv)))
         (url2 (format "http://127.0.0.1:%d/v2.html" (cdr srv)))
         (buf (ecef-test-open url1 25))
         (vid (buffer-local-value 'ecef--id buf))
         (vxid (buffer-local-value 'ecef--xid buf)))
    (ecef-test-await-geom vxid (selected-window) 8)
    (ecef-test-xdotool "windowfocus" "--sync" (number-to-string (ecef-test-frame-outer-xid)))
    (ecef-test-await (ecef-test-js vid "Boolean(document.getElementById('pmenu'))" 0) 5)

    ;; 1. [role=menu] popup gets Escape (dismisses menu, stays in insert mode); second Escape unfocuses.
    (ecef-test-js vid "var pm=document.getElementById('pmenu'); pm.style.display='block'; document.getElementById('mitem').focus(); 1" 0)
    (with-current-buffer buf (ecef-insert-mode))
    (ecef-test-await (and (buffer-local-value 'ecef--insert buf)
                         (ecef-test-foc--x-focus-in-p vxid))
                    5)
    (ecef-test-sleep 0.1)
    (ecef-test-xdotool "key" "Escape")
    (ecef-test-report
     "focus-aria-menu-escape-dismisses"
     (and (ecef-test-await (equal (ecef-test-js vid "document.getElementById('pmenu').style.display" 0) "none") 5)
          (buffer-local-value 'ecef--insert buf))
     (format "display=%S insert=%S"
             (ecef-test-js vid "document.getElementById('pmenu').style.display" 0)
             (buffer-local-value 'ecef--insert buf)))
    (ecef-test-xdotool "key" "Escape")
    (ecef-test-report
     "focus-escape-unfocus-after-aria-menu"
     (ecef-test-await (not (buffer-local-value 'ecef--insert buf)) 5)
     (format "insert=%S" (buffer-local-value 'ecef--insert buf)))

    ;; 2. Keyup-driven ARIA modal after exiting insert mode via Escape:
    ;; FocusOut must clear swallowed Escape so the first Escape in the
    ;; modal delivers both keydown and keyup and closes it immediately.
    (with-current-buffer buf (ecef-insert-mode))
    (ecef-test-await (and (buffer-local-value 'ecef--insert buf)
                         (ecef-test-foc--x-focus-in-p vxid))
                    5)
    (ecef-test-xdotool "key" "--delay" "80" "Escape")
    (ecef-test-await (not (buffer-local-value 'ecef--insert buf)) 5)

    (ecef-test-js vid "window.escEvents=[]; var mk=document.getElementById('modal-keyup'); mk.style.display='block'; document.getElementById('mkbtn').focus(); 1" 0)
    (with-current-buffer buf (ecef-insert-mode))
    (ecef-test-await (and (buffer-local-value 'ecef--insert buf)
                         (ecef-test-foc--x-focus-in-p vxid))
                    5)
    (ecef-test-sleep 0.1)
    (ecef-test-xdotool "key" "--delay" "80" "Escape")
    (let* ((closed (ecef-test-await
                    (equal (ecef-test-js vid "document.getElementById('modal-keyup').style.display" 0) "none")
                    5))
           (ev (ecef-test-js vid "window.escEvents.join(',')" 0)))
      (ecef-test-report
       "focus-aria-modal-keyup-first-escape"
       (and closed (equal ev "keydown,keyup") (buffer-local-value 'ecef--insert buf))
       (format "display=%S escEvents=%S insert=%S"
               (ecef-test-js vid "document.getElementById('modal-keyup').style.display" 0)
               ev (buffer-local-value 'ecef--insert buf))))
    (ecef-test-js vid "document.getElementById('modal-keyup').style.display='none'; 1" 0)
    (ecef-test-xdotool "key" "--delay" "80" "Escape")
    (ecef-test-report
     "focus-escape-unfocus-after-keyup-modal"
     (ecef-test-await (not (buffer-local-value 'ecef--insert buf)) 5)
     (format "insert=%S" (buffer-local-value 'ecef--insert buf)))

    ;; 3. Out-of-band unfocus on a non-owner view must not steal focus from the
    ;; active view; C-g then unfocuses the active view cleanly.
    (let* ((w1 (selected-window))
           (w2 (split-window w1 nil 'below))
           (_ (select-window w2))
           (buf2 (ecef-test-open url2 25))
           (vid2 (buffer-local-value 'ecef--id buf2))
           (vxid2 (buffer-local-value 'ecef--xid buf2)))
      (ecef-test-await-geom vxid2 w2 8)
      (select-window w1)
      (with-current-buffer buf (ecef-insert-mode))
      (ecef-test-await (and (buffer-local-value 'ecef--insert buf)
                           (ecef-test-foc--x-focus-in-p vxid))
                      5)
      (select-window w2)
      (with-current-buffer buf2 (ecef-insert-mode))
      (ecef-test-await (and (buffer-local-value 'ecef--insert buf2)
                           (ecef-test-foc--x-focus-in-p vxid2))
                      5)
      ;; Out-of-band unfocus for view 1 while view 2 owns focus.
      (ecef--send vid ecef--cmd-set-focus (list :focused :false))
      (ecef-test-sleep 0.25)
      (let ((xf (ecef-test-foc--x-focus))
            (in-v2 (ecef-test-foc--x-focus-in-p vxid2)))
        (ecef-test-report
         "focus-other-view-unfocus-keeps-owner"
         (and (buffer-local-value 'ecef--insert buf2)
              in-v2)
         (format "insert2=%S x-focus=0x%x vxid2=0x%x"
                 (buffer-local-value 'ecef--insert buf2) (or xf 0) (or vxid2 0))))
      (ecef-test-xdotool "key" "ctrl+g")
      (ecef-test-report
       "focus-second-view-ctrl-g-unfocus"
       (ecef-test-await (not (buffer-local-value 'ecef--insert buf2)) 5)
       (format "insert2=%S" (buffer-local-value 'ecef--insert buf2)))
      (when (buffer-live-p buf2) (kill-buffer buf2))
      (delete-other-windows))

    ;; 4. P0-1 regression: active SPA setting same document.title + history.replaceState
    ;;    at 25 Hz in split window must not cause IPC flood, Emacs redisplay churn,
    ;;    or cursor flicker in the active Emacs window.
    (let* ((url-spa (format "http://127.0.0.1:%d/spa.html" (cdr srv)))
           (w-edit (selected-window))
           (ebuf (get-buffer-create "*focus-edit*"))
           (_ (switch-to-buffer ebuf))
           (_ (erase-buffer))
           (_ (insert "   CURSOR_PROBE\n"))
           (_ (goto-char (+ (point-min) 3)))
           (w-web (split-window w-edit nil 'right))
           (_ (select-window w-web))
           (sbuf (ecef-test-open url-spa 25))
           (svid (buffer-local-value 'ecef--id sbuf))
           (sxid (buffer-local-value 'ecef--xid sbuf))
           (redisp-cnt 0)
           (rfn (lambda (_w) (setq redisp-cnt (1+ redisp-cnt)))))
      (ecef-test-await-geom sxid w-web 8)
      (ecef-test-await (> (or (ecef-test-js svid "window._spaTicks" 0) 0) 5) 5)
      (select-window w-edit)
      (blink-cursor-mode -1)
      (redisplay t)
      (let* ((edges (window-inside-pixel-edges w-edit))
             (xy (posn-x-y (posn-at-point (point) w-edit)))
             (cx (+ (nth 0 edges) (car xy)))
             (cy (+ (nth 1 edges) (cdr xy)))
             (win-id (string-to-number (frame-parameter nil 'window-id)))
             (t0 (float-time))
             (ticks0 (ecef-test-js svid "window._spaTicks" 0))
             (r0 0)
             (py-script (expand-file-name "cursor-probe.py" ecef-test-foc-dir))
             (py-res (expand-file-name "cursor-probe.json" ecef-test-foc-dir)))
        (with-temp-file py-script
          (insert "import ctypes, json, os, sys, time\n"
                  "win_id, cx, cy, out_path = int(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3]), sys.argv[4]\n"
                  "x11 = ctypes.CDLL('libX11.so.6')\n"
                  "class XI(ctypes.Structure):\n"
                  "    _fields_ = [\n"
                  "        ('w', ctypes.c_int), ('h', ctypes.c_int), ('xo', ctypes.c_int), ('f', ctypes.c_int),\n"
                  "        ('data', ctypes.c_void_p),\n"
                  "        ('bo', ctypes.c_int), ('bu', ctypes.c_int), ('bbo', ctypes.c_int), ('bp', ctypes.c_int),\n"
                  "        ('d', ctypes.c_int), ('bpl', ctypes.c_int), ('bpp', ctypes.c_int),\n"
                  "        ('rm', ctypes.c_ulong), ('gm', ctypes.c_ulong), ('bm', ctypes.c_ulong),\n"
                  "        ('od', ctypes.c_void_p),\n"
                  "    ]\n"
                  "x11.XOpenDisplay.argtypes = [ctypes.c_char_p]\n"
                  "x11.XOpenDisplay.restype = ctypes.c_void_p\n"
                  "x11.XGetImage.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.c_int, ctypes.c_int, ctypes.c_uint, ctypes.c_uint, ctypes.c_ulong, ctypes.c_int]\n"
                  "x11.XGetImage.restype = ctypes.POINTER(XI)\n"
                  "x11.XDestroyImage.argtypes = [ctypes.c_void_p]\n"
                  "x11.XCloseDisplay.argtypes = [ctypes.c_void_p]\n"
                  "dpy = x11.XOpenDisplay(os.environ['DISPLAY'].encode())\n"
                  "darks, trans, prev = [], 0, None\n"
                  "t0 = time.monotonic()\n"
                  "for i in range(140):\n"
                  "    img = x11.XGetImage(dpy, win_id, cx, cy, 10, 16, 0xffffffff, 2)\n"
                  "    if img:\n"
                  "        c = img.contents\n"
                  "        buf = (ctypes.c_ubyte * (c.bpl * 16)).from_address(c.data)\n"
                  "        bpp = c.bpp // 8\n"
                  "        d = 0\n"
                  "        for r in range(16):\n"
                  "            off = r * c.bpl\n"
                  "            for col in range(10):\n"
                  "                px = off + col * bpp\n"
                  "                if (0.299 * buf[px + 2] + 0.587 * buf[px + 1] + 0.114 * buf[px]) < 120:\n"
                  "                    d += 1\n"
                  "        darks.append(d)\n"
                  "        cur = 'ON' if d >= 60 else 'OFF'\n"
                  "        if prev is not None and cur != prev:\n"
                  "            trans += 1\n"
                  "        prev = cur\n"
                  "        x11.XDestroyImage(img)\n"
                  "    rem = (t0 + (i + 1) / 60.0) - time.monotonic()\n"
                  "    if rem > 0.001:\n"
                  "        time.sleep(rem)\n"
                  "x11.XCloseDisplay(dpy)\n"
                  "with open(out_path, 'w') as f:\n"
                  "    json.dump({'n': len(darks), 'min': min(darks), 'max': max(darks), 'trans': trans}, f)\n"))
        ;; 140 frames at 60 Hz (~2.33s) spans the 0.15s warmup + 2.0s
        ;; measurement window so `cursor-probe' does not exit and trigger a
        ;; process-sentinel redisplay before `rfn' is removed.
        (let ((proc (start-process
                     "cursor-probe" nil "python3" py-script
                     (number-to-string win-id) (number-to-string cx)
                     (number-to-string cy) py-res)))
          (set-process-query-on-exit-flag proc nil)
          (iter-yield 0.15)
          (add-hook 'pre-redisplay-functions rfn)
          (unwind-protect
              (progn
                (setq r0 redisp-cnt)
                (iter-yield 2.0))
            (remove-hook 'pre-redisplay-functions rfn))
          (ecef-test-await (not (process-live-p proc)) 5))
        (let* ((ticks1 (ecef-test-js svid "window._spaTicks" 0))
               (redisp-delta (- redisp-cnt r0))
               (meta-ev (cl-count-if
                         (lambda (ev)
                           (and (>= (nth 0 ev) t0)
                                (eql (nth 2 ev) svid)
                                (memq (nth 1 ev)
                                      (list ecef--evt-title ecef--evt-url ecef--evt-load-progress))))
                         ecef-test--events))
               (probe (and (file-exists-p py-res)
                           (json-parse-string
                            (with-temp-buffer (insert-file-contents py-res) (buffer-string))
                            :object-type 'plist))))
          (ecef-test-report
           "focus-spa-zero-redisplay-churn"
           (and (> (- ticks1 ticks0) 20) (<= redisp-delta 2) (= meta-ev 0))
           (format "spaTicks=%d->%d redisplays=%d metaIpc=%d" ticks0 ticks1 redisp-delta meta-ev))
          (ecef-test-report
           "focus-spa-cursor-video-stable"
           (and probe (= (plist-get probe :trans) 0) (>= (plist-get probe :min) 60))
           (format "probe=%S" probe))))
      (when (buffer-live-p sbuf) (kill-buffer sbuf))
      (when (buffer-live-p ebuf) (kill-buffer ebuf))
      (delete-other-windows))

    ;; 5. P2 regression: C-x C-f + typing in minibuffer starting from an
    ;;    ecef-focused view (with pointer over the view) must not trigger
    ;;    NotifyGrab/NotifyUngrab FocusOut/FocusIn churn or extra minibuffer
    ;;    redisplays compared to starting from *scratch*.
    (let* ((probe-str "mb_reg_12345")
           (win-id (frame-parameter nil 'window-id))
           (fw (frame-pixel-width))
           (fh (frame-pixel-height))
           (results nil))
      (ecef-test-xdotool "mousemove" "--sync" "--window" win-id
                         (number-to-string (/ fw 2))
                         (number-to-string (/ fh 2)))
      (dolist (mode '(scratch ecef))
        (if (eq mode 'scratch)
            (progn
              (switch-to-buffer "*scratch*")
              (delete-other-windows)
              (redisplay t)
              (ecef-test-sleep 0.2))
          (switch-to-buffer buf)
          (ecef-test-await-geom vxid (selected-window) 8)
          (with-current-buffer buf (ecef-insert-mode))
          (ecef-test-await (and (buffer-local-value 'ecef--insert buf)
                                (ecef-test-foc--x-focus-in-p vxid))
                           5)
          (ecef-test-sleep 0.2))
        (let* ((redisp 0)
               (foc-chg 0)
               (mb-tail "")
               (rfn (lambda (_w) (setq redisp (1+ redisp))))
               (ffn (lambda () (setq foc-chg (1+ foc-chg))))
               (mfn (lambda ()
                      (when (minibufferp)
                        (setq mb-tail (minibuffer-contents-no-properties)))))
               (typer nil))
          (add-hook 'pre-redisplay-functions rfn)
          (add-function :after after-focus-change-function ffn)
          (add-hook 'minibuffer-exit-hook mfn)
          (unwind-protect
              (progn
                (setq typer
                      (start-process
                       "mb-typer" nil "python3" "-c"
                       (format
                        (concat
                         "import subprocess, time\n"
                         "time.sleep(0.10)\n"
                         "subprocess.run(['xdotool', 'key', 'ctrl+x'], check=False)\n"
                         "time.sleep(0.15)\n"
                         "subprocess.run(['xdotool', 'key', 'ctrl+f'], check=False)\n"
                         "time.sleep(0.25)\n"
                         "for ch in %S:\n"
                         "  subprocess.run(['xdotool', 'type', '--delay', '60', ch], check=False)\n"
                         "  time.sleep(0.05)\n"
                         "time.sleep(0.25)\n"
                         "subprocess.run(['xdotool', 'key', 'ctrl+g'], check=False)\n")
                        probe-str)))
                (set-process-query-on-exit-flag typer nil)
                (ecef-test-await (and (not (process-live-p typer))
                                      (null (active-minibuffer-window)))
                                 10)
                (ecef-test-sleep 0.15))
            (when (and typer (process-live-p typer))
              (delete-process typer))
            (remove-hook 'pre-redisplay-functions rfn)
            (remove-function after-focus-change-function ffn)
            (remove-hook 'minibuffer-exit-hook mfn))
          (push (cons mode (list redisp foc-chg mb-tail)) results)))
      (let* ((base (cdr (assq 'scratch results)))
             (from-ecef (cdr (assq 'ecef results)))
             (base-r (nth 0 base))
             (ecef-r (nth 0 from-ecef))
             (ecef-f (nth 1 from-ecef))
             (ecef-txt (nth 2 from-ecef)))
        (ecef-test-report
         "focus-minibuffer-from-ecef-no-focus-churn"
         (and (string-suffix-p probe-str ecef-txt)
              (<= ecef-f 2)
              (<= ecef-r (+ base-r 12)))
         (format "base_redisp=%d ecef_redisp=%d ecef_focus_chg=%d mb_tail=%S"
                 base-r ecef-r ecef-f ecef-txt))))))

;;; focus.el ends here
