;;; daily-driver-lisp.el --- E2E GPU tests for daily-driver Emacs Lisp features  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Hermetic end-to-end GPU outcome suite covering daily-driver Emacs Lisp features:
;; 1. Localhost/LAN bare host:port expansion to plain http:// and HTTP GET delivery.
;; 2. Permission persistence to `ecef-permission-file' (0600), reload after
;;    `ecef-stop' restart without re-prompting, and `ecef-site-settings' +
;;    `ecef-site-settings-revoke' forcing re-prompt and updating disk state.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'tabulated-list)
(require 'ecef-test-lib)

(defvar ecef-permission-file)
(defvar ecef-permission-memory)
(defvar ecef--permissions-loaded)

(declare-function ecef "ecef" (url &optional arg))
(declare-function ecef-reload "ecef" ())
(declare-function ecef-stop "ecef" (&optional wait))
(declare-function ecef-site-settings "ecef" ())
(declare-function ecef-site-settings-revoke "ecef" ())
(declare-function ecef--permission-lookup "ecef" (origin perm))

(defvar ecef-test-dd-out
  (file-name-as-directory (expand-file-name "daily-driver-lisp" ecef-test-out-dir)))
(make-directory ecef-test-dd-out t)

(defun ecef-test-dd--start-http-server (log-file)
  "Start a plain-HTTP Python server on 127.0.0.1:0 logging GET paths to LOG-FILE.
Returns (PROC . PORT) or nil on failure."
  (let* ((code "import http.server, socketserver, sys
log_path = sys.argv[1]
ROUTES = {
    '/hello': '''<!doctype html><html><head><meta charset=\"utf-8\"><title>Localhost HTTP</title></head>
<body><main id=\"status\">LOCALHOST_HTTP_OK</main></body></html>''',
    '/perm': '''<!doctype html><html><head><meta charset=\"utf-8\"><title>Perm Test</title></head>
<body><div id=\"perm-out\">init</div>
<script>
window.askNotif = function() {
  window.__notifRes = 'pending';
  Notification.requestPermission().then(
    function(s) { window.__notifRes = 'notif:' + s; document.getElementById('perm-out').textContent = window.__notifRes; },
    function(e) { window.__notifRes = 'err:' + e.name; document.getElementById('perm-out').textContent = window.__notifRes; }
  );
};
</script></body></html>''',
}
class S(socketserver.ThreadingMixIn, http.server.HTTPServer):
    allow_reuse_address = True
    daemon_threads = True
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        with open(log_path, 'a', encoding='utf-8') as f:
            f.write(f'GET {self.path}\\n')
        body = ROUTES.get(self.path)
        if body is None:
            self.send_response(404)
            self.end_headers()
            return
        data = body.encode('utf-8')
        self.send_response(200)
        self.send_header('Content-Type', 'text/html; charset=utf-8')
        self.send_header('Content-Length', str(len(data)))
        self.send_header('Cache-Control', 'no-store')
        self.end_headers()
        self.wfile.write(data)
s = S(('127.0.0.1', 0), H)
print('PORT', s.server_address[1], flush=True)
s.serve_forever()
")
         (proc (ecef-test-start-proc "python3" "-u" "-c" code log-file))
         (port nil)
         (deadline (+ (float-time) 10)))
    (push (lambda () (when (process-live-p proc) (delete-process proc)))
          ecef-test--cleanup-fns)
    (while (and (null port) (< (float-time) deadline))
      (accept-process-output proc 0.05)
      (with-current-buffer (process-buffer proc)
        (goto-char (point-min))
        (when (re-search-forward "^PORT \\([0-9]+\\)$" nil t)
          (setq port (string-to-number (match-string 1))))))
    (when port (cons proc port))))

(defun ecef-test-dd--read-file-string (path)
  "Return contents of PATH as a string, or nil if unreadable."
  (when (file-readable-p path)
    (with-temp-buffer
      (insert-file-contents path)
      (buffer-string))))

(defun ecef-test-dd--read-eld (path)
  "Read Lisp data form from PATH, or return nil."
  (when (file-readable-p path)
    (with-temp-buffer
      (insert-file-contents path)
      (goto-char (point-min))
      (ignore-errors (read (current-buffer))))))

(ecef-test-deftest
  (ecef-test-frame-setup)
  (let* ((req-log (expand-file-name "http-requests.log" ecef-test-dd-out))
         (srv (progn
                (when (file-exists-p req-log) (delete-file req-log))
                (ecef-test-dd--start-http-server req-log)))
         (port (cdr srv))
         (orig-perm-file ecef-permission-file)
         (orig-perm-mem ecef-permission-memory)
         (orig-perm-loaded ecef--permissions-loaded))
    (push (lambda ()
            (setq ecef-permission-file orig-perm-file
                  ecef-permission-memory orig-perm-mem
                  ecef--permissions-loaded orig-perm-loaded))
          ecef-test--cleanup-fns)

    (ecef-test-report "dd-http-server-started" (integerp port)
                     (format "port=%S" port))

    (when (integerp port)
      ;;;; 1. Localhost/LAN http:// load via bare host:port/path
      (let* ((bare-url (format "localhost:%d/hello" port))
             (want-url (format "http://localhost:%d/hello" port))
             (t0 (float-time))
             (buf nil))
        (switch-to-buffer "*scratch*")
        (setq buf (ecef bare-url))
        (let* ((vid (and (buffer-live-p buf) (buffer-local-value 'ecef--id buf)))
               (loaded (and vid
                            (ecef-test-await
                             (and (buffer-live-p buf)
                                  (buffer-local-value 'ecef--xid buf)
                                  (ecef-test-find-event
                                   ecef--evt-load-state t0 vid
                                   (lambda (d) (equal (plist-get d :state) "succeeded"))))
                             20))))
          (when loaded
            (iter-yield-from (ecef-test-wait-idle buf 10 50)))
          (let* ((got-url (and (buffer-live-p buf) (buffer-local-value 'ecef--url buf)))
                 (dom-txt (and loaded (ecef-test-js vid "document.getElementById('status').innerText.trim()" 0)))
                 (srv-log (or (ecef-test-dd--read-file-string req-log) "")))
            (ecef-test-report "localhost-http-expand-and-load"
                             (and (equal got-url want-url)
                                  (equal dom-txt "LOCALHOST_HTTP_OK")
                                  (string-match-p "^GET /hello$" srv-log))
                             (format "url=%S dom=%S logged=%S"
                                     got-url dom-txt
                                     (not (null (string-match-p "^GET /hello$" srv-log))))))
          (when (buffer-live-p buf)
            (kill-buffer buf)
            (ecef-test-await (null (gethash vid ecef--views)) 5))))

      ;;;; 2. Permission persistence + M-x ecef-site-settings revocation
      (let* ((perm-file (expand-file-name "ecef-permissions.eld" ecef-test-dd-out))
             (origin (format "http://127.0.0.1:%d/" port))
             (perm-url (concat origin "perm"))
             (prompts 0)
             (perm-answer t)
             (adv-fn (lambda (_prompt)
                       (cl-incf prompts)
                       perm-answer)))
        (when (file-exists-p perm-file) (delete-file perm-file))
        (setq ecef-permission-file perm-file
              ecef-permission-memory nil
              ecef--permissions-loaded nil)
        (advice-add 'y-or-n-p :override adv-fn)
        (push (lambda () (advice-remove 'y-or-n-p adv-fn)) ecef-test--cleanup-fns)
        (unwind-protect
            (let* ((buf (ecef-test-open perm-url 25))
                   (vid (buffer-local-value 'ecef--id buf)))
              ;; 2a. Grant notifications -> .eld written with 0600
              (setq prompts 0 perm-answer t)
              (ecef-test-js vid "window.askNotif(); 1" 0)
              (let* ((res1 (ecef-test-await
                            (let ((r (ecef-test-js vid "window.__notifRes" 0)))
                              (and (stringp r) (not (equal r "pending")) r))
                            10))
                     (modes (and (file-exists-p perm-file) (file-modes perm-file)))
                     (disk1 (ecef-test-dd--read-eld perm-file))
                     (entry1 (assoc (cons origin "notifications") disk1)))
                (ecef-test-report "perm-persist-write"
                                 (and (equal res1 "notif:granted")
                                      (= prompts 1)
                                      (integerp modes)
                                      (= (logand modes #o777) #o600)
                                      (eq (cdr entry1) 'allow))
                                 (format "res=%S prompts=%d modes=%s entry=%S"
                                         res1 prompts (and modes (format "%o" modes)) entry1)))

              ;; 2b. Simulate restart: kill view, stop host, clear memory + loaded flag, reopen
              (kill-buffer buf)
              (ecef-test-await (null (gethash vid ecef--views)) 5)
              (ecef-stop t)
              (setq ecef-permission-memory nil
                    ecef--permissions-loaded nil
                    prompts 0)
              (let* ((buf2 (ecef-test-open perm-url 25))
                     (vid2 (buffer-local-value 'ecef--id buf2)))
                (ecef-test-js vid2 "window.askNotif(); 1" 0)
                (let ((res2 (ecef-test-await
                             (let ((r (ecef-test-js vid2 "window.__notifRes" 0)))
                               (and (stringp r) (not (equal r "pending")) r))
                             10)))
                  (ecef-test-report "perm-persist-restart-autogrant"
                                   (and ecef--permissions-loaded
                                        (eq (ecef--permission-lookup origin "notifications") 'allow)
                                        (equal res2 "notif:granted")
                                        (= prompts 0))
                                   (format "loaded=%S res=%S prompts=%d"
                                           ecef--permissions-loaded res2 prompts)))

                ;; 2c. Open M-x ecef-site-settings, find row, revoke via ecef-site-settings-revoke
                (let ((ss-buf (call-interactively #'ecef-site-settings))
                      (found-row nil)
                      (revoked-ok nil))
                  (when (buffer-live-p ss-buf)
                    (with-current-buffer ss-buf
                      (goto-char (point-min))
                      (while (and (not found-row) (not (eobp)))
                        (when (equal (tabulated-list-get-id) (cons origin "notifications"))
                          (setq found-row t))
                        (unless found-row
                          (forward-line 1)))
                      (when found-row
                        (call-interactively #'ecef-site-settings-revoke)
                        (goto-char (point-min))
                        (let ((still-listed nil))
                          (while (not (eobp))
                            (when (equal (tabulated-list-get-id) (cons origin "notifications"))
                              (setq still-listed t))
                            (forward-line 1))
                          (setq revoked-ok (not still-listed)))))
                    (kill-buffer ss-buf))
                  (switch-to-buffer buf2)
                  (delete-other-windows)
                  (redisplay t)
                  (let* ((disk2 (ecef-test-dd--read-eld perm-file))
                         (disk-gone (null (assoc (cons origin "notifications") disk2)))
                         (mem-gone (null (assoc (cons origin "notifications") ecef-permission-memory)))
                         (t-rel (float-time)))
                    (with-current-buffer buf2 (ecef-reload))
                    (ecef-test-await
                     (ecef-test-find-event ecef--evt-load-state t-rel vid2
                                          (lambda (d) (equal (plist-get d :state) "succeeded")))
                     15)
                    (iter-yield-from (ecef-test-wait-idle buf2 10 50))
                    (setq prompts 0 perm-answer nil)
                    (let ((t-reask (float-time)))
                      (ecef-test-js vid2 "window.askNotif(); 1" 0)
                      (let* ((ev (ecef-test-await
                                  (ecef-test-find-event ecef--evt-ui-request t-reask vid2
                                                       (lambda (d) (equal (plist-get d :permission) "notifications")))
                                  10))
                             (res3 (ecef-test-await
                                    (let ((r (ecef-test-js vid2 "window.__notifRes" 0)))
                                      (and (stringp r) (not (equal r "pending")) r))
                                    10)))
                        (ecef-test-report "perm-site-settings-revoke"
                                         (and found-row revoked-ok disk-gone mem-gone
                                              (not (null ev))
                                              (= prompts 1)
                                              (member res3 '("notif:denied" "notif:default")))
                                         (format "row=%S revoked=%S disk-gone=%S prompts=%d res=%S"
                                                 found-row revoked-ok disk-gone prompts res3))))))
                (when (buffer-live-p buf2)
                  (kill-buffer buf2)
                  (ecef-test-await (null (gethash vid2 ecef--views)) 5))))
          (advice-remove 'y-or-n-p adv-fn))))))

(provide 'daily-driver-lisp)
;;; daily-driver-lisp.el ends here
