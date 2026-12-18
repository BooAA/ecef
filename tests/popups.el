;;; popups.el --- window.open and target=_blank popup/new-window tests -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ecef-test-lib)

(defvar exwm--id)

(defvar ecef-test-pop-dir
  (file-name-as-directory (expand-file-name "popups" ecef-test-out-dir)))
(make-directory ecef-test-pop-dir t)

(with-temp-file (expand-file-name "child1.html" ecef-test-pop-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>Popup Child 1</title></head>"
          "<body><h1>Child 1</h1></body></html>"))

(with-temp-file (expand-file-name "child2.html" ecef-test-pop-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>Popup Child 2</title></head>"
          "<body><h1>Child 2</h1></body></html>"))

(with-temp-file (expand-file-name "child3.html" ecef-test-pop-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>Popup Child 3</title></head>"
          "<body><h1>Child 3 (Background)</h1></body></html>"))

(with-temp-file (expand-file-name "child4.html" ecef-test-pop-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>Popup Child 4</title></head>"
          "<body><h1>Child 4 (Dialog)</h1></body></html>"))

(with-temp-file (expand-file-name "autoclose.html" ecef-test-pop-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>SSO Popup</title></head>"
          "<body><h1>Auth Done</h1><script>setTimeout(function(){ window.close(); }, 250);</script></body></html>"))

(with-temp-file (expand-file-name "index.html" ecef-test-pop-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>Popup Opener</title></head>
<body style='margin:0'>
<button id='openbtn' style='position:fixed;top:0;left:0;width:100vw;height:20vh;font-size:20px'
        onclick=\"window.open('/child1.html', '_blank')\">Open Window</button>
<a id='blanklink' href='/child2.html' target='_blank'
   style='position:fixed;top:20vh;left:0;width:100vw;height:20vh;display:block;font-size:20px;background:#eef'>Blank Link</a>
<a id='bglink' href='/child3.html'
   style='position:fixed;top:40vh;left:0;width:100vw;height:20vh;display:block;font-size:20px;background:#efe'>Background Link</a>
<button id='dlgbtn' style='position:fixed;top:60vh;left:0;width:100vw;height:20vh;font-size:20px;background:#fee'
        onclick=\"window.open('/child4.html', '_blank', 'width=400,height=300')\">Dialog Popup</button>
<button id='closebtn' style='position:fixed;top:80vh;left:0;width:100vw;height:20vh;font-size:20px;background:#ffe'
        onclick=\"window.open('/autoclose.html', '_blank')\">SSO AutoClose</button>
</body></html>"))

(defun ecef-test-pop--resolve-child (child-id)
  "Return the live paired buffer for CHILD-ID, or nil if still pairing."
  (let ((b (and child-id (gethash child-id ecef--views))))
    (and (buffer-live-p b)
         (or (not (buffer-local-value 'ecef--toplevel b))
             (with-current-buffer b
               (and (derived-mode-p 'exwm-mode)
                    (bound-and-true-p ecef-page-mode)
                    (integerp (bound-and-true-p exwm--id)))))
         b)))

(iter-defun ecef-test-pop--await-child (since &optional timeout)
  "Yield until `ECEF_EVT_NEW_VIEW' since SINCE pairs with a live child buffer.
Returns (EV CHILD-ID CHILD-BUF)."
  (let* ((to (or timeout 10))
         (ev (ecef-test-await (ecef-test-find-event ecef--evt-new-view since) to))
         (cid (and ev (nth 2 ev)))
         (cbuf (and cid (ecef-test-await (ecef-test-pop--resolve-child cid) to))))
    (list ev cid (or cbuf (and cid (gethash cid ecef--views))))))

(iter-defun ecef-test-pop--kill-child (child-id &optional child-buf)
  "Kill the live view buffer for CHILD-ID (or CHILD-BUF) and await removal."
  (let ((cur (or (and child-id (gethash child-id ecef--views)) child-buf)))
    (when (buffer-live-p cur)
      (with-current-buffer cur
        (ecef-close)))
    (when cur
      (ecef-test-await (not (buffer-live-p cur)) 5)))
  (when child-id
    (ecef-test-await (null (gethash child-id ecef--views)) 5)))

(iter-defun ecef-test-pop--prepare-opener (buf &optional keep-splits)
  "Switch to opener BUF, await placement/JS readiness, and return (ax ay w h).
When KEEP-SPLITS is nil, delete other windows first."
  (switch-to-buffer buf)
  (unless keep-splits
    (delete-other-windows))
  (let* ((vid (buffer-local-value 'ecef--id buf))
         (xid (with-current-buffer buf
                (or (and ecef--toplevel (bound-and-true-p exwm--id))
                    ecef--xid))))
    (ecef-test-await
     (and (eq (window-buffer (selected-window)) buf)
          (buffer-local-value 'ecef--shown buf)
          (ecef-test-geom-ok xid (selected-window))
          (let ((info (ecef-test-x-info xid)))
            (and (integerp (plist-get info :abs-x))
                 (integerp (plist-get info :abs-y)))))
     8)
    (ecef-test-await (eql (ecef-test-js vid "1" 1 5) 1) 5)
    (ecef-test-await (eq (ecef-test-js vid "document.visibilityState === 'visible'" 0 5) t) 5)
    (let ((info (ecef-test-x-info xid)))
      (list (plist-get info :abs-x)
            (plist-get info :abs-y)
            (plist-get info :w)
            (plist-get info :h)))))

(ecef-test-deftest
  (let* ((srv (ecef-test-http-start ecef-test-pop-dir))
         (url (format "http://127.0.0.1:%d/index.html" (cdr srv)))
         (buf (ecef-test-open url 25)))

    ;; 1. Click button calling window.open('/child1.html', '_blank')
    (pcase-let* ((`(,ax ,ay ,w ,h) (iter-yield-from (ecef-test-pop--prepare-opener buf)))
                 (t0 (float-time))
                 (n0 (hash-table-count ecef--views)))
      (ecef-test-xdotool "mousemove" "--sync"
                        (number-to-string (+ ax (/ w 2)))
                        (number-to-string (+ ay (/ h 10)))
                        "click" "1")
      (pcase-let* ((`(,ev ,child-id ,child-buf)
                    (iter-yield-from (ecef-test-pop--await-child t0 10))))
        (ecef-test-report "popup-window-open-event"
                         (and ev (>= child-id #x80000000) (buffer-live-p child-buf)
                              (> (hash-table-count ecef--views) n0))
                         (format "id=0x%x buf=%S" (or child-id 0) child-buf))
        (when (buffer-live-p child-buf)
          (let ((loaded (ecef-test-await
                         (equal (buffer-local-value 'ecef--title child-buf) "Popup Child 1")
                         10)))
            (ecef-test-report "popup-window-open-loads" loaded
                             (format "title=%S url=%S"
                                     (buffer-local-value 'ecef--title child-buf)
                                     (buffer-local-value 'ecef--url child-buf)))))
        (iter-yield-from (ecef-test-pop--kill-child child-id child-buf))))

    ;; 2. Return to opener buffer and click <a target="_blank">
    (pcase-let* ((`(,ax ,ay ,w ,h) (iter-yield-from (ecef-test-pop--prepare-opener buf)))
                 (t1 (float-time)))
      (ecef-test-xdotool "mousemove" "--sync"
                        (number-to-string (+ ax (/ w 2)))
                        (number-to-string (+ ay (/ (* h 3) 10)))
                        "click" "1")
      (pcase-let* ((`(,ev ,child-id ,child-buf)
                    (iter-yield-from (ecef-test-pop--await-child t1 10))))
        (ecef-test-report "popup-target-blank-event"
                         (and ev (>= child-id #x80000000) (buffer-live-p child-buf))
                         (format "id=0x%x buf=%S" (or child-id 0) child-buf))
        (when (buffer-live-p child-buf)
          (let ((loaded (ecef-test-await
                         (equal (buffer-local-value 'ecef--title child-buf) "Popup Child 2")
                         10)))
            (ecef-test-report "popup-target-blank-loads" loaded
                             (format "title=%S" (buffer-local-value 'ecef--title child-buf)))))
        (iter-yield-from (ecef-test-pop--kill-child child-id child-buf))))

    ;; 3. Middle-click link -> new_background_tab keeps opener active & hidden until switched
    (pcase-let* ((`(,ax ,ay ,w ,h) (iter-yield-from (ecef-test-pop--prepare-opener buf)))
                 (t2 (float-time)))
      (ecef-test-xdotool "mousemove" "--sync"
                        (number-to-string (+ ax (/ w 2)))
                        (number-to-string (+ ay (/ (* h 5) 10)))
                        "click" "2")
      (pcase-let* ((`(,ev ,child-id ,child-buf)
                    (iter-yield-from (ecef-test-pop--await-child t2 10)))
                   (disp (and ev (plist-get (nth 4 ev) :disposition))))
        (ecef-test-report "popup-background-tab-keeps-focus"
                         (and ev (equal disp "new_background_tab")
                              (buffer-live-p child-buf)
                              (eq (window-buffer (selected-window)) buf)
                              (buffer-local-value 'ecef--shown buf)
                              (not (buffer-local-value 'ecef--shown child-buf)))
                         (format "disp=%S cur=%S opener-shown=%S child-shown=%S"
                                 disp (window-buffer (selected-window))
                                 (buffer-local-value 'ecef--shown buf)
                                 (and (buffer-live-p child-buf)
                                      (buffer-local-value 'ecef--shown child-buf))))
        (when (buffer-live-p child-buf)
          (let ((loaded (ecef-test-await
                         (equal (buffer-local-value 'ecef--title child-buf) "Popup Child 3")
                         10)))
            (ecef-test-report "popup-background-tab-loads-hidden"
                             (and loaded
                                  (eq (window-buffer (selected-window)) buf)
                                  (buffer-local-value 'ecef--shown buf)
                                  (not (buffer-local-value 'ecef--shown child-buf)))
                             (format "title=%S cur=%S shown=%S"
                                     (buffer-local-value 'ecef--title child-buf)
                                     (window-buffer (selected-window))
                                     (buffer-local-value 'ecef--shown child-buf))))
          ;; Verify `ecef--shown' transitions t/nil cleanly on buffer switch and switch-back.
          (switch-to-buffer child-buf)
          (let ((to-child (ecef-test-await
                           (and (eq (window-buffer (selected-window)) child-buf)
                                (buffer-local-value 'ecef--shown child-buf)
                                (not (buffer-local-value 'ecef--shown buf)))
                           5)))
            (switch-to-buffer buf)
            (let ((to-opener (ecef-test-await
                              (and (eq (window-buffer (selected-window)) buf)
                                   (buffer-local-value 'ecef--shown buf)
                                   (not (buffer-local-value 'ecef--shown child-buf)))
                              5)))
              (ecef-test-report "popup-shown-transitions"
                               (and to-child to-opener)
                               (format "to-child=%S to-opener=%S" to-child to-opener)))))
        (iter-yield-from (ecef-test-pop--kill-child child-id child-buf))))

    ;; 4. Dialog popup -> display-buffer opens in another window without replacing opener
    (pcase-let* ((`(,ax ,ay ,w ,h) (iter-yield-from (ecef-test-pop--prepare-opener buf)))
                 (t3 (float-time)))
      (ecef-test-xdotool "mousemove" "--sync"
                        (number-to-string (+ ax (/ w 2)))
                        (number-to-string (+ ay (/ (* h 7) 10)))
                        "click" "1")
      (pcase-let* ((`(,ev ,child-id ,child-buf)
                    (iter-yield-from (ecef-test-pop--await-child t3 10)))
                   (disp (and ev (plist-get (nth 4 ev) :disposition)))
                   (opener-win (get-buffer-window buf 'visible))
                   (child-win (and (buffer-live-p child-buf)
                                   (get-buffer-window child-buf 'visible))))
        (ecef-test-report "popup-dialog-does-not-replace-opener"
                         (and ev (equal disp "new_dialog")
                              (buffer-live-p child-buf)
                              (window-live-p opener-win)
                              (window-live-p child-win)
                              (not (eq opener-win child-win)))
                         (format "disp=%S opener-win=%S child-win=%S"
                                 disp opener-win child-win))
        (when (buffer-live-p child-buf)
          (let ((loaded (ecef-test-await
                         (equal (buffer-local-value 'ecef--title child-buf) "Popup Child 4")
                         10)))
            (ecef-test-report "popup-dialog-loads" loaded
                             (format "title=%S" (buffer-local-value 'ecef--title child-buf)))))
        (iter-yield-from (ecef-test-pop--kill-child child-id child-buf))
        (delete-other-windows)))

    ;; 5. Popup calling window.close() emits ECEF_EVT_CLOSE_REQUESTED,
    ;;    kills its buffer cleanly, and restores the opener window.
    (pcase-let* ((`(,ax ,ay ,w ,h) (iter-yield-from (ecef-test-pop--prepare-opener buf)))
                 (t4 (float-time)))
      (ecef-test-xdotool "mousemove" "--sync"
                        (number-to-string (+ ax (/ w 2)))
                        (number-to-string (+ ay (/ (* h 9) 10)))
                        "click" "1")
      (let* ((ev (ecef-test-await (ecef-test-find-event ecef--evt-new-view t4) 10))
             (child-id (and ev (nth 2 ev)))
             (close-ev (and child-id
                            (ecef-test-await
                             (ecef-test-find-event ecef--evt-close-requested t4 child-id)
                             10)))
             (gone (and child-id
                        (ecef-test-await (null (gethash child-id ecef--views)) 6)))
             (restored (ecef-test-await
                        (and (eq (window-buffer (selected-window)) buf)
                             (buffer-local-value 'ecef--shown buf))
                        6)))
        (ecef-test-report "popup-window-close-restores-opener"
                         (and ev close-ev gone restored)
                         (format "id=0x%x close-ev=%S gone=%S cur=%S shown=%S"
                                 (or child-id 0) (not (null close-ev))
                                 gone (window-buffer (selected-window))
                                 (buffer-local-value 'ecef--shown buf)))))))
