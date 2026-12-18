;;; dialogs.el --- JS alert, confirm, prompt, and beforeunload dialog tests -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ecef-test-lib)

(defvar ecef-test-dlg-dir
  (file-name-as-directory (expand-file-name "dialogs" ecef-test-out-dir)))
(make-directory ecef-test-dlg-dir t)

(with-temp-file (expand-file-name "index.html" ecef-test-dlg-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>Dialogs Test</title></head>
<body><button id='b' style='width:200px;height:100px'>Activate</button>
<p><input id='dt' type='date' value='2026-01-01' style='width:200px;height:40px'></p>
<p><select id='dup-sel' style='width:200px;height:40px'>
  <option value='same'>First Same</option>
  <option value='same'>Second Same</option>
</select></p>
<script>
window.doAlert = function() {
  window.__res = 'pending';
  setTimeout(function() { alert('Hello from alert'); window.__res = 'alert-done'; }, 10);
};
window.doConfirm = function() {
  window.__res = 'pending';
  setTimeout(function() { window.__res = 'confirm:' + confirm('Proceed?'); }, 10);
};
window.doPrompt = function() {
  window.__res = 'pending';
  setTimeout(function() { window.__res = 'prompt:' + prompt('Name?', 'default-val'); }, 10);
};
window.armBeforeUnload = function() {
  window.addEventListener('beforeunload', function(e) { e.preventDefault(); e.returnValue = ''; });
};
</script></body></html>"))

(with-temp-file (expand-file-name "next.html" ecef-test-dlg-dir)
  (insert "<!doctype html><html><head><title>Left Page</title></head><body>Left</body></html>"))

(defvar ecef-test--dlg-yn-ans t)
(defvar ecef-test--dlg-yn-quit nil)
(defvar ecef-test--dlg-rs-ans "Alice")
(defvar ecef-test--dlg-rs-quit nil)
(defvar ecef-test--dlg-yesno-ans t)
(defvar ecef-test--dlg-yesno-called nil)
(defvar ecef-test--dlg-cr-ans nil)
(defvar ecef-test--dlg-alert-prompt nil)

(advice-add 'read-from-minibuffer :around
            (lambda (orig prompt &rest args)
              (if (and (stringp prompt) (string-prefix-p "Page says: " prompt))
                  (progn
                    (setq ecef-test--dlg-alert-prompt prompt)
                    "")
                (apply orig prompt args))))

(advice-add 'y-or-n-p :override
            (lambda (_p) (if ecef-test--dlg-yn-quit (signal 'quit nil) ecef-test--dlg-yn-ans)))
(advice-add 'read-string :override
            (lambda (_p &optional _init &rest _)
              (if ecef-test--dlg-rs-quit (signal 'quit nil) ecef-test--dlg-rs-ans)))
(advice-add 'yes-or-no-p :override
            (lambda (_p) (setq ecef-test--dlg-yesno-called t) ecef-test--dlg-yesno-ans))
(advice-add 'completing-read :override
            (lambda (_p choices &rest _)
              (or ecef-test--dlg-cr-ans (caar choices))))

(ecef-test-deftest
  (let* ((srv (ecef-test-http-start ecef-test-dlg-dir))
         (url (format "http://127.0.0.1:%d/index.html" (cdr srv)))
         (next-url (format "http://127.0.0.1:%d/next.html" (cdr srv)))
         (buf (ecef-test-open url 25))
         (vid (buffer-local-value 'ecef--id buf))
         (xid (buffer-local-value 'ecef--xid buf)))

    ;; 1. alert() prompts in minibuffer and waits for dismissal before JS resumes
    (setq ecef-test--dlg-alert-prompt nil)
    (ecef-test-js vid "window.doAlert(); 1" 0)
    (let ((r (ecef-test-await
              (let ((v (ecef-test-js vid "window.__res" 0)))
                (and (equal v "alert-done") v))
              8)))
      (ecef-test-report "dialog-alert"
                       (and (equal r "alert-done")
                            (stringp ecef-test--dlg-alert-prompt)
                            (string-match-p "Hello from alert" ecef-test--dlg-alert-prompt))
                       (format "res=%S prompt=%S" r ecef-test--dlg-alert-prompt)))

    ;; 2. confirm() accept -> true
    (setq ecef-test--dlg-yn-ans t ecef-test--dlg-yn-quit nil)
    (ecef-test-js vid "window.doConfirm(); 1" 0)
    (let ((r (ecef-test-await
              (let ((v (ecef-test-js vid "window.__res" 0)))
                (and (stringp v) (not (equal v "pending")) v))
              8)))
      (ecef-test-report "dialog-confirm-accept" (equal r "confirm:true") (format "res=%S" r)))

    ;; 3. confirm() reject -> false
    (setq ecef-test--dlg-yn-ans nil ecef-test--dlg-yn-quit nil)
    (ecef-test-js vid "window.doConfirm(); 1" 0)
    (let ((r (ecef-test-await
              (let ((v (ecef-test-js vid "window.__res" 0)))
                (and (stringp v) (not (equal v "pending")) v))
              8)))
      (ecef-test-report "dialog-confirm-reject" (equal r "confirm:false") (format "res=%S" r)))

    ;; 4. prompt() accept -> returns entered string
    (setq ecef-test--dlg-rs-ans "Alice" ecef-test--dlg-rs-quit nil)
    (ecef-test-js vid "window.doPrompt(); 1" 0)
    (let ((r (ecef-test-await
              (let ((v (ecef-test-js vid "window.__res" 0)))
                (and (stringp v) (not (equal v "pending")) v))
              8)))
      (ecef-test-report "dialog-prompt-accept" (equal r "prompt:Alice") (format "res=%S" r)))

    ;; 5. prompt() quit -> rejected cleanly (returns null, does not hang)
    (setq ecef-test--dlg-rs-quit t)
    (ecef-test-js vid "window.doPrompt(); 1" 0)
    (let ((r (ecef-test-await
              (let ((v (ecef-test-js vid "window.__res" 0)))
                (and (stringp v) (not (equal v "pending")) v))
              8)))
      (ecef-test-report "dialog-prompt-quit-rejects" (equal r "prompt:null") (format "res=%S" r)))

    ;; 5b. HTML5 <input type="date"> picker opens and applies value
    (ecef-test-await-geom xid (selected-window) 6)
    (setq ecef-test--dlg-rs-ans "2026-12-25" ecef-test--dlg-rs-quit nil)
    (ecef-test-js vid "window.__dtChanged = false; document.getElementById('dt').addEventListener('change', function(){ window.__dtChanged = true; }); 1" 0)
    (let* ((rect (ecef-test-js vid "(function(){var r=document.getElementById('dt').getBoundingClientRect(); return [Math.round(r.left+r.width/2), Math.round(r.top+r.height/2)];})()" 0))
           (info (ecef-test-x-info xid))
           (cx (+ (or (plist-get info :abs-x) 0) (elt rect 0)))
           (cy (+ (or (plist-get info :abs-y) 0) (elt rect 1))))
      (ecef-test-xdotool "mousemove" "--sync" (number-to-string cx) (number-to-string cy) "click" "1"))
    (let ((dt-ok (ecef-test-await
                  (and (equal (ecef-test-js vid "document.getElementById('dt').value" 0) "2026-12-25")
                       (eq (ecef-test-js vid "window.__dtChanged" 0) t))
                  8)))
      (ecef-test-report "picker-datetime-date" (not (null dt-ok))
                       (format "val=%S changed=%S"
                               (ecef-test-js vid "document.getElementById('dt').value" 0)
                               (ecef-test-js vid "window.__dtChanged" 0))))

    ;; 5c. <select> with duplicate option values selects the chosen index
    (setq ecef-test--dlg-cr-ans "Second Same")
    (ecef-test-js vid "window.__selChanged = false; document.getElementById('dup-sel').addEventListener('change', function(){ window.__selChanged = true; }); 1" 0)
    (let* ((rect (ecef-test-js vid "(function(){var r=document.getElementById('dup-sel').getBoundingClientRect(); return [Math.round(r.left+r.width/2), Math.round(r.top+r.height/2)];})()" 0))
           (info (ecef-test-x-info xid))
           (cx (+ (or (plist-get info :abs-x) 0) (elt rect 0)))
           (cy (+ (or (plist-get info :abs-y) 0) (elt rect 1))))
      (ecef-test-xdotool "mousemove" "--sync" (number-to-string cx) (number-to-string cy) "click" "1"))
    (let ((sel-ok (ecef-test-await
                   (and (eql (ecef-test-js vid "document.getElementById('dup-sel').selectedIndex" 0) 1)
                        (eq (ecef-test-js vid "window.__selChanged" 0) t))
                   8)))
      (ecef-test-report "picker-select-duplicate-values" (not (null sel-ok))
                       (format "idx=%S changed=%S"
                               (ecef-test-js vid "document.getElementById('dup-sel').selectedIndex" 0)
                               (ecef-test-js vid "window.__selChanged" 0))))

    ;; 6. beforeunload dialog: arm handler, click page for user activation, navigate away
    (ecef-test-js vid "window.armBeforeUnload(); 1" 0)
    (let ((ctr (ecef-test-view-center xid)))
      (ecef-test-xdotool "mousemove" "--sync"
                        (number-to-string (car ctr)) (number-to-string (cdr ctr))
                        "click" "1")
      (ecef-test-sleep 0.25))
    (setq ecef-test--dlg-yesno-ans t ecef-test--dlg-yesno-called nil)
    (with-current-buffer buf (ecef-open next-url))
    (let ((left (ecef-test-await (equal (buffer-local-value 'ecef--title buf) "Left Page") 8)))
      (ecef-test-report "dialog-beforeunload-accept"
                       (and left ecef-test--dlg-yesno-called)
                       (format "left=%S yesno-called=%S title=%S"
                               left ecef-test--dlg-yesno-called
                               (buffer-local-value 'ecef--title buf))))

    ;; 7. Closing a buffer with an active beforeunload handler (`ecef-close')
    ;;    must NOT spawn an orphaned native Chromium X11 "Leave site?" dialog.
    (let* ((buf2 (ecef-test-open url 25))
           (vid2 (buffer-local-value 'ecef--id buf2))
           (xid2 (buffer-local-value 'ecef--xid buf2)))
      (switch-to-buffer buf2)
      (ecef-test-await-geom xid2 (selected-window) 6)
      (ecef-test-js vid2 "window.armBeforeUnload(); 1" 0)
      (let ((ctr (ecef-test-view-center xid2)))
        (ecef-test-xdotool "mousemove" "--sync"
                          (number-to-string (car ctr)) (number-to-string (cdr ctr))
                          "click" "1")
        (ecef-test-sleep 0.25))
      (with-current-buffer buf2 (ecef-close))
      (ecef-test-sleep 0.6)
      (let* ((tree (with-output-to-string
                     (call-process "xwininfo" nil standard-output nil "-root" "-tree")))
             (orphan (or (string-match-p "Leave site\\?" tree)
                         (string-match-p "chromium-browser" tree))))
        (ecef-test-report "dialog-beforeunload-close-no-orphan"
                         (and (not (buffer-live-p buf2))
                              (null (gethash vid2 ecef--views))
                              (null orphan))
                         (format "live=%S in-views=%S orphan=%S"
                                 (buffer-live-p buf2)
                                 (not (null (gethash vid2 ecef--views)))
                                 (not (null orphan))))))))
