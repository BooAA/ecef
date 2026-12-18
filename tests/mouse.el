;;; mouse.el --- Mouse click focus, scroll wheel, and unfocus tests -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ecef-test-lib)

(defvar ecef-test-mouse-dir
  (file-name-as-directory (expand-file-name "mouse" ecef-test-out-dir)))
(make-directory ecef-test-mouse-dir t)

(with-temp-file (expand-file-name "index.html" ecef-test-mouse-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>Mouse Test</title></head>
<body style='margin:0'>
<button id='btn' style='position:fixed;top:0;left:0;width:100vw;height:100vh;opacity:0.2'>Click Me</button>
<div style='height:4000px;background:linear-gradient(#dfd,#88a)'>Tall content</div>
<script>
window.__clicks = 0;
window.__clickTs = [];
document.getElementById('btn').addEventListener('mousedown', function(e) {
  window.__clickTs.push({ts: e.timeStamp, perf: performance.now()});
});
document.getElementById('btn').addEventListener('click', function() { window.__clicks++; });
</script></body></html>"))

(defun ecef-test-mouse--x-server-time ()
  "Query the X server's current millisecond clock via PropertyNotify."
  (string-to-number
   (ecef-test-call
    "python3" "-c"
    "import ctypes
x = ctypes.CDLL('libX11.so.6')
class XProp(ctypes.Structure):
    _fields_ = [('type', ctypes.c_int), ('serial', ctypes.c_ulong),
                ('send_event', ctypes.c_int), ('display', ctypes.c_void_p),
                ('window', ctypes.c_ulong), ('atom', ctypes.c_ulong),
                ('time', ctypes.c_ulong), ('state', ctypes.c_int)]
class XEv(ctypes.Union):
    _fields_ = [('xproperty', XProp), ('pad', ctypes.c_long * 24)]
x.XOpenDisplay.restype = ctypes.c_void_p
x.XOpenDisplay.argtypes = [ctypes.c_char_p]
x.XDefaultScreen.argtypes = [ctypes.c_void_p]
x.XRootWindow.restype = ctypes.c_ulong
x.XRootWindow.argtypes = [ctypes.c_void_p, ctypes.c_int]
x.XCreateSimpleWindow.restype = ctypes.c_ulong
x.XCreateSimpleWindow.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.c_int, ctypes.c_int, ctypes.c_uint, ctypes.c_uint, ctypes.c_uint, ctypes.c_ulong, ctypes.c_ulong]
x.XSelectInput.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.c_long]
x.XInternAtom.restype = ctypes.c_ulong
x.XInternAtom.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int]
x.XChangeProperty.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.c_ulong, ctypes.c_ulong, ctypes.c_int, ctypes.c_int, ctypes.c_char_p, ctypes.c_int]
x.XWindowEvent.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.c_long, ctypes.POINTER(XEv)]
x.XDestroyWindow.argtypes = [ctypes.c_void_p, ctypes.c_ulong]
x.XCloseDisplay.argtypes = [ctypes.c_void_p]
d = x.XOpenDisplay(None)
r = x.XRootWindow(d, x.XDefaultScreen(d))
w = x.XCreateSimpleWindow(d, r, 0, 0, 1, 1, 0, 0, 0)
x.XSelectInput(d, w, 1 << 22)  # PropertyChangeMask
a = x.XInternAtom(d, b'_ECEF_TIME_PROBE', False)
x.XChangeProperty(d, w, a, 6, 8, 0, b'1', 1)
ev = XEv()
x.XWindowEvent(d, w, 1 << 22, ctypes.byref(ev))
print(ev.xproperty.time)
x.XDestroyWindow(d, w)
x.XCloseDisplay(d)
")))

(ecef-test-deftest
  (let* ((srv (ecef-test-http-start ecef-test-mouse-dir))
         (url (format "http://127.0.0.1:%d/index.html" (cdr srv)))
         (buf (ecef-test-open url 25))
         (vid (buffer-local-value 'ecef--id buf))
         (xid (buffer-local-value 'ecef--xid buf)))

    (ecef-test-await-geom xid (selected-window) 8)
    (ecef-test-report "starts-unfocused" (not (buffer-local-value 'ecef--insert buf)))

    ;; 1. Click inside view focuses it (enters insert mode), delivers click to page,
    ;;    and delivers monotonic X11 event timestamps matching the X server clock.
    (let* ((ctr (ecef-test-view-center xid))
           (cx (number-to-string (car ctr)))
           (cy (number-to-string (cdr ctr)))
           (x1-before (ecef-test-mouse--x-server-time)))
      (ecef-test-xdotool "mousemove" "--sync" cx cy "click" "1")
      (let ((focused (ecef-test-await (buffer-local-value 'ecef--insert buf) 5))
            (clicks (ecef-test-await
                     (let ((c (ecef-test-js vid "window.__clicks" 0)))
                       (and (numberp c) (> c 0) c))
                     5))
            (x1-after (ecef-test-mouse--x-server-time)))
        (ecef-test-report "mouse-click-focuses-view" focused
                         (format "insert=%S" focused))
        (ecef-test-report "mouse-click-reaches-page" (and (numberp clicks) (> clicks 0))
                         (format "clicks=%S" clicks))
        (ecef-test-sleep 0.25)
        (let ((x2-before (ecef-test-mouse--x-server-time)))
          (ecef-test-xdotool "click" "1")
          (let* ((got2 (ecef-test-await
                        (let ((n (ecef-test-js vid "window.__clickTs.length" 0)))
                          (and (numberp n) (>= n 2) n))
                        5))
                 (x2-after (ecef-test-mouse--x-server-time))
                 (ts-list (ecef-test-js vid "window.__clickTs" 0))
                 (e1 (nth 0 ts-list))
                 (e2 (nth 1 ts-list))
                 (ts1 (plist-get e1 :ts))
                 (perf1 (plist-get e1 :perf))
                 (ts2 (plist-get e2 :ts))
                 (perf2 (plist-get e2 :perf))
                 (lag1 (and (numberp ts1) (numberp perf1) (- perf1 ts1)))
                 (lag2 (and (numberp ts2) (numberp perf2) (- perf2 ts2)))
                 (dt-dom (and (numberp ts1) (numberp ts2) (- ts2 ts1)))
                 (dt-xmin (- x2-before x1-after))
                 (dt-xmax (- x2-after x1-before)))
            (ecef-test-report
             "x11-event-timestamps-match-xserver"
             (and got2
                  (numberp ts1) (> ts1 0)
                  (numberp ts2) (> ts2 ts1)
                  (numberp lag1) (>= lag1 -5.0) (< lag1 500.0)
                  (numberp lag2) (>= lag2 -5.0) (< lag2 500.0)
                  (numberp dt-dom)
                  (>= dt-dom (- dt-xmin 15.0))
                  (<= dt-dom (+ dt-xmax 15.0)))
             (format "ts=(%.2f,%.2f) lag=(%.1f,%.1f)ms dt-dom=%.1fms x-bracket=[%d,%d]ms"
                     (or ts1 -1) (or ts2 -1) (or lag1 -1) (or lag2 -1)
                     (or dt-dom -1) dt-xmin dt-xmax)))))

      ;; 2. Wheel scroll down and up
      (dotimes (_ 6)
        (ecef-test-xdotool "click" "5")
        (ecef-test-sleep 0.04))
      (let ((y1 (ecef-test-await
                 (let ((y (ecef-test-js vid "window.scrollY")))
                   (and (numberp y) (> y 0) y))
                 5)))
        (ecef-test-report "mouse-wheel-scroll-down" (and (numberp y1) (> y1 0))
                         (format "scrollY=%S" y1))
        (dotimes (_ 6)
          (ecef-test-xdotool "click" "4")
          (ecef-test-sleep 0.04))
        (let ((y2 (ecef-test-await
                   (let ((y (ecef-test-js vid "window.scrollY")))
                     (and (numberp y) (numberp y1) (< y y1) y))
                   5)))
          (ecef-test-report "mouse-wheel-scroll-up" (and (numberp y2) (< y2 (or y1 0)))
                           (format "before=%S after=%S" y1 y2))))

      ;; 3. Clicking another Emacs window unfocuses the view
      (let* ((w2 (split-window-right)))
        (set-window-buffer w2 (get-buffer-create "*scratch*"))
        (ecef-test-sleep 0.25)
        (let* ((e2 (window-inside-pixel-edges w2))
               (fx (or (plist-get (ecef-test-x-info (ecef-test-frame-xid)) :abs-x) 0))
               (fy (or (plist-get (ecef-test-x-info (ecef-test-frame-xid)) :abs-y) 0))
               (rx (number-to-string (+ fx (/ (+ (nth 0 e2) (nth 2 e2)) 2))))
               (ry (number-to-string (+ fy (/ (+ (nth 1 e2) (nth 3 e2)) 2)))))
          (ecef-test-xdotool "mousemove" "--sync" rx ry "click" "1")
          (let ((unfocused (ecef-test-await (not (buffer-local-value 'ecef--insert buf)) 5)))
            (ecef-test-report "click-other-window-unfocuses" unfocused
                             (format "insert=%S sel-buf=%S"
                                     (buffer-local-value 'ecef--insert buf)
                                     (buffer-name (window-buffer (selected-window)))))))))))
