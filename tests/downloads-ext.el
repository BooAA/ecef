;;; downloads-ext.el --- E2E attachment PDF, inline PDF, and concurrent download progress  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;
;; Closes partial downloads.el gaps:
;; - Content-Disposition: attachment PDF triggers download instead of inline viewer
;; - Inline PDF (no Content-Disposition: attachment) opens inline with 0 downloads
;; - Concurrent downloads in the same view track independent progress & complete intact
;; - Cancelling one concurrent download lets the other finish

(require 'ecef-test-lib)

(defconst ecef-test-dlx--server-py
  "import http.server, socketserver, time

def make_min_pdf():
    objs = [
        b'1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\\n',
        b'2 0 obj<</Type/Pages/Kids[3 0 R]/Count 1>>endobj\\n',
        b'3 0 obj<</Type/Page/MediaBox[0 0 200 200]/Parent 2 0 R>>endobj\\n',
    ]
    out = bytearray(b'%PDF-1.4\\n')
    offs = []
    for o in objs:
        offs.append(len(out))
        out += o
    xref = len(out)
    out += f'xref\\n0 {len(objs)+1}\\n0000000000 65535 f \\n'.encode()
    for off in offs:
        out += f'{off:010d} 00000 n \\n'.encode()
    out += f'trailer<</Size {len(objs)+1}/Root 1 0 R>>\\nstartxref\\n{xref}\\n%%EOF\\n'.encode()
    return bytes(out)

MIN_PDF = make_min_pdf()

class Srv(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True

class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def send_stream(self, name, byte_ch, chunks, chunk_sz, delay):
        total = chunks * chunk_sz
        self.send_response(200)
        self.send_header('Content-Type', 'application/octet-stream')
        self.send_header('Content-Disposition', f'attachment; filename=\"{name}\"')
        self.send_header('Content-Length', str(total))
        self.end_headers()
        blk = byte_ch * chunk_sz
        try:
            for _ in range(chunks):
                self.wfile.write(blk)
                self.wfile.flush()
                time.sleep(delay)
        except OSError:
            pass
    def do_GET(self):
        if self.path == '/page':
            b = (b'<!doctype html><html><head><title>DLX</title></head><body>'
                 b'<a id=c1 href=/conc1 download=conc-one.bin>C1</a>'
                 b'<a id=c2 href=/conc2 download=conc-two.bin>C2</a>'
                 b'<a id=s1 href=/slow1 download=slow-one.bin>S1</a>'
                 b'<a id=s2 href=/fast2 download=fast-two.bin>S2</a>'
                 b'</body></html>')
            self.send_response(200)
            self.send_header('Content-Type', 'text/html')
            self.send_header('Content-Length', str(len(b)))
            self.end_headers()
            self.wfile.write(b)
        elif self.path == '/pdf-attach':
            self.send_response(200)
            self.send_header('Content-Type', 'application/pdf')
            self.send_header('Content-Disposition', 'Attachment; filename=\"statement.pdf\"')
            self.send_header('Content-Length', str(len(MIN_PDF)))
            self.end_headers()
            self.wfile.write(MIN_PDF)
        elif self.path == '/pdf-inline.pdf':
            self.send_response(200)
            self.send_header('Content-Type', 'application/pdf')
            self.send_header('Content-Length', str(len(MIN_PDF)))
            self.end_headers()
            self.wfile.write(MIN_PDF)
        elif self.path == '/conc1':
            self.send_stream('conc-one.bin', b'A', 12, 256 * 1024, 0.06)
        elif self.path == '/conc2':
            self.send_stream('conc-two.bin', b'B', 16, 256 * 1024, 0.06)
        elif self.path == '/slow1':
            self.send_stream('slow-one.bin', b'S', 200, 65536, 0.05)
        elif self.path == '/fast2':
            self.send_stream('fast-two.bin', b'F', 8, 128 * 1024, 0.04)
        else:
            self.send_response(404)
            self.end_headers()

srv = Srv(('127.0.0.1', 0), H)
print('PORT:' + str(srv.server_address[1]), flush=True)
srv.serve_forever()
")

(defun ecef-test-dlx--find (name)
  "Return the most recent download plist for NAME."
  (cdr (seq-find (lambda (cell) (equal (plist-get (cdr cell) :filename) name))
                 ecef--downloads)))

(defun ecef-test-dlx--events (since vid dl-id &optional state)
  "Return download events for VID and DL-ID since SINCE, optionally matching STATE."
  (seq-filter (lambda (ev)
                (and (>= (car ev) since)
                     (= (nth 1 ev) ecef--evt-download)
                     (= (nth 2 ev) vid)
                     (let ((d (nth 4 ev)))
                       (and (eql (plist-get d :id) dl-id)
                            (or (null state)
                                (equal (plist-get d :state) state))))))
              ecef-test--events))

(ecef-test-deftest
  (let* ((dl-dir (file-name-as-directory (expand-file-name "dlx-files" ecef-test-out-dir)))
         (port nil)
         (srv (make-process
               :name "ecef-dlx-server"
               :buffer nil
               :command (list "python3" "-u" "-c" ecef-test-dlx--server-py)
               :filter (lambda (_p s)
                         (when (and (not port) (string-match "PORT:\\([0-9]+\\)" s))
                           (setq port (string-to-number (match-string 1 s)))))
               :noquery t))
         (orig-dir ecef-download-directory)
         (orig-alist ecef-download-action-alist))
    (make-directory dl-dir t)
    (push (lambda ()
            (setq ecef-download-directory orig-dir
                  ecef-download-action-alist orig-alist)
            (when (process-live-p srv) (delete-process srv)))
          ecef-test--cleanup-fns)
    (setq ecef-download-directory dl-dir
          ecef-download-action-alist '((".*" . ecef-download-save)))
    (ecef-test-await port 10)
    (ecef-test-report "dlx-server-started" (integerp port) (format "port=%S" port))
    (when (integerp port)
      (let* ((base (format "http://127.0.0.1:%d" port))
             (buf (ecef-test-open (concat base "/page") 25))
             (vid (buffer-local-value 'ecef--id buf)))

        ;; 1. Content-Disposition: attachment PDF triggers download, not inline viewer
        (let ((t1 (float-time)))
          (with-current-buffer buf (ecef-open (concat base "/pdf-attach")))
          (let* ((ev (ecef-test-await
                      (ecef-test-find-event ecef--evt-download t1 vid
                                           (lambda (d) (equal (plist-get d :state) "completed")))
                      15))
                 (path (expand-file-name "statement.pdf" dl-dir))
                 (data (and (file-exists-p path)
                            (with-temp-buffer
                              (set-buffer-multibyte nil)
                              (insert-file-contents-literally path)
                              (buffer-string))))
                 (cur-url (buffer-local-value 'ecef--url buf)))
            (ecef-test-report "dlx-pdf-attachment"
                              (and ev
                                   (stringp data) (string-prefix-p "%PDF-1.4" data)
                                   (not (string-suffix-p "/pdf-attach" cur-url)))
                              (format "ev=%S url=%S prefix=%S"
                                      (and ev t) cur-url
                                      (and (stringp data) (substring data 0 (min 8 (length data))))))))

        ;; 2a. Inline PDF (no Content-Disposition: attachment) renders inline with 0 downloads
        ;;     when `ecef-pdf-viewer' is non-nil (default).
        (let ((t2a (float-time))
              (dl-before (length ecef--downloads)))
          (with-current-buffer buf (ecef-open (concat base "/pdf-inline.pdf")))
          (let* ((loaded (ecef-test-await
                          (ecef-test-find-event ecef--evt-load-state t2a vid
                                               (lambda (d) (equal (plist-get d :state) "succeeded")))
                          15))
                 (ct (ecef-test-js vid "document.contentType" 0))
                 (dl-ev (ecef-test-find-event ecef--evt-download t2a vid)))
            (ecef-test-report "dlx-pdf-inline-renders"
                              (and loaded (equal ct "application/pdf")
                                   (null dl-ev) (= (length ecef--downloads) dl-before))
                              (format "loaded=%S ct=%S dl=%S" (and loaded t) ct (and dl-ev t)))))

        ;; 2b. Attachment PDF with `ecef-download-open' downloads cleanly and opens in Emacs.
        (setq ecef-download-action-alist '(("\\.pdf\\'" . ecef-download-open)))
        (let ((t2 (float-time)))
          (with-current-buffer buf (ecef-open (concat base "/pdf-attach")))
          (let* ((ev (ecef-test-await
                      (ecef-test-find-event ecef--evt-download t2 vid
                                           (lambda (d) (equal (plist-get d :state) "completed")))
                      15))
                 (path (and ev (plist-get (nth 4 ev) :path)))
                 (pdf-buf (and path (ecef-test-await (find-buffer-visiting path) 5))))
            (ecef-test-report "dlx-pdf-open-in-emacs"
                              (and ev (stringp path) (file-exists-p path)
                                   (buffer-live-p pdf-buf))
                              (format "ev=%S path=%S buf=%S" (and ev t) path pdf-buf))
            (when (buffer-live-p pdf-buf)
              (kill-buffer pdf-buf))))
        (setq ecef-download-action-alist '((".*" . ecef-download-save)))

        ;; 2c. Opening an attachment URL in a new buffer (e.g. `F' / `ecef-hints-new-buffer')
        ;;     downloads cleanly and auto-closes the blank buffer once settled.
        (let* ((t2c (float-time))
               (dl-buf (ecef-new (concat base "/pdf-attach")))
               (dl-vid (buffer-local-value 'ecef--id dl-buf)))
          (with-current-buffer dl-buf
            (setq ecef--opener buf))
          (let* ((ev (ecef-test-await
                      (ecef-test-find-event ecef--evt-download t2c dl-vid
                                           (lambda (d) (equal (plist-get d :state) "completed")))
                      15))
                 (path (and ev (plist-get (nth 4 ev) :path)))
                 (closed (ecef-test-await (not (buffer-live-p dl-buf)) 6)))
            (ecef-test-report "dlx-new-buffer-attachment-autoclose"
                              (and ev (stringp path) (file-exists-p path) closed
                                   (buffer-live-p buf))
                              (format "ev=%S path=%S closed=%S opener-live=%S"
                                      (and ev t) path (and closed t) (buffer-live-p buf)))
            (ignore-errors (when path (delete-file path)))))

        ;; Return to /page for concurrent download tests
        (let ((t-ret (float-time)))
          (with-current-buffer buf (ecef-open (concat base "/page")))
          (ecef-test-await
           (ecef-test-find-event ecef--evt-load-state t-ret vid
                                (lambda (d) (equal (plist-get d :state) "succeeded")))
           10))

        ;; 3. Concurrent downloads in the same view: independent progress + mode-line + completion
        (let ((t3 (float-time))
              (saw-indicator nil)
              (id1 nil) (id2 nil))
          (ecef-test-js vid "document.getElementById('c1').click(); document.getElementById('c2').click(); 1" 0)
          (ecef-test-await
           (let ((e1 (ecef-test-dlx--find "conc-one.bin"))
                 (e2 (ecef-test-dlx--find "conc-two.bin")))
             (when e1 (setq id1 (plist-get e1 :id)))
             (when e2 (setq id2 (plist-get e2 :id)))
             (when (ecef--active-download-indicator)
               (setq saw-indicator (ecef--active-download-indicator)))
             (and e1 e2
                  (eq (plist-get e1 :state) 'completed)
                  (eq (plist-get e2 :state) 'completed)))
           20)
          (let* ((e1 (ecef-test-dlx--find "conc-one.bin"))
                 (e2 (ecef-test-dlx--find "conc-two.bin"))
                 (p1 (and e1 (plist-get e1 :path)))
                 (p2 (and e2 (plist-get e2 :path)))
                 (sz1 (and p1 (file-exists-p p1) (file-attribute-size (file-attributes p1))))
                 (sz2 (and p2 (file-exists-p p2) (file-attribute-size (file-attributes p2))))
                 (prog1 (and id1 (length (ecef-test-dlx--events t3 vid id1 "progress"))))
                 (prog2 (and id2 (length (ecef-test-dlx--events t3 vid id2 "progress"))))
                 (ind-after (ecef--active-download-indicator)))
            (ecef-test-report "dlx-concurrent-progress-and-complete"
                              (and id1 id2 (not (eql id1 id2))
                                   (eql sz1 (* 12 256 1024))
                                   (eql sz2 (* 16 256 1024))
                                   (> prog1 0) (> prog2 0)
                                   (stringp saw-indicator)
                                   (string-prefix-p "[dl " saw-indicator)
                                   (null ind-after))
                              (format "ids=%S/%S sz=%S/%S prog=%S/%S ind=%S->%S"
                                      id1 id2 sz1 sz2 prog1 prog2 saw-indicator ind-after))
            (ignore-errors (when p1 (delete-file p1)) (when p2 (delete-file p2)))))

        ;; 4. Concurrent cancel: cancelling slow-one lets fast-two complete normally
        (let ((id-s1 nil))
          (ecef-test-js vid "document.getElementById('s1').click(); document.getElementById('s2').click(); 1" 0)
          (ecef-test-await
           (let ((e1 (ecef-test-dlx--find "slow-one.bin")))
             (and e1 (eq (plist-get e1 :state) 'downloading)
                  (> (plist-get e1 :received) 0)
                  (setq id-s1 (plist-get e1 :id))))
           10)
          (when id-s1
            (ecef-download-cancel id-s1))
          (let ((done (ecef-test-await
                       (let ((e1 (ecef-test-dlx--find "slow-one.bin"))
                             (e2 (ecef-test-dlx--find "fast-two.bin")))
                         (and e1 e2
                              (eq (plist-get e1 :state) 'cancelled)
                              (eq (plist-get e2 :state) 'completed)))
                       15)))
            (ecef-test-report "dlx-concurrent-cancel-one"
                              (not (null done))
                              (format "s1=%S f2=%S"
                                      (plist-get (ecef-test-dlx--find "slow-one.bin") :state)
                                      (plist-get (ecef-test-dlx--find "fast-two.bin") :state)))))))))

;;; downloads-ext.el ends here
