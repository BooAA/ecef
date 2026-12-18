;;; lost-release.el --- a held <select> menu opens even when button release is unseen  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;
;; Clicking <select> triggers mousedown while button 1 is still held down and
;; X11 holds an implicit grab on the view's window.  ecef-host defers the
;; `select' UI_REQUEST until buttons 1..3 are up.  When the view is hidden
;; while button 1 is pressed, the implicit grab ends early and ButtonRelease
;; goes elsewhere; the host's query-pointer timer must detect that all buttons
;; are up and send the menu anyway.

(require 'ecef-test-lib)

(defvar lr-dir
  (file-name-as-directory (expand-file-name "lost-release" ecef-test-out-dir)))
(make-directory lr-dir t)

(with-temp-file (expand-file-name "lost-release.html" lr-dir)
  (insert "<!doctype html><html><head><meta charset=utf-8><title>LR</title></head>
<body style='margin:0;background:#eef'>
<select id=sel style='position:absolute;left:100px;top:100px;font-size:24px'>
<option value=a>Alpha</option><option value=b selected>Bravo</option><option value=c>Charlie</option>
</select></body></html>"))

(defconst lr-grab-py "
import ctypes
x = ctypes.CDLL('libX11.so.6')
x.XOpenDisplay.restype = ctypes.c_void_p
x.XOpenDisplay.argtypes = [ctypes.c_char_p]
x.XDefaultRootWindow.restype = ctypes.c_ulong
x.XDefaultRootWindow.argtypes = [ctypes.c_void_p]
x.XGrabPointer.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.c_int, ctypes.c_uint,
                           ctypes.c_int, ctypes.c_int, ctypes.c_ulong, ctypes.c_ulong, ctypes.c_ulong]
x.XUngrabPointer.argtypes = [ctypes.c_void_p, ctypes.c_ulong]
x.XSync.argtypes = [ctypes.c_void_p, ctypes.c_int]
d = x.XOpenDisplay(None)
st = x.XGrabPointer(d, x.XDefaultRootWindow(d), 0, 0, 1, 1, 0, 0, 0)
print(st)
if st == 0:
    x.XUngrabPointer(d, 0)
x.XSync(d, 0)
"
  "Try an active pointer grab from another client; 0=GrabSuccess, 1=AlreadyGrabbed.")

(defconst lr-buttons-free-py "
import ctypes
x = ctypes.CDLL('libX11.so.6')
x.XOpenDisplay.restype = ctypes.c_void_p
x.XOpenDisplay.argtypes = [ctypes.c_char_p]
x.XDefaultRootWindow.restype = ctypes.c_ulong
x.XDefaultRootWindow.argtypes = [ctypes.c_void_p]
x.XQueryPointer.argtypes = [ctypes.c_void_p, ctypes.c_ulong,
                            ctypes.POINTER(ctypes.c_ulong), ctypes.POINTER(ctypes.c_ulong),
                            ctypes.POINTER(ctypes.c_int), ctypes.POINTER(ctypes.c_int),
                            ctypes.POINTER(ctypes.c_int), ctypes.POINTER(ctypes.c_int),
                            ctypes.POINTER(ctypes.c_uint)]
d = x.XOpenDisplay(None)
r, c = ctypes.c_ulong(), ctypes.c_ulong()
rx, ry, wx, wy = ctypes.c_int(), ctypes.c_int(), ctypes.c_int(), ctypes.c_int()
m = ctypes.c_uint()
x.XQueryPointer(d, x.XDefaultRootWindow(d), ctypes.byref(r), ctypes.byref(c),
                ctypes.byref(rx), ctypes.byref(ry), ctypes.byref(wx), ctypes.byref(wy), ctypes.byref(m))
print(1 if (m.value & (256 | 512 | 1024)) == 0 else 0)
")

(defun lr-san-scale (secs)
  "Scale SECS threshold under sanitizer builds (`ECEF_TEST_SAN')."
  (if (let ((san (getenv "ECEF_TEST_SAN")))
        (and san (not (string-empty-p san))))
      (* secs 2.5)
    secs))

(defun lr-pointer-free-p ()
  "Non-nil when no X11 mouse button 1..3 is currently held."
  (equal (string-trim (ecef-test-call "python3" "-c" lr-buttons-free-py)) "1"))

(defun lr-select-count (since vid)
  "Count `select' UI_REQUEST events for VID since timestamp SINCE."
  (cl-count-if (lambda (ev)
                 (and (>= (car ev) since)
                      (= (nth 1 ev) ecef--evt-ui-request)
                      (= (nth 2 ev) vid)
                      (equal (plist-get (nth 4 ev) :kind) "select")))
               ecef-test--events))

(ecef-test-deftest
  (delete-other-windows)
  ;; Cancel select UI_REQUEST immediately without opening a modal prompt.
  (fset 'ecef--handle-select
        (lambda (view-id serial _buf _data)
          (ecef--ui-reply view-id serial nil)))
  (let* ((srv (ecef-test-http-start lr-dir))
         (url (format "http://127.0.0.1:%d/lost-release.html" (cdr srv)))
         (buf (ecef-test-open url 25))
         (vid (buffer-local-value 'ecef--id buf))
         (xid (buffer-local-value 'ecef--xid buf)))
    (ecef-test-await-geom xid (selected-window) 8)
    (let* ((r (ecef-test-js vid "(function(){var b=document.getElementById('sel').getBoundingClientRect();return [b.left+20,b.top+b.height/2];})()" 0))
           (info (ecef-test-x-info xid))
           (scale (let ((dpr (ecef-test-js vid "window.devicePixelRatio" 0)))
                    (if (numberp dpr) dpr 1.0)))
           (cx (+ (or (plist-get info :abs-x) 0) (round (* scale (nth 0 r)))))
           (cy (+ (or (plist-get info :abs-y) 0) (round (* scale (nth 1 r))))))
      (dotimes (round 3)
        (ecef-test-await (lr-pointer-free-p) 5)
        ;; Nudge away first so `mousemove --sync' does not wait ~15s when already at (cx, cy).
        (ecef-test-xdotool "mousemove" (number-to-string (max 0 (- cx 2))) (number-to-string cy)
                          "mousemove" "--sync" (number-to-string cx) (number-to-string cy))
        (ecef-test-sleep 0.2)
        (let ((t0 (float-time)))
          (ecef-test-xdotool "mousedown" "1")
          (ecef-test-await (> (lr-select-count t0 vid) 0) 0.6)
          (let ((held (= 0 (lr-select-count t0 vid)))
                (foreign (string-trim (ecef-test-call "python3" "-c" lr-grab-py))))
            ;; Hide the view while button 1 is pressed: implicit grab ends and
            ;; the release goes elsewhere (host never sees ButtonRelease).
            (ecef--send vid ecef--cmd-set-visible '(:visible :false))
            (ecef-test-await-unmapped xid 5)
            (let ((t1 (float-time))
                  (limit (lr-san-scale 1.0)))
              (ecef-test-xdotool "mouseup" "1")
              (ecef-test-await (> (lr-select-count t0 vid) 0) (lr-san-scale 2.0))
              (let ((dt (- (float-time) t1))
                    (n (lr-select-count t0 vid)))
                (ecef-test-log "round %d: held=%S foreign-grab-status=%s menu=%d after %.2fs"
                              round held foreign n dt)
                (ecef-test-report (format "lost-release-held-while-pressed-%d" round) held
                                  (format "menu requests before release: %d" (- 1 (if held 1 0))))
                (ecef-test-report (format "lost-release-foreign-grab-refused-%d" round)
                                  (equal foreign "1")
                                  (format "XGrabPointer during implicit grab: status %s (1=AlreadyGrabbed)"
                                          foreign))
                (ecef-test-report (format "lost-release-menu-sent-%d" round)
                                  (and (= n 1) (< dt limit))
                                  (format "%d menu request(s) %.2fs after unseen release (limit %.2fs)"
                                          n dt limit))))))
        (ecef--send vid ecef--cmd-set-visible '(:visible t))
        (ecef-test-await-geom xid (selected-window) 5)
        (ecef-test-js vid "document.activeElement && document.activeElement.blur(); 1" 0)
        (ecef-test-sleep 0.3)))))

;;; lost-release.el ends here
