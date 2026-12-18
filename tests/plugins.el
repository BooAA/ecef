;;; plugins.el --- hook hygiene at 0 views, quiet echo area, and hints/scripts  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;
;; Plugin and extension integration tests:
;; - No global window/frame hooks or timers installed at 0 views
;; - Hooks installed when a view exists and removed again when last view closes
;; - Routine events (page load, title/URL/progress updates, insert mode, C-g,
;;   background navigation) leave the echo area and *Messages* quiet
;; - User scripts/styles, URL expansion, title rename, and link hints click/cancel

(require 'ecef-test-lib)

(defvar ecef-test-plug-dir
  (file-name-as-directory (expand-file-name "plugins" ecef-test-out-dir)))
(make-directory ecef-test-plug-dir t)

(defvar ecef-test-plug-html (expand-file-name "plugins.html" ecef-test-plug-dir))
(with-temp-file ecef-test-plug-html
  (insert "<!doctype html><html><head><title>ECEF Plugins</title></head>
<body style='background:#ffffff;font-size:24px'>
<p><button id=b1 onclick=\"window.clicked='b1'\">one</button></p>
<p><button id=b2 onclick=\"window.clicked='b2'\">two</button></p>
<p><input id=q style='font-size:24px'></p>
</body></html>"))

(defun ecef-test-plug--window-hooks-p ()
  "Non-nil if any of ecef's global window/frame hooks is installed."
  (or (memq 'ecef--window-state-change window-state-change-functions)
      (memq 'ecef--on-frame-size-change window-size-change-functions)
      (memq 'ecef--delete-frame delete-frame-functions)
      (and (fboundp 'advice-member-p)
           (advice-member-p #'ecef--focus-change 'after-focus-change-function))))

(defun ecef-test-plug--messages ()
  "Return non-harness lines currently in `*Messages*'."
  (with-current-buffer "*Messages*"
    (cl-remove-if (lambda (l)
                    (or (string-empty-p l)
                        (string-prefix-p "[ecef-test" l)))
                  (split-string (buffer-string) "\n"))))

(ecef-test-deftest
  (delete-other-windows)
  ;; 1. Zero views: no global hooks, no placement timer, empty tables.
  (ecef-test-report "plugins-no-hooks-before-first-buffer"
                    (and (not (ecef-test-plug--window-hooks-p))
                         (null ecef--place-timer)
                         (= (hash-table-count ecef--views) 0)
                         (null ecef--buffers))
                    (format "hooks=%S timer=%S views=%d"
                            (ecef-test-plug--window-hooks-p) ecef--place-timer
                            (hash-table-count ecef--views)))

  (let* ((msgs0 (ecef-test-plug--messages))
         (_ (message nil))
         (buf (ecef-test-open (concat "file://" ecef-test-plug-html) 25))
         (vid (buffer-local-value 'ecef--id buf))
         (xid (buffer-local-value 'ecef--xid buf)))
    (ecef-test-await-geom xid (get-buffer-window buf) 8)
    (ecef-test-report "plugins-hooks-with-buffer" (ecef-test-plug--window-hooks-p))
    (ecef-test-await (equal (buffer-name buf) "*ecef: ECEF Plugins*") 5)
    (ecef-test-report "plugins-buffer-renamed"
                      (equal (buffer-name buf) "*ecef: ECEF Plugins*")
                      (buffer-name buf))
    (let ((new-msgs (nthcdr (length msgs0) (ecef-test-plug--messages))))
      (ecef-test-report "plugins-no-echo-for-routine-events"
                        (and (null (current-message)) (null new-msgs))
                        (format "echo=%S new=%S" (current-message) new-msgs)))

    ;; 2. Insert mode + C-g leave echo area & *Messages* quiet.
    (setq msgs0 (ecef-test-plug--messages))
    (message nil)
    (with-current-buffer buf (ecef-insert-mode))
    (ecef-test-await (buffer-local-value 'ecef--insert buf) 5)
    (ecef-test-xdotool "key" "ctrl+g")
    (ecef-test-await (not (buffer-local-value 'ecef--insert buf)) 5)
    (let ((new-msgs (nthcdr (length msgs0) (ecef-test-plug--messages))))
      (ecef-test-report "plugins-insert-and-cg-quiet"
                        (and (null (current-message)) (null new-msgs))
                        (format "echo=%S new=%S" (current-message) new-msgs)))

    ;; 3. Background navigation while another buffer is selected preserves echo area.
    (let ((notes (get-buffer-create "*ecef-test-notes*")))
      (set-window-buffer (split-window nil nil 'right) notes)
      (other-window 1)
      (message "user message")
      (with-current-buffer buf
        (ecef-open (concat "file://" ecef-test-plug-html "#sec")))
      (ecef-test-await (string-suffix-p "#sec" (or (buffer-local-value 'ecef--url buf) "")) 5)
      (ecef-test-report "plugins-nav-echo-preserved"
                        (equal (current-message) "user message")
                        (format "echo=%S" (current-message)))
      (delete-window)
      (kill-buffer notes))

    ;; 4. Shorter prefix rename regression + URL expansion.
    (with-current-buffer buf
      (ecef--rename-for-title "GitHub - foo/bar")
      (let ((longer (buffer-name buf)))
        (ecef--rename-for-title "GitHub")
        (let ((shorter (buffer-name buf)))
          (ecef-test-report "plugins-rename-shorter-prefix"
                            (and (equal longer "*ecef: GitHub - foo/bar*")
                                 (equal shorter "*ecef: GitHub*"))
                            (format "%S -> %S" longer shorter))))
      (ecef--rename-for-title "ECEF Plugins"))

    (let ((u1 (ecef--expand-url "localhost:8080"))
          (u2 (ecef--expand-url "localhost:8080/foo"))
          (u3 (ecef--expand-url "localhost"))
          (g1 (ecef--expand-url "g emacs qt"))
          (d1 (ecef--expand-url "ddg c++ & rust"))
          (w1 (ecef--expand-url "w Emacs"))
          (gh1 (ecef--expand-url "gh emacs ecef"))
          (p1 (ecef--expand-url "https://example.com/a?b=1"))
          (dom (ecef--expand-url "example.com"))
          (def (ecef--expand-url "plain search query")))
      (ecef-test-report "plugins-expand-url"
                        (and (equal u1 "https://localhost:8080")
                             (equal u2 "https://localhost:8080/foo")
                             (equal u3 "https://localhost")
                             (equal g1 "https://www.google.com/search?q=emacs+qt")
                             (equal d1 "https://duckduckgo.com/?q=c%2B%2B+%26+rust")
                             (equal w1 "https://en.wikipedia.org/w/index.php?search=Emacs")
                             (equal gh1 "https://github.com/search?q=emacs+ecef")
                             (equal p1 "https://example.com/a?b=1")
                             (equal dom "https://example.com")
                             (string-suffix-p "plain+search+query" def))
                        (format "u1=%S g=%S ddg=%S dom=%S def=%S" u1 g1 d1 dom def)))

    ;; 5. Link hints shown, clicked via xdotool, and C-g cancels cleanly.
    (switch-to-buffer buf)
    (ecef-test-await-geom xid (selected-window) 5)
    (with-current-buffer buf (ecef-hints))
    (let ((n (ecef-test-await
              (let ((v (ecef-test-js vid "document.querySelectorAll('div[style*=\"2147483647\"] > div').length" 1)))
                (and (numberp v) (> v 0) v))
              5)))
      (ecef-test-report "plugins-hints-shown" (equal n 3) (format "hints=%S" n)))
    (ecef-test-await ecef-hints--state 3)
    (let ((lbl (ecef-test-js
                vid
                "(function(){var r=document.getElementById('b2').getBoundingClientRect(),best='',bd=1e9;document.querySelectorAll('div[style*=\"2147483647\"] > div').forEach(function(h){var hr=h.getBoundingClientRect(),d=Math.hypot(hr.left-r.left,hr.top-r.top);if(d<bd){bd=d;best=h.textContent.trim().toLowerCase();}});return best;})()"
                1)))
      (ecef-test-xdotool "type" "--delay" "30" "--" lbl))
    (let ((c (ecef-test-await (equal (ecef-test-js vid "window.clicked || ''" 0) "b2") 5)))
      (ecef-test-report "plugins-hints-click" c
                        (format "clicked=%S" (ecef-test-js vid "window.clicked || ''" 0))))
    (ecef-test-report "plugins-hints-removed"
                      (equal (ecef-test-js vid "document.querySelectorAll('div[style*=\"2147483647\"] > div').length" 1) 0))

    (with-current-buffer buf (ecef-hints))
    (ecef-test-await (equal (ecef-test-js vid "document.querySelectorAll('div[style*=\"2147483647\"] > div').length" 1) 3) 5)
    (ecef-test-await ecef-hints--state 3)
    (ecef-test-xdotool "key" "ctrl+g")
    (ecef-test-report "plugins-hints-cancel"
                      (ecef-test-await
                       (equal (ecef-test-js vid "document.querySelectorAll('div[style*=\"2147483647\"] > div').length" 1) 0)
                       5))

    ;; 6. Killing last ecef buffer removes global hooks and clears state.
    (with-current-buffer buf (ecef-close))
    (ecef-test-await (and (not (ecef-test-plug--window-hooks-p))
                          (null ecef--place-timer)
                          (= (hash-table-count ecef--views) 0)
                          (null ecef--buffers))
                     5)
    (ecef-test-report "plugins-no-hooks-after-last-buffer"
                      (and (not (ecef-test-plug--window-hooks-p))
                           (null ecef--place-timer)
                           (= (hash-table-count ecef--views) 0)
                           (null ecef--buffers))
                      (format "hooks=%S timer=%S views=%d buffers=%S"
                              (ecef-test-plug--window-hooks-p) ecef--place-timer
                              (hash-table-count ecef--views) ecef--buffers))))

;;; plugins.el ends here
