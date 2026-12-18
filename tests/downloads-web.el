;;; downloads-web.el --- E2E web/Drive-style download suite for ecef  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;
;; Engine-agnostic local HTTP E2E coverage for web/Drive/Docs download patterns:
;; 1. blob: URL via <a download>
;; 2. data: URL download
;; 3. <a download="renamed.bin"> rename attribute
;; 4. Download started from a hidden <iframe> (display:none / visibility:hidden / zero-size)
;; 5. Download started from a window.open popup that self-closes
;; 6. 302 redirect chain ending in Content-Disposition: attachment
;; 7. Download requiring HTTP cookies set by a prior page (403 without cookie)
;; 8. Interstitial HTML form POST ("Download anyway") leading to attachment
;; 9. Server-side generated valid .zip after server delay (1.2s)

(require 'ecef-test-lib)

(defconst ecef-test-dlw--server-py
  "import base64, http.server, io, os, socketserver, sys, time, urllib.parse, zipfile

EXP_DIR = sys.argv[1]
os.makedirs(EXP_DIR, exist_ok=True)

def build_zip_bytes():
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, 'w', compression=zipfile.ZIP_DEFLATED) as zf:
        zi1 = zipfile.ZipInfo('manifest.txt', date_time=(2026, 1, 2, 3, 4, 5))
        zf.writestr(zi1, b'ecef-downloads-web-manifest\\n')
        zi2 = zipfile.ZipInfo('nested/payload.bin', date_time=(2026, 1, 2, 3, 4, 6))
        zf.writestr(zi2, bytes(range(256)) * 4)
    return buf.getvalue()

PAYLOADS = {
    'blob': bytes(range(256)) * 8 + b'\\x00ECEF_BLOB_END\\xff\\xfe',
    'data': b'\\x00\\x01\\x02ECEF_DATA_URL\\xfe\\xff' * 64,
    'rename': b'RENAME_HDR\\x00' + bytes(range(255, -1, -1)) * 6,
    'iframe': b'IFRAME_HIDDEN_DL\\x00\\r\\n' + bytes(range(256)) * 5,
    'popup': b'POPUP_AUTOCLOSE_DL\\x00' + bytes(range(256)) * 6,
    'redir': b'REDIR_CHAIN_DRIVE\\x00' + bytes(range(256)) * 7,
    'cookie': b'COOKIE_GATED_SECRET\\x00' + bytes(range(256)) * 5,
    'post': b'INTERSTITIAL_POST_ANYWAY\\x00' + bytes(range(256)) * 6,
    'zip': build_zip_bytes(),
}

for k, v in PAYLOADS.items():
    with open(os.path.join(EXP_DIR, k + '.bin'), 'wb') as f:
        f.write(v)

BLOB_B64 = base64.b64encode(PAYLOADS['blob']).decode('ascii')
DATA_B64 = base64.b64encode(PAYLOADS['data']).decode('ascii')

COOKIE_NAME = 'ecef_dl_auth'
COOKIE_VAL = 'sess_tok_98765'

def has_valid_cookie(headers):
    raw = headers.get('Cookie', '')
    for part in raw.split(';'):
        kv = part.strip().split('=', 1)
        if len(kv) == 2 and kv[0].strip() == COOKIE_NAME and kv[1].strip() == COOKIE_VAL:
            return True
    return False

class Srv(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True

class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def send_bytes(self, code, ctype, data, extra_headers=None):
        self.send_response(code)
        self.send_header('Content-Type', ctype)
        self.send_header('Cache-Control', 'no-store')
        if extra_headers:
            for k, v in extra_headers:
                self.send_header(k, v)
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path == '/page':
            html = f'''<!doctype html><html><head><meta charset=\"utf-8\"><title>DLWeb</title></head>
<body style=\"margin:0;padding:8px;font-family:sans-serif\">
<div><a id=\"btn-blob\" download=\"blob-sample.bin\" href=\"#\">Blob DL</a></div>
<div><a id=\"btn-data\" download=\"data-sample.bin\" href=\"data:application/octet-stream;base64,{DATA_B64}\">Data DL</a></div>
<div><a id=\"btn-rename\" href=\"/raw-payload.dat\" download=\"renamed.bin\">Rename DL</a></div>
<div><button id=\"btn-iframe\" type=\"button\">Hidden Iframe DL</button></div>
<div><button id=\"btn-popup\" type=\"button\">Popup Self-Close DL</button></div>
<div><a id=\"btn-redir\" href=\"/redir-1\">Redirect Chain DL</a></div>
<div><a id=\"btn-interstitial\" href=\"/interstitial\">Interstitial Page</a></div>
<div><a id=\"btn-zip\" href=\"/delayed-zip\">Delayed ZIP DL</a></div>
<script>
(function(){{
  var raw = atob('{BLOB_B64}');
  var u8 = new Uint8Array(raw.length);
  for (var i = 0; i < raw.length; i++) u8[i] = raw.charCodeAt(i);
  var blob = new Blob([u8], {{type: 'application/octet-stream'}});
  document.getElementById('btn-blob').href = URL.createObjectURL(blob);

  document.getElementById('btn-iframe').addEventListener('click', function(){{
    var old = document.getElementById('dl-hidden-frame');
    if (old) old.remove();
    var fr = document.createElement('iframe');
    fr.id = 'dl-hidden-frame';
    fr.style.display = 'none';
    fr.style.visibility = 'hidden';
    fr.style.width = '0px';
    fr.style.height = '0px';
    fr.style.border = '0';
    fr.src = '/iframe-dl';
    document.body.appendChild(fr);
  }});

  document.getElementById('btn-popup').addEventListener('click', function(){{
    window.open('/popup-dl-page', '_blank', 'width=420,height=320');
  }});
}})();
</script></body></html>'''.encode('utf-8')
            self.send_bytes(200, 'text/html; charset=utf-8', html)
        elif self.path == '/raw-payload.dat':
            self.send_bytes(200, 'application/octet-stream', PAYLOADS['rename'])
        elif self.path == '/iframe-dl':
            self.send_bytes(200, 'application/octet-stream', PAYLOADS['iframe'],
                            [('Content-Disposition', 'attachment; filename=\"iframe-hidden.bin\"')])
        elif self.path == '/popup-dl-page':
            html = (b'<!doctype html><html><head><meta charset=\"utf-8\"><title>Popup DL</title></head>'
                    b'<body><p>Starting download...</p>'
                    b'<iframe style=\"display:none\" src=\"/popup-dl\"></iframe>'
                    b'<script>setTimeout(function(){ window.close(); }, 120);</script>'
                    b'</body></html>')
            self.send_bytes(200, 'text/html; charset=utf-8', html)
        elif self.path == '/popup-dl':
            data = PAYLOADS['popup']
            self.send_response(200)
            self.send_header('Content-Type', 'application/octet-stream')
            self.send_header('Content-Disposition', 'attachment; filename=\"popup-autoclose.bin\"')
            self.send_header('Content-Length', str(len(data)))
            self.send_header('Cache-Control', 'no-store')
            self.end_headers()
            mid = len(data) // 2
            try:
                self.wfile.write(data[:mid])
                self.wfile.flush()
                time.sleep(0.25)
                self.wfile.write(data[mid:])
                self.wfile.flush()
            except OSError:
                pass
        elif self.path == '/redir-1':
            self.send_response(302)
            self.send_header('Location', '/redir-2')
            self.send_header('Cache-Control', 'no-store')
            self.end_headers()
        elif self.path == '/redir-2':
            self.send_response(302)
            self.send_header('Location', '/redir-3')
            self.send_header('Cache-Control', 'no-store')
            self.end_headers()
        elif self.path == '/redir-3':
            self.send_response(302)
            self.send_header('Location', '/redir-final')
            self.send_header('Cache-Control', 'no-store')
            self.end_headers()
        elif self.path == '/redir-final':
            self.send_bytes(200, 'application/octet-stream', PAYLOADS['redir'],
                            [('Content-Disposition', 'attachment; filename=\"drive-redir.bin\"')])
        elif self.path == '/cookie-login':
            html = (b'<!doctype html><html><head><meta charset=\"utf-8\"><title>Cookie Page</title></head>'
                    b'<body><a id=\"btn-cookie-dl\" href=\"/cookie-dl\">Download With Cookie</a></body></html>')
            self.send_bytes(200, 'text/html; charset=utf-8', html,
                            [('Set-Cookie', f'{COOKIE_NAME}={COOKIE_VAL}; Path=/; HttpOnly')])
        elif self.path == '/cookie-dl':
            if not has_valid_cookie(self.headers):
                self.send_bytes(403, 'text/plain; charset=utf-8', b'forbidden: missing cookie')
            else:
                self.send_bytes(200, 'application/octet-stream', PAYLOADS['cookie'],
                                [('Content-Disposition', 'attachment; filename=\"cookie-gated.bin\"')])
        elif self.path == '/interstitial':
            html = (b'<!doctype html><html><head><meta charset=\"utf-8\"><title>Virus Scan Warning</title></head>'
                    b'<body><p>Cannot scan file for viruses.</p>'
                    b'<form method=\"POST\" action=\"/interstitial-dl\">'
                    b'<input type=\"hidden\" name=\"confirm\" value=\"t\">'
                    b'<input type=\"hidden\" name=\"id\" value=\"doc-88\">'
                    b'<button id=\"btn-dl-anyway\" type=\"submit\">Download anyway</button>'
                    b'</form></body></html>')
            self.send_bytes(200, 'text/html; charset=utf-8', html)
        elif self.path == '/delayed-zip':
            time.sleep(1.2)
            self.send_bytes(200, 'application/zip', PAYLOADS['zip'],
                            [('Content-Disposition', 'attachment; filename=\"generated.zip\"')])
        else:
            self.send_bytes(404, 'text/plain', b'not found')

    def do_POST(self):
        length = int(self.headers.get('Content-Length', '0') or '0')
        body = self.rfile.read(length).decode('utf-8', errors='replace')
        params = urllib.parse.parse_qs(body)
        if self.path == '/interstitial-dl' and params.get('confirm') == ['t'] and params.get('id') == ['doc-88']:
            self.send_bytes(200, 'application/octet-stream', PAYLOADS['post'],
                            [('Content-Disposition', 'attachment; filename=\"anyway-post.bin\"')])
        else:
            self.send_bytes(400, 'text/plain', b'bad interstitial post')

srv = Srv(('127.0.0.1', 0), H)
print('PORT:' + str(srv.server_address[1]), flush=True)
srv.serve_forever()
")

(defvar ecef-test-dlw--prompt-calls nil)
(defvar ecef-test-dlw--prompt-handler nil)

(defun ecef-test-dlw--read-bytes (path)
  "Read raw unibyte contents of PATH, or nil if missing."
  (when (and (stringp path) (file-exists-p path))
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert-file-contents-literally path)
      (buffer-string))))

(defun ecef-test-dlw--view-buffers ()
  "Return all live `ecef-mode' or `ecef-page-mode' buffers."
  (seq-filter (lambda (b)
                (and (buffer-live-p b)
                     (or (eq (buffer-local-value 'major-mode b) 'ecef-mode)
                         (buffer-local-value 'ecef-page-mode b))))
              (buffer-list)))

(defun ecef-test-dlw--clean-state-p (main-buf)
  "Return non-nil when MAIN-BUF is the sole view and is displayed cleanly."
  (let ((vbufs (ecef-test-dlw--view-buffers))
        (main-vid (buffer-local-value 'ecef--id main-buf)))
    (and (= (hash-table-count ecef--views) 1)
         (eq (gethash main-vid ecef--views) main-buf)
         (= (length vbufs) 1)
         (eq (car vbufs) main-buf)
         (eq (window-buffer (selected-window)) main-buf))))

(defun ecef-test-dlw--zip-valid-p (path)
  "Return non-nil if PATH is a valid ZIP archive containing expected entries."
  (when (and (stringp path) (file-exists-p path))
    (eq 0 (call-process
           "python3" nil nil nil "-c"
           "import sys, zipfile
with zipfile.ZipFile(sys.argv[1], 'r') as z:
    assert z.testzip() is None
    assert z.read('manifest.txt') == b'ecef-downloads-web-manifest\\n'
    assert z.read('nested/payload.bin') == bytes(range(256)) * 4
"
           path))))

(iter-defun ecef-test-dlw--run-case
    (buf vid dl-dir exp-dir case-name expected-key expected-filename mode trigger
         &optional timeout extra-ok-fn)
  "Run one download case and assert prompt/save, exact bytes, and clean buffers."
  (let ((t0 (float-time))
        (exp-path (expand-file-name expected-filename dl-dir))
        (exp-bytes (ecef-test-dlw--read-bytes
                    (expand-file-name (concat expected-key ".bin") exp-dir))))
    (when (file-exists-p exp-path)
      (delete-file exp-path))
    (setq ecef-test-dlw--prompt-calls nil)
    (if (eq mode 'prompt)
        (setq ecef-download-action-alist nil
              ecef-test-dlw--prompt-handler
              (lambda (_p dir initial)
                (expand-file-name (or initial expected-filename) dir)))
      (setq ecef-download-action-alist '((".*" . ecef-download-save))
            ecef-test-dlw--prompt-handler nil))
    (cond
     ((stringp trigger)
      (ecef-test-js vid trigger 0))
     ((and (consp trigger) (eq (car trigger) :click))
      (iter-yield-from (ecef-test-click-selector buf (cdr trigger) 10)))
     (t
      (error "Unknown trigger spec: %S" trigger)))
    (let* ((ev (ecef-test-await
                (ecef-test-find-event ecef--evt-download t0 nil
                                     (lambda (d) (equal (plist-get d :state) "completed")))
                (or timeout 15)))
           (dl-path (and ev (plist-get (nth 4 ev) :path)))
           (got-bytes (ecef-test-dlw--read-bytes exp-path))
           (bytes-ok (and (stringp exp-bytes) (stringp got-bytes)
                          (equal got-bytes exp-bytes)))
           (prompt-ok
            (if (eq mode 'prompt)
                (and (= (length ecef-test-dlw--prompt-calls) 1)
                     (string-match-p (regexp-quote expected-filename)
                                     (nth 0 (car ecef-test-dlw--prompt-calls)))
                     (equal (file-name-as-directory
                             (expand-file-name (nth 1 (car ecef-test-dlw--prompt-calls))))
                            dl-dir)
                     (equal (nth 2 (car ecef-test-dlw--prompt-calls)) expected-filename))
              (= (length ecef-test-dlw--prompt-calls) 0)))
           (extra-ok (if extra-ok-fn (funcall extra-ok-fn exp-path) t))
           (clean-ok (ecef-test-await (ecef-test-dlw--clean-state-p buf) 8)))
      (ecef-test-report
       case-name
       (and ev (equal dl-path exp-path) bytes-ok prompt-ok extra-ok clean-ok)
       (format "ev=%S path=%S exp=%S bytes=%S(%S/%S) prompt=%S extra=%S clean=%S views=%d"
               (and ev t) dl-path exp-path bytes-ok
               (and got-bytes (length got-bytes))
               (and exp-bytes (length exp-bytes))
               prompt-ok extra-ok clean-ok
               (hash-table-count ecef--views))))))

(ecef-test-deftest
  (delete-other-windows)
  (let* ((dl-dir (file-name-as-directory (expand-file-name "dlw-files" ecef-test-out-dir)))
         (exp-dir (file-name-as-directory (expand-file-name "dlw-expected" ecef-test-out-dir)))
         (port nil)
         (srv (make-process
               :name "ecef-dlw-server"
               :buffer nil
               :command (list "python3" "-u" "-c" ecef-test-dlw--server-py exp-dir)
               :filter (lambda (_p s)
                         (when (and (not port) (string-match "PORT:\\([0-9]+\\)" s))
                           (setq port (string-to-number (match-string 1 s)))))
               :noquery t))
         (orig-dir ecef-download-directory)
         (orig-alist ecef-download-action-alist)
         (rf-advice
          (lambda (prompt &optional dir _def _must initial _pred)
            (push (list prompt dir initial) ecef-test-dlw--prompt-calls)
            (if ecef-test-dlw--prompt-handler
                (funcall ecef-test-dlw--prompt-handler prompt dir initial)
              (error "Unexpected read-file-name prompt: %s" prompt)))))
    (make-directory dl-dir t)
    (make-directory exp-dir t)
    (setq ecef-test-dlw--prompt-calls nil
          ecef-test-dlw--prompt-handler nil)
    (advice-add 'read-file-name :override rf-advice)
    (push (lambda ()
            (advice-remove 'read-file-name rf-advice)
            (setq ecef-test-dlw--prompt-calls nil
                  ecef-test-dlw--prompt-handler nil
                  ecef-download-directory orig-dir
                  ecef-download-action-alist orig-alist)
            (when (process-live-p srv) (delete-process srv)))
          ecef-test--cleanup-fns)
    (setq ecef-download-directory dl-dir)
    (ecef-test-await port 10)
    (ecef-test-report "dlw-server-started" (integerp port) (format "port=%S" port))
    (when (integerp port)
      (let* ((base (format "http://127.0.0.1:%d" port))
             (buf (ecef-test-open (concat base "/page") 25))
             (vid (buffer-local-value 'ecef--id buf)))

        (iter-yield-from (ecef-test-wait-idle buf 10 50))

        ;; 1. blob: URL via <a download> (interactive save-as prompt)
        (iter-yield-from
         (ecef-test-dlw--run-case
          buf vid dl-dir exp-dir "dlw-1-blob-url" "blob" "blob-sample.bin" 'prompt
          "document.getElementById('btn-blob').click(); 1"))

        ;; 2. data: URL download (configured auto-save)
        (iter-yield-from
         (ecef-test-dlw--run-case
          buf vid dl-dir exp-dir "dlw-2-data-url" "data" "data-sample.bin" 'autosave
          "document.getElementById('btn-data').click(); 1"))

        ;; 3. <a download="renamed.bin"> rename attribute (interactive save-as prompt)
        (iter-yield-from
         (ecef-test-dlw--run-case
          buf vid dl-dir exp-dir "dlw-3-a-download-rename" "rename" "renamed.bin" 'prompt
          "document.getElementById('btn-rename').click(); 1"))

        ;; 4. Download started from a hidden <iframe> (configured auto-save)
        (iter-yield-from
         (ecef-test-dlw--run-case
          buf vid dl-dir exp-dir "dlw-4-hidden-iframe" "iframe" "iframe-hidden.bin" 'autosave
          "document.getElementById('btn-iframe').click(); 1"))

        ;; 5. Download started from a window.open popup that self-closes (Drive/Docs pattern)
        (iter-yield-from (ecef-test-wait-selector buf "#btn-popup" 5))
        (let ((t5-click (float-time))
              (exp-path (expand-file-name "popup-autoclose.bin" dl-dir))
              (exp-bytes (ecef-test-dlw--read-bytes (expand-file-name "popup.bin" exp-dir))))
          (when (file-exists-p exp-path) (delete-file exp-path))
          (setq ecef-test-dlw--prompt-calls nil
                ecef-download-action-alist '((".*" . ecef-download-save))
                ecef-test-dlw--prompt-handler nil)
          (iter-yield-from (ecef-test-click-selector buf "#btn-popup" 10))
          (let* ((pop-ev (ecef-test-await
                          (ecef-test-find-event ecef--evt-new-view t5-click) 10))
                 (pop-id (and pop-ev (nth 2 pop-ev)))
                 (dl-ev (ecef-test-await
                         (ecef-test-find-event ecef--evt-download t5-click nil
                                              (lambda (d) (equal (plist-get d :state) "completed")))
                         15))
                 (close-ev (and pop-id
                                (ecef-test-await
                                 (ecef-test-find-event ecef--evt-close-requested t5-click pop-id)
                                 10)))
                 (clean-ok (ecef-test-await (ecef-test-dlw--clean-state-p buf) 10))
                 (dl-path (and dl-ev (plist-get (nth 4 dl-ev) :path)))
                 (got-bytes (ecef-test-dlw--read-bytes exp-path))
                 (bytes-ok (and (stringp exp-bytes) (stringp got-bytes)
                                (equal got-bytes exp-bytes))))
            (ecef-test-report
             "dlw-5-popup-self-close"
             (and pop-ev dl-ev close-ev clean-ok
                  (equal dl-path exp-path) bytes-ok (= (length ecef-test-dlw--prompt-calls) 0))
             (format "pop=%S dl=%S close=%S clean=%S path=%S bytes=%S(%S/%S) views=%d"
                     (and pop-ev t) (and dl-ev t) (and close-ev t) clean-ok
                     dl-path bytes-ok
                     (and got-bytes (length got-bytes))
                     (and exp-bytes (length exp-bytes))
                     (hash-table-count ecef--views)))))

        ;; 6. 302 redirect chain ending in Content-Disposition: attachment (interactive save-as prompt)
        (iter-yield-from
         (ecef-test-dlw--run-case
          buf vid dl-dir exp-dir "dlw-6-redirect-chain" "redir" "drive-redir.bin" 'prompt
          "document.getElementById('btn-redir').click(); 1"))

        ;; 7. Download requiring HTTP cookies set by prior page (403 without cookie)
        (ecef-test-js vid
                      "window.__cookie403=null;fetch('/cookie-dl').then(function(r){window.__cookie403=r.status;});1"
                      0)
        (let ((st403 nil))
          (ecef-test-await
           (let ((v (ecef-test-js vid "window.__cookie403" 0 5)))
             (when (integerp v) (setq st403 v)))
           10)
          (let ((t7-nav (float-time)))
            (with-current-buffer buf (ecef-open (concat base "/cookie-login")))
            (ecef-test-await
             (ecef-test-find-event ecef--evt-load-state t7-nav vid
                                  (lambda (d) (equal (plist-get d :state) "succeeded")))
             10))
          (iter-yield-from (ecef-test-wait-selector buf "#btn-cookie-dl" 10))
          (iter-yield-from
           (ecef-test-dlw--run-case
            buf vid dl-dir exp-dir "dlw-7-cookie-gated" "cookie" "cookie-gated.bin" 'autosave
            "document.getElementById('btn-cookie-dl').click(); 1"
            15
            (lambda (_p) (eql st403 403)))))

        ;; 8. Interstitial HTML form POST ("Download anyway") leading to attachment
        (let ((t8-nav (float-time)))
          (with-current-buffer buf (ecef-open (concat base "/interstitial")))
          (ecef-test-await
           (ecef-test-find-event ecef--evt-load-state t8-nav vid
                                (lambda (d) (equal (plist-get d :state) "succeeded")))
           10))
        (iter-yield-from (ecef-test-wait-selector buf "#btn-dl-anyway" 10))
        (iter-yield-from
         (ecef-test-dlw--run-case
          buf vid dl-dir exp-dir "dlw-8-interstitial-post" "post" "anyway-post.bin" 'prompt
          '(:click . "#btn-dl-anyway")))

        ;; 9. Server-side generated valid .zip after 1.2s server delay
        (let ((t9-nav (float-time)))
          (with-current-buffer buf (ecef-open (concat base "/page")))
          (ecef-test-await
           (ecef-test-find-event ecef--evt-load-state t9-nav vid
                                (lambda (d) (equal (plist-get d :state) "succeeded")))
           10))
        (iter-yield-from (ecef-test-wait-selector buf "#btn-zip" 10))
        (iter-yield-from
         (ecef-test-dlw--run-case
          buf vid dl-dir exp-dir "dlw-9-delayed-zip" "zip" "generated.zip" 'autosave
          "document.getElementById('btn-zip').click(); 1"
          20
          #'ecef-test-dlw--zip-valid-p))))))

;;; downloads-web.el ends here
