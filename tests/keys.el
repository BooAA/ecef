;;; keys.el --- Page-mode keys, insert mode, C-g, M-x/C-x forwarding, no key leaks -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ecef-test-lib)

(defvar ecef-test-keys-dir
  (file-name-as-directory (expand-file-name "keys" ecef-test-out-dir)))
(make-directory ecef-test-keys-dir t)

(with-temp-file (expand-file-name "index.html" ecef-test-keys-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>Keys Test</title></head>
<body style='margin:0'>
<input id='inp' type='text' style='position:fixed;top:10px;left:10px;width:300px;height:40px;font-size:20px'>
<div style='height:4000px;background:linear-gradient(#eee,#99b)'>Tall page</div>
<script>
window.__keys = [];
window.addEventListener('keydown', function(e) {
  if (e.key.length === 1) window.__keys.push(e.key);
}, true);
document.getElementById('inp').focus();
</script></body></html>"))

(ecef-test-deftest
  (let* ((srv (ecef-test-http-start ecef-test-keys-dir))
         (url (format "http://127.0.0.1:%d/index.html" (cdr srv)))
         (buf (ecef-test-open url 25))
         (vid (buffer-local-value 'ecef--id buf))
         (xid (buffer-local-value 'ecef--xid buf)))

    (ecef-test-await-geom xid (selected-window) 8)
    (let* ((ctr (ecef-test-view-center xid))
           (cx (number-to-string (car ctr)))
           (cy (number-to-string (cdr ctr))))
      ;; Move pointer over the view while NOT in insert mode.
      (ecef-test-xdotool "mousemove" "--sync" cx cy)
      ;; Focus Emacs frame explicitly so X focus is on Emacs.
      (ecef-test-xdotool "windowfocus" "--sync" (number-to-string (ecef-test-frame-outer-xid)))
      (ecef-test-sleep 0.2)

      ;; 1. No key leaks outside insert mode (even with pointer over view!)
      (ecef-test-xdotool "type" "--delay" "30" "abc")
      (ecef-test-sleep 0.3)
      (let ((val (ecef-test-js vid "document.getElementById('inp').value"))
            (keys (ecef-test-js vid "window.__keys.join('')" 0)))
        (ecef-test-report "no-key-leak-outside-insert"
                         (and (equal val "") (equal keys ""))
                         (format "inp=%S keys=%S" val keys)))

      ;; 2. Page-mode keys: j (scroll down), k (scroll up), G (bottom), g g (top), y (copy url)
      (ecef-test-xdotool "key" "j" "j" "j")
      (let* ((y-prev nil)
             (y1 (ecef-test-await
                  (progn
                    (let ((y (ecef-test-js vid "Math.round(window.scrollY)")))
                      (prog1 (and (numberp y) (> y 0) (eql y y-prev) y)
                        (setq y-prev y))))
                  6)))
        (unless y1
          (setq y1 (ecef-test-js vid "Math.round(window.scrollY)")))
        (ecef-test-report "page-key-j-scrolls-down" (and (numberp y1) (> y1 0))
                         (format "scrollY=%S" y1))
        (ecef-test-xdotool "key" "k")
        (let ((y2 (ecef-test-await
                   (let ((y (ecef-test-js vid "Math.round(window.scrollY)")))
                     (and (numberp y) (numberp y1) (< y y1) y))
                   6)))
          (ecef-test-report "page-key-k-scrolls-up" (and (numberp y2) (< y2 (or y1 0)))
                           (format "before=%S after=%S" y1 y2))))

      (ecef-test-xdotool "key" "G")
      (let ((ybot (ecef-test-await
                   (let ((y (ecef-test-js vid "window.scrollY")))
                     (and (numberp y) (> y 1000) y))
                   6)))
        (ecef-test-report "page-key-G-bottom" (and (numberp ybot) (> ybot 1000))
                         (format "scrollY=%S" ybot)))

      (ecef-test-xdotool "key" "g" "g")
      (let ((ytop (ecef-test-await
                   (let ((y (ecef-test-js vid "window.scrollY")))
                     (and (numberp y) (= y 0) t))
                   6)))
        (ecef-test-report "page-key-gg-top" ytop
                         (format "scrollY=%S" (ecef-test-js vid "window.scrollY"))))

      (setq kill-ring nil)
      (ecef-test-xdotool "key" "y" "y")
      (let ((copied (ecef-test-await (car kill-ring) 4)))
        (ecef-test-report "page-key-yy-copies-url" (equal copied url)
                         (format "copied=%S want=%S" copied url)))

      ;; 3. Enter insert mode via 'i' -> typing reaches page input
      (ecef-test-xdotool "key" "i")
      (let ((in-ins (ecef-test-await (buffer-local-value 'ecef--insert buf) 4)))
        (ecef-test-report "insert-mode-enter" in-ins
                         (format "ecef--insert=%S xfocus=0x%x xid=0x%x"
                                 in-ins (ecef-test-x-focus) xid)))
      (ecef-test-js vid "document.getElementById('inp').focus(); 1")
      (ecef-test-sleep 0.15)
      (ecef-test-xdotool "type" "--delay" "30" "hello")
      (let ((typed (ecef-test-await
                    (let ((v (ecef-test-js vid "document.getElementById('inp').value")))
                      (and (equal v "hello") v))
                    6)))
        (ecef-test-report "insert-mode-receives-keys" (equal typed "hello")
                         (format "inp=%S" (ecef-test-js vid "document.getElementById('inp').value"))))

      ;; 4. C-g leaves insert mode & returns focus to Emacs (no 'g' leak to page)
      (ecef-test-xdotool "key" "ctrl+g")
      (let ((left (ecef-test-await (not (buffer-local-value 'ecef--insert buf)) 5)))
        (ecef-test-sleep 0.2)
        (let ((val-after (ecef-test-js vid "document.getElementById('inp').value")))
          (ecef-test-report "ctrl-g-leaves-insert"
                           (and left (equal val-after "hello"))
                           (format "left=%S inp=%S xfocus=0x%x"
                                   left val-after (ecef-test-x-focus)))))

      ;; 5. Typing after C-g does not leak to page
      (ecef-test-xdotool "type" "--delay" "30" "mmm")
      (ecef-test-sleep 0.25)
      (let ((val-noleak (ecef-test-js vid "document.getElementById('inp').value")))
        (ecef-test-report "no-leak-after-ctrl-g" (equal val-noleak "hello")
                         (format "inp=%S" val-noleak)))

      ;; 6. M-x forwarding from insert mode opens Emacs minibuffer
      (ecef-insert-mode)
      (ecef-test-sleep 0.2)
      (ecef-test-xdotool "key" "alt+x")
      (let ((mini (ecef-test-await (and (not (buffer-local-value 'ecef--insert buf))
                                       (> (minibuffer-depth) 0))
                                  5)))
        (ecef-test-report "forward-M-x" mini
                         (format "insert=%S minibuffer-depth=%d"
                                 (buffer-local-value 'ecef--insert buf)
                                 (minibuffer-depth)))
        ;; Abort minibuffer cleanly
        (when (> (minibuffer-depth) 0)
          (ecef-test-xdotool "key" "ctrl+g")
          (ecef-test-await (= (minibuffer-depth) 0) 4)))

      ;; 7. C-x forwarding from insert mode (C-x 2 splits window)
      (delete-other-windows)
      (ecef-insert-mode)
      (ecef-test-sleep 0.2)
      (ecef-test-xdotool "key" "ctrl+x")
      (ecef-test-sleep 0.15)
      (ecef-test-xdotool "key" "2")
      (let ((split-ok (ecef-test-await (and (not (buffer-local-value 'ecef--insert buf))
                                           (= (count-windows) 2))
                                      5)))
        (ecef-test-report "forward-C-x" split-ok
                         (format "insert=%S windows=%d"
                                 (buffer-local-value 'ecef--insert buf)
                                 (count-windows)))))))
