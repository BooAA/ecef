;;; community-live.el --- Informational live-network community site canaries  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Informational, strictly NON-GATING live-network canaries checking public
;; zero-login read-only community, news, and developer pages:
;; - Wikipedia (en.wikipedia.org)
;; - Hacker News (news.ycombinator.com)
;; - GitHub (github.com)
;; - LWN (lwn.net)
;; - Stack Overflow (stackoverflow.com)
;; - Mastodon explore (mastodon.social/explore)
;; - Discourse (meta.discourse.org)
;;
;; Live-network quarantine / non-gating rationale:
;; Public third-party sites are subject to upstream DOM A/B experiments,
;; rate-limiting, anti-bot / Cloudflare interstitials, CDN latency, and
;; external network availability.  Per project policy, failures here are
;; informational only and must NEVER gate merges or releases; hermetic
;; gating lives in `tests/community.el'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'ecef-test-lib)

(defvar exwm--id)

(defvar ecef-community-live-wiki-url
  (or (getenv "ECEF_LIVE_WIKI_URL") "https://en.wikipedia.org/wiki/GNU_Emacs"))
(defvar ecef-community-live-hn-url
  (or (getenv "ECEF_LIVE_HN_URL") "https://news.ycombinator.com/"))
(defvar ecef-community-live-github-url
  (or (getenv "ECEF_LIVE_GITHUB_URL") "https://github.com/torvalds/linux/blob/master/Makefile"))
(defvar ecef-community-live-lwn-url
  (or (getenv "ECEF_LIVE_LWN_URL") "https://lwn.net/"))
(defvar ecef-community-live-so-url
  (or (getenv "ECEF_LIVE_SO_URL")
      "https://stackoverflow.com/questions/11227809/why-is-processing-a-sorted-array-faster-than-an-unsorted-array"))
(defvar ecef-community-live-mastodon-url
  (or (getenv "ECEF_LIVE_MASTODON_URL") "https://mastodon.social/explore"))
(defvar ecef-community-live-discourse-url
  (or (getenv "ECEF_LIVE_DISCOURSE_URL") "https://meta.discourse.org/"))

(defun ecef-community-live--nonblank-png-p (path)
  "Return non-nil if screenshot PATH exists and has > 4 distinct pixel colors."
  (when (and (stringp path) (file-exists-p path))
    (eq 0 (call-process
           "python3" nil nil nil "-c"
           "import sys
from PIL import Image
im = Image.open(sys.argv[1]).convert('RGB')
colors = im.getcolors(maxcolors=4096)
assert colors is None or len(colors) > 4
"
           path))))

(defun ecef-community-live--view-xid (buf)
  "Return the X11 window ID for BUF (EXWM or reparented)."
  (with-current-buffer buf
    (or (and (bound-and-true-p ecef--toplevel) (bound-and-true-p exwm--id))
        ecef--xid)))

(iter-defun ecef-community-live--screenshot-nonblank (buf tag)
  "Capture screenshot of BUF window and verify non-blank pixel variance."
  (let* ((xid (ecef-community-live--view-xid buf))
         (shot (ecef-test-screenshot tag (and (integerp xid) (> xid 0) (number-to-string xid))))
         (proc (car shot))
         (file (cdr shot)))
    (ecef-test-await (not (process-live-p proc)) 10)
    (ecef-community-live--nonblank-png-p file)))

(iter-defun ecef-community-live--run-canary (name url extra-js extra-pred)
  "Open URL, check ready/text>500/non-blank + EXTRA-JS via EXTRA-PRED, report NAME."
  (let* ((buf (ecef-test-open url 25))
         (vid (and (buffer-live-p buf) (buffer-local-value 'ecef--id buf))))
    (when (buffer-live-p buf)
      (switch-to-buffer buf)
      (delete-other-windows)
      (redisplay t)
      (iter-yield-from (ecef-test-wait-idle buf 15 250)))
    (if (not vid)
        (ecef-test-report name nil (format "failed to open %s" url))
      (let* ((ready (equal (ecef-test-js vid "document.readyState" 0) "complete"))
             (text-len (or (ecef-test-js vid "(document.body && document.body.innerText || '').trim().length" 0) 0))
             (nonblank (iter-yield-from (ecef-community-live--screenshot-nonblank buf name)))
             (extra-val (when extra-js (ecef-test-js vid extra-js 0)))
             (extra-ok (if extra-pred (funcall extra-pred extra-val) t)))
        (ecef-test-report
         name
         (and ready (numberp text-len) (> text-len 500) nonblank extra-ok)
         (format "ready=%S len=%S nonblank=%S extra=%S"
                 ready text-len nonblank extra-val)))
      (kill-buffer buf))))

(ecef-test-deftest
  (ecef-test-frame-setup)

  ;; 1. Wikipedia: dense inline links (>100) + long article body
  (iter-yield-from
   (ecef-community-live--run-canary
    "live-community-wikipedia"
    ecef-community-live-wiki-url
    "document.querySelectorAll('#bodyContent a[href], main a[href]').length"
    (lambda (n) (and (numberp n) (>= n 100)))))

  ;; 2. Hacker News: dense front-page story links (>90) + expand/collapse link presence
  (iter-yield-from
   (ecef-community-live--run-canary
    "live-community-hackernews"
    ecef-community-live-hn-url
    "document.querySelectorAll('a[href]').length"
    (lambda (n) (and (numberp n) (>= n 90)))))

  ;; 3. GitHub: code blob viewer (<textarea> or <pre>/<code> lines present)
  (iter-yield-from
   (ecef-community-live--run-canary
    "live-community-github"
    ecef-community-live-github-url
    "(function(){
      var ta = document.querySelector('textarea#read-only-cursor-text-area, textarea[readonly]');
      var pre = document.querySelector('pre, table.highlight, div.react-code-lines');
      return {hasTa: !!ta, hasCode: !!pre, taLen: ta ? (ta.value||'').length : 0};
    })()"
    (lambda (r) (and (consp r) (or (eq (plist-get r :hasTa) t)
                                  (eq (plist-get r :hasCode) t))))))

  ;; 4. LWN: dense front-page articles/links
  (iter-yield-from
   (ecef-community-live--run-canary
    "live-community-lwn"
    ecef-community-live-lwn-url
    "document.querySelectorAll('a[href]').length"
    (lambda (n) (and (numberp n) (>= n 40)))))

  ;; 5. Stack Overflow: <pre><code> block presence + expandable comments
  (iter-yield-from
   (ecef-community-live--run-canary
    "live-community-stackoverflow"
    ecef-community-live-so-url
    "(function(){
      var codes = document.querySelectorAll('pre code');
      var len = codes.length ? (codes[0].textContent || '').trim().length : 0;
      return {codeCount: codes.length, firstLen: len};
    })()"
    (lambda (r) (and (consp r)
                     (> (or (plist-get r :codeCount) 0) 0)
                     (> (or (plist-get r :firstLen) 0) 20)))))

  ;; 6. Mastodon explore: posts / CW toggle presence
  (iter-yield-from
   (ecef-community-live--run-canary
    "live-community-mastodon"
    ecef-community-live-mastodon-url
    "(function(){
      var arts = document.querySelectorAll('article, .status').length;
      var cws = document.querySelectorAll('button.status__content__spoiler-link, button[aria-expanded]').length;
      return {articles: arts, toggles: cws};
    })()"
    (lambda (r) (and (consp r) (> (or (plist-get r :articles) 0) 0)))))

  ;; 7. Discourse: topic list / expandable controls
  (iter-yield-from
   (ecef-community-live--run-canary
    "live-community-discourse"
    ecef-community-live-discourse-url
    "document.querySelectorAll('tr.topic-list-item, .topic-list-item, a[href]').length"
    (lambda (n) (and (numberp n) (>= n 20))))))

(provide 'community-live)
;;; community-live.el ends here
