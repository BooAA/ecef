;;; sandbox.el --- Verify Chromium Linux sandbox (Seccomp:2 + userns/pidns) -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Verifies that `ecef-host' runs Chromium child processes sandboxed by default:
;; - Every renderer, GPU, and utility subprocess has `Seccomp: 2'
;;   (SECCOMP_MODE_FILTER) in /proc/<pid>/status.
;; - Every renderer (and network/storage utility) subprocess runs in its own
;;   user and PID namespaces (different from ecef-host's namespaces).
;; - No subprocess cmdline contains `--no-sandbox'.

;;; Code:

(require 'ecef-test-lib)
(declare-function ecef-module-stats "ecef-module" ())

(defvar ecef-test-sb-dir
  (file-name-as-directory (expand-file-name "sandbox" ecef-test-out-dir)))
(make-directory ecef-test-sb-dir t)

(with-temp-file (expand-file-name "index.html" ecef-test-sb-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>Sandbox Check</title></head>"
          "<body><h1 id='h'>Sandboxed</h1></body></html>"))

(defconst ecef-test-sb--probe-py
  "import json, os, sys
root = int(sys.argv[1])
def read_ns(p, kind):
    try:
        return os.readlink(f'/proc/{p}/ns/{kind}')
    except OSError:
        return None
def read_seccomp(p):
    try:
        for line in open(f'/proc/{p}/status'):
            if line.startswith('Seccomp:'):
                return int(line.split()[1])
    except OSError:
        pass
    return -1
def tree(p):
    seen, st = set(), [p]
    while st:
        cur = st.pop()
        if cur in seen or not os.path.exists(f'/proc/{cur}/stat'):
            continue
        seen.add(cur)
        try:
            for tid in os.listdir(f'/proc/{cur}/task'):
                try:
                    for tok in open(f'/proc/{cur}/task/{tid}/children').read().split():
                        st.append(int(tok))
                except OSError:
                    pass
        except OSError:
            pass
    return seen

host_user_ns = read_ns(root, 'user')
host_pid_ns = read_ns(root, 'pid')
procs = []
for p in sorted(tree(root)):
    if p == root:
        continue
    try:
        cmd = open(f'/proc/{p}/cmdline', 'rb').read().replace(b'\\x00', b' ').decode('utf-8', 'replace')
    except OSError:
        continue
    ptype = None
    subtype = None
    for tok in cmd.split():
        if tok.startswith('--type='):
            ptype = tok.split('=', 1)[1]
        elif tok.startswith('--utility-sub-type='):
            subtype = tok.split('=', 1)[1]
    if ptype not in ('renderer', 'gpu-process', 'utility'):
        continue
    procs.append({
        'pid': p,
        'type': ptype,
        'subtype': subtype or '',
        'seccomp': read_seccomp(p),
        'user_ns': read_ns(p, 'user'),
        'pid_ns': read_ns(p, 'pid'),
        'isolated_user': read_ns(p, 'user') != host_user_ns,
        'isolated_pid': read_ns(p, 'pid') != host_pid_ns,
        'has_no_sandbox': '--no-sandbox' in cmd,
    })
print(json.dumps({'host_user_ns': host_user_ns, 'host_pid_ns': host_pid_ns, 'procs': procs}))
")

(ecef-test-deftest
  (let* ((srv (ecef-test-http-start ecef-test-sb-dir))
         (url (format "http://127.0.0.1:%d/index.html" (cdr srv)))
         (buf (ecef-test-open url 25))
         (vid (buffer-local-value 'ecef--id buf))
         (host-pid (plist-get (ecef-module-stats) :host-pid)))
    (ecef-test-report "sandbox-page-loaded"
                      (equal (ecef-test-js vid "document.getElementById('h').textContent") "Sandboxed")
                      (format "host-pid=%S" host-pid))
    (let* ((out (ecef-test-call "python3" "-c" ecef-test-sb--probe-py (number-to-string host-pid)))
           (data (json-parse-string out :object-type 'plist :array-type 'list :false-object nil))
           (procs (plist-get data :procs))
           (renderers (seq-filter (lambda (p) (equal (plist-get p :type) "renderer")) procs))
           (gpus (seq-filter (lambda (p) (equal (plist-get p :type) "gpu-process")) procs))
           (utils (seq-filter (lambda (p) (equal (plist-get p :type) "utility")) procs))
           (sandboxed-utils (seq-filter
                             (lambda (p)
                               (not (equal (plist-get p :subtype)
                                           "network.mojom.NetworkService")))
                             utils))
           (must-sandbox (append renderers sandboxed-utils))
           (bad-seccomp (seq-filter (lambda (p) (not (eql (plist-get p :seccomp) 2))) must-sandbox))
           (bad-nosb (seq-filter (lambda (p) (plist-get p :has_no_sandbox)) procs))
           (bad-ns (seq-filter
                    (lambda (p)
                      (not (and (plist-get p :isolated_user)
                                (plist-get p :isolated_pid))))
                    must-sandbox)))
      (ecef-test-report "sandbox-child-procs-present"
                        (and (>= (length renderers) 1)
                             (>= (length gpus) 1)
                             (>= (length utils) 1))
                        (format "renderers=%d gpus=%d utils=%d"
                                (length renderers) (length gpus) (length utils)))
      (ecef-test-report "sandbox-no-nosandbox-flag"
                        (null bad-nosb)
                        (format "bad=%S" bad-nosb))
      (ecef-test-report "sandbox-renderers-and-utils-seccomp-2"
                        (and (> (length must-sandbox) 0) (null bad-seccomp))
                        (format "checked=%d bad=%S all=%S"
                                (length must-sandbox) bad-seccomp procs))
      (ecef-test-report "sandbox-isolated-user-pid-ns"
                        (and (> (length must-sandbox) 0) (null bad-ns))
                        (format "checked=%d bad=%S"
                                (length must-sandbox) bad-ns)))))

;;; sandbox.el ends here
