;;; pdf.el --- Built-in PDF viewer renders lazily and releases extension process  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;
;; Verifies that with --disable-component-extensions-with-background-pages:
;; 1. Opening a normal HTML page spawns zero --extension-process renderers.
;; 2. Opening a local file:// PDF and an http:// PDF renders them in Chromium's
;;    built-in PDF viewer (verified by rendered red pixels) and spawns the
;;    extension renderer lazily only while a PDF tab is open.
;; 3. Closing the PDF tabs reclaims the --extension-process renderer cleanly.

;;; Code:

(require 'ecef-test-lib)
(declare-function ecef-module-stats "ecef-module" ())

(defvar ecef-test-pdf-dir
  (file-name-as-directory (expand-file-name "pdf" ecef-test-out-dir)))
(make-directory ecef-test-pdf-dir t)

(defun ecef-test-pdf--write-red-pdf (path)
  "Write a valid minimal 1-page PDF filled with bright red (#ff0000) to PATH."
  (let* ((stream "1 0 0 rg 0 0 612 792 re f\n")
         (objs (list
                "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n"
                "2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n"
                "3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R >>\nendobj\n"
                (format "4 0 obj\n<< /Length %d >>\nstream\n%sendstream\nendobj\n"
                        (length stream) stream)))
         (header "%PDF-1.4\n")
         (offsets nil)
         (pos (length header)))
    (with-temp-file path
      (set-buffer-multibyte nil)
      (insert header)
      (dolist (obj objs)
        (push pos offsets)
        (insert obj)
        (setq pos (+ pos (length obj))))
      (setq offsets (nreverse offsets))
      (let ((xref-pos pos))
        (insert (format "xref\n0 %d\n0000000000 65535 f \n" (1+ (length objs))))
        (dolist (off offsets)
          (insert (format "%010d 00000 n \n" off)))
        (insert (format "trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n"
                        (1+ (length objs)) xref-pos))))))

(defun ecef-test-pdf--ext-proc-pids (host-pid)
  "Return list of descendant PIDs of HOST-PID running with --extension-process."
  (when (and (integerp host-pid) (> host-pid 0))
    (let* ((default-directory ecef-test-pdf-dir)
           (out (string-trim
                (ecef-test-call
                 "python3" "-c"
                 (concat
                  "import os, sys\n"
                  "root = int(sys.argv[1])\n"
                  "children = {}\n"
                  "for e in os.listdir('/proc'):\n"
                  "  if not e.isdigit(): continue\n"
                  "  try:\n"
                  "    s = open(f'/proc/{e}/stat').read()\n"
                  "    ppid = int(s[s.rfind(')')+2:].split()[1])\n"
                  "    children.setdefault(ppid, []).append(int(e))\n"
                  "  except OSError: pass\n"
                  "q, seen = [root], {root}\n"
                  "ext = []\n"
                  "while q:\n"
                  "  p = q.pop()\n"
                  "  for c in children.get(p, []):\n"
                  "    if c not in seen:\n"
                  "      seen.add(c); q.append(c)\n"
                  "      try:\n"
                  "        cmd = open(f'/proc/{c}/cmdline', 'rb').read().decode('utf-8', 'ignore')\n"
                  "        if '--extension-process' in cmd: ext.append(str(c))\n"
                  "      except OSError: pass\n"
                  "print(' '.join(ext))\n")
                 (number-to-string host-pid)))))
      (unless (string-empty-p out)
        (mapcar #'string-to-number (split-string out))))))

(defun ecef-test-pdf--red-frac (xid)
  "Capture XID via ffmpeg x11grab and return bright-red pixel fraction."
  (let* ((default-directory ecef-test-pdf-dir)
         (geom (ecef-test-x-info xid))
         (ax (plist-get geom :abs-x))
         (ay (plist-get geom :abs-y))
         (w (min 400 (max 64 (- (or (plist-get geom :w) 400) 40))))
         (h (min 300 (max 64 (- (or (plist-get geom :h) 300) 80))))
         (png (expand-file-name "pdf-shot.png" ecef-test-pdf-dir))
         (disp (or (getenv "DISPLAY") ":150")))
    (if (not (and (integerp ax) (integerp ay)))
        -1.0
      (ignore-errors (delete-file png))
      (ecef-test-call "ffmpeg" "-nostdin" "-y" "-loglevel" "error"
                      "-f" "x11grab" "-video_size" (format "%dx%d" w h)
                      "-i" (format "%s+%d,%d" disp (+ ax 20) (+ ay 60))
                      "-frames:v" "1" png)
      (if (not (file-exists-p png))
          -1.0
        (string-to-number
         (string-trim
          (ecef-test-call
           "python3" "-c"
           "import sys; from PIL import Image; im=Image.open(sys.argv[1]).convert('RGB'); px=list(im.getdata()); r=sum(1 for R,G,B in px if R>180 and G<60 and B<60); print(f'{r/max(len(px),1):.3f}')"
           png)))))))

(with-temp-file (expand-file-name "plain.html" ecef-test-pdf-dir)
  (insert "<!doctype html><html><head><title>Plain HTML</title></head><body>ok</body></html>"))

(defvar ecef-test-pdf-file (expand-file-name "red.pdf" ecef-test-pdf-dir))
(ecef-test-pdf--write-red-pdf ecef-test-pdf-file)

(defconst ecef-test-pdf--server-py
  "import http.server, socketserver, sys

PDF_PATH = sys.argv[1]
HTML_PATH = sys.argv[2]
with open(PDF_PATH, 'rb') as f:
    PDF_BYTES = f.read()
with open(HTML_PATH, 'rb') as f:
    HTML_BYTES = f.read()

class Srv(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True

class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass
    def do_GET(self):
        if self.path == '/plain.html':
            self.send_response(200)
            self.send_header('Content-Type', 'text/html; charset=utf-8')
            self.send_header('Content-Length', str(len(HTML_BYTES)))
            self.end_headers()
            self.wfile.write(HTML_BYTES)
        elif self.path == '/inline.pdf':
            self.send_response(200)
            self.send_header('Content-Type', 'application/pdf')
            self.send_header('Content-Disposition', 'inline; filename=\"inline.pdf\"')
            self.send_header('Content-Length', str(len(PDF_BYTES)))
            self.end_headers()
            self.wfile.write(PDF_BYTES)
        elif self.path == '/attachment.pdf':
            self.send_response(200)
            self.send_header('Content-Type', 'application/pdf')
            self.send_header('Content-Disposition', 'attachment; filename=\"attached.pdf\"')
            self.send_header('Content-Length', str(len(PDF_BYTES)))
            self.end_headers()
            self.wfile.write(PDF_BYTES)
        else:
            self.send_response(404)
            self.end_headers()

srv = Srv(('127.0.0.1', 0), H)
print('PORT:' + str(srv.server_address[1]), flush=True)
srv.serve_forever()
")

(ecef-test-deftest
  (delete-other-windows)
  (let* ((default-directory ecef-test-pdf-dir)
         (dl-dir (file-name-as-directory (expand-file-name "pdf-dl" ecef-test-pdf-dir)))
         (orig-dir ecef-download-directory)
         (orig-alist ecef-download-action-alist)
         (port nil)
         (srv (make-process
               :name "ecef-pdf-server"
               :buffer nil
               :command (list "python3" "-u" "-c" ecef-test-pdf--server-py
                              ecef-test-pdf-file
                              (expand-file-name "plain.html" ecef-test-pdf-dir))
               :filter (lambda (_p s)
                         (when (and (not port) (string-match "PORT:\\([0-9]+\\)" s))
                           (setq port (string-to-number (match-string 1 s)))))
               :noquery t)))
    (make-directory dl-dir t)
    (push (lambda ()
            (setq ecef-download-directory orig-dir
                  ecef-download-action-alist orig-alist)
            (when (process-live-p srv) (delete-process srv)))
          ecef-test--cleanup-fns)
    (setq ecef-download-directory dl-dir
          ecef-download-action-alist '((".*" . ecef-download-save)))
    (ecef-test-await port 10)
    (let* ((html-url (format "http://127.0.0.1:%d/plain.html" port))
           (inline-pdf-url (format "http://127.0.0.1:%d/inline.pdf" port))
           (attach-pdf-url (format "http://127.0.0.1:%d/attachment.pdf" port))
           (file-pdf-url (concat "file://" ecef-test-pdf-file))
           (html-buf (ecef-test-open html-url 25))
           (html-vid (buffer-local-value 'ecef--id html-buf))
           (host-pid (plist-get (ecef-module-stats) :host-pid)))
      (ecef-test-sleep 0.4)
      (let ((ext0 (ecef-test-pdf--ext-proc-pids host-pid)))
        (ecef-test-report "pdf-no-extension-proc-on-html"
                          (null ext0)
                          (format "ext_pids=%S" ext0)))

      ;; 1. Local file:// PDF renders red in built-in viewer (default `ecef-pdf-viewer' t)
      ;;    with 0 downloads & spawns extension proc lazily.
      (let* ((fbuf (ecef-new file-pdf-url))
             (fid (buffer-local-value 'ecef--id fbuf))
             (fxid (ecef-test-await (buffer-local-value 'ecef--xid fbuf) 10)))
        (switch-to-buffer fbuf)
        (redisplay t)
        (let ((default-directory ecef-test-pdf-dir))
          (when fxid (ecef-test-await-geom fxid (selected-window) 8))
          (let* ((red (ecef-test-await
                       (let ((r (and fxid (ecef-test-pdf--red-frac fxid))))
                         (and (numberp r) (> r 0.15) r))
                       12))
                 (ct (ecef-test-js fid "document.contentType" 0))
                 (ext1 (ecef-test-await (ecef-test-pdf--ext-proc-pids host-pid) 5)))
            (ecef-test-report "pdf-local-file-renders"
                              (and (numberp red) (> red 0.15) (= (length ecef--downloads) 0))
                              (format "red_frac=%S ct=%S dl=%d" red ct (length ecef--downloads)))
            (ecef-test-report "pdf-extension-proc-spawned-lazily"
                              (not (null ext1))
                              (format "ext_pids=%S" ext1))))
        (kill-buffer fbuf))

      ;; 2. HTTP inline PDF (Content-Disposition: inline) renders red with 0 downloads.
      (let* ((hbuf (ecef-new inline-pdf-url))
             (hid (buffer-local-value 'ecef--id hbuf))
             (hxid (ecef-test-await (buffer-local-value 'ecef--xid hbuf) 10)))
        (switch-to-buffer hbuf)
        (redisplay t)
        (let ((default-directory ecef-test-pdf-dir))
          (when hxid (ecef-test-await-geom hxid (selected-window) 8))
          (let ((red (ecef-test-await
                      (let ((r (and hxid (ecef-test-pdf--red-frac hxid))))
                        (and (numberp r) (> r 0.15) r))
                      12))
                (ct (ecef-test-js hid "document.contentType" 0)))
            (ecef-test-report "pdf-http-inline-renders"
                              (and (numberp red) (> red 0.15) (= (length ecef--downloads) 0))
                              (format "red_frac=%S ct=%S dl=%d" red ct (length ecef--downloads)))))
        (kill-buffer hbuf))

      ;; 3. HTTP attachment PDF (Content-Disposition: attachment) downloads cleanly.
      (switch-to-buffer html-buf)
      (redisplay t)
      (let ((t-att (float-time))
            (att-path (expand-file-name "attached.pdf" dl-dir)))
        (when (file-exists-p att-path) (delete-file att-path))
        (with-current-buffer html-buf (ecef-open attach-pdf-url))
        (let* ((ev (ecef-test-await
                    (ecef-test-find-event ecef--evt-download t-att html-vid
                                         (lambda (d) (equal (plist-get d :state) "completed")))
                    15))
               (data (and (file-exists-p att-path)
                          (with-temp-buffer
                            (set-buffer-multibyte nil)
                            (insert-file-contents-literally att-path)
                            (buffer-string))))
               (cur-url (buffer-local-value 'ecef--url html-buf)))
          (ecef-test-report "pdf-http-attachment-downloads"
                            (and ev (stringp data) (string-prefix-p "%PDF-1.4" data)
                                 (not (string-suffix-p "/attachment.pdf" cur-url)))
                            (format "ev=%S path=%S len=%S url=%S"
                                    (and ev t) (and ev (plist-get (nth 4 ev) :path))
                                    (and data (length data)) cur-url))))

      ;; 4. After closing all PDF tabs, the extension renderer exits cleanly.
      (switch-to-buffer html-buf)
      (redisplay t)
      (let* ((default-directory ecef-test-pdf-dir)
             (gone (ecef-test-await (null (ecef-test-pdf--ext-proc-pids host-pid)) 10)))
        (ecef-test-report "pdf-extension-proc-reclaimed-after-close"
                          gone
                          (format "ext_pids=%S" (ecef-test-pdf--ext-proc-pids host-pid))))
      (kill-buffer html-buf))))

;;; pdf.el ends here
