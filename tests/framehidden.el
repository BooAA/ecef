;;; framehidden.el --- pages in an iconified frame are reported hidden  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;
;; The view's X window stays mapped when its Emacs frame is iconified, so
;; ecef-host watches the frame's WM_STATE / _NET_WM_STATE and reports
;; the page hidden meanwhile (document.visibilityState), combined with the
;; explicit show/hide from Lisp.  No window manager is needed: the test
;; sets _NET_WM_STATE_HIDDEN and WM_STATE on the frame's outer window itself.

(require 'ecef-test-lib)

(defmacro fh-state (id)
  "Return `document.visibilityState' for view ID."
  `(ecef-test-js ,id "document.visibilityState" 0))

(ecef-test-deftest
  (delete-other-windows)
  (let* ((buf (ecef-test-open "data:text/html,<title>fh</title><body>frame hidden test</body>" 25))
         (id (buffer-local-value 'ecef--id buf))
         (xid (buffer-local-value 'ecef--xid buf))
         (outer (format "0x%x" (ecef-test-frame-outer-xid)))
         s)
    (ecef-test-await-geom xid (selected-window) 8)
    (ecef-test-await (equal (setq s (fh-state id)) "visible") 5)
    (ecef-test-report "framehidden-visible-initially" (equal s "visible") (format "%S" s))

    (ecef-test-run-proc "xprop" "-id" outer "-f" "_NET_WM_STATE" "32a"
                       "-set" "_NET_WM_STATE" "_NET_WM_STATE_HIDDEN")
    (ecef-test-await (equal (setq s (fh-state id)) "hidden") 5)
    (ecef-test-report "framehidden-hidden-when-iconified" (equal s "hidden") (format "%S" s))

    (ecef-test-run-proc "xprop" "-id" outer "-remove" "_NET_WM_STATE")
    (ecef-test-await (equal (setq s (fh-state id)) "visible") 5)
    (ecef-test-report "framehidden-visible-when-restored" (equal s "visible") (format "%S" s))

    ;; Hidden from Lisp: restoring the frame must not show it.
    (ecef--send id ecef--cmd-set-visible '(:visible :false))
    (ecef-test-await (equal (fh-state id) "hidden") 5)
    (ecef-test-run-proc "xprop" "-id" outer "-f" "_NET_WM_STATE" "32a"
                       "-set" "_NET_WM_STATE" "_NET_WM_STATE_HIDDEN")
    (ecef-test-run-proc "xprop" "-id" outer "-remove" "_NET_WM_STATE")
    (ecef-test-await-unmapped xid 5)
    (setq s (fh-state id))
    (ecef-test-report "framehidden-lisp-hide-kept" (equal s "hidden") (format "%S" s))

    (ecef--send id ecef--cmd-set-visible '(:visible t))
    (ecef-test-await (equal (setq s (fh-state id)) "visible") 5)
    (ecef-test-report "framehidden-lisp-show" (equal s "visible") (format "%S" s))

    ;; Per-property cache: WM_STATE IconicState (3) + _NET_WM_STATE_HIDDEN
    ;; stay independent when only one atom changes or is deleted, and
    ;; unrelated atoms do not perturb the cached state.
    (let ((py (concat
               "import ctypes, sys; x = ctypes.CDLL('libX11.so.6'); "
               "x.XOpenDisplay.restype = ctypes.c_void_p; "
               "x.XInternAtom.restype = ctypes.c_ulong; "
               "d = x.XOpenDisplay(None); "
               "a = x.XInternAtom(d, b'WM_STATE', 0); "
               "arr = (ctypes.c_long * 2)(int(sys.argv[2]), 0); "
               "x.XChangeProperty(d, ctypes.c_ulong(int(sys.argv[1], 0)), "
               "a, a, 32, 0, arr, 2); x.XSync(d, 0)")))
      (ecef-test-run-proc "python3" "-c" py outer "3")
      (ecef-test-run-proc "xprop" "-id" outer "-f" "_NET_WM_STATE" "32a"
                         "-set" "_NET_WM_STATE" "_NET_WM_STATE_HIDDEN")
      (ecef-test-await (equal (setq s (fh-state id)) "hidden") 5)
      (ecef-test-run-proc "xprop" "-id" outer "-remove" "_NET_WM_STATE")
      (ecef-test-run-proc "xprop" "-id" outer "-f" "_ECEF_TEST_NOISE" "32c"
                         "-set" "_ECEF_TEST_NOISE" "1")
      (ecef-test-sleep 0.2)
      (setq s (fh-state id))
      (ecef-test-report "framehidden-wm-iconic-kept-on-net-delete"
                        (equal s "hidden") (format "%S" s))

      (ecef-test-run-proc "python3" "-c" py outer "1")
      (ecef-test-await (equal (setq s (fh-state id)) "visible") 5)
      (ecef-test-report "framehidden-wm-normal-restores"
                        (equal s "visible") (format "%S" s))

      (ecef-test-run-proc "xprop" "-id" outer "-f" "_NET_WM_STATE" "32a"
                         "-set" "_NET_WM_STATE" "_NET_WM_STATE_HIDDEN")
      (ecef-test-await (equal (setq s (fh-state id)) "hidden") 5)
      (ecef-test-run-proc "python3" "-c" py outer "1")
      (ecef-test-sleep 0.2)
      (setq s (fh-state id))
      (ecef-test-report "framehidden-net-hidden-kept-on-wm-normal"
                        (equal s "hidden") (format "%S" s))

      (ecef-test-run-proc "xprop" "-id" outer "-remove" "_NET_WM_STATE")
      (ecef-test-run-proc "xprop" "-id" outer "-remove" "_ECEF_TEST_NOISE")
      (ecef-test-await (equal (setq s (fh-state id)) "visible") 5)
      (ecef-test-report "framehidden-final-visible"
                        (equal s "visible") (format "%S" s))

      ;; Default freeze delay is 300000 ms (5 min): a hidden silent tab must NOT
      ;; freeze within 6 s (catching any regression back to 5000 ms).
      (ecef-test-js id "window.__fhFreezeCount=0;document.addEventListener('freeze',function(){window.__fhFreezeCount++;});1" 0)
      (ecef-test-run-proc "xprop" "-id" outer "-f" "_NET_WM_STATE" "32a"
                         "-set" "_NET_WM_STATE" "_NET_WM_STATE_HIDDEN")
      (ecef-test-await (equal (setq s (fh-state id)) "hidden") 5)
      (ecef-test-sleep 6.0)
      (let ((fc (ecef-test-js id "window.__fhFreezeCount" 0))
            (vis2 (fh-state id)))
        (ecef-test-report "framehidden-silent-not-frozen-before-delay"
                          (and (equal vis2 "hidden") (eql fc 0))
                          (format "vis=%S freezeCount=%S" vis2 fc)))
      (ecef-test-run-proc "xprop" "-id" outer "-remove" "_NET_WM_STATE")
      (ecef-test-await (equal (fh-state id) "visible") 5))))

;;; framehidden.el ends here
