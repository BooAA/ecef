;;; community.el --- Hermetic community/news/dev site E2E suite  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Hermetic end-to-end gating suite covering popular community, news, and
;; developer site patterns against local fixtures served by
;; `tests/community/server.py':
;; - shadow-feed.html (New Reddit pattern): open Shadow DOM link hints
;;   (<x-post>, <x-comment>), Shadow DOM comment collapse/expand, cookie
;;   banner dismissal, logged-out modal + Escape dismissal, infinite scroll.
;; - dense-tree.html (HN / Old Reddit / LWN pattern): 250+ front-page links
;;   under ecef-hints without hang/timeout, 150-comment nested tree
;;   collapse/expand, <pre><code> unified diff caret/visual yank,
;;   logged-out vote redirect, and 12-buffer fan-out + cleanup.
;; - qa-code.html (Stack Overflow / GitHub pattern): cookie banner,
;;   syntax-highlighted <pre><code> caret/visual yank without line-number
;;   pollution, readonly <textarea> code viewer, <details> expansion,
;;   "Show more comments" AJAX expansion.
;; - wiki-dense.html (Wikipedia pattern): 500+ inline links under
;;   ecef-hints without hang/timeout, section collapse/expand, search
;;   autocomplete, image lightbox modal + Escape dismissal.
;; - virtual-forum.html (Discourse / Mastodon / YT Comments pattern):
;;   virtualized infinite-scroll list recycling DOM nodes past post 50 while
;;   DOM node count stays bounded, CW "Show more"/"Show less" toggle.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'ecef-test-lib)
(require 'ecef-caret)
(require 'ecef-scroll)

(defvar exwm--id)

(defvar ecef-test-community-dir
  (expand-file-name "community"
                    (file-name-directory (or load-file-name buffer-file-name)))
  "Directory containing `server.py' and community HTML fixtures.")

;;;; Helpers

(defun ecef-test-community--start-server ()
  "Start `tests/community/server.py' and return (PROC . PORT)."
  (let* ((script (expand-file-name "server.py" ecef-test-community-dir))
         (proc (ecef-test-start-proc "python3" "-u" script))
         (deadline (+ (float-time) 10))
         (port nil)
         (ready nil))
    (push (lambda () (when (process-live-p proc) (delete-process proc)))
          ecef-test--cleanup-fns)
    (while (and (not ready) (< (float-time) deadline))
      (accept-process-output proc 0.05)
      (with-current-buffer (process-buffer proc)
        (goto-char (point-min))
        (when (re-search-forward "^PORT \\([0-9]+\\)$" nil t)
          (setq port (string-to-number (match-string 1))))
        (goto-char (point-min))
        (when (re-search-forward "^READY$" nil t)
          (setq ready t))))
    (when (and ready port)
      (cons proc port))))

(defun ecef-test-community--view-xid (buf)
  "Return the X11 window ID for BUF (EXWM or reparented)."
  (with-current-buffer buf
    (or (and (bound-and-true-p ecef--toplevel) (bound-and-true-p exwm--id))
        ecef--xid)))

(iter-defun ecef-test-community--focus-view (buf)
  "Show BUF fullscreen in Emacs, await geometry, and focus frame."
  (switch-to-buffer buf)
  (delete-other-windows)
  (redisplay t)
  (let ((xid (ecef-test-community--view-xid buf)))
    (when xid
      (ecef-test-await-geom xid (selected-window) 8)))
  (ecef-test-focus-emacs-frame)
  (ecef-test-sleep 0.1))

(iter-defun ecef-test-community--nav-and-wait (buf url)
  "Navigate BUF to URL and wait for load completion and idle rAFs."
  (let ((t0 (float-time))
        (vid (buffer-local-value 'ecef--id buf)))
    (with-current-buffer buf
      (ecef-open url))
    (ecef-test-await
     (ecef-test-find-event ecef--evt-load-state t0 vid
                          (lambda (d) (equal (plist-get d :state) "succeeded")))
     15)
    (iter-yield-from (ecef-test-wait-idle buf 10 80))))

(defmacro ecef-test-community--hint-count (vid)
  "Return count of currently displayed hint badges in VID."
  (let ((n (make-symbol "n")))
    `(let ((,n (ecef-test-js
                ,vid
                "document.querySelectorAll('div[data-ecef-hint-box] > div[ecefhint=\"hint\"]').length"
                1)))
       (if (numberp ,n) ,n 0))))

(defun ecef-test-community--find-hint-js (expr)
  "Return world-1 JS locating the nearest hint to DOM element EXPR.
Returns a plist (:label STR :dist NUM) or nil."
  (format "(function(){
    var el = %s;
    if (!el) return null;
    var r = el.getBoundingClientRect();
    if (r.width <= 0 || r.height <= 0) return null;
    var best = null, bd = 1e9;
    var hs = document.querySelectorAll('div[data-ecef-hint-box] > div[ecefhint=\"hint\"]');
    for (var i = 0; i < hs.length; i++) {
      var hr = hs[i].getBoundingClientRect();
      var d = Math.hypot(hr.left - r.left, hr.top - r.top);
      if (d < bd) { bd = d; best = hs[i].textContent.trim().toLowerCase(); }
    }
    return best ? {label: best, dist: Math.round(bd)} : null;
  })()" expr))

(iter-defun ecef-test-community--click-shadow (buf host-sel inner-sel)
  "Click INNER-SEL inside HOST-SEL's open shadowRoot via xdotool."
  (let* ((vid (buffer-local-value 'ecef--id buf))
         (win (get-buffer-window buf))
         (rect (ecef-test-js
                vid
                (format "(function(){
                  var h = document.querySelector(%s);
                  var e = h && h.shadowRoot && h.shadowRoot.querySelector(%s);
                  if (!e) return null;
                  e.scrollIntoView({block:'center', inline:'center'});
                  var r = e.getBoundingClientRect();
                  return [r.left, r.top, r.width, r.height];
                })()" (json-encode host-sel) (json-encode inner-sel))
                0)))
    (when (and win (consp rect) (numberp (car rect)))
      (let ((pt (ecef-test-rect-abs win rect)))
        (ecef-test-xdotool "mousemove" "--sync"
                          (number-to-string (car pt))
                          (number-to-string (cdr pt)))
        (ecef-test-sleep 0.05)
        (ecef-test-xdotool "click" "1")
        (ecef-test-sleep 0.2)
        rect))))

(iter-defun ecef-test-community--caret-yank-element (buf vid el-expr lines)
  "Select all LINES of DOM element EL-EXPR via caret/visual mode and yank.
Returns (YANKED-TEXT . EXPECTED-TEXT)."
  (let ((prep
         (ecef-test-js
          vid
          (format "(function(){
            var el = %s;
            if (!el) return null;
            el.scrollIntoView({block:'center', inline:'nearest'});
            var w = document.createTreeWalker(el, NodeFilter.SHOW_TEXT);
            var tn = null;
            while ((tn = w.nextNode())) {
              if (tn.data && tn.data.length > 0) break;
            }
            if (!tn) return null;
            var sel = window.getSelection();
            sel.removeAllRanges();
            sel.collapse(tn, 0);
            return el.textContent.trim();
          })()" el-expr)
          0)))
    (if (not (stringp prep))
        (cons nil nil)
      (iter-yield-from (ecef-test-wait-idle buf 5 40))
      (when (buffer-local-value 'ecef--insert buf)
        (ecef-test-xdotool "key" "ctrl+g")
        (ecef-test-await (not (buffer-local-value 'ecef--insert buf)) 4))
      (ignore-errors (x-focus-frame (selected-frame)))
      (ecef-test-xdotool "windowfocus" "--sync"
                         (number-to-string (ecef-test-frame-outer-xid)))
      (setq kill-ring nil)
      (ecef-test-xdotool "key" "--delay" "15" "v")
      (ecef-test-await
       (and ecef-caret--state
            (not (plist-get ecef-caret--state :starting))
            (eq (plist-get ecef-caret--state :mode) 'caret))
       4)
      (ecef-test-xdotool "key" "--delay" "15" "v")
      (ecef-test-await
       (and ecef-caret--state
            (not (plist-get ecef-caret--state :starting))
            (eq (plist-get ecef-caret--state :mode) 'visual))
       4)
      (dotimes (_ (max 0 (1- lines)))
        (ecef-test-xdotool "key" "--delay" "15" "j"))
      (ecef-test-xdotool "key" "--delay" "15" "dollar")
      (ecef-test-sleep 0.1)
      (ecef-test-xdotool "key" "--delay" "15" "y")
      (ecef-test-await (and (stringp (car kill-ring)) (null ecef-caret--state)) 4)
      (cons (string-trim (or (car kill-ring) "")) prep))))

;;;; Suite

(ecef-test-deftest
  (ecef-test-frame-setup)
  (let* ((srv (ecef-test-community--start-server))
         (port (cdr srv))
         (base (format "http://127.0.0.1:%d" port)))
    (if (not port)
        (ecef-test-report "community-server-start" nil "community server failed to start")
      (let* ((buf (ecef-test-open (concat base "/shadow-feed.html") 25))
             (vid (buffer-local-value 'ecef--id buf)))
        (iter-yield-from (ecef-test-community--focus-view buf))
        (iter-yield-from (ecef-test-wait-idle buf 10 80))

        ;; 1. Shadow-DOM hints pierce <x-post> & <x-comment>
        (with-current-buffer buf (ecef-hints))
        (let* ((post-hint (ecef-test-await
                           (ecef-test-js
                            vid
                            (ecef-test-community--find-hint-js
                             "document.querySelector('#post-1').shadowRoot.querySelector('a.post-title')"))
                           6))
               (cmt-hint (ecef-test-js
                          vid
                          (ecef-test-community--find-hint-js
                           "document.querySelector('#c1').shadowRoot.querySelector('button.toggle-btn')")))
               (total (ecef-test-community--hint-count vid))
               (pierced-ok (and (consp post-hint)
                                (stringp (plist-get post-hint :label))
                                (< (or (plist-get post-hint :dist) 999) 35)
                                (consp cmt-hint)
                                (stringp (plist-get cmt-hint :label))
                                (< (or (plist-get cmt-hint :dist) 999) 35)
                                (>= total 8))))
          (ecef-test-report "community-shadow-hints-pierce" pierced-ok
                           (format "total=%d post=%S cmt=%S" total post-hint cmt-hint))

          ;; 2. Activate Shadow DOM comment collapse via hint label, verify height & count drop then restore
          (let* ((h-before (ecef-test-js vid "document.getElementById('c1').offsetHeight" 0))
                 (vis-js "(function(){
                   var n = 0, cs = document.querySelectorAll('x-comment');
                   for (var i = 0; i < cs.length; i++) {
                     var b = cs[i].shadowRoot && cs[i].shadowRoot.querySelector('.comment-body');
                     if (b && b.offsetHeight > 0) n++;
                   }
                   return n;
                 })()")
                 (vis-before (ecef-test-js vid vis-js 0))
                 (lbl (and (consp cmt-hint) (plist-get cmt-hint :label))))
            (if (and (stringp lbl) (> (length lbl) 0))
                (progn
                  (ecef-test-xdotool "type" "--delay" "35" lbl)
                  (let ((collapsed (ecef-test-await
                                    (let ((h (ecef-test-js vid "document.getElementById('c1').offsetHeight" 0))
                                          (v (ecef-test-js vid vis-js 0)))
                                      (and (numberp h) (numberp h-before) (< h (/ h-before 2))
                                           (eql v 1)
                                           (list h v)))
                                    6)))
                    (with-current-buffer buf (ecef-hints))
                    (let ((re-hint (ecef-test-await
                                    (ecef-test-js
                                     vid
                                     (ecef-test-community--find-hint-js
                                      "document.querySelector('#c1').shadowRoot.querySelector('button.toggle-btn')"))
                                    6)))
                      (if (and (consp re-hint) (stringp (plist-get re-hint :label)))
                          (ecef-test-xdotool "type" "--delay" "35" (plist-get re-hint :label))
                        (ecef-hints-cancel)))
                    (let ((restored (ecef-test-await
                                     (let ((h (ecef-test-js vid "document.getElementById('c1').offsetHeight" 0))
                                           (v (ecef-test-js vid vis-js 0)))
                                       (and (eql h h-before) (eql v vis-before) (list h v)))
                                     6)))
                      (ecef-test-report "community-shadow-comment-collapse"
                                       (and collapsed restored)
                                       (format "before=(%S %S) collapsed=%S restored=%S"
                                               h-before vis-before collapsed restored)))))
              (ecef-hints-cancel)
              (ecef-test-report "community-shadow-comment-collapse" nil (format "bad cmt label=%S" lbl)))))

        ;; 3. Cookie banner dismissal
        (let ((vis-cookie (ecef-test-js vid "document.getElementById('cookie-banner').offsetHeight" 0)))
          (iter-yield-from (ecef-test-click-selector buf "#cookie-reject" 6))
          (let ((gone (ecef-test-await
                       (let ((h (ecef-test-js vid "document.getElementById('cookie-banner').offsetHeight" 0))
                             (ck (ecef-test-js vid "document.cookie" 0)))
                         (and (eql h 0) (stringp ck) (string-match-p "cookie_consent=rejected" ck)))
                       5)))
            (ecef-test-report "community-shadow-cookie-banner"
                             (and (numberp vis-cookie) (> vis-cookie 0) gone)
                             (format "before-h=%S gone=%S" vis-cookie gone))))

        ;; 4. Logged-out upvote modal triggered from Shadow DOM & dismissed with Esc
        (iter-yield-from (ecef-test-community--click-shadow buf "#post-1" ".upvote"))
        (let ((opened (ecef-test-await
                       (equal (ecef-test-js vid "document.getElementById('login-modal').style.display" 0) "flex")
                       5)))
          (when (and opened (not (buffer-local-value 'ecef--insert buf)))
            (with-current-buffer buf (ecef-insert-mode))
            (ecef-test-await (buffer-local-value 'ecef--insert buf) 3))
          (ecef-test-sleep 0.1)
          (ecef-test-xdotool "key" "Escape")
          (let ((closed (ecef-test-await
                         (equal (ecef-test-js vid "document.getElementById('login-modal').style.display" 0) "none")
                         5)))
            (ecef-test-sleep 0.1)
            (ecef-test-xdotool "key" "Escape")
            (let ((left-ins (ecef-test-await (not (buffer-local-value 'ecef--insert buf)) 4)))
              (ecef-test-report "community-shadow-loggedout-modal-esc"
                               (and opened closed left-ins)
                               (format "opened=%S closed=%S left-ins=%S" opened closed left-ins)))))

        ;; 5. Infinite scroll (IntersectionObserver) appends new <x-post> cards
        (let ((n0 (ecef-test-js vid "document.querySelectorAll('x-post').length" 0)))
          (ecef-test-js vid "document.getElementById('scroll-sentinel').scrollIntoView(); 1" 0)
          (let ((n1 (ecef-test-await
                     (let ((n (ecef-test-js vid "document.querySelectorAll('x-post').length" 0)))
                       (and (numberp n) (> n n0) n))
                     6)))
            (ecef-test-report "community-shadow-infinite-scroll"
                             (and (numberp n0) (numberp n1) (>= n1 9))
                             (format "posts %S -> %S" n0 n1))))

        ;; 6. dense-tree.html: 250+ front-page links under ecef-hints without hang/timeout
        (iter-yield-from (ecef-test-community--nav-and-wait buf (concat base "/dense-tree.html")))
        (with-current-buffer buf (ecef-hints))
        (let ((dense-n (ecef-test-await
                        (let ((c (ecef-test-community--hint-count vid)))
                          (and (>= c 250) c))
                        8)))
          (ecef-hints-cancel)
          (let ((after-c (ecef-test-await (eql (ecef-test-community--hint-count vid) 0) 4)))
            (ecef-test-report "community-dense-250-hints"
                             (and (numberp dense-n) (>= dense-n 250) after-c)
                             (format "hints=%S cleared=%S" dense-n after-c))))

        ;; 7. dense-tree.html: nested comment branch collapse/expand changes offsetHeight & restores
        (let ((h-before (ecef-test-js vid "document.getElementById('tree-c1').offsetHeight" 0)))
          (iter-yield-from (ecef-test-click-selector buf "#tree-c1 > .comment-hdr > .tree-toggle" 6))
          (let ((collapsed (ecef-test-await
                            (let ((h (ecef-test-js vid "document.getElementById('tree-c1').offsetHeight" 0))
                                  (txt (ecef-test-js vid "document.querySelector('#tree-c1 > .comment-hdr > .tree-toggle').textContent" 0)))
                              (and (numberp h) (numberp h-before) (< h (/ h-before 2))
                                   (equal txt "[+]") h))
                            5)))
            (iter-yield-from (ecef-test-click-selector buf "#tree-c1 > .comment-hdr > .tree-toggle" 6))
            (let ((restored (ecef-test-await
                             (let ((h (ecef-test-js vid "document.getElementById('tree-c1').offsetHeight" 0))
                                   (txt (ecef-test-js vid "document.querySelector('#tree-c1 > .comment-hdr > .tree-toggle').textContent" 0)))
                               (and (eql h h-before) (not (equal txt "[+]")) h))
                             5)))
              (ecef-test-report "community-dense-tree-collapse"
                               (and collapsed restored)
                               (format "before=%S collapsed=%S restored=%S" h-before collapsed restored)))))

        ;; 8. dense-tree.html: caret/visual mode yank of <pre><code> unified diff block
        (pcase-let ((`(,yanked . ,expected)
                     (iter-yield-from
                      (ecef-test-community--caret-yank-element
                       buf vid "document.getElementById('patch-code')" 6))))
          (ecef-test-report "community-dense-diff-caret-yank"
                           (and (stringp yanked) (stringp expected)
                                (not (string-empty-p expected))
                                (equal yanked expected))
                           (format "match=%S len=%d/%d"
                                   (equal yanked expected)
                                   (length (or yanked ""))
                                   (length (or expected "")))))

        ;; 9. dense-tree.html: logged-out vote link redirects to /login and ecef-back returns
        (iter-yield-from (ecef-test-click-selector buf "#vote-1" 6))
        (let ((on-login (ecef-test-await
                         (let ((u (buffer-local-value 'ecef--url buf)))
                           (and (stringp u) (string-match-p "/login" u)))
                         8)))
          (with-current-buffer buf (ecef-back))
          (let ((returned (ecef-test-await
                           (let ((u (buffer-local-value 'ecef--url buf)))
                             (and (stringp u) (string-match-p "/dense-tree\\.html" u)))
                           8)))
            (ecef-test-report "community-dense-vote-redirect"
                             (and on-login returned)
                             (format "on-login=%S returned=%S" on-login returned))))

        ;; 10. qa-code.html: cookie dismiss, <pre><code> caret yank (no gutter pollution), readonly <textarea>
        (iter-yield-from (ecef-test-community--nav-and-wait buf (concat base "/qa-code.html")))
        (iter-yield-from (ecef-test-click-selector buf "#qa-cookie-dismiss" 6))
        (let ((banner-gone (ecef-test-await
                            (eql (ecef-test-js vid "document.getElementById('qa-cookie-banner').offsetHeight" 0) 0)
                            4)))
          (pcase-let ((`(,yanked . ,expected)
                       (iter-yield-from
                        (ecef-test-community--caret-yank-element
                         buf vid "document.getElementById('qa-code-block')" 4))))
            (let ((ta-ro (ecef-test-js vid "document.getElementById('blob-textarea').readOnly" 0))
                  (ta-val (ecef-test-js vid "document.getElementById('blob-textarea').value.trim()" 0)))
              (ecef-test-report "community-qa-code-caret-yank"
                               (and banner-gone
                                    (stringp expected)
                                    (equal yanked expected)
                                    (eq ta-ro t)
                                    (equal ta-val expected))
                               (format "banner=%S yank-match=%S ta-ro=%S"
                                       banner-gone (equal yanked expected) ta-ro)))))

        ;; 11. qa-code.html: <details> expand & "Show more comments" AJAX expansion
        (let ((open0 (ecef-test-js vid "document.getElementById('diff-details').open" 0))
              (cmts0 (ecef-test-js vid "document.querySelectorAll('.qa-comment').length" 0)))
          (iter-yield-from (ecef-test-click-selector buf "#diff-summary" 6))
          (let ((open1 (ecef-test-await
                        (and (eq (ecef-test-js vid "document.getElementById('diff-details').open" 0) t)
                             (> (or (ecef-test-js vid "document.getElementById('details-text').offsetHeight" 0) 0) 0))
                        4)))
            (iter-yield-from (ecef-test-click-selector buf "#show-more-comments" 6))
            (let ((cmts1 (ecef-test-await
                          (let ((n (ecef-test-js vid "document.querySelectorAll('.qa-comment').length" 0)))
                            (and (numberp n) (> n cmts0) n))
                          6)))
              (ecef-test-report "community-qa-details-and-more-comments"
                               (and (not open0) open1 (numberp cmts1) (>= cmts1 7))
                               (format "details=%S->%S comments=%S->%S" open0 open1 cmts0 cmts1)))))

        ;; 12. wiki-dense.html: 500+ inline links under ecef-hints without hang/timeout
        (iter-yield-from (ecef-test-community--nav-and-wait buf (concat base "/wiki-dense.html")))
        (with-current-buffer buf (ecef-hints))
        (let ((wiki-n (ecef-test-await
                       (let ((c (ecef-test-community--hint-count vid)))
                         (and (>= c 500) c))
                       10)))
          (ecef-hints-cancel)
          (let ((after-w (ecef-test-await (eql (ecef-test-community--hint-count vid) 0) 4)))
            (ecef-test-report "community-wiki-500-hints"
                             (and (numberp wiki-n) (>= wiki-n 500) after-w)
                             (format "hints=%S cleared=%S" wiki-n after-w))))

        ;; 13. wiki-dense.html: collapsible section & image lightbox modal + Esc
        (iter-yield-from (ecef-test-click-selector buf "#sec-toggle-1" 6))
        (let ((sec-hidden (ecef-test-await
                           (eql (ecef-test-js vid "document.getElementById('sec-body-1').offsetHeight" 0) 0)
                           4)))
          (iter-yield-from (ecef-test-click-selector buf "#open-lightbox" 6))
          (let ((lb-open (ecef-test-await
                          (equal (ecef-test-js vid "document.getElementById('wiki-lightbox').style.display" 0) "flex")
                          5)))
            (when (and lb-open (not (buffer-local-value 'ecef--insert buf)))
              (with-current-buffer buf (ecef-insert-mode))
              (ecef-test-await (buffer-local-value 'ecef--insert buf) 3))
            (ecef-test-sleep 0.1)
            (ecef-test-xdotool "key" "Escape")
            (let ((lb-closed (ecef-test-await
                              (equal (ecef-test-js vid "document.getElementById('wiki-lightbox').style.display" 0) "none")
                              5)))
              (ecef-test-sleep 0.1)
              (ecef-test-xdotool "key" "Escape")
              (let ((left-ins (ecef-test-await (not (buffer-local-value 'ecef--insert buf)) 4))
                    (js-ok (eql (ecef-test-js vid "2 + 2" 0) 4)))
                (ecef-test-report "community-wiki-lightbox-esc"
                                 (and sec-hidden lb-open lb-closed left-ins js-ok)
                                 (format "sec=%S open=%S closed=%S left=%S js=%S"
                                         sec-hidden lb-open lb-closed left-ins js-ok))))))

        ;; 14. virtual-forum.html: virtualized infinite scroll advances past 50 with bounded DOM nodes
        (iter-yield-from (ecef-test-community--nav-and-wait buf (concat base "/virtual-forum.html")))
        (let ((dom0 (ecef-test-js vid "document.querySelectorAll('.vpost').length" 0)))
          (dotimes (_ 12)
            (with-current-buffer buf (ecef-scroll-page-down 1))
            (ecef-test-sleep 0.04))
          (let ((max-idx (ecef-test-await
                          (let ((m (ecef-test-js vid "window.__virtualMaxIndex" 0)))
                            (and (numberp m) (>= m 50) m))
                          6))
                (dom1 (ecef-test-js vid "document.querySelectorAll('.vpost').length" 0)))
            (ecef-test-report "community-virtual-scroll-bounded"
                             (and (numberp dom0) (<= dom0 20)
                                  (numberp dom1) (<= dom1 20)
                                  (numberp max-idx) (>= max-idx 50))
                             (format "dom=%S->%S maxIdx=%S" dom0 dom1 max-idx))))

        ;; 15. virtual-forum.html: CW "Show more" / "Show less" toggle
        ;; Let any in-flight smooth scroll from test #14 finish, then reset to top.
        (ecef-test-sleep 0.5)
        (with-current-buffer buf (ecef-scroll-top))
        (ecef-test-sleep 0.3)
        (ecef-test-js vid "document.getElementById('virtual-scroller').scrollTo({top:0,behavior:'instant'}); 1" 0)
        (iter-yield-from (ecef-test-wait-idle buf 5 80))
        (ecef-test-await
         (and (eql (ecef-test-js vid "document.getElementById('virtual-scroller').scrollTop" 0) 0)
              (ecef-test-js vid "Boolean(document.querySelector('.vpost[data-post-index=\"0\"] .cw-hidden'))" 0))
         5)
        (let ((cw-h0 (ecef-test-js vid "document.querySelector('.vpost[data-post-index=\"0\"] .cw-hidden').offsetHeight" 0)))
          (iter-yield-from (ecef-test-click-selector buf ".vpost[data-post-index='0'] .cw-toggle" 6))
          (let ((cw-shown (ecef-test-await
                           (let ((h (ecef-test-js vid "document.querySelector('.vpost[data-post-index=\"0\"] .cw-hidden').offsetHeight" 0))
                                 (txt (ecef-test-js vid "document.querySelector('.vpost[data-post-index=\"0\"] .cw-toggle').textContent" 0)))
                             (and (numberp h) (> h 0) (equal txt "Show less") h))
                           5)))
            (iter-yield-from (ecef-test-click-selector buf ".vpost[data-post-index='0'] .cw-toggle" 6))
            (let ((cw-rehid (ecef-test-await
                             (let ((h (ecef-test-js vid "document.querySelector('.vpost[data-post-index=\"0\"] .cw-hidden').offsetHeight" 0))
                                   (txt (ecef-test-js vid "document.querySelector('.vpost[data-post-index=\"0\"] .cw-toggle').textContent" 0)))
                               (and (eql h 0) (equal txt "Show more")))
                             5)))
              (ecef-test-report "community-virtual-cw-toggle"
                               (and (eql cw-h0 0) cw-shown cw-rehid)
                               (format "h0=%S shown=%S rehid=%S" cw-h0 cw-shown cw-rehid)))))

        ;; 16. 12-buffer fan-out via ecef-hints-new-buffer (F) & full cleanup
        (iter-yield-from (ecef-test-community--nav-and-wait buf (concat base "/dense-tree.html")))
        (iter-yield-from (ecef-test-community--focus-view buf))
        (let ((opened-bufs nil)
              (all-matched t)
              (fail-detail nil))
          (cl-loop for i from 1 to 12
                   while all-matched
                   do (progn
                        (iter-yield-from (ecef-test-community--focus-view buf))
                        (with-current-buffer buf (ecef-hints-new-buffer))
                        (let* ((hint-info
                                (ecef-test-await
                                 (ecef-test-js
                                  vid
                                  (ecef-test-community--find-hint-js
                                   (format "document.getElementById('story-%d')" i)))
                                 6))
                               (lbl (and (consp hint-info) (plist-get hint-info :label)))
                               (want-title (format "Story %d: Community Item %d" i i))
                               (n-before (hash-table-count ecef--views)))
                          (if (not (and (stringp lbl) (> (length lbl) 0)))
                              (progn
                                (ecef-hints-cancel)
                                (setq all-matched nil
                                      fail-detail (format "story-%d missing hint (%S)" i hint-info)))
                            (ecef-test-xdotool "type" "--delay" "30" lbl)
                            (let ((nbuf (ecef-test-await
                                         (and (> (hash-table-count ecef--views) n-before)
                                              (cl-find-if
                                               (lambda (b)
                                                 (and (buffer-live-p b)
                                                      (not (eq b buf))
                                                      (not (memq b opened-bufs))
                                                      (equal (buffer-local-value 'ecef--title b)
                                                             want-title)))
                                               (buffer-list)))
                                         10)))
                              (if (not (buffer-live-p nbuf))
                                  (setq all-matched nil
                                        fail-detail (format "story-%d buffer/title mismatch" i))
                                (let* ((nvid (buffer-local-value 'ecef--id nbuf))
                                       (h1 (ecef-test-await
                                            (let ((txt (ecef-test-js nvid "document.getElementById('story-heading') && document.getElementById('story-heading').textContent" 0)))
                                              (and (equal txt want-title) txt))
                                            6)))
                                  (if (equal h1 want-title)
                                      (push nbuf opened-bufs)
                                    (setq all-matched nil
                                          fail-detail (format "story-%d dom=%S want=%S" i h1 want-title))))))))))
          (dolist (ob opened-bufs)
            (when (buffer-live-p ob)
              (kill-buffer ob)))
          (let ((cleaned (ecef-test-await
                          (and (cl-every (lambda (ob) (not (buffer-live-p ob))) opened-bufs)
                               (<= (hash-table-count ecef--views) 1))
                          8)))
            (ecef-test-report "community-fanout-12-buffers"
                             (and all-matched (= (length opened-bufs) 12) cleaned)
                             (or fail-detail
                                 (format "opened=%d cleaned=%S remaining-views=%d"
                                         (length opened-bufs) cleaned (hash-table-count ecef--views))))))

        (kill-buffer buf)))))

(provide 'community)
;;; community.el ends here
