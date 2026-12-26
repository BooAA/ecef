;;; test-ecef-native.el --- ERT tests for the native bundle installer -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ecef contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Hermetic Emacs --batch ERT tests for `ecef-native.el': layout
;; detection (source build, full tarball, package install), the y/n
;; prompt, downloads from a local HTTP server (curl and `url-retrieve'),
;; checksum and truncation refusals, version mismatch, offline install,
;; and loading/byte-compiling the Lisp with no native code present.
;; Fake bundles hold shell-script stand-ins for the binaries, so no
;; GPU, CEF or network access is needed.

;;; Code:

(require 'ert)
(require 'cl-lib)

;; When Emacs was started with LD_PRELOAD (ASan/TSan for ecef-module.so),
;; avoid propagating LD_PRELOAD to subprocesses (sh, tar, sha256sum, curl,
;; python3, emacs); /bin/sh crashes under libtsan.
(when (getenv "ECEF_TEST_SAN")
  (setenv "LD_PRELOAD" nil))

(defconst ecef-native-test--dir
  (file-name-directory (or load-file-name buffer-file-name default-directory)))

(add-to-list 'load-path (expand-file-name ".." ecef-native-test--dir))
(require 'ecef)

(defvar package-user-dir)
(defvar url-proxy-services)

(defconst ecef-native-test--server-py "
import http.server, os, socketserver, sys, time
root = sys.argv[1]
class H(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *a, **k):
        super().__init__(*a, directory=root, **k)
    def log_message(self, *a):
        pass
    def do_GET(self):
        mode, _, rest = self.path[1:].partition('/')
        if mode == 'redir':
            self.send_response(302)
            self.send_header('Location', '/' + rest)
            self.send_header('Content-Length', '0')
            self.end_headers()
            return
        if mode not in ('trunc', 'slow'):
            return super().do_GET()
        data = open(os.path.join(root, rest), 'rb').read()
        self.send_response(200)
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        if mode == 'trunc':
            self.wfile.write(data[:len(data) // 2])
        else:
            time.sleep(30)
            self.wfile.write(data)
socketserver.ThreadingTCPServer.daemon_threads = True
httpd = socketserver.ThreadingTCPServer(('127.0.0.1', 0), H)
print(httpd.server_address[1], flush=True)
httpd.serve_forever()
"
  "Local HTTP server serving a directory.
/redir/P answers 302 to /P, /trunc/P sends half the body then closes,
/slow/P stalls before sending.")

(defun ecef-native-test--sh (dir &rest args)
  "Run ARGS in DIR synchronously; return output, failing the test on error."
  (let ((default-directory (file-name-as-directory dir)))
    (with-temp-buffer
      (let ((rc (apply #'call-process (car args) nil t nil (cdr args))))
        (unless (eq rc 0)
          (error "%S failed (%s): %s" args rc (buffer-string)))
        (buffer-string)))))

(defun ecef-native-test--write (file content &optional mode)
  "Write CONTENT to FILE (creating parents) and chmod it to MODE."
  (make-directory (file-name-directory file) t)
  (with-temp-file file (insert content))
  (when mode (set-file-modes file mode)))

(defun ecef-native-test--fake-build (build version &optional name)
  "Create a fake native `build/' tree in BUILD for VERSION.
NAME is the manifest bundle_name (default \"ecef-native\"); nil-like
\"none\" omits the manifest."
  (ecef-native-test--write (expand-file-name "module/ecef-module.so" build)
                           "fake module\n")
  (dolist (f '("host/ecef-host" "host/ecef-helper"))
    (ecef-native-test--write (expand-file-name f build)
                             "#!/bin/sh\nexit 0\n" #o755))
  (ecef-native-test--write (expand-file-name "host/locales/en-US.pak" build)
                           "pak\n")
  (unless (equal name "none")
    (ecef-native-test--write
     (expand-file-name "BUILD-MANIFEST" build)
     (format "bundle_name: %s\nbundle_channel: release\nbundle_version: v%s+20261226-test\n\n# --- Embedded CEF BUILD-MANIFEST ---\nbuild_id: x\n"
             (or name "ecef-native") version))))

(defun ecef-native-test--make-bundle (dir version &optional corrupt)
  "Build a fake native bundle for VERSION under DIR.
Return a plist (:file :sha256 :size).  With CORRUPT, alter a file
after writing SHA256SUMS."
  (let* ((stage (expand-file-name (format "stage-%s" version) dir))
         (build (expand-file-name "build" stage))
         (out-dir (expand-file-name (format "srv/v%s" version) dir))
         (file (expand-file-name (format "ecef-native-v%s-linux-x86_64.tar.gz"
                                         version)
                                 out-dir)))
    (ecef-native-test--fake-build build version)
    (ecef-native-test--sh build "sh" "-c"
                          "find . -type f ! -name SHA256SUMS -printf '%P\\n' | LC_ALL=C sort | xargs -d '\\n' sha256sum > SHA256SUMS")
    (when corrupt
      (ecef-native-test--write (expand-file-name "host/locales/en-US.pak" build)
                               "tampered\n"))
    (make-directory out-dir t)
    (ecef-native-test--sh stage "tar" "-czf" file "build")
    (list :file file
          :sha256 (car (split-string
                        (ecef-native-test--sh dir "sha256sum" file)))
          :size (file-attribute-size (file-attributes file)))))

(defun ecef-native-test--start-server (root)
  "Start the local HTTP server serving ROOT; return (PROCESS . PORT)."
  (let* ((buf (generate-new-buffer " *ecef-native-test-server*"))
         (proc (make-process :name "ecef-native-test-server" :buffer buf
                             :noquery t :connection-type 'pipe
                             :command (list "python3" "-c"
                                            ecef-native-test--server-py root)))
         (deadline (+ (float-time) 10)))
    (while (and (not (with-current-buffer buf
                       (string-match-p "\\`[0-9]+\n" (buffer-string))))
                (< (float-time) deadline))
      (accept-process-output proc 0.1))
    (cons proc (string-to-number (with-current-buffer buf (buffer-string))))))

(defun ecef-native-test--wait ()
  "Wait until the running install finishes; return `ecef-native--last-result'."
  (let ((deadline (+ (float-time) 30)))
    (while (and ecef-native--job (< (float-time) deadline))
      (accept-process-output nil 0.05))
    (should-not ecef-native--job)
    ecef-native--last-result))

(defun ecef-native-test--leftovers (root)
  "Return temporary install directories left in ROOT."
  (directory-files root nil "\\`\\.ecef-native-" t))

(defmacro ecef-native-test--with-package (spec &rest body)
  "Run BODY with a fake package install.
SPEC is (ROOT &key bundle corrupt version layout).  ROOT is bound to
the package root.  LAYOUT is `vc' (Lisp in ROOT/lisp, under
`package-user-dir'), `elpa' (Lisp in ROOT) or `source' (a source
tree outside `package-user-dir').  A fake bundle for `ecef-version'
is served over HTTP and pinned; BUNDLE is bound to its plist."
  (declare (indent 1))
  (let ((root (car spec))
        (layout (or (plist-get (cdr spec) :layout) ''vc))
        (corrupt (plist-get (cdr spec) :corrupt)))
    `(let* ((tmp (make-temp-file "ecef-native-test-" t))
            (elpa (expand-file-name "elpa" tmp))
            (,root (file-name-as-directory
                    (expand-file-name
                     (if (eq ,layout 'source) "src/ecef" "elpa/ecef") tmp)))
            (lisp-dir (if (eq ,layout 'elpa) ,root
                        (file-name-as-directory (expand-file-name "lisp" ,root))))
            (bundle (ecef-native-test--make-bundle tmp ecef-version ,corrupt))
            (server (ecef-native-test--start-server (expand-file-name "srv" tmp)))
            (package-user-dir elpa)
            (ecef--dir lisp-dir)
            (ecef-module-file (expand-file-name
                               (if (eq ,layout 'elpa) "build/module/ecef-module.so"
                                 "../build/module/ecef-module.so")
                               lisp-dir))
            (ecef-host-program (expand-file-name
                                (if (eq ,layout 'elpa) "build/host/ecef-host"
                                  "../build/host/ecef-host")
                                lisp-dir))
            (ecef-native-download-url (format "http://127.0.0.1:%d" (cdr server)))
            (ecef-native-pin (list :version ecef-version
                                   :sha256 (plist-get bundle :sha256)
                                   :size (plist-get bundle :size)
                                   :unpacked-size 4096))
            (ecef-native--job nil)
            (ecef-native--last-result nil)
            (noninteractive nil)
            ;; Hermetic: the local server must never be reached via a proxy.
            (url-proxy-services nil)
            (process-environment
             (seq-remove (lambda (e) (string-match-p "\\`[A-Za-z_]*_proxy=" e))
                         process-environment)))
       (ignore bundle)
       (make-directory lisp-dir t)
       (when (eq ,layout 'source)
         (ecef-native-test--write (expand-file-name "CMakeLists.txt" ,root) "\n"))
       (unwind-protect
           (progn ,@body)
         (ecef-native--cleanup)
         (delete-process (car server))
         (delete-directory tmp t)))))

(defmacro ecef-native-test--no-prompt (&rest body)
  "Run BODY, failing if it asks a y/n question."
  `(cl-letf (((symbol-function 'y-or-n-p)
              (lambda (p) (error "Unexpected prompt: %s" p))))
     ,@body))

;;;; Layout detection

(ert-deftest ecef-native-test-source-and-tarball-layouts-never-prompt ()
  "Source builds and full tarballs are used as-is and never prompt."
  (ecef-native-test--with-package (root :layout 'source)
    ;; Unbuilt source tree: explain, never offer a download.
    (should (equal (ecef-native-status) '(unbuilt)))
    (ecef-native-test--no-prompt
     (should-error (ecef-native-ensure #'ignore) :type 'user-error))
    ;; Source build: binaries, no build/BUILD-MANIFEST.
    (ecef-native-test--fake-build (expand-file-name "build" root) "0.0.1" "none")
    (should (equal (ecef-native-status) '(external)))
    (ecef-native-test--no-prompt (should (ecef-native-ensure #'ignore)))
    ;; Full tarball: root BUILD-MANIFEST says bundle_name: ecef.
    (ecef-native-test--write (expand-file-name "BUILD-MANIFEST" root)
                             "bundle_name: ecef\nbundle_version: v0.0.1+x\n")
    (should (equal (ecef-native-status) '(external)))
    (ecef-native-test--no-prompt (should (ecef-native-ensure #'ignore)))
    ;; Neither can be replaced by a bundle.
    (should-error (ecef-install-native-from-file (plist-get bundle :file))
                  :type 'user-error)
    (should (file-exists-p (expand-file-name "build/host/ecef-host" root)))
    (should-not (file-exists-p (expand-file-name "build/BUILD-MANIFEST" root)))))

(ert-deftest ecef-native-test-loaded-module-skips-checks ()
  "Once the module is loaded, `ecef-native-ensure' never inspects disk."
  (ecef-native-test--with-package (_root)
    (should-not (featurep 'ecef-module))
    (provide 'ecef-module)
    (unwind-protect
        (ecef-native-test--no-prompt (should (ecef-native-ensure #'ignore)))
      (setq features (delq 'ecef-module features)))))

;;;; Downloads

(ert-deftest ecef-native-test-fresh-install-via-prompt ()
  "A package install offers the download, installs it and continues."
  (ecef-native-test--with-package (root)
    (should (equal (ecef-native-status) '(missing)))
    (let (prompt continued)
      (cl-letf (((symbol-function 'y-or-n-p)
                 (lambda (p) (setq prompt p) t)))
        (should-not (ecef-native-ensure (lambda () (setq continued t)))))
      (should (string-match-p (regexp-quote (format "v%s" ecef-version)) prompt))
      (should (string-match-p "download" prompt))
      (should (eq (ecef-native-test--wait) 'ok))
      (should continued)
      (should (equal (ecef-native-status) (list 'ok ecef-version)))
      (should (file-executable-p (expand-file-name "build/host/ecef-host" root)))
      (should-not (ecef-native-test--leftovers root))
      ;; Installed: no further prompt.
      (ecef-native-test--no-prompt (should (ecef-native-ensure #'ignore))))))

(ert-deftest ecef-native-test-declined-prompt-installs-nothing ()
  "Answering n installs nothing and leaves no files behind."
  (ecef-native-test--with-package (root)
    (cl-letf (((symbol-function 'y-or-n-p) #'ignore))
      (should-error (ecef-native-ensure #'ignore) :type 'user-error))
    (should-not ecef-native--job)
    (should-not (file-exists-p (expand-file-name "build" root)))
    (should-not (ecef-native-test--leftovers root))))

(ert-deftest ecef-native-test-unpinned-version-never-downloads ()
  "A development version without a pin never offers a download."
  (ecef-native-test--with-package (root)
    (let ((ecef-native-pin (list :version ecef-version :sha256 nil)))
      (ecef-native-test--no-prompt
       (should-error (ecef-native-ensure #'ignore) :type 'user-error)
       (should-error (ecef-install-native) :type 'user-error)))
    ;; A pin for another version does not count either.
    (let ((ecef-native-pin (list :version "0.0.1" :sha256 "00")))
      (ecef-native-test--no-prompt
       (should-error (ecef-native-ensure #'ignore) :type 'user-error)))
    (should-not (ecef-native-test--leftovers root))))

(ert-deftest ecef-native-test-sha-mismatch-refused ()
  "A bundle that does not match the pinned SHA-256 is not installed."
  (ecef-native-test--with-package (root)
    (plist-put ecef-native-pin :sha256 (make-string 64 ?0))
    (ecef-install-native)
    (let ((res (ecef-native-test--wait)))
      (should (eq (car-safe res) 'error))
      (should (string-match-p "SHA-256" (cdr res))))
    (should-not (file-exists-p (expand-file-name "build" root)))
    (should-not (ecef-native-test--leftovers root))))

(ert-deftest ecef-native-test-truncated-download-cleaned-up ()
  "A connection that drops mid-body leaves nothing behind."
  (ecef-native-test--with-package (root)
    (setq ecef-native-download-url (concat ecef-native-download-url "/trunc"))
    (ecef-install-native)
    (should (eq (car-safe (ecef-native-test--wait)) 'error))
    (should-not (file-exists-p (expand-file-name "build" root)))
    (should-not (ecef-native-test--leftovers root))
    ;; Size check catches a short file even when the transfer "succeeds".
    (plist-put ecef-native-pin :size (1+ (plist-get bundle :size)))
    (setq ecef-native-download-url
          (string-remove-suffix "/trunc" ecef-native-download-url))
    (ecef-install-native)
    (let ((res (ecef-native-test--wait)))
      (should (string-match-p "truncated" (cdr res))))
    (should-not (ecef-native-test--leftovers root))))

(ert-deftest ecef-native-test-interrupted-download-cleaned-up ()
  "Stopping a download (as on Emacs exit) deletes its temporary files."
  (ecef-native-test--with-package (root)
    (setq ecef-native-download-url (concat ecef-native-download-url "/slow"))
    (ecef-install-native)
    (should ecef-native--job)
    (should (memq #'ecef-native--cleanup kill-emacs-hook))
    (accept-process-output nil 0.3)
    (should (eq (plist-get ecef-native--job :phase) 'download))
    (should (ecef-native-test--leftovers root))
    (ecef-native--cleanup)
    (should-not ecef-native--job)
    (should-not (memq #'ecef-native--cleanup kill-emacs-hook))
    (should-not (file-exists-p (expand-file-name "build" root)))
    (should-not (ecef-native-test--leftovers root))))

(ert-deftest ecef-native-test-version-mismatch-prompts-and-replaces ()
  "An installed bundle for another version prompts and is replaced."
  (ecef-native-test--with-package (root)
    (ecef-native-test--fake-build (expand-file-name "build" root) "0.0.1")
    (should (equal (ecef-native-status) '(mismatch "0.0.1")))
    (let (prompt)
      (cl-letf (((symbol-function 'y-or-n-p)
                 (lambda (p) (setq prompt p) t)))
        (should-not (ecef-native-ensure #'ignore)))
      (should (string-match-p "installed: v0\\.0\\.1" prompt))
      (should (eq (ecef-native-test--wait) 'ok)))
    (should (equal (ecef-native-status) (list 'ok ecef-version)))
    (should-not (ecef-native-test--leftovers root))))

(defun ecef-native-test--http-buffers ()
  "Return live `url-retrieve' response buffers."
  (seq-filter (lambda (b) (string-prefix-p " *http " (buffer-name b)))
              (buffer-list)))

(ert-deftest ecef-native-test-url-retrieve-fallback ()
  "Without curl the download goes through `url-retrieve', following redirects."
  ;; WHY skipped under TSan: the TSan CTest pass preloads libtsan into
  ;; this (uninstrumented) Emacs to check ecef-module.so, and Emacs then
  ;; crashes inside the TSan runtime during `url-retrieve''s asynchronous
  ;; connect.  No module code runs here; the regular and ASan CTest
  ;; passes run this test.
  (skip-unless (not (equal (getenv "ECEF_TEST_SAN") "thread")))
  (ecef-native-test--with-package (root)
    (let ((real (symbol-function 'executable-find))
          (before (ecef-native-test--http-buffers)))
      (cl-letf (((symbol-function 'executable-find)
                 (lambda (cmd &rest r)
                   (unless (equal cmd "curl") (apply real cmd r)))))
        ;; GitHub release assets answer with a redirect.
        (setq ecef-native-download-url (concat ecef-native-download-url "/redir"))
        (ecef-install-native)
        (should (plist-get ecef-native--job :url-buffer))
        (should (eq (ecef-native-test--wait) 'ok)))
      (should-not (seq-difference (ecef-native-test--http-buffers) before)))
    (should (equal (ecef-native-status) (list 'ok ecef-version)))
    (should-not (ecef-native-test--leftovers root))))

(ert-deftest ecef-native-test-requests-during-install-join-it ()
  "Requests made during an install join it instead of starting another.
A failing continuation does not stop the others."
  (ecef-native-test--with-package (_root)
    (let (ran)
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (_p) t)))
        (should-not (ecef-native-ensure (lambda () (push 1 ran)))))
      (should ecef-native--job)
      (let ((job ecef-native--job))
        (ecef-native-test--no-prompt
         (should-not (ecef-native-ensure (lambda () (error "Boom"))))
         (should-not (ecef-native-ensure (lambda () (push 3 ran)))))
        (should (eq job ecef-native--job)))
      (should-error (ecef-install-native) :type 'user-error)
      (should-error (ecef-native--start (list :url "http://127.0.0.1:1/") nil)
                    :type 'user-error)
      (should (eq (ecef-native-test--wait) 'ok))
      (should (equal (sort ran #'<) '(1 3))))))

(ert-deftest ecef-native-test-proxy-args ()
  "`url-proxy-services' is passed to curl, honouring no_proxy."
  (let ((url-proxy-services '(("https" . "proxy.test:3128")
                              ("no_proxy" . "\\`internal\\.test\\'"))))
    (should (equal (ecef-native--proxy-args "https://example.test/x")
                   '("--proxy" "http://proxy.test:3128")))
    (should (equal (ecef-native--proxy-args "https://internal.test/x")
                   '("--noproxy" "*")))
    (should-not (ecef-native--proxy-args "file:///tmp/x")))
  (let ((url-proxy-services nil))
    (should-not (ecef-native--proxy-args "https://example.test/x"))))

;;;; Offline install

(ert-deftest ecef-native-test-install-from-file ()
  "Offline install verifies the pin, or SHA256SUMS when unpinned."
  (ecef-native-test--with-package (root :layout 'elpa)
    ;; ELPA layout: Lisp files at the package root.
    (should (equal (ecef-native--root) root))
    (ecef-install-native-from-file (plist-get bundle :file))
    (should (eq (ecef-native-test--wait) 'ok))
    (should (file-exists-p (expand-file-name "build/module/ecef-module.so" root)))
    (should (equal (ecef-native-status) (list 'ok ecef-version)))
    ;; Unpinned (development) version: reinstall relies on SHA256SUMS.
    (let ((ecef-native-pin (list :version nil)))
      (ecef-install-native-from-file (plist-get bundle :file))
      (should (eq (ecef-native-test--wait) 'ok)))
    (should-not (ecef-native-test--leftovers root))))

(ert-deftest ecef-native-test-corrupt-bundle-refused ()
  "A bundle whose files do not match its SHA256SUMS is refused intact."
  (ecef-native-test--with-package (root :corrupt t)
    (ecef-native-test--fake-build (expand-file-name "build" root) "0.0.1")
    (let ((ecef-native-pin (list :version nil)))
      (ecef-install-native-from-file (plist-get bundle :file))
      (should (eq (car-safe (ecef-native-test--wait)) 'error)))
    ;; The previously installed bundle is untouched.
    (should (equal (ecef-native-status) '(mismatch "0.0.1")))
    (should-not (ecef-native-test--leftovers root))))

(ert-deftest ecef-native-test-wrong-version-bundle-refused ()
  "A bundle for another version is refused even when offered by hand."
  (ecef-native-test--with-package (root)
    (let* ((other (ecef-native-test--make-bundle tmp "0.0.2"))
           (ecef-native-pin (list :version nil)))
      (ecef-install-native-from-file (plist-get other :file))
      (let ((res (ecef-native-test--wait)))
        (should (string-match-p "v0\\.0\\.2" (cdr res)))))
    (should-not (file-exists-p (expand-file-name "build" root)))
    (should-not (ecef-native-test--leftovers root))))

;;;; Protocol mismatch

(ert-deftest ecef-native-test-protocol-mismatch-refused-clearly ()
  "A host speaking another protocol is stopped with an actionable message."
  (let ((ecef--gpu-unavailable-reason nil)
        (ecef--hello-info nil)
        stopped)
    (cl-letf (((symbol-function 'ecef-stop) (lambda (&rest _) (setq stopped t)))
              ((symbol-function 'ecef--close-all-views) #'ignore))
      ;; Matching protocol: accepted.
      (ecef--dispatch ecef--msg-hello-reply 0 0
                      (list :version ecef--protocol-version :ok t))
      (should-not stopped)
      (should-not ecef--gpu-unavailable-reason)
      ;; Mismatch: host stopped, reason recorded, later starts refused.
      (ecef--dispatch ecef--msg-hello-reply 0 0
                      (list :version (1+ ecef--protocol-version) :ok t
                            :ecef_version "1.4.0"))
      (should stopped)
      (should (string-match-p "protocol" ecef--gpu-unavailable-reason))
      (should (string-match-p "ecef-install-native" ecef--gpu-unavailable-reason))
      (should-error (ecef--ensure) :type 'user-error))))

;;;; No native code present

(ert-deftest ecef-native-test-info-reports-state ()
  "`ecef-native-info' describes the installed state."
  (ecef-native-test--with-package (_root)
    (should (string-match-p "not installed" (ecef-native-info)))
    (should (string-match-p "Pinned bundle: +ecef-native-v" (ecef-native-info)))))

(ert-deftest ecef-native-test-byte-compile-and-load-without-native-code ()
  "The Lisp byte-compiles cleanly and loads with no native code present."
  (let* ((tmp (make-temp-file "ecef-native-bc-" t))
         (pkg (expand-file-name "ecef-1.0" tmp))
         (src (expand-file-name ".." ecef-native-test--dir)))
    (unwind-protect
        (progn
          (make-directory pkg)
          (dolist (f (directory-files src t "\\.\\(el\\|js\\)\\'"))
            (copy-file f (file-name-as-directory pkg)))
          (let ((out (ecef-native-test--sh
                      pkg (expand-file-name invocation-name invocation-directory)
                      "-Q" "--batch" "-L" "."
                      "--eval" "(setq byte-compile-error-on-warn t)"
                      "-f" "batch-byte-compile"
                      "ecef.el" "ecef-native.el")))
            (should-not (string-match-p "Error" out)))
          (let ((out (ecef-native-test--sh
                      pkg (expand-file-name invocation-name invocation-directory)
                      "-Q" "--batch" "-L" "."
                      "--eval"
                      (concat "(progn (require 'ecef)"
                              " (princ (format \"status=%S\\n\" (ecef-native-status)))"
                              " (princ (ecef-native-info))"
                              " (condition-case err (ecef-new \"about:blank\")"
                              "   (user-error (princ (format \"refused=%s\\n\" (cadr err))))))"))))
            (should (string-match-p "status=(missing)" out))
            (should (string-match-p "refused=ecef: Native bundle" out))))
      (delete-directory tmp t))))

(provide 'test-ecef-native)
;;; test-ecef-native.el ends here
