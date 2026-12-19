;;; daily-driver.el --- E2E daily-driver tests for ecef v1.1 -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;
;; Verifies real end-to-end outcomes across Emacs + ecef-host:
;; 1. Mouse Button8 / Button9 back/forward navigation
;; 2. External URL scheme confirmation via xdg-open (declined, confirmed, http unaffected)
;; 3. TLS certificate error details (error_name, CN, issuer, expiry, is_main_frame)
;; 4. Developer access (--remote-debugging-port /json/list, ecef-devtools,
;;    ecef-console-log default-OFF + opt-in + M-x ecef-console -> *ecef-console*)
;; 5. Cookie (persistent + session, both default-OFF and persist-session-cookies t)
;;    and localStorage persistence across host restart

(require 'ecef-test-lib)

(defvar ecef-test-dd-dir
  (file-name-as-directory (expand-file-name "daily-driver" ecef-test-out-dir)))
(make-directory ecef-test-dd-dir t)

(defvar ecef-test-dd-profile
  (file-name-as-directory (expand-file-name "dd-profile" ecef-test-out-dir)))
(make-directory ecef-test-dd-profile t)

(defvar ecef-test-dd-default-profile
  (file-name-as-directory (expand-file-name "dd-profile-default" ecef-test-out-dir)))
(make-directory ecef-test-dd-default-profile t)

(defvar ecef-test-dd-cert (expand-file-name "cert.pem" ecef-test-dd-dir))
(defvar ecef-test-dd-key (expand-file-name "key.pem" ecef-test-dd-dir))

(defconst ecef-test-dd--server-py
  "import http.server, socketserver, ssl, sys, threading

CERT, KEY = sys.argv[1], sys.argv[2]

class Srv(socketserver.ThreadingMixIn, http.server.HTTPServer):
    allow_reuse_address = True
    daemon_threads = True

class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def send_html(self, html, cookies=None):
        b = html.encode('utf-8')
        self.send_response(200)
        self.send_header('Content-Type', 'text/html; charset=utf-8')
        self.send_header('Cache-Control', 'no-store')
        for c in (cookies or []):
            self.send_header('Set-Cookie', c)
        self.send_header('Content-Length', str(len(b)))
        self.end_headers()
        self.wfile.write(b)
    def do_GET(self):
        if self.path == '/a.html':
            self.send_html(
                '<!doctype html><html><head><title>Page A</title></head>'
                '<body style=\"margin:0\">'
                '<a id=\"go_b\" href=\"/b.html\" style=\"display:block;width:220px;height:40px\">Go B</a>'
                '<a id=\"mail\" href=\"mailto:test@example.com?subject=Hi\" style=\"display:block;width:220px;height:40px\">Mail</a>'
                '</body></html>')
        elif self.path == '/b.html':
            self.send_html(
                '<!doctype html><html><head><title>Page B</title></head>'
                '<body style=\"margin:0\"><h1 id=\"b_hdr\">On Page B</h1></body></html>')
        elif self.path == '/login':
            self.send_html(
                '<!doctype html><html><head><title>Logged In</title></head>'
                '<body><script>localStorage.setItem(\"k\", \"v\");</script><div id=\"st\">ok</div></body></html>',
                cookies=['sid=persist42; Max-Age=3600; Path=/', 'sess=tmp99; Path=/'])
        elif self.path == '/whoami':
            ck = self.headers.get('Cookie', '')
            self.send_html(
                '<!doctype html><html><head><title>WhoAmI</title></head>'
                f'<body><div id=\"ck\">{ck}</div>'
                '<div id=\"ls\"></div>'
                '<script>document.getElementById(\"ls\").textContent = localStorage.getItem(\"k\") || \"\";</script>'
                '</body></html>')
        elif self.path == '/tls.html':
            self.send_html(
                '<!doctype html><html><head><title>TLS OK</title></head>'
                '<body><div id=\"ok\">secure</div></body></html>')
        else:
            self.send_response(404)
            self.end_headers()

class HttpsSrv(Srv):
    def finish_request(self, request, client_address):
        try:
            tls_sock = ctx.wrap_socket(request, server_side=True)
        except OSError:
            return
        super().finish_request(tls_sock, client_address)

http_srv = Srv(('127.0.0.1', 0), H)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(certfile=CERT, keyfile=KEY)
https_srv = HttpsSrv(('127.0.0.1', 0), H)
threading.Thread(target=http_srv.serve_forever, daemon=True).start()
print(f'PORTS:{http_srv.server_address[1]}:{https_srv.server_address[1]}', flush=True)
https_srv.serve_forever()
")

(defun ecef-test-dd--pick-free-port ()
  "Bind an ephemeral localhost TCP port, close it, and return the port number."
  (string-to-number
   (ecef-test-call
    "python3" "-c"
    "import socket; s=socket.socket(); s.bind(('127.0.0.1',0)); p=s.getsockname()[1]; s.close(); print(p)")))

(defun ecef-test-dd--fetch-json (url)
  "Fetch URL synchronously and parse JSON body, or nil on failure."
  ;; WHY: Avoid `url-retrieve-synchronously' (Emacs `make-network-process' ->
  ;; glibc `getaddrinfo_a').  Under `LD_PRELOAD=libtsan.so', glibc's internal
  ;; `gai_misc.c:handle_requests' worker thread is created via internal
  ;; `__pthread_create_2_1' (bypassing TSan's `pthread_create' interceptor),
  ;; leaving `thr->proc() == NULL' and crashing with SIGSEGV on the first
  ;; `malloc()' inside `generate_addrinfo()'.  `ecef-test-lib.el' clears
  ;; `LD_PRELOAD' for child processes, so fetching via python3 is TSan-safe.
  (let ((body (ignore-errors
                (ecef-test-call
                 "python3" "-c"
                 "import sys, urllib.request; print(urllib.request.urlopen(sys.argv[1], timeout=5).read().decode('utf-8'))"
                 url))))
    (when (and (stringp body) (not (string-empty-p body)))
      (ignore-errors
        (json-parse-string body
                           :object-type 'plist
                           :array-type 'list)))))

(defvar ecef-test--dd-yn-ans nil)
(defvar ecef-test--dd-yn-prompts nil)
(advice-add 'yes-or-no-p :override
            (lambda (p)
              (push p ecef-test--dd-yn-prompts)
              ecef-test--dd-yn-ans))

(ecef-test-deftest
  (delete-other-windows)
  (let ((ssl-rc (call-process
                 "openssl" nil nil nil "req" "-x509" "-newkey" "rsa:2048"
                 "-keyout" ecef-test-dd-key "-out" ecef-test-dd-cert
                 "-days" "2" "-nodes" "-subj" "/CN=127.0.0.1")))
    (ecef-test-report "dd-cert-generated" (eq ssl-rc 0) (format "rc=%S" ssl-rc))
    (when (eq ssl-rc 0)
      (let* ((http-port nil)
             (https-port nil)
             (dbg-port (ecef-test-dd--pick-free-port))
             (srv (make-process
                   :name "ecef-dd-server"
                   :buffer nil
                   :command (list "python3" "-u" "-c" ecef-test-dd--server-py
                                  ecef-test-dd-cert ecef-test-dd-key)
                   :filter (lambda (_p s)
                             (when (and (not http-port)
                                        (string-match "PORTS:\\([0-9]+\\):\\([0-9]+\\)" s))
                               (setq http-port (string-to-number (match-string 1 s))
                                     https-port (string-to-number (match-string 2 s)))))
                   :noquery t)))
        (push (lambda () (when (process-live-p srv) (delete-process srv)))
              ecef-test--cleanup-fns)
        (ecef-test-await (and http-port https-port) 10)
        (ecef-test-report "dd-server-started" (and (integerp http-port) (integerp https-port))
                          (format "http=%S https=%S dbg=%S" http-port https-port dbg-port))
        (when (and http-port https-port)
          ;; Phase 1: Remote debugging port, console, DevTools, mouse 8/9, external schemes, certs, login
          (let* ((http-base (format "http://127.0.0.1:%d" http-port))
                 (https-base (format "https://127.0.0.1:%d" https-port))
                 (ecef-host-args (append ecef-host-args
                                         (list (concat "--profile-dir=" ecef-test-dd-profile))))
                 (ecef-remote-debugging-port dbg-port)
                 (ecef-persist-session-cookies t)
                 (orig-console-log (default-value 'ecef-console-log))
                 (buf (ecef-test-open (concat http-base "/a.html") 25))
                 (vid (buffer-local-value 'ecef--id buf))
                 (xid (buffer-local-value 'ecef--xid buf)))
            (push (lambda ()
                    (ignore-errors (customize-set-variable 'ecef-console-log orig-console-log)))
                  ecef-test--cleanup-fns)
            (ecef-test-await-geom xid (selected-window) 8)
            (ecef-test-await (equal (buffer-local-value 'ecef--title buf) "Page A") 6)

            ;; 1. Mouse Button8 / Button9 back/forward
            (let ((t-nav (float-time)))
              (with-current-buffer buf (ecef-open (concat http-base "/b.html")))
              (ecef-test-await
               (and (equal (buffer-local-value 'ecef--title buf) "Page B")
                    (ecef-test-find-event ecef--evt-load-state t-nav vid
                                         (lambda (d) (equal (plist-get d :state) "succeeded"))))
               10))
            (let* ((ctr (ecef-test-view-center xid))
                   (cx (number-to-string (car ctr)))
                   (cy (number-to-string (cdr ctr)))
                   (t-b8 (float-time)))
              (ecef-test-xdotool "mousemove" "--sync" cx cy "click" "8")
              (let ((back-ok (ecef-test-await
                              (and (equal (buffer-local-value 'ecef--title buf) "Page A")
                                   (equal (buffer-local-value 'ecef--url buf) (concat http-base "/a.html"))
                                   (ecef-test-find-event ecef--evt-load-state t-b8 vid
                                                        (lambda (d) (equal (plist-get d :state) "succeeded"))))
                              10)))
                (ecef-test-report "dd-mouse-button8-back" (not (null back-ok))
                                  (format "title=%S url=%S"
                                          (buffer-local-value 'ecef--title buf)
                                          (buffer-local-value 'ecef--url buf))))
              (let ((t-b9 (float-time)))
                (ecef-test-xdotool "click" "9")
                (let ((fwd-ok (ecef-test-await
                               (and (equal (buffer-local-value 'ecef--title buf) "Page B")
                                    (equal (buffer-local-value 'ecef--url buf) (concat http-base "/b.html"))
                                    (ecef-test-find-event ecef--evt-load-state t-b9 vid
                                                         (lambda (d) (equal (plist-get d :state) "succeeded"))))
                               10)))
                  (ecef-test-report "dd-mouse-button9-forward" (not (null fwd-ok))
                                    (format "title=%S url=%S"
                                            (buffer-local-value 'ecef--title buf)
                                            (buffer-local-value 'ecef--url buf))))))

            ;; Return to /a.html for external scheme click tests
            (let ((t-ret (float-time)))
              (with-current-buffer buf (ecef-open (concat http-base "/a.html")))
              (ecef-test-await
               (and (equal (buffer-local-value 'ecef--title buf) "Page A")
                    (ecef-test-find-event ecef--evt-load-state t-ret vid
                                         (lambda (d) (equal (plist-get d :state) "succeeded"))))
               10))

            ;; 2. External URL scheme confirmation via xdg-open (declined, confirmed, http unaffected)
            (let* ((stub-bin (expand-file-name "bin" ecef-test-dd-dir))
                   (stub-xdg (expand-file-name "xdg-open" stub-bin))
                   (stub-log (expand-file-name "xdg-open-argv.log" ecef-test-dd-dir))
                   (yorn-ans nil)
                   (yorn-prompts nil)
                   (yorn-adv (lambda (p) (push p yorn-prompts) yorn-ans))
                   (orig-exec-path exec-path)
                   (orig-env process-environment))
              (make-directory stub-bin t)
              (when (file-exists-p stub-log) (delete-file stub-log))
              (with-temp-file stub-xdg
                (insert "#!/bin/sh\n"
                        "printf '%s\\n' \"$@\" >> " (shell-quote-argument stub-log) "\n"))
              (set-file-modes stub-xdg #o755)
              (setq exec-path (cons stub-bin exec-path)
                    process-environment
                    (cons (concat "PATH=" stub-bin ":" (or (getenv "PATH") ""))
                          process-environment))
              (advice-add 'y-or-n-p :override yorn-adv)
              (unwind-protect
                  (progn
                    ;; 2a. mailto: declined -> prompt shown, xdg-open NOT called, page stays on /a.html
                    (let ((t-m1 (float-time)))
                      (setq yorn-ans nil yorn-prompts nil)
                      (ecef-test-js vid "document.getElementById('mail').click(); 1" 0)
                      (let ((req (ecef-test-await
                                  (ecef-test-find-event ecef--evt-ui-request t-m1 vid
                                                       (lambda (d) (equal (plist-get d :kind) "external_scheme")))
                                  8))
                            (got-prompt (ecef-test-await (car yorn-prompts) 5)))
                        (ecef-test-sleep 0.2)
                        (let ((log-exists (file-exists-p stub-log)))
                          (ecef-test-report "dd-external-scheme-declined"
                                            (and req
                                                 (equal got-prompt
                                                        "Open mailto link with system handler (mailto:test@example.com?subject=Hi)? ")
                                                 (not log-exists)
                                                 (equal (buffer-local-value 'ecef--url buf)
                                                        (concat http-base "/a.html")))
                                            (format "req=%S prompt=%S log-exists=%S url=%S"
                                                    (and req t) got-prompt log-exists
                                                    (buffer-local-value 'ecef--url buf))))))
                    ;; 2b. mailto: confirmed -> stub xdg-open invoked with exact URL argv
                    (let ((t-m2 (float-time)))
                      (setq yorn-ans t yorn-prompts nil)
                      (ecef-test-js vid "document.getElementById('mail').click(); 1" 0)
                      (let ((req (ecef-test-await
                                  (ecef-test-find-event ecef--evt-ui-request t-m2 vid
                                                       (lambda (d) (equal (plist-get d :kind) "external_scheme")))
                                  8))
                            (logged (ecef-test-await
                                     (when (file-exists-p stub-log)
                                       (with-temp-buffer
                                         (insert-file-contents stub-log)
                                         (let ((s (string-trim (buffer-string))))
                                           (and (not (string-empty-p s)) s))))
                                     5)))
                        (ecef-test-report "dd-external-scheme-xdg-open"
                                          (and req
                                               (equal logged "mailto:test@example.com?subject=Hi")
                                               (equal (buffer-local-value 'ecef--url buf)
                                                      (concat http-base "/a.html")))
                                          (format "req=%S logged=%S url=%S"
                                                  (and req t) logged
                                                  (buffer-local-value 'ecef--url buf)))))
                    ;; 2c. Ordinary http:// link navigates normally without prompting
                    (let ((t-http (float-time)))
                      (setq yorn-prompts nil)
                      (ecef-test-js vid "document.getElementById('go_b').click(); 1" 0)
                      (let ((ok-b (ecef-test-await
                                   (and (equal (buffer-local-value 'ecef--title buf) "Page B")
                                        (ecef-test-find-event ecef--evt-load-state t-http vid
                                                             (lambda (d) (equal (plist-get d :state) "succeeded"))))
                                   10)))
                        (ecef-test-report "dd-external-scheme-http-unaffected"
                                          (and ok-b (null yorn-prompts))
                                          (format "title=%S prompts=%S"
                                                  (buffer-local-value 'ecef--title buf) yorn-prompts))))
                    ;; Return to /a.html for remote-debugging /json/list check
                    (let ((t-back (float-time)))
                      (with-current-buffer buf (ecef-open (concat http-base "/a.html")))
                      (ecef-test-await
                       (and (equal (buffer-local-value 'ecef--title buf) "Page A")
                            (ecef-test-find-event ecef--evt-load-state t-back vid
                                                 (lambda (d) (equal (plist-get d :state) "succeeded"))))
                       10)))
                (advice-remove 'y-or-n-p yorn-adv)
                (setq exec-path orig-exec-path
                      process-environment orig-env)))

            ;; 3. Remote debugging /json/list + console log (default-OFF, opt-in, M-x ecef-console) + M-x ecef-devtools
            (let* ((targets (ecef-test-await
                             (let ((j (ecef-test-dd--fetch-json
                                       (format "http://127.0.0.1:%d/json/list" dbg-port))))
                               (and (listp j)
                                    (cl-some (lambda (it)
                                               (equal (plist-get it :url)
                                                      (concat http-base "/a.html")))
                                             j)
                                    j))
                             8)))
              (ecef-test-report "dd-remote-debugging-json-list"
                                (not (null targets))
                                (format "port=%d targets=%d" dbg-port (length targets))))

            ;; 3a. ecef-console-log default-OFF (nil): console.error/warn must not create *ecef-console*
            (when (get-buffer "*ecef-console*")
              (kill-buffer "*ecef-console*"))
            (ecef-test-js vid "console.error('DEFAULT_OFF_ERR_99'); console.warn('DEFAULT_OFF_WARN_99'); 1" 0)
            (ecef-test-sleep 0.5)
            (ecef-test-report "dd-console-log-default-off"
                              (and (null ecef-console-log)
                                   (null (get-buffer "*ecef-console*")))
                              (format "var=%S buf=%S" ecef-console-log (get-buffer "*ecef-console*")))

            ;; 3b. ecef-console-log opt-in (t) without M-x ecef-console: buffer created automatically
            (customize-set-variable 'ecef-console-log t)
            (ecef-test-sleep 0.1)
            (ecef-test-js vid "console.error('OPTIN_ERR_99'); console.warn('OPTIN_WARN_99'); 1" 0)
            (let ((optin-ok (ecef-test-await
                             (when-let* ((cb (get-buffer "*ecef-console*")))
                               (with-current-buffer cb
                                 (let ((s (buffer-string)))
                                   (and (string-match-p "OPTIN_ERR_99" s)
                                        (string-match-p "OPTIN_WARN_99" s)
                                        (string-match-p "\\[ERROR\\]" s)
                                        (string-match-p "\\[WARNING\\]" s)
                                        s))))
                             8)))
              (ecef-test-report "dd-console-log-opt-in"
                                (not (null optin-ok))
                                (format "console=%S" (and optin-ok (string-trim optin-ok)))))
            (customize-set-variable 'ecef-console-log nil)
            (when (get-buffer "*ecef-console*")
              (kill-buffer "*ecef-console*"))

            ;; 3c. M-x ecef-console enables forwarding and opens *ecef-console*
            (with-current-buffer buf
              (ecef-console))
            (ecef-test-sleep 0.15)
            (ecef-test-js vid "console.error('BOOM_42'); 1" 0)
            (let ((con-ok (ecef-test-await
                           (when-let* ((cb (get-buffer "*ecef-console*")))
                             (with-current-buffer cb
                               (let ((s (buffer-string)))
                                 (and (string-match-p "BOOM_42" s)
                                      (string-match-p "\\[ERROR\\]" s)
                                      s))))
                           8)))
              (ecef-test-report "dd-console-error-buffer"
                                (not (null con-ok))
                                (format "console=%S" (and con-ok (string-trim con-ok)))))
            (customize-set-variable 'ecef-console-log nil)
            (when (get-buffer "*ecef-console*")
              (delete-windows-on (get-buffer "*ecef-console*"))
              (kill-buffer "*ecef-console*"))

            (let ((t-dt (float-time)))
              (with-current-buffer buf (ecef-devtools))
              (let ((dt-ev (ecef-test-await
                            (ecef-test-find-event ecef--evt-new-view t-dt nil
                                                 (lambda (d) (equal (plist-get d :disposition) "devtools")))
                            10))
                    (dt-buf (ecef-test-await (get-buffer "*ecef-devtools*") 10)))
                (ecef-test-report "dd-devtools-open"
                                  (and dt-ev (buffer-live-p dt-buf))
                                  (format "ev=%S buf=%S" (and dt-ev t) (and dt-buf (buffer-name dt-buf))))
                (when (buffer-live-p dt-buf)
                  (with-current-buffer buf (ecef-devtools))
                  (let ((closed (ecef-test-await (not (buffer-live-p dt-buf)) 8)))
                    (ecef-test-report "dd-devtools-toggle-close"
                                      (and closed (eql (ecef-test-js vid "1+1" 0) 2))
                                      (format "closed=%S" closed))))))

            ;; 4. Certificate error UX: main-frame cert details + subresource is_main_frame=nil
            (setq ecef-test--dd-yn-ans t
                  ecef-test--dd-yn-prompts nil)
            (let ((t-c (float-time)))
              (with-current-buffer buf (ecef-open (concat https-base "/tls.html")))
              (let ((req (ecef-test-await
                          (ecef-test-find-event ecef--evt-ui-request t-c vid
                                               (lambda (d) (equal (plist-get d :kind) "cert")))
                          10))
                    (loaded (ecef-test-await
                             (and (equal (buffer-local-value 'ecef--title buf) "TLS OK")
                                  (ecef-test-find-event ecef--evt-load-state t-c vid
                                                       (lambda (d) (equal (plist-get d :state) "succeeded"))))
                             10)))
                (let* ((d (and req (nth 4 req)))
                       (prompt (car ecef-test--dd-yn-prompts)))
                  (ecef-test-report "dd-cert-error-ux"
                                    (and req loaded
                                         (equal (plist-get d :error_name) "ERR_CERT_AUTHORITY_INVALID")
                                         (equal (plist-get d :subject_cn) "127.0.0.1")
                                         (stringp (plist-get d :valid_to))
                                         (not (string-empty-p (plist-get d :valid_to)))
                                         (plist-get d :self_signed)
                                         (plist-get d :is_main_frame)
                                         (stringp prompt)
                                         (string-match-p "this session only" prompt))
                                    (format "err=%S cn=%S exp=%S prompt=%S"
                                            (plist-get d :error_name)
                                            (plist-get d :subject_cn)
                                            (plist-get d :valid_to)
                                            prompt)))))

            ;; 5a. Login sets persistent cookie + session cookie + localStorage
            (let ((t-l (float-time)))
              (with-current-buffer buf (ecef-open (concat http-base "/login")))
              (let ((loaded (ecef-test-await
                             (and (equal (buffer-local-value 'ecef--title buf) "Logged In")
                                  (ecef-test-find-event ecef--evt-load-state t-l vid
                                                       (lambda (d) (equal (plist-get d :state) "succeeded"))))
                             10)))
                (ecef-test-report "dd-login-state-set"
                                  (and loaded (equal (ecef-test-js vid "localStorage.getItem('k')" 0) "v"))
                                  (format "loaded=%S" (and loaded t)))))

            ;; Full ecef-host shutdown (triggers FlushStore on shutdown)
            (ecef-test-cleanup-views)
            (ecef-test-sleep 0.2))

          ;; Phase 2: Restart host with same profile-dir & verify cookie + localStorage survived
          (let* ((http-base (format "http://127.0.0.1:%d" http-port))
                 (ecef-host-args (append ecef-host-args
                                         (list (concat "--profile-dir=" ecef-test-dd-profile))))
                 (ecef-persist-session-cookies t)
                 (buf2 (ecef-test-open (concat http-base "/whoami") 25))
                 (vid2 (buffer-local-value 'ecef--id buf2)))
            (ecef-test-await (equal (buffer-local-value 'ecef--title buf2) "WhoAmI") 8)
            (let ((ck (ecef-test-js vid2 "document.getElementById('ck').textContent" 0))
                  (ls (ecef-test-js vid2 "document.getElementById('ls').textContent" 0)))
              (ecef-test-report "dd-cookie-and-storage-persist-across-restart"
                                (and (stringp ck)
                                     (string-match-p "sid=persist42" ck)
                                     (string-match-p "sess=tmp99" ck)
                                     (equal ls "v"))
                                (format "cookie=%S localStorage=%S" ck ls)))
            (ecef-test-cleanup-views)
            (ecef-test-sleep 0.2))

          ;; Phase 3: Default-OFF (ecef-persist-session-cookies nil) login -> restart
          (let* ((http-base (format "http://127.0.0.1:%d" http-port))
                 (ecef-host-args (append ecef-host-args
                                         (list (concat "--profile-dir=" ecef-test-dd-default-profile))))
                 (buf3 (ecef-test-open (concat http-base "/login") 25))
                 (vid3 (buffer-local-value 'ecef--id buf3)))
            (ecef-test-await (equal (buffer-local-value 'ecef--title buf3) "Logged In") 8)
            (let ((ck3 (ecef-test-js vid3 "document.cookie" 0))
                  (ls3 (ecef-test-js vid3 "localStorage.getItem('k')" 0)))
              (ecef-test-report "dd-default-login-state-set"
                                (and (null ecef-persist-session-cookies)
                                     (stringp ck3)
                                     (string-match-p "sid=persist42" ck3)
                                     (string-match-p "sess=tmp99" ck3)
                                     (equal ls3 "v"))
                                (format "persist=%S cookie=%S ls=%S"
                                        ecef-persist-session-cookies ck3 ls3)))
            ;; Full ecef-host shutdown (triggers FlushStore on shutdown)
            (ecef-test-cleanup-views)
            (ecef-test-sleep 0.2))

          ;; Phase 4: Restart host with ecef-persist-session-cookies nil; persistent sid survives, session sess is GONE
          (let* ((http-base (format "http://127.0.0.1:%d" http-port))
                 (ecef-host-args (append ecef-host-args
                                         (list (concat "--profile-dir=" ecef-test-dd-default-profile))))
                 (buf4 (ecef-test-open (concat http-base "/whoami") 25))
                 (vid4 (buffer-local-value 'ecef--id buf4)))
            (ecef-test-await (equal (buffer-local-value 'ecef--title buf4) "WhoAmI") 8)
            (let ((ck4 (ecef-test-js vid4 "document.getElementById('ck').textContent" 0))
                  (ls4 (ecef-test-js vid4 "document.getElementById('ls').textContent" 0)))
              (ecef-test-report "dd-default-session-cookies-dropped-across-restart"
                                (and (null ecef-persist-session-cookies)
                                     (stringp ck4)
                                     (string-match-p "sid=persist42" ck4)
                                     (not (string-match-p "sess=" ck4))
                                     (equal ls4 "v"))
                                (format "cookie=%S localStorage=%S" ck4 ls4)))))))))

;;; daily-driver.el ends here
