;;; ui-prompts.el --- E2E HTTP Basic Auth, TLS cert error, and file chooser tests -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;
;; Closes partial ui.el E2E gaps through real Emacs + ecef-host:
;; - HTTP Basic Auth (401 -> UI_REQUEST auth -> cancel & accept)
;; - TLS cert error (self-signed HTTPS -> UI_REQUEST cert -> reject, accept + [insecure],
;;   subsequent navigation clears [insecure], subresource cert error auto-rejects)
;; - File chooser (<input type=file> -> UI_REQUEST file_dialog -> cancel & accept + FileReader)

(require 'ecef-test-lib)

(defvar ecef-test-uip-dir
  (file-name-as-directory (expand-file-name "ui-prompts" ecef-test-out-dir)))
(make-directory ecef-test-uip-dir t)

(defvar ecef-test-uip-upload
  (expand-file-name "upload-sample.txt" ecef-test-uip-dir))
(with-temp-file ecef-test-uip-upload
  (insert "ECEF_UPLOAD_DATA_42"))

(defvar ecef-test-uip-cert (expand-file-name "cert.pem" ecef-test-uip-dir))
(defvar ecef-test-uip-key (expand-file-name "key.pem" ecef-test-uip-dir))

(defconst ecef-test-uip--server-py
  "import base64, http.server, socketserver, ssl, sys

CERT, KEY = sys.argv[1], sys.argv[2]

class Srv(socketserver.ThreadingMixIn, http.server.HTTPServer):
    allow_reuse_address = True
    daemon_threads = True

class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        if self.path == '/auth':
            hdr = self.headers.get('Authorization', '')
            want = 'Basic ' + base64.b64encode(b'alice:s3cr3t').decode()
            if hdr == want:
                b = b'<!doctype html><html><head><title>Auth OK</title></head><body><div id=who>alice</div></body></html>'
                self.send_response(200)
                self.send_header('Content-Type', 'text/html')
                self.send_header('Content-Length', str(len(b)))
                self.end_headers()
                self.wfile.write(b)
            else:
                b = b'<!doctype html><html><head><title>Auth Required</title></head><body>denied</body></html>'
                self.send_response(401)
                self.send_header('WWW-Authenticate', 'Basic realm=\"EcefRealm\"')
                self.send_header('Content-Type', 'text/html')
                self.send_header('Content-Length', str(len(b)))
                self.end_headers()
                self.wfile.write(b)
        elif self.path == '/tls.html':
            b = b'<!doctype html><html><head><title>TLS OK</title></head><body><div id=ok>secure</div></body></html>'
            self.send_response(200)
            self.send_header('Content-Type', 'text/html')
            self.send_header('Content-Length', str(len(b)))
            self.end_headers()
            self.wfile.write(b)
        elif self.path == '/pixel.png':
            b = b'\\x89PNG\\r\\n\\x1a\\n'
            self.send_response(200)
            self.send_header('Content-Type', 'image/png')
            self.send_header('Content-Length', str(len(b)))
            self.end_headers()
            self.wfile.write(b)
        elif self.path == '/clean.html':
            b = (b'<!doctype html><html><head><meta charset=utf-8><title>Clean Page</title></head>'
                 b'<body style=margin:0><input id=fileinp type=file style=\"position:absolute;left:40px;top:40px;width:220px;height:50px\">'
                 b'<script>'
                 b'window.__fileContent = null;'
                 b'document.getElementById(\"fileinp\").addEventListener(\"change\", function(e){'
                 b'  var f = e.target.files && e.target.files[0];'
                 b'  if (!f) { window.__fileContent = \"none\"; return; }'
                 b'  var r = new FileReader();'
                 b'  r.onload = function(){ window.__fileContent = r.result; };'
                 b'  r.readAsText(f);'
                 b'});'
                 b'</script></body></html>')
            self.send_response(200)
            self.send_header('Content-Type', 'text/html')
            self.send_header('Content-Length', str(len(b)))
            self.end_headers()
            self.wfile.write(b)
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

import threading
threading.Thread(target=http_srv.serve_forever, daemon=True).start()
print(f'PORTS:{http_srv.server_address[1]}:{https_srv.server_address[1]}', flush=True)
https_srv.serve_forever()
")

(defvar ecef-test--uip-rs-ans "alice")
(defvar ecef-test--uip-rs-quit nil)
(defvar ecef-test--uip-pw-ans "s3cr3t")
(defvar ecef-test--uip-yn-ans nil)
(defvar ecef-test--uip-yn-count 0)
(defvar ecef-test--uip-yn-last-prompt "")
(defvar ecef-test--uip-rf-ans nil)
(defvar ecef-test--uip-rf-quit nil)

(advice-add 'read-string :override
            (lambda (_p &optional _init &rest _)
              (if ecef-test--uip-rs-quit (signal 'quit nil) ecef-test--uip-rs-ans)))
(advice-add 'read-passwd :override
            (lambda (_p &rest _) ecef-test--uip-pw-ans))
(advice-add 'yes-or-no-p :override
            (lambda (p)
              (setq ecef-test--uip-yn-count (1+ ecef-test--uip-yn-count)
                    ecef-test--uip-yn-last-prompt p)
              ecef-test--uip-yn-ans))
(advice-add 'read-file-name :override
            (lambda (_p &rest _)
              (if ecef-test--uip-rf-quit (signal 'quit nil) ecef-test--uip-rf-ans)))

(ecef-test-deftest
  (delete-other-windows)
  (let ((ssl-rc (call-process
                 "openssl" nil nil nil "req" "-x509" "-newkey" "rsa:2048"
                 "-keyout" ecef-test-uip-key "-out" ecef-test-uip-cert
                 "-days" "2" "-nodes" "-subj" "/CN=127.0.0.1")))
    (ecef-test-report "uip-cert-generated" (eq ssl-rc 0) (format "rc=%S" ssl-rc))
    (when (eq ssl-rc 0)
      (let* ((http-port nil)
             (https-port nil)
             (srv (make-process
                   :name "ecef-uip-server"
                   :buffer nil
                   :command (list "python3" "-u" "-c" ecef-test-uip--server-py
                                  ecef-test-uip-cert ecef-test-uip-key)
                   :filter (lambda (_p s)
                             (when (and (not http-port)
                                        (string-match "PORTS:\\([0-9]+\\):\\([0-9]+\\)" s))
                               (setq http-port (string-to-number (match-string 1 s))
                                     https-port (string-to-number (match-string 2 s)))))
                   :noquery t)))
        (push (lambda () (when (process-live-p srv) (delete-process srv)))
              ecef-test--cleanup-fns)
        (ecef-test-await (and http-port https-port) 10)
        (ecef-test-report "uip-server-started" (and (integerp http-port) (integerp https-port))
                          (format "http=%S https=%S" http-port https-port))
        (when (and http-port https-port)
          (let* ((http-base (format "http://127.0.0.1:%d" http-port))
                 (https-base (format "https://127.0.0.1:%d" https-port))
                 (buf (ecef-test-open (concat http-base "/clean.html") 25))
                 (vid (buffer-local-value 'ecef--id buf))
                 (xid (buffer-local-value 'ecef--xid buf)))
            (ecef-test-await-geom xid (selected-window) 8)

            ;; 1. HTTP Basic Auth: cancel/quit rejects cleanly without hanging
            (setq ecef-test--uip-rs-quit t)
            (let ((t1 (float-time)))
              (with-current-buffer buf (ecef-open (concat http-base "/auth")))
              (let ((req (ecef-test-await
                          (ecef-test-find-event ecef--evt-ui-request t1 vid
                                               (lambda (d) (equal (plist-get d :kind) "auth")))
                          10))
                    (done (ecef-test-await
                           (ecef-test-find-event ecef--evt-load-state t1 vid
                                                (lambda (d)
                                                  (member (plist-get d :state) '("succeeded" "failed"))))
                           10)))
                (ecef-test-report "uip-http-auth-cancel"
                                  (and req done (not (equal (buffer-local-value 'ecef--title buf) "Auth OK")))
                                  (format "req=%S state=%S title=%S"
                                          (and req t)
                                          (and done (plist-get (nth 4 done) :state))
                                          (buffer-local-value 'ecef--title buf)))))

            ;; 2. HTTP Basic Auth: valid credentials authenticate and load page
            (setq ecef-test--uip-rs-quit nil
                  ecef-test--uip-rs-ans "alice"
                  ecef-test--uip-pw-ans "s3cr3t")
            (let ((t2 (float-time)))
              (with-current-buffer buf (ecef-open (concat http-base "/auth")))
              (let ((req (ecef-test-await
                          (ecef-test-find-event ecef--evt-ui-request t2 vid
                                               (lambda (d) (equal (plist-get d :kind) "auth")))
                          10))
                    (loaded (ecef-test-await (equal (buffer-local-value 'ecef--title buf) "Auth OK") 10)))
                (ecef-test-report "uip-http-auth-accept"
                                  (and req loaded
                                       (equal (ecef-test-js vid "document.getElementById('who').textContent" 0) "alice"))
                                  (format "req=%S title=%S who=%S"
                                          (and req t)
                                          (buffer-local-value 'ecef--title buf)
                                          (ecef-test-js vid "document.getElementById('who') && document.getElementById('who').textContent" 0)))))

            ;; 3. TLS cert error: reject leaves page failed and not marked [insecure]
            (setq ecef-test--uip-yn-ans nil
                  ecef-test--uip-yn-count 0)
            (let ((t3 (float-time)))
              (with-current-buffer buf (ecef-open (concat https-base "/tls.html")))
              (let ((req (ecef-test-await
                          (ecef-test-find-event ecef--evt-ui-request t3 vid
                                               (lambda (d) (equal (plist-get d :kind) "cert")))
                          10))
                    (failed (ecef-test-await
                             (ecef-test-find-event ecef--evt-load-state t3 vid
                                                  (lambda (d) (equal (plist-get d :state) "failed")))
                             10)))
                (ecef-test-report "uip-tls-cert-reject"
                                  (and req failed
                                       (> ecef-test--uip-yn-count 0)
                                       (string-match-p "ERR_CERT_AUTHORITY_INVALID" ecef-test--uip-yn-last-prompt)
                                       (string-match-p "CN=127\\.0\\.0\\.1" ecef-test--uip-yn-last-prompt)
                                       (string-match-p "Issuer=" ecef-test--uip-yn-last-prompt)
                                       (string-match-p "Expires=" ecef-test--uip-yn-last-prompt)
                                       (string-match-p "this session only" ecef-test--uip-yn-last-prompt)
                                       (not (buffer-local-value 'ecef--cert-overridden buf)))
                                  (format "req=%S failed=%S yn=%d overridden=%S prompt=%S"
                                          (and req t) (and failed t) ecef-test--uip-yn-count
                                          (buffer-local-value 'ecef--cert-overridden buf)
                                          ecef-test--uip-yn-last-prompt))))

            ;; 4. TLS cert error: accept loads page and displays [insecure] in mode-line
            (setq ecef-test--uip-yn-ans t
                  ecef-test--uip-yn-count 0)
            (let ((t4 (float-time)))
              (with-current-buffer buf (ecef-open (concat https-base "/tls.html")))
              (let ((req (ecef-test-await
                          (ecef-test-find-event ecef--evt-ui-request t4 vid
                                               (lambda (d) (equal (plist-get d :kind) "cert")))
                          10))
                    (loaded (ecef-test-await
                             (and (equal (buffer-local-value 'ecef--title buf) "TLS OK")
                                  (ecef-test-find-event ecef--evt-load-state t4 vid
                                                       (lambda (d) (equal (plist-get d :state) "succeeded"))))
                             10))
                    (ml (with-current-buffer buf (ecef--mode-line))))
                (ecef-test-report "uip-tls-cert-accept-insecure-modeline"
                                  (and req loaded
                                       (> ecef-test--uip-yn-count 0)
                                       (buffer-local-value 'ecef--cert-overridden buf)
                                       (string-match-p (regexp-quote "[insecure]") ml))
                                  (format "req=%S title=%S ml=%S"
                                          (and req t) (buffer-local-value 'ecef--title buf) ml))))

            ;; 5. Navigating away to clean localhost HTTP clears [insecure]
            (let ((t5 (float-time))
                  (clean-url (concat http-base "/clean.html")))
              (with-current-buffer buf (ecef-open clean-url))
              (let ((loaded (ecef-test-await
                             (ecef-test-find-event ecef--evt-load-state t5 vid
                                                  (lambda (d)
                                                    (and (equal (plist-get d :state) "succeeded")
                                                         (equal (plist-get d :url) clean-url))))
                             10))
                    (ml (with-current-buffer buf (ecef--mode-line))))
                (ecef-test-report "uip-tls-nav-clears-insecure"
                                  (and loaded
                                       (not (buffer-local-value 'ecef--cert-overridden buf))
                                       (not (string-match-p (regexp-quote "[insecure]") ml)))
                                  (format "loaded=%S overridden=%S ml=%S"
                                          (and loaded t)
                                          (buffer-local-value 'ecef--cert-overridden buf) ml))))

            ;; 6. Subresource TLS cert error (different host: localhost vs 127.0.0.1) auto-rejects without prompt
            (setq ecef-test--uip-yn-count 0)
            (ecef-test-js
             vid
             (format "(function(){window.__subRes='pending';var i=new Image();i.onload=function(){window.__subRes='ok';};i.onerror=function(){window.__subRes='err';};i.src='https://localhost:%d/pixel.png';var f=document.createElement('iframe');f.src='https://localhost:%d/tls.html';document.body.appendChild(f);})()" https-port https-port)
             0)
            (let ((sub (ecef-test-await
                        (let ((r (ecef-test-js vid "window.__subRes" 0)))
                          (and (stringp r) (not (equal r "pending")) r))
                        8)))
              (ecef-test-report "uip-tls-subresource-auto-reject"
                                (and (equal sub "err") (= ecef-test--uip-yn-count 0))
                                (format "sub=%S prompts=%d" sub ecef-test--uip-yn-count)))

            ;; 7. File chooser (<input type=file>) E2E through Emacs: cancel + accept
            (ecef-test-await-geom xid (selected-window) 6)
            (let* ((info (ecef-test-x-info xid))
                   (r (ecef-test-js vid "(function(){var b=document.getElementById('fileinp').getBoundingClientRect();return [Math.round(b.left+40),Math.round(b.top+b.height/2)];})()" 0))
                   (cx (+ (or (plist-get info :abs-x) 0) (nth 0 r)))
                   (cy (+ (or (plist-get info :abs-y) 0) (nth 1 r))))
              ;; 7a. Cancel
              (setq ecef-test--uip-rf-quit t)
              (let ((t6 (float-time)))
                (ecef-test-xdotool "mousemove" "--sync" (number-to-string cx) (number-to-string cy) "click" "1")
                (let ((req (ecef-test-await
                            (ecef-test-find-event ecef--evt-ui-request t6 vid
                                                 (lambda (d) (equal (plist-get d :kind) "file_dialog")))
                            8)))
                  (ecef-test-sleep 0.2)
                  (ecef-test-report "uip-file-chooser-cancel"
                                    (and req
                                         (eql (ecef-test-js vid "document.getElementById('fileinp').files.length" 0) 0)
                                         (eql (ecef-test-js vid "1+1" 0) 2))
                                    (format "req=%S files=%S"
                                            (and req t)
                                            (ecef-test-js vid "document.getElementById('fileinp').files.length" 0)))))
              ;; 7b. Accept
              (setq ecef-test--uip-rf-quit nil
                    ecef-test--uip-rf-ans ecef-test-uip-upload)
              (let ((t7 (float-time))
                    (req nil)
                    (fc nil))
                (ecef-test-xdotool "mousemove" "--sync" (number-to-string cx) (number-to-string cy) "click" "1")
                (setq req (ecef-test-await
                           (ecef-test-find-event ecef--evt-ui-request t7 vid
                                                (lambda (d) (equal (plist-get d :kind) "file_dialog")))
                           8))
                (setq fc (ecef-test-await
                          (let ((v (ecef-test-js vid "window.__fileContent" 0)))
                            (and (equal v "ECEF_UPLOAD_DATA_42") v))
                          8))
                (let ((fname (ecef-test-js vid "document.getElementById('fileinp').files[0] && document.getElementById('fileinp').files[0].name" 0)))
                  (ecef-test-report "uip-file-chooser-accept"
                                    (and req
                                         (equal fname "upload-sample.txt")
                                         (equal fc "ECEF_UPLOAD_DATA_42"))
                                    (format "req=%S name=%S content=%S"
                                            (and req t) fname fc)))))))))))

;;; ui-prompts.el ends here
