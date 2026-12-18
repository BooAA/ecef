;;; search-submit.el --- search submission and new-window opening tests -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;
;; Regression tests for search boxes and user-initiated new windows:
;; - Bilibili-style form submit calling preventDefault() + window.open()
;;   on Enter, reached via link hints (f) and via mouse click
;; - window.open() from mouse click and hint click on a search button/icon
;; - window.open() from keydown Enter listener
;; - keypress / keyup Enter listeners (key='Enter', keyCode=13, which=13)
;; - <form target="_blank"> submit on Enter (via hint and via click)
;; - Unsolicited window.open() without user gesture (must be blocked)

(require 'ecef-test-lib)

(defvar exwm--id)

(defvar ecef-test-ss-dir
  (file-name-as-directory (expand-file-name "search-submit" ecef-test-out-dir)))
(make-directory ecef-test-ss-dir t)

(with-temp-file (expand-file-name "result.html" ecef-test-ss-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>Search Result</title></head>
<body><h1 id=res>Search Result</h1>
<script>document.getElementById('res').textContent = location.search;</script>
</body></html>"))

(with-temp-file (expand-file-name "search.html" ecef-test-ss-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>Search Fixtures</title></head>
<body style='margin:20px;font-size:16px'>
  <form id=bili-form style='margin-bottom:16px'>
    <input id=bili-inp type=text placeholder='bili search' style='width:220px;height:28px'>
    <button id=bili-btn type=button style='height:32px'>Search</button>
  </form>
  <div style='margin-bottom:16px'>
    <input id=kd-inp type=text placeholder='keydown open' style='width:220px;height:28px'>
  </div>
  <div style='margin-bottom:16px'>
    <input id=kp-inp type=text placeholder='keypress/keyup' style='width:220px;height:28px'>
  </div>
  <form id=blank-form target='_blank' action='result.html' method='get' style='margin-bottom:16px'>
    <input id=blank-inp name='q' type=text placeholder='target blank form' style='width:220px;height:28px'>
  </form>
  <script>
    window.kpFired = null;
    window.kuFired = null;
    window.unsolicitedTried = false;
    window.__consoleErrors = [];
    window.addEventListener('error', function(e){ window.__consoleErrors.push(String(e.message || e)); });
    setTimeout(function () {
      window.unsolicitedTried = true;
      window.open('result.html?src=unsolicited');
    }, 100);
    var biliForm = document.getElementById('bili-form');
    var biliInp = document.getElementById('bili-inp');
    var biliBtn = document.getElementById('bili-btn');
    biliForm.addEventListener('submit', function (e) {
      e.preventDefault();
      window.open('result.html?src=bili-submit&q=' + encodeURIComponent(biliInp.value));
    });
    biliBtn.addEventListener('click', function () {
      window.open('result.html?src=bili-click&q=' + encodeURIComponent(biliInp.value));
    });
    document.getElementById('kd-inp').addEventListener('keydown', function (e) {
      if (e.key === 'Enter' && e.keyCode === 13 && e.which === 13) {
        e.preventDefault();
        window.open('result.html?src=keydown&q=' + encodeURIComponent(this.value));
      }
    });
    var kpInp = document.getElementById('kp-inp');
    kpInp.addEventListener('keypress', function (e) {
      if (e.key === 'Enter' && e.keyCode === 13 && e.which === 13) {
        window.kpFired = this.value;
      }
    });
    kpInp.addEventListener('keyup', function (e) {
      if (e.key === 'Enter' && e.keyCode === 13 && e.which === 13) {
        window.kuFired = this.value;
      }
    });
  </script>
</body></html>"))

(iter-defun ecef-test-ss--click-selector (buf vid selector)
  "Click center of element matching SELECTOR in BUF/VID via xdotool."
  (let* ((xid (buffer-local-value 'ecef--xid buf))
         (info (ecef-test-x-info xid))
         (ax (or (plist-get info :abs-x) 0))
         (ay (or (plist-get info :abs-y) 0))
         (dpr (let ((d (ecef-test-js vid "window.devicePixelRatio" 0)))
                (if (numberp d) d 1.0)))
         (pt (ecef-test-js
              vid
              (format "(function(){var r=document.querySelector(%S).getBoundingClientRect();return [r.left+r.width/2,r.top+r.height/2];})()" selector)
              0)))
    (ecef-test-xdotool "mousemove" "--sync"
                      (number-to-string (+ ax (round (* dpr (nth 0 pt)))))
                      (number-to-string (+ ay (round (* dpr (nth 1 pt)))))
                      "click" "1")))

(iter-defun ecef-test-ss--hint-for (buf vid selector)
  "Activate link hint for SELECTOR in BUF/VID."
  (with-current-buffer buf
    (when ecef--insert (ecef--set-buffer-focus buf nil)))
  (ecef-test-await (not (buffer-local-value 'ecef--insert buf)) 3)
  (ecef-test-xdotool "key" "--delay" "50" "f")
  (ecef-test-await
   (let ((n (ecef-test-js vid "document.querySelectorAll('div[style*=\"2147483647\"] > div').length" 1)))
     (and (numberp n) (> n 0)))
   5)
  (let ((label (ecef-test-js
                vid
                (format "(function(){
  var el = document.querySelector(%S);
  var er = el ? el.getBoundingClientRect() : null;
  if (!er) return '';
  var best = '', bestD = 1e9;
  document.querySelectorAll('div[style*=\"2147483647\"] > div').forEach(function(l) {
    var r = l.getBoundingClientRect();
    var d = Math.hypot(r.left - er.left, r.top - er.top);
    if (d < bestD) { bestD = d; best = l.textContent.trim(); }
  });
  return best.toLowerCase();
})()" selector)
                1)))
    (ecef-test-log "hint for %s -> %S" selector label)
    (ecef-test-xdotool "type" "--delay" "50" "--" label)
    (ecef-test-await (null ecef-hints--state) 5)))

(defun ecef-test-ss--paired-p (buf)
  "Return non-nil when BUF is a live, paired `ecef' view buffer."
  (and (buffer-live-p buf)
       (buffer-local-value 'ecef--id buf)
       (or (not (buffer-local-value 'ecef--toplevel buf))
           (with-current-buffer buf
             (and (derived-mode-p 'exwm-mode)
                  (bound-and-true-p ecef-page-mode)
                  (integerp (bound-and-true-p exwm--id)))))))

(defun ecef-test-ss--view-xid (buf)
  "Return active X11 window ID for BUF in either reparent or EXWM mode."
  (with-current-buffer buf
    (or (and ecef--toplevel (bound-and-true-p exwm--id))
        ecef--xid)))

(iter-defun ecef-test-ss--kill-new-and-return (orig-buf new-buf)
  "Close NEW-BUF quietly and return to ORIG-BUF."
  (when (and (buffer-live-p new-buf) (not (eq new-buf orig-buf)))
    (with-current-buffer new-buf
      (ecef-close)))
  (switch-to-buffer orig-buf)
  (ecef-test-await
   (and (eq (window-buffer (selected-window)) orig-buf)
        (buffer-local-value 'ecef--shown orig-buf)
        (ecef-test-geom-ok (ecef-test-ss--view-xid orig-buf) (selected-window)))
   5)
  (let ((orig-id (buffer-local-value 'ecef--id orig-buf)))
    (ecef-test-await (eql (ecef-test-js orig-id "1" 1 5) 1) 5)
    (ecef-test-await (eq (ecef-test-js orig-id "document.visibilityState === 'visible'" 0 5) t) 5)))

(iter-defun ecef-test-ss--check-new-buf (name orig-buf want-substr)
  "Verify a new paired `ecef' buffer opened, is selected, and has WANT-SUBSTR."
  (let* ((new-buf (ecef-test-await
                   (cl-find-if (lambda (b)
                                 (and (not (eq b orig-buf))
                                      (ecef-test-ss--paired-p b)))
                               (ecef--buffer-list))
                   8))
         (opened (buffer-live-p new-buf))
         (new-id (and opened (buffer-local-value 'ecef--id new-buf)))
         (uri-ok (and new-id
                      (ecef-test-await
                       (let ((u (buffer-local-value 'ecef--url new-buf)))
                         (and (stringp u) (string-search want-substr u)))
                       8)))
         (uri (and (buffer-live-p new-buf) (buffer-local-value 'ecef--url new-buf)))
         (shown (and opened
                     (ecef-test-await (eq (window-buffer (selected-window)) new-buf) 3))))
    (when new-id
      (ecef-test-await (equal (ecef-test-js new-id "document.readyState" 0 5) "complete") 5))
    (ecef-test-report name (and opened uri-ok shown)
                      (format "opened=%S shown=%S uri=%S" opened shown uri))
    (iter-yield-from (ecef-test-ss--kill-new-and-return orig-buf new-buf))))

(ecef-test-deftest
  (delete-other-windows)
  (let* ((t0 (float-time))
         (srv (ecef-test-http-start ecef-test-ss-dir))
         (url (format "http://127.0.0.1:%d/search.html" (cdr srv)))
         (buf (ecef-test-open url 25))
         (vid (buffer-local-value 'ecef--id buf))
         (xid (buffer-local-value 'ecef--xid buf)))
    (ecef-test-await-geom xid (selected-window) 8)
    (ecef-test-report "ss-page-loaded"
                      (equal (buffer-local-value 'ecef--title buf) "Search Fixtures"))

    ;; 0. Unsolicited window.open() on page load (no user gesture) must be blocked
    (ecef-test-await (eq (ecef-test-js vid "window.unsolicitedTried" 0) t) 5)
    (ecef-test-sleep 0.3)
    (ecef-test-report "ss-unsolicited-popup-blocked"
                      (= (length ecef--buffers) 1)
                      (format "buffers=%d" (length ecef--buffers)))

    ;; 1. Hint -> Bilibili-style form submit calling window.open() on Enter
    (iter-yield-from (ecef-test-ss--hint-for buf vid "#bili-inp"))
    (ecef-test-await (buffer-local-value 'ecef--insert buf) 5)
    (ecef-test-xdotool "type" "--delay" "40" "--" "hintquery")
    (ecef-test-xdotool "key" "--delay" "50" "Return")
    (iter-yield-from (ecef-test-ss--check-new-buf
                      "ss-bili-hint-enter" buf "result.html?src=bili-submit&q=hintquery"))

    ;; 2. Mouse click -> Bilibili-style form submit calling window.open() on Enter
    (ecef-test-js vid "document.getElementById('bili-inp').value = ''; 'ok';" 0)
    (iter-yield-from (ecef-test-ss--click-selector buf vid "#bili-inp"))
    (ecef-test-await (buffer-local-value 'ecef--insert buf) 5)
    (ecef-test-xdotool "type" "--delay" "40" "--" "clickquery")
    (ecef-test-xdotool "key" "--delay" "50" "Return")
    (iter-yield-from (ecef-test-ss--check-new-buf
                      "ss-bili-click-enter" buf "result.html?src=bili-submit&q=clickquery"))

    ;; 3. Mouse click on search icon/button calling window.open()
    (iter-yield-from (ecef-test-ss--click-selector buf vid "#bili-btn"))
    (iter-yield-from (ecef-test-ss--check-new-buf
                      "ss-bili-icon-click" buf "result.html?src=bili-click&q=clickquery"))

    ;; 3b. Hint click on search icon/button calling window.open()
    (iter-yield-from (ecef-test-ss--hint-for buf vid "#bili-btn"))
    (iter-yield-from (ecef-test-ss--check-new-buf
                      "ss-bili-icon-hint" buf "result.html?src=bili-click&q=clickquery"))

    ;; 4. Hint -> keydown Enter listener calling window.open()
    (iter-yield-from (ecef-test-ss--hint-for buf vid "#kd-inp"))
    (ecef-test-await (buffer-local-value 'ecef--insert buf) 5)
    (ecef-test-xdotool "type" "--delay" "40" "--" "kdtest")
    (ecef-test-xdotool "key" "--delay" "50" "Return")
    (iter-yield-from (ecef-test-ss--check-new-buf
                      "ss-keydown-hint-enter" buf "result.html?src=keydown&q=kdtest"))

    ;; 5. Hint -> keypress and keyup Enter listeners
    (iter-yield-from (ecef-test-ss--hint-for buf vid "#kp-inp"))
    (ecef-test-await (buffer-local-value 'ecef--insert buf) 5)
    (ecef-test-xdotool "type" "--delay" "40" "--" "kptest")
    (ecef-test-xdotool "key" "--delay" "50" "Return")
    (ecef-test-await (and (equal (ecef-test-js vid "window.kpFired" 0 5) "kptest")
                          (equal (ecef-test-js vid "window.kuFired" 0 5) "kptest"))
                     5)
    (ecef-test-report "ss-keypress-enter"
                      (equal (ecef-test-js vid "window.kpFired" 0) "kptest")
                      (format "kpFired=%S" (ecef-test-js vid "window.kpFired" 0)))
    (ecef-test-report "ss-keyup-enter"
                      (equal (ecef-test-js vid "window.kuFired" 0) "kptest")
                      (format "kuFired=%S" (ecef-test-js vid "window.kuFired" 0)))

    ;; 6. Hint -> <form target="_blank"> submit on Enter
    (iter-yield-from (ecef-test-ss--hint-for buf vid "#blank-inp"))
    (ecef-test-await (buffer-local-value 'ecef--insert buf) 5)
    (ecef-test-xdotool "type" "--delay" "40" "--" "formhint")
    (ecef-test-xdotool "key" "--delay" "50" "Return")
    (iter-yield-from (ecef-test-ss--check-new-buf
                      "ss-form-blank-hint-enter" buf "result.html?q=formhint"))

    ;; 7. Mouse click -> <form target="_blank"> submit on Enter
    (ecef-test-js vid "document.getElementById('blank-inp').value = ''; 'ok';" 0)
    (iter-yield-from (ecef-test-ss--click-selector buf vid "#blank-inp"))
    (ecef-test-await (buffer-local-value 'ecef--insert buf) 5)
    (ecef-test-xdotool "type" "--delay" "40" "--" "formclick")
    (ecef-test-xdotool "key" "--delay" "50" "Return")
    (iter-yield-from (ecef-test-ss--check-new-buf
                      "ss-form-blank-click-enter" buf "result.html?q=formclick"))

    (let ((errs (ecef-test-js vid "window.__consoleErrors" 0))
          (crashed (ecef-test-find-event ecef--evt-render-crash t0)))
      (ecef-test-report "ss-no-console-errors" (null errs) (format "%S" errs))
      (ecef-test-report "ss-no-render-crash" (null crashed) (format "%S" crashed)))))

;;; search-submit.el ends here
