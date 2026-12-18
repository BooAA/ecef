;;; escape-modal.el --- Live test for Escape on WAI-ARIA modals in ecef -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ecef contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Verifies that plain Escape in insert mode is forwarded to the page
;; when an open WAI-ARIA modal dialog/menu is active, unfocuses once the
;; modal is dismissed, and that C-g always unfocuses immediately.

;;; Code:

(require 'ecef-test-lib)

(defvar ecef-test-esc-dir
  (file-name-as-directory (expand-file-name "escape-modal" ecef-test-out-dir)))
(make-directory ecef-test-esc-dir t)

(with-temp-file (expand-file-name "modal.html" ecef-test-esc-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>ARIA Modal</title></head>
<body>
  <button id='open-btn' onclick=\"document.getElementById('dlg').style.display='block'\">Open</button>
  <div id='dlg' role='dialog' aria-modal='true'
       style='display:block;position:fixed;inset:40px;background:#fff;border:2px solid #000;padding:16px'>
    <input id='dlg-inp' type='text' value=''>
  </div>
  <script>
    window.__escCount = 0;
    document.addEventListener('keydown', function(e) {
      if (e.key === 'Escape') {
        window.__escCount++;
        var d = document.getElementById('dlg');
        if (d.style.display !== 'none') d.style.display = 'none';
      }
    });
  </script>
</body></html>"))

(ecef-test-deftest
  (let* ((srv (ecef-test-http-start ecef-test-esc-dir))
         (url (format "http://127.0.0.1:%d/modal.html" (cdr srv)))
         (buf (ecef-test-open url 20))
         (vid (buffer-local-value 'ecef--id buf)))
    ;; 1. Enter insert mode while ARIA modal is open; Escape dismisses modal.
    (switch-to-buffer buf)
    (with-current-buffer buf (ecef-insert-mode))
    (ecef-test-await (buffer-local-value 'ecef--insert buf) 4)
    (ecef-test-js vid "document.getElementById('dlg-inp').focus(); 1" 0)
    (ecef-test-sleep 0.15)
    (ecef-test-xdotool "key" "Escape")
    (let ((dismissed (ecef-test-await
                      (equal (ecef-test-js vid "document.getElementById('dlg').style.display" 0)
                             "none")
                      5)))
      (let ((cnt (ecef-test-js vid "window.__escCount" 0))
            (still-ins (buffer-local-value 'ecef--insert buf)))
        (ecef-test-report "escape-dismisses-aria-modal"
                         (and dismissed (eql cnt 1) still-ins)
                         (format "dismissed=%S escCount=%S still-ins=%S"
                                 dismissed cnt still-ins))))

    ;; 2. Second Escape (no modal open) exits insert mode back to Emacs.
    (ecef-test-sleep 0.15)
    (ecef-test-xdotool "key" "Escape")
    (let ((left (ecef-test-await (not (buffer-local-value 'ecef--insert buf)) 5)))
      (ecef-test-report "escape-unfocuses-after-modal"
                       left
                       (format "left=%S" left)))

    ;; 3. Re-open modal, enter insert mode, C-g always exits insert mode immediately.
    (ecef-test-js vid "document.getElementById('dlg').style.display='block'; 1" 0)
    (with-current-buffer buf (ecef-insert-mode))
    (ecef-test-await (buffer-local-value 'ecef--insert buf) 4)
    (ecef-test-sleep 0.15)
    (ecef-test-xdotool "key" "ctrl+g")
    (let ((left-cg (ecef-test-await (not (buffer-local-value 'ecef--insert buf)) 5))
          (dlg-still (ecef-test-js vid "document.getElementById('dlg').style.display" 0)))
      (ecef-test-report "ctrl-g-unfocuses-during-modal"
                       (and left-cg (equal dlg-still "block"))
                       (format "left=%S dlg=%S" left-cg dlg-still)))

    (kill-buffer buf)))

(provide 'escape-modal)
;;; escape-modal.el ends here
