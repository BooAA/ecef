;;; js-world.el --- JS isolated world isolation, user scripts, and eval types -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ecef-test-lib)
(declare-function ecef-module-stats "ecef-module" ())

(defvar ecef-test-jsw-dir
  (file-name-as-directory (expand-file-name "js-world" ecef-test-out-dir)))
(make-directory ecef-test-jsw-dir t)

(with-temp-file (expand-file-name "p1.html" ecef-test-jsw-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>JS World 1</title></head>
<body><div id='msg'>DOM OK</div>
<script>
window.__pageVar = 'from-page';
window.__checkIsolation = function() {
  return {
    sawEcefSecret: typeof window.__ecefSecret !== 'undefined',
    sawEcefHints: typeof window.__ecefHints !== 'undefined',
    sawUserScript: typeof window.__ecefUserScript !== 'undefined'
  };
};
</script></body></html>"))

(with-temp-file (expand-file-name "silence.wav" ecef-test-jsw-dir)
  (set-buffer-multibyte nil)
  (let ((coding-system-for-write 'binary)
        (n 1600))
    (insert "RIFF"
            (unibyte-string (logand (+ 36 n) #xff)
                            (logand (ash (+ 36 n) -8) #xff)
                            (logand (ash (+ 36 n) -16) #xff)
                            (logand (ash (+ 36 n) -24) #xff))
            "WAVEfmt "
            (unibyte-string 16 0 0 0 1 0 1 0
                            #x40 #x1f 0 0 #x40 #x1f 0 0
                            1 0 8 0)
            "data"
            (unibyte-string (logand n #xff)
                            (logand (ash n -8) #xff)
                            (logand (ash n -16) #xff)
                            (logand (ash n -24) #xff))
            (make-string n #x80))))

(with-temp-file (expand-file-name "settings.html" ecef-test-jsw-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>Settings</title></head>
<body><div id='js-flag'>no-js</div><audio id='aud' preload='auto' src='/silence.wav'></audio>
<script>
document.getElementById('js-flag').textContent = 'js-ran';
window.tryPlay = function() {
  window._playRes = 'pending';
  document.getElementById('aud').play().then(
    function() { window._playRes = 'ok'; },
    function(e) { window._playRes = 'err:' + e.name; });
};
</script></body></html>"))

(with-temp-file (expand-file-name "p2.html" ecef-test-jsw-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>JS World 2</title></head>
<body><h1>Page 2</h1>
<script>
window.__mainSawUserScript = (typeof window.__ecefUserScript !== 'undefined');
</script></body></html>"))

(ecef-test-deftest
  (let* ((srv (ecef-test-http-start ecef-test-jsw-dir))
         (u1 (format "http://127.0.0.1:%d/p1.html" (cdr srv)))
         (u2 (format "http://127.0.0.1:%d/p2.html" (cdr srv)))
         (buf (ecef-test-open u1 25))
         (vid (buffer-local-value 'ecef--id buf)))

    ;; 1. Set a global in ecef's isolated world (world 1)
    (let ((w1-set (ecef-test-js vid "window.__ecefSecret = 'top-secret'; window.__ecefSecret" 1)))
      (ecef-test-report "isolated-world-write" (equal w1-set "top-secret")
                       (format "got=%S" w1-set)))

    ;; 2. World 1 can read DOM, cannot see page's JS window.__pageVar
    (let ((dom (ecef-test-js vid "document.getElementById('msg').textContent" 1))
          (pvar (ecef-test-js vid "typeof window.__pageVar" 1)))
      (ecef-test-report "isolated-world-reads-dom" (equal dom "DOM OK")
                       (format "dom=%S" dom))
      (ecef-test-report "isolated-world-no-page-globals" (equal pvar "undefined")
                       (format "typeof __pageVar in world 1 = %S" pvar)))

    ;; 3. Page's main world (world 0) CANNOT see __ecefSecret or __ecefHints
    (let ((iso (ecef-test-js vid "window.__checkIsolation()" 0)))
      (ecef-test-report "page-cannot-see-ecef-world"
                       (and (listp iso)
                            (null (plist-get iso :sawEcefSecret))
                            (null (plist-get iso :sawEcefHints)))
                       (format "iso=%S" iso)))

    ;; 4. User script in world 1 runs on next navigation and stays invisible to page (world 0)
    (ecef--add-user-script vid "window.__ecefUserScript = 'injected-w1';" 1 "document_ready" nil)
    (let ((t0 (float-time)))
      (with-current-buffer buf (ecef-open u2))
      (ecef-test-await
       (ecef-test-find-event ecef--evt-load-state t0 vid
                            (lambda (d) (equal (plist-get d :state) "succeeded")))
       10)
      (ecef-test-sleep 0.2)
      (let ((in-w1 (ecef-test-js vid "window.__ecefUserScript" 1))
            (in-w0 (ecef-test-js vid "window.__mainSawUserScript" 0)))
        (ecef-test-report "user-script-runs-in-world-1" (equal in-w1 "injected-w1")
                         (format "w1=%S" in-w1))
        (ecef-test-report "user-script-invisible-in-world-0" (null in-w0)
                         (format "w0=%S" in-w0))))

    ;; 5. JS return value types round-trip cleanly
    (let ((obj (ecef-test-js vid "({num: 42, str: 'hi', arr: [1, 2, 3], ok: true, nilv: null})" 1)))
      (ecef-test-report "js-return-types"
                       (and (eql (plist-get obj :num) 42)
                            (equal (plist-get obj :str) "hi")
                            (equal (plist-get obj :arr) '(1 2 3))
                            (eq (plist-get obj :ok) t)
                            (null (plist-get obj :nilv)))
                       (format "obj=%S" obj)))

    ;; 6. Global user-script clear preserves isolated-world builtins and leaves world 0 clean
    (ecef--send 0 ecef--cmd-user-script '(:op "clear") 0 ecef--flag-essential)
    (let ((t0 (float-time)))
      (with-current-buffer buf (ecef-open u1))
      (ecef-test-await
       (ecef-test-find-event ecef--evt-load-state t0 vid
                            (lambda (d) (equal (plist-get d :state) "succeeded")))
       10)
      (let ((picker (ecef-test-js vid "Boolean(window.__ecefPickerInstalled)" 1))
            (w0-ecef-globals (ecef-test-js vid "Object.getOwnPropertyNames(window).filter(function(k){return k.indexOf('__ecef')===0;}).length" 0))
            (rtc-patched (ecef-test-js vid "(function(){var p=new RTCPeerConnection();var w=Object.prototype.hasOwnProperty.call(p,'close');p.close();return w;})()" 0)))
        (ecef-test-report "global-clear-preserves-builtins"
                          (and (eq picker t)
                               (eql w0-ecef-globals 0)
                               (null rtc-patched))
                          (format "picker=%S w0-ecef-globals=%S rtc-patched=%S"
                                  picker w0-ecef-globals rtc-patched))))

    ;; 7a. ecef-user-agent-alist uses persistent host interceptor, preserves cookies,
    ;;     and survives host restart.
    (let ((ua-js "(function(){var x=new XMLHttpRequest();x.open('GET','/__ua',false);x.send();return x.responseText;})()")
          (orig-alist ecef-user-agent-alist))
      (unwind-protect
          (progn
            (setq ecef-user-agent-alist '(("127\\.0\\.0\\.1" . "AlistUA/1.0")))
            (ecef-test-js vid "document.cookie = 'ecef_persist=keepme; path=/'; document.cookie" 0)
            (let ((t0 (float-time)))
              (with-current-buffer buf (ecef-open u2))
              (ecef-test-await
               (ecef-test-find-event ecef--evt-load-state t0 vid
                                    (lambda (d) (equal (plist-get d :state) "succeeded")))
               10))
            (let ((ua-alist (ecef-test-await (let ((u (ecef-test-js vid ua-js 0))) (and (equal u "AlistUA/1.0") u)) 6))
                  (ck (ecef-test-js vid "document.cookie" 0)))
              (ecef-test-report "site-ua-alist-preserves-cookie"
                               (and (equal ua-alist "AlistUA/1.0")
                                    (stringp ck)
                                    (string-match-p "ecef_persist=keepme" ck))
                               (format "ua=%S cookie=%S" ua-alist ck)))
            ;; Kill host and verify per-site UA rule is re-synced on HOST_RESTARTED.
            (let* ((pid1 (plist-get (ecef-module-stats) :host-pid))
                   (t-kill (float-time)))
              (when (and (integerp pid1) (> pid1 0))
                (signal-process pid1 'SIGKILL))
              (let ((restarted (ecef-test-await (ecef-test-find-event ecef--evt-host-restarted t-kill) 15))
                    (loaded (ecef-test-await
                             (ecef-test-find-event ecef--evt-load-state t-kill vid
                                                  (lambda (d) (equal (plist-get d :state) "succeeded")))
                             20)))
                (let ((ua-after (and restarted loaded
                                     (ecef-test-await
                                      (let ((u (ecef-test-js vid ua-js 0))) (and (equal u "AlistUA/1.0") u))
                                      6))))
                  (ecef-test-report "site-ua-alist-survives-host-restart"
                                   (equal ua-after "AlistUA/1.0")
                                   (format "restarted=%S loaded=%S ua=%S"
                                           (not (null restarted)) (not (null loaded)) ua-after)))
                ;; In EXWM top-level mode, host restart re-pairs vid into a new buffer.
                (when (ecef--toplevel-p)
                  (setq buf (or (ecef-test-await
                                 (let ((b (gethash vid ecef--views)))
                                   (and (buffer-live-p b)
                                        (with-current-buffer b
                                          (bound-and-true-p ecef-page-mode))
                                        b))
                                 10)
                                (gethash vid ecef--views)
                                buf))))))
        ;; Clear alist rule so subsequent tests start clean.
        (setq ecef-user-agent-alist orig-alist)
        (ecef--apply-site-user-agent vid u1)))

    ;; 7. Lazy per-site UA interceptor works on default and live custom-UA profiles
    (let ((ua-js "(function(){var x=new XMLHttpRequest();x.open('GET','/__ua',false);x.send();return x.responseText;})()"))
      (ecef--send 0 ecef--cmd-set-user-agent '(:host "127.0.0.1" :user_agent "SiteUA/1.0") 0 ecef--flag-essential)
      (let ((ua1 (ecef-test-await (let ((u (ecef-test-js vid ua-js 0))) (and (equal u "SiteUA/1.0") u)) 6)))
        (ecef-test-report "site-ua-default-profile" (equal ua1 "SiteUA/1.0") (format "ua=%S" ua1)))
      ;; Detach interceptor, switch view to customProfile_, then re-attach and verify live customProfile_
      (ecef--send 0 ecef--cmd-set-user-agent '(:host "127.0.0.1" :user_agent "") 0 ecef--flag-essential)
      (ecef--send vid ecef--cmd-set-user-agent '(:user_agent "ViewUA/1.0" :scope "view") 0 ecef--flag-essential)
      (let ((t0 (float-time)))
        (with-current-buffer buf (ecef-open u2))
        (ecef-test-await
         (ecef-test-find-event ecef--evt-load-state t0 vid
                              (lambda (d) (equal (plist-get d :state) "succeeded")))
         10))
      (let ((ua-view (ecef-test-js vid ua-js 0)))
        (ecef--send 0 ecef--cmd-set-user-agent '(:host "127.0.0.1" :user_agent "SiteUA/2.0") 0 ecef--flag-essential)
        (let ((ua-site (ecef-test-await (let ((u (ecef-test-js vid ua-js 0))) (and (equal u "SiteUA/2.0") u)) 6)))
          (ecef--send 0 ecef--cmd-set-user-agent '(:host "127.0.0.1" :user_agent "") 0 ecef--flag-essential)
          (ecef-test-report "site-ua-custom-profile"
                           (and (equal ua-view "ViewUA/1.0") (equal ua-site "SiteUA/2.0"))
                           (format "view=%S site=%S" ua-view ua-site)))))

    ;; 8. M-x ecef-enable-javascript disables and re-enables JS in the current view
    (let ((u-set (format "http://127.0.0.1:%d/settings.html" (cdr srv))))
      (let ((t0 (float-time)))
        (with-current-buffer buf (ecef-open u-set))
        (ecef-test-await
         (ecef-test-find-event ecef--evt-load-state t0 vid
                              (lambda (d) (equal (plist-get d :state) "succeeded")))
         10))
      (let ((before (ecef-test-js vid "document.getElementById('js-flag').textContent" 1)))
        (with-current-buffer buf (call-interactively #'ecef-enable-javascript))
        (let ((t0 (float-time)))
          (with-current-buffer buf (ecef-reload))
          (ecef-test-await
           (ecef-test-find-event ecef--evt-load-state t0 vid
                                (lambda (d) (equal (plist-get d :state) "succeeded")))
           10))
        (let ((disabled (ecef-test-js vid "document.getElementById('js-flag').textContent" 1)))
          (with-current-buffer buf (call-interactively #'ecef-enable-javascript))
          (let ((t0 (float-time)))
            (with-current-buffer buf (ecef-reload))
            (ecef-test-await
             (ecef-test-find-event ecef--evt-load-state t0 vid
                                  (lambda (d) (equal (plist-get d :state) "succeeded")))
             10))
          (let ((reenabled (ecef-test-js vid "document.getElementById('js-flag').textContent" 1)))
            (ecef-test-report "ecef-enable-javascript-toggle"
                             (and (equal before "js-ran")
                                  (equal disabled "no-js")
                                  (equal reenabled "js-ran"))
                             (format "before=%S disabled=%S reenabled=%S"
                                     before disabled reenabled)))))

      ;; 9. ecef-autoplay=deny blocks autoplay without gesture, allow permits it
      (let* ((deny-buf (let ((ecef-autoplay 'deny)) (ecef-test-open u-set 25)))
             (deny-vid (buffer-local-value 'ecef--id deny-buf))
             (_ (ecef-test-js deny-vid "window.tryPlay()" 0))
             (deny-res (ecef-test-await
                        (let ((r (ecef-test-js deny-vid "window._playRes" 0)))
                          (and (stringp r) (not (equal r "pending")) r))
                        6))
             (allow-buf (let ((ecef-autoplay 'allow)) (ecef-test-open u-set 25)))
             (allow-vid (buffer-local-value 'ecef--id allow-buf))
             (_ (ecef-test-js allow-vid "window.tryPlay()" 0))
             (allow-res (ecef-test-await
                         (let ((r (ecef-test-js allow-vid "window._playRes" 0)))
                           (and (stringp r) (not (equal r "pending")) r))
                         6)))
        (when (buffer-live-p deny-buf) (kill-buffer deny-buf))
        (when (buffer-live-p allow-buf) (kill-buffer allow-buf))
        (ecef-test-report "ecef-autoplay-policy"
                         (and (equal deny-res "err:NotAllowedError")
                              (equal allow-res "ok"))
                         (format "deny=%S allow=%S" deny-res allow-res))))))
