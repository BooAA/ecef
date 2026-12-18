;;; csp-sandbox.el --- browsing features on CSP sandbox pages  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;
;; CSP and sandboxed-iframe isolation tests:
;; Pages served with `Content-Security-Policy: default-src 'none'; sandbox'
;; block page-world script execution, so ecef's internal scripts/queries
;; (scroll, find, caret, copy-selection, link hints) must run in the
;; isolated JS world (world 1) without weakening CSP for world 0.

(require 'ecef-test-lib)

(defvar ecef--isearch-overlay)
(defvar ecef-caret--state)

(defconst ecef-test-csp--server-py
  "import http.server, socketserver
PLAIN = ('CARET_LINE_ALPHA\\nCARET_LINE_BETA\\n'
         + 'line with cspneedle one\\n'
         + ''.join(f'filler line {i:03d}\\n' for i in range(1, 80))
         + 'line with cspneedle two\\n'
         + ''.join(f'filler line {i:03d}\\n' for i in range(80, 160))
         + 'line with cspneedle three\\n'
         + ''.join(f'filler line {i:03d}\\n' for i in range(160, 240))).encode()
SPACER = '<pre>' + ('\\n' * 80) + '</pre>'
HTML = ('''<!doctype html><html><head><title>CSP Sandbox HTML</title></head>
<body>
<p id=top>HTML_CARET_LINE <a id=lnk href='/target'>Go Target</a></p>
<p>first cspneedle here</p>''' + SPACER + '''
<p>second cspneedle here</p>''' + SPACER + '''
<p>third cspneedle here</p>''' + SPACER + '''
<p>bottom</p>
</body></html>''').encode()
TARGET = b'<!doctype html><html><head><title>CSP Target</title></head><body><p>Arrived</p></body></html>'

class Srv(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True

class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        if self.path == '/plain':
            ct, body = 'text/plain; charset=utf-8', PLAIN
        elif self.path == '/html':
            ct, body = 'text/html; charset=utf-8', HTML
        elif self.path == '/target':
            ct, body = 'text/html; charset=utf-8', TARGET
        else:
            self.send_response(404); self.end_headers(); return
        self.send_response(200)
        self.send_header('Content-Type', ct)
        self.send_header('Content-Security-Policy', \"default-src 'none'; sandbox\")
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

srv = Srv(('127.0.0.1', 0), H)
print(srv.server_address[1], flush=True)
srv.serve_forever()
")

(defvar ecef-test-csp--proc nil)
(defvar ecef-test-csp--port nil)

(defun ecef-test-csp--start-server ()
  "Start local strict CSP sandbox HTTP server."
  (let ((script (expand-file-name "csp-server.py" ecef-test-out-dir)))
    (with-temp-file script (insert ecef-test-csp--server-py))
    (setq ecef-test-csp--port nil)
    (setq ecef-test-csp--proc
          (make-process
           :name "ecef-test-csp-srv"
           :command (list "python3" "-u" script)
           :noquery t
           :filter (lambda (_p out)
                     (when (and (not ecef-test-csp--port)
                                (string-match "\\([0-9]+\\)" out))
                       (setq ecef-test-csp--port
                             (string-to-number (match-string 1 out)))))))))

(defun ecef-test-csp--stop-server ()
  "Stop local strict CSP sandbox HTTP server."
  (when (process-live-p ecef-test-csp--proc)
    (delete-process ecef-test-csp--proc))
  (setq ecef-test-csp--proc nil))

(ecef-test-deftest
  (ecef-test-csp--start-server)
  (ecef-test-await ecef-test-csp--port 10)
  (ecef-test-report "csp-server-started" (integerp ecef-test-csp--port)
                   (format "port=%S" ecef-test-csp--port))
  (when (integerp ecef-test-csp--port)
    (unwind-protect
        (let* ((base (format "http://127.0.0.1:%d" ecef-test-csp--port))
               (buf (ecef-test-open (concat base "/plain") 25))
               (vid (buffer-local-value 'ecef--id buf))
               (xid (buffer-local-value 'ecef--xid buf)))
          (ecef-test-await-geom xid (selected-window) 8)
          (ecef-test-xdotool "windowfocus" "--sync"
                            (number-to-string (ecef-test-frame-outer-xid)))
          (ecef-test-sleep 0.3)

          ;; 1. Plain-text CSP sandbox page: scrolling (j/k/SPC/G/gg)
          (let ((y0 (ecef-test-js vid "Math.round(window.scrollY)" 1 5)))
            (ecef-test-report "plain-internal-js-works" (numberp y0)
                             (format "y0=%S" y0))
            (ecef-test-xdotool "key" "j" "j")
            (ecef-test-await
             (let ((y (ecef-test-js vid "Math.round(window.scrollY)" 1 4)))
               (and (numberp y) (> y 0) y))
             5)
            ;; Wait for both `j' smooth scrolls to settle before sending `k',
            ;; otherwise an in-flight second `j' cancels `k' around y=60.
            (let ((y-prev (ecef-test-js vid "Math.round(window.scrollY)" 1 4))
                  (y-j nil))
              (ecef-test-await
               (progn
                 (ecef-test-sleep 0.08)
                 (let ((y-cur (ecef-test-js vid "Math.round(window.scrollY)" 1 4)))
                   (prog1 (and (numberp y-cur) (eql y-cur y-prev) (> y-cur 0)
                               (setq y-j y-cur))
                     (setq y-prev y-cur))))
               5)
              (setq y-j (or y-j y-prev))
              (ecef-test-report "plain-scroll-j" (and (numberp y-j) (> y-j 0))
                               (format "y=%S" y-j))
              (ecef-test-xdotool "key" "k")
              (let ((y-k (ecef-test-await
                          (let ((y (ecef-test-js vid "Math.round(window.scrollY)" 1 4)))
                            (and (numberp y) (numberp y-j) (< y y-j) y))
                          5)))
                (ecef-test-report "plain-scroll-k"
                                 (and (numberp y-j) (numberp y-k) (< y-k y-j))
                                 (format "y-j=%S y-k=%S" y-j y-k))))
            (ecef-test-xdotool "key" "space")
            (let ((y-spc (ecef-test-await
                          (let ((y (ecef-test-js vid "Math.round(window.scrollY)" 1 4)))
                            (and (numberp y) (> y 200) y))
                          5)))
              (ecef-test-report "plain-scroll-spc" (and (numberp y-spc) (> y-spc 200))
                               (format "y=%S" y-spc)))
            (ecef-test-xdotool "key" "G")
            (let ((y-G (ecef-test-await
                        (let ((y (ecef-test-js vid "Math.round(window.scrollY)" 1 4)))
                          (and (numberp y) (> y 1000) y))
                        5)))
              (ecef-test-report "plain-scroll-G" (and (numberp y-G) (> y-G 1000))
                               (format "y=%S" y-G)))
            (ecef-test-xdotool "key" "g" "g")
            (let ((y-gg (ecef-test-await
                         (let ((y (ecef-test-js vid "Math.round(window.scrollY)" 1 4)))
                           (and (numberp y) (= y 0) y))
                         5)))
              (ecef-test-report "plain-scroll-gg" (and (numberp y-gg) (= y-gg 0))
                               (format "y=%S" y-gg))))

          ;; 2. Plain-text CSP sandbox page: find-in-page match counts
          (ecef-test-xdotool "key" "slash")
          (ecef-test-await (active-minibuffer-window) 5)
          (ecef-test-xdotool "type" "--delay" "20" "cspneedle")
          (ecef-test-await
           (and (overlayp ecef--isearch-overlay)
                (string-match-p "/3\\]"
                                (or (overlay-get ecef--isearch-overlay 'after-string) "")))
           6)
          (let ((cnt (and (overlayp ecef--isearch-overlay)
                          (overlay-get ecef--isearch-overlay 'after-string))))
            (ecef-test-report "plain-isearch-count"
                             (and (stringp cnt) (string-match-p "\\[[0-9]+/3\\]" cnt))
                             (format "overlay=%S" cnt)))
          (ecef-test-xdotool "key" "ctrl+g")
          (ecef-test-await (not (active-minibuffer-window)) 5)
          (ecef-test-sleep 0.25)

          ;; 3. Plain-text CSP sandbox page: caret/visual mode yank
          (setq kill-ring nil)
          (ecef-test-xdotool "key" "v")
          (ecef-test-await (bound-and-true-p ecef-caret--state) 5)
          (ecef-test-sleep 0.25)
          (ecef-test-xdotool "key" "V")
          (ecef-test-sleep 0.2)
          (ecef-test-xdotool "key" "y")
          (ecef-test-await (car kill-ring) 5)
          (ecef-test-report "plain-caret-yank"
                           (and (stringp (car kill-ring)) (> (length (car kill-ring)) 0))
                           (format "yanked=%S" (car kill-ring)))

          ;; 4. HTML CSP sandbox page: scrolling, find, caret, copy-selection, link hints
          (let ((t-nav (float-time)))
            (with-current-buffer buf (ecef-open (concat base "/html")))
            (ecef-test-await
             (ecef-test-find-event ecef--evt-load-state t-nav vid
                                  (lambda (d) (equal (plist-get d :state) "succeeded")))
             12))
          (ecef-test-await
           (let ((h (ecef-test-js vid "document.documentElement ? document.documentElement.scrollHeight : 0" 1 3)))
             (and (numberp h) (> h 2000)))
           6)
          (ecef-test-xdotool "windowfocus" "--sync"
                            (number-to-string (ecef-test-frame-outer-xid)))
          (ecef-test-sleep 0.2)

          (ecef-test-xdotool "key" "G")
          (let ((y-G (ecef-test-await
                      (let ((y (ecef-test-js vid "Math.round(window.scrollY)" 1 4)))
                        (and (numberp y) (> y 1000) y))
                      5)))
            (ecef-test-report "html-scroll-G" (and (numberp y-G) (> y-G 1000))
                             (format "y=%S cur=%S sh=%S"
                                     y-G
                                     (ecef-test-js vid "Math.round(window.scrollY)" 1 3)
                                     (ecef-test-js vid "document.documentElement.scrollHeight" 1 3))))
          (ecef-test-xdotool "key" "g" "g")
          (let ((y-gg (ecef-test-await
                       (let ((y (ecef-test-js vid "Math.round(window.scrollY)" 1 4)))
                         (and (numberp y) (= y 0) y))
                       5)))
            (ecef-test-report "html-scroll-gg" (and (numberp y-gg) (= y-gg 0))
                             (format "y=%S" y-gg)))

          ;; HTML find-in-page count + incremental-isearch anchor & C-s jump
          (ecef-test-xdotool "key" "slash")
          (ecef-test-await (active-minibuffer-window) 5)
          (ecef-test-xdotool "type" "--delay" "20" "cspneedle")
          (ecef-test-await
           (and (overlayp ecef--isearch-overlay)
                (string-match-p "/3\\]"
                                (or (overlay-get ecef--isearch-overlay 'after-string) "")))
           6)
          (let ((cnt (and (overlayp ecef--isearch-overlay)
                          (overlay-get ecef--isearch-overlay 'after-string)))
                (y-anchor (ecef-test-js vid "Math.round(window.scrollY)" 1 4)))
            (ecef-test-report "html-isearch-count"
                             (and (stringp cnt) (string-match-p "\\[[0-9]+/3\\]" cnt))
                             (format "overlay=%S" cnt))
            (ecef-test-report "html-isearch-anchor"
                             (eql y-anchor 0)
                             (format "y=%S overlay=%S" y-anchor cnt)))
          (ecef-test-xdotool "key" "ctrl+s")
          (let ((y-next (ecef-test-await
                         (let ((y (ecef-test-js vid "Math.round(window.scrollY)" 1 4)))
                           (and (numberp y) (> y 500) y))
                         5)))
            (ecef-test-report "html-isearch-next"
                             (and (numberp y-next) (> y-next 500))
                             (format "y=%S overlay=%S"
                                     y-next
                                     (and (overlayp ecef--isearch-overlay)
                                          (overlay-get ecef--isearch-overlay 'after-string)))))
          (ecef-test-xdotool "key" "ctrl+g")
          (ecef-test-await (not (active-minibuffer-window)) 5)
          (ecef-test-sleep 0.25)
          (ecef-test-xdotool "key" "g" "g")
          (ecef-test-await
           (eql (ecef-test-js vid "Math.round(window.scrollY)" 1 4) 0)
           5)

          ;; HTML caret/visual yank
          (setq kill-ring nil)
          (ecef-test-xdotool "key" "v")
          (ecef-test-await (bound-and-true-p ecef-caret--state) 5)
          (ecef-test-sleep 0.25)
          (ecef-test-xdotool "key" "V")
          (ecef-test-sleep 0.2)
          (ecef-test-xdotool "key" "y")
          (ecef-test-await (car kill-ring) 5)
          (ecef-test-report "html-caret-yank"
                           (and (stringp (car kill-ring)) (> (length (car kill-ring)) 0))
                           (format "yanked=%S" (car kill-ring)))

          ;; HTML copy-selection (M-w) via isolated world
          (setq kill-ring nil)
          (ecef-test-js vid
                       "(function(){var r=document.createRange();r.selectNodeContents(document.getElementById('top'));var s=window.getSelection();s.removeAllRanges();s.addRange(r);return s.toString();})()"
                       1 4)
          (ecef-test-xdotool "key" "alt+w")
          (let ((copied (ecef-test-await (car kill-ring) 5)))
            (ecef-test-report "html-copy-selection"
                             (and (stringp copied) (string-match-p "HTML_CARET_LINE" copied))
                             (format "copied=%S" copied)))

          ;; HTML link hints (f) -> click #lnk -> navigates to /target
          (ecef-test-xdotool "key" "f")
          (let ((lbl (ecef-test-await
                      (let ((s (ecef-test-js vid
                                            "(function(){var h=document.querySelector('[ecefhint=hint]');return h?h.textContent:null;})()"
                                            1 3)))
                        (and (stringp s) (> (length s) 0) s))
                      6)))
            (ecef-test-report "html-hints-shown" (and (stringp lbl) (> (length lbl) 0))
                             (format "label=%S" lbl))
            (when (and (stringp lbl) (> (length lbl) 0))
              (ecef-test-xdotool "type" "--delay" "30" lbl)
              (let ((nav-ok (ecef-test-await
                             (equal (buffer-local-value 'ecef--url buf)
                                    (concat base "/target"))
                             8)))
                (ecef-test-report "html-hints-navigate" nav-ok
                                 (format "url=%S" (buffer-local-value 'ecef--url buf))))))

          ;; Verify CSP sandbox still blocks page-world (world 0) script execution
          (let ((world0-res (ecef-test-js vid "1+1" 0 3)))
            (ecef-test-report "page-world-still-sandboxed"
                             (not (eql world0-res 2))
                             (format "world0-res=%S" world0-res)))

          (kill-buffer buf))
      (ecef-test-csp--stop-server))))

(provide 'csp-sandbox)
;;; csp-sandbox.el ends here
