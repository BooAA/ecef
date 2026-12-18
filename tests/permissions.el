;;; permissions.el --- Permission prompt, deny/allow, memory, quit safety, mic path -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ecef-test-lib)

;; Provide a fake media device (NOT fake UI!) so getUserMedia({audio:true})
;; and getUserMedia({video:true}) always exercise the real permissionRequested
;; prompt path even on headless machines without a hardware microphone.
(setenv "ECEF_CHROMIUM_FLAGS" "--use-fake-device-for-media-stream")

(defvar ecef-test-perm-dir
  (file-name-as-directory (expand-file-name "permissions" ecef-test-out-dir)))
(make-directory ecef-test-perm-dir t)

(with-temp-file (expand-file-name "index.html" ecef-test-perm-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>Permissions Test</title></head>
<body><button id='b'>Perm</button>
<script>
window.askCamera = function() {
  window.__res = 'pending';
  navigator.mediaDevices.getUserMedia({video: true}).then(
    function(s) { s.getTracks().forEach(t => t.stop()); window.__res = 'granted'; },
    function(e) { window.__res = 'err:' + e.name; });
};
window.askMic = function() {
  window.__res = 'pending';
  navigator.mediaDevices.getUserMedia({audio: true}).then(
    function(s) { s.getTracks().forEach(t => t.stop()); window.__res = 'granted'; },
    function(e) { window.__res = 'err:' + e.name; });
};
window.askCameraMic = function() {
  window.__res = 'pending';
  navigator.mediaDevices.getUserMedia({video: true, audio: true}).then(
    function(s) { s.getTracks().forEach(t => t.stop()); window.__res = 'granted'; },
    function(e) { window.__res = 'err:' + e.name; });
};
window.askNotif = function() {
  window.__res = 'pending';
  Notification.requestPermission().then(
    function(s) { window.__res = 'notif:' + s; },
    function(e) { window.__res = 'err:' + e.name; });
};
</script></body></html>"))

(defvar ecef-test--perm-prompts 0)
(defvar ecef-test--perm-answer nil)
(defvar ecef-test--perm-quit nil)
(defvar ecef-test--perm-last-prompt nil)

(advice-add 'y-or-n-p :override
            (lambda (prompt)
              (cl-incf ecef-test--perm-prompts)
              (setq ecef-test--perm-last-prompt prompt)
              (if ecef-test--perm-quit
                  (signal 'quit nil)
                ecef-test--perm-answer)))

(ecef-test-deftest
  (let* ((srv (ecef-test-http-start ecef-test-perm-dir))
         (url (format "http://127.0.0.1:%d/index.html" (cdr srv)))
         (buf (ecef-test-open url 25))
         (vid (buffer-local-value 'ecef--id buf)))

    (setq ecef-permission-memory nil)

    ;; 1. Deny camera permission -> rejects NotAllowedError & remembered
    (setq ecef-test--perm-prompts 0 ecef-test--perm-answer nil ecef-test--perm-quit nil)
    (ecef-test-js vid "window.askCamera(); 1" 0)
    (let ((res (ecef-test-await
                (let ((r (ecef-test-js vid "window.__res" 0)))
                  (and (stringp r) (not (equal r "pending")) r))
                10)))
      (ecef-test-report "perm-deny"
                       (and (member res '("err:NotAllowedError" "err:AbortError"))
                            (= ecef-test--perm-prompts 1)
                            (eq (cdr (assoc (cons (format "http://127.0.0.1:%d/" (cdr srv)) "camera")
                                            ecef-permission-memory))
                                'deny))
                       (format "res=%S prompts=%d mem=%S" res ecef-test--perm-prompts ecef-permission-memory)))

    ;; 2. Second request for same origin+permission uses memory (no re-prompt)
    (setq ecef-test--perm-prompts 0)
    (ecef-test-js vid "window.askCamera(); 1" 0)
    (let ((res (ecef-test-await
                (let ((r (ecef-test-js vid "window.__res" 0)))
                  (and (stringp r) (not (equal r "pending")) r))
                10)))
      (ecef-test-report "perm-deny-remembered"
                       (and (member res '("err:NotAllowedError" "err:AbortError"))
                            (= ecef-test--perm-prompts 0))
                       (format "res=%S prompts=%d" res ecef-test--perm-prompts)))

    ;; 3. Fresh origin (second HTTP port) + quit (C-g) on prompt
    ;;    -> prompt MUST still be answered with deny (never hangs!)
    (let* ((srv2 (ecef-test-http-start ecef-test-perm-dir))
           (url2 (format "http://127.0.0.1:%d/index.html" (cdr srv2)))
           (t-nav (float-time)))
      (with-current-buffer buf (ecef-open url2))
      (ecef-test-await
       (ecef-test-find-event ecef--evt-load-state t-nav vid
                            (lambda (d) (equal (plist-get d :state) "succeeded")))
       10))
    (setq ecef-permission-memory nil ecef-test--perm-prompts 0 ecef-test--perm-quit t)
    (ecef-test-js vid "window.askCamera(); 1" 0)
    (let ((res (ecef-test-await
                (let ((r (ecef-test-js vid "window.__res" 0)))
                  (and (stringp r) (not (equal r "pending")) r))
                10)))
      (ecef-test-report "perm-quit-always-answered"
                       (and (member res '("err:NotAllowedError" "err:AbortError"))
                            (= ecef-test--perm-prompts 1)
                            (null ecef-permission-memory))
                       (format "res=%S prompts=%d mem=%S" res ecef-test--perm-prompts ecef-permission-memory)))

    ;; 3b. After C-g temporary dismiss, reload + retry camera MUST re-prompt and allow grant.
    (let ((t-rel (float-time)))
      (with-current-buffer buf (ecef-reload))
      (ecef-test-await
       (ecef-test-find-event ecef--evt-load-state t-rel vid
                            (lambda (d) (equal (plist-get d :state) "succeeded")))
       10))
    (setq ecef-test--perm-prompts 0 ecef-test--perm-quit nil ecef-test--perm-answer t)
    (ecef-test-js vid "window.askCamera(); 1" 0)
    (let ((res (ecef-test-await
                (let ((r (ecef-test-js vid "window.__res" 0)))
                  (and (stringp r) (not (equal r "pending")) r))
                10)))
      (ecef-test-report "perm-quit-camera-reprompts-after-reload"
                       (and (equal res "granted")
                            (= ecef-test--perm-prompts 1))
                       (format "res=%S prompts=%d" res ecef-test--perm-prompts)))

    ;; 3c. Persistent permission (notifications) C-g dismiss -> reload -> re-prompts & grants.
    (let* ((srv2b (ecef-test-http-start ecef-test-perm-dir))
           (url2b (format "http://127.0.0.1:%d/index.html" (cdr srv2b)))
           (t-nav2b (float-time)))
      (with-current-buffer buf (ecef-open url2b))
      (ecef-test-await
       (ecef-test-find-event ecef--evt-load-state t-nav2b vid
                            (lambda (d) (equal (plist-get d :state) "succeeded")))
       10)
      (setq ecef-permission-memory nil ecef-test--perm-prompts 0 ecef-test--perm-quit t)
      (ecef-test-js vid "window.askNotif(); 1" 0)
      (let ((r1 (ecef-test-await
                 (let ((r (ecef-test-js vid "window.__res" 0)))
                   (and (stringp r) (not (equal r "pending")) r))
                 10)))
        (let ((t-rel2b (float-time)))
          (with-current-buffer buf (ecef-reload))
          (ecef-test-await
           (ecef-test-find-event ecef--evt-load-state t-rel2b vid
                                (lambda (d) (equal (plist-get d :state) "succeeded")))
           10))
        (setq ecef-test--perm-prompts 0 ecef-test--perm-quit nil ecef-test--perm-answer t)
        (ecef-test-js vid "window.askNotif(); 1" 0)
        (let ((r2 (ecef-test-await
                   (let ((r (ecef-test-js vid "window.__res" 0)))
                     (and (stringp r) (not (equal r "pending")) r))
                   10)))
          (ecef-test-report "perm-quit-notif-reprompts-after-reload"
                           (and (member r1 '("notif:default" "notif:denied"))
                                (equal r2 "notif:granted")
                                (= ecef-test--perm-prompts 1))
                           (format "r1=%S r2=%S prompts=%d" r1 r2 ecef-test--perm-prompts)))))

    ;; Navigate to a fresh origin for section 4 notifications allow test.
    (let* ((srv2c (ecef-test-http-start ecef-test-perm-dir))
           (url2c (format "http://127.0.0.1:%d/index.html" (cdr srv2c)))
           (t-nav2c (float-time)))
      (with-current-buffer buf (ecef-open url2c))
      (ecef-test-await
       (ecef-test-find-event ecef--evt-load-state t-nav2c vid
                            (lambda (d) (equal (plist-get d :state) "succeeded")))
       10))

    ;; 4. Allow notifications -> granted + remembered on second call
    (setq ecef-permission-memory nil ecef-test--perm-prompts 0 ecef-test--perm-quit nil ecef-test--perm-answer t)
    (ecef-test-js vid "window.askNotif(); 1" 0)
    (let ((res1 (ecef-test-await
                 (let ((r (ecef-test-js vid "window.__res" 0)))
                   (and (stringp r) (not (equal r "pending")) r))
                 10)))
      (ecef-test-report "perm-allow-notifications"
                       (and (equal res1 "notif:granted") (= ecef-test--perm-prompts 1))
                       (format "res=%S prompts=%d" res1 ecef-test--perm-prompts))
      (setq ecef-test--perm-prompts 0)
      (ecef-test-js vid "window.askNotif(); 1" 0)
      (let ((res2 (ecef-test-await
                   (let ((r (ecef-test-js vid "window.__res" 0)))
                     (and (stringp r) (not (equal r "pending")) r))
                   10)))
        (ecef-test-report "perm-allow-remembered"
                         (and (equal res2 "notif:granted") (= ecef-test--perm-prompts 0))
                         (format "res=%S prompts=%d" res2 ecef-test--perm-prompts))))

    ;; 5. Microphone prompt path: UI_REQUEST with permission="mic", allowed -> granted
    (setq ecef-permission-memory nil ecef-test--perm-prompts 0 ecef-test--perm-quit nil ecef-test--perm-answer t)
    (let ((t-mic (float-time)))
      (ecef-test-js vid "window.askMic(); 1" 0)
      (let* ((ev (ecef-test-await
                  (ecef-test-find-event ecef--evt-ui-request t-mic vid
                                       (lambda (d) (equal (plist-get d :permission) "mic")))
                  10))
             (res (ecef-test-await
                   (let ((r (ecef-test-js vid "window.__res" 0)))
                     (and (stringp r) (not (equal r "pending")) r))
                   10)))
        (ecef-test-report "perm-mic-prompt-path"
                         (and (not (null ev))
                              (= ecef-test--perm-prompts 1)
                              (equal res "granted"))
                         (format "ev=%S res=%S prompts=%d" (nth 4 ev) res ecef-test--perm-prompts))))

    ;; 6. Granting camera+mic satisfies subsequent camera and mic without re-prompting
    (let* ((srv3 (ecef-test-http-start ecef-test-perm-dir))
           (origin3 (format "http://127.0.0.1:%d/" (cdr srv3)))
           (url3 (concat origin3 "index.html"))
           (t-nav3 (float-time)))
      (with-current-buffer buf (ecef-open url3))
      (ecef-test-await
       (ecef-test-find-event ecef--evt-load-state t-nav3 vid
                            (lambda (d) (equal (plist-get d :state) "succeeded")))
       10)
      (setq ecef-permission-memory nil ecef-test--perm-prompts 0
            ecef-test--perm-quit nil ecef-test--perm-answer t)
      (ecef-test-js vid "window.askCameraMic(); 1" 0)
      (let ((res-both (ecef-test-await
                       (let ((r (ecef-test-js vid "window.__res" 0)))
                         (and (stringp r) (not (equal r "pending")) r))
                       10)))
        (setq ecef-test--perm-prompts 0)
        (ecef-test-js vid "window.askCamera(); 1" 0)
        (let ((res-cam (ecef-test-await
                        (let ((r (ecef-test-js vid "window.__res" 0)))
                          (and (stringp r) (not (equal r "pending")) r))
                        10)))
          (ecef-test-js vid "window.askMic(); 1" 0)
          (let ((res-mic (ecef-test-await
                          (let ((r (ecef-test-js vid "window.__res" 0)))
                            (and (stringp r) (not (equal r "pending")) r))
                          10)))
            (ecef-test-report "perm-camera-mic-unified-cache"
                             (and (equal res-both "granted")
                                  (equal res-cam "granted")
                                  (equal res-mic "granted")
                                  (= ecef-test--perm-prompts 0))
                             (format "both=%S cam=%S mic=%S extra-prompts=%d mem=%S"
                                     res-both res-cam res-mic ecef-test--perm-prompts
                                     ecef-permission-memory)))))

      ;; 7. ecef-clear-permissions revokes cached entries for origin AND in ecef-host
      (let ((cleared (ecef-clear-permissions origin3)))
        (ecef-test-report "perm-clear-permissions"
                         (and (> cleared 0)
                              (null (ecef--permission-lookup origin3 "camera+mic"))
                              (null (ecef--permission-lookup origin3 "camera"))
                              (null (ecef--permission-lookup origin3 "mic")))
                         (format "cleared=%d mem=%S" cleared ecef-permission-memory)))

      ;; 7b. After ecef-clear-permissions (per-origin) + reload, getUserMedia MUST prompt again
      (let ((t-rel (float-time)))
        (with-current-buffer buf (ecef-reload))
        (ecef-test-await
         (ecef-test-find-event ecef--evt-load-state t-rel vid
                              (lambda (d) (equal (plist-get d :state) "succeeded")))
         10)
        (setq ecef-test--perm-prompts 0
              ecef-test--perm-quit nil
              ecef-test--perm-answer nil)
        (let ((t-reask (float-time)))
          (ecef-test-js vid "window.askCamera(); 1" 0)
          (let* ((ev (ecef-test-await
                      (ecef-test-find-event ecef--evt-ui-request t-reask vid
                                           (lambda (d) (equal (plist-get d :permission) "camera")))
                      10))
                 (res (ecef-test-await
                       (let ((r (ecef-test-js vid "window.__res" 0)))
                         (and (stringp r) (not (equal r "pending")) r))
                       10)))
            (ecef-test-report "perm-clear-revokes-host-origin"
                             (and (not (null ev))
                                  (= ecef-test--perm-prompts 1)
                                  (member res '("err:NotAllowedError" "err:AbortError")))
                             (format "ev=%S res=%S prompts=%d" (nth 4 ev) res ecef-test--perm-prompts)))))

      ;; 8. Background-tab permission prompt includes buffer name and origin
      (let* ((srv4 (ecef-test-http-start ecef-test-perm-dir))
             (origin4 (format "http://127.0.0.1:%d/" (cdr srv4)))
             (url4 (concat origin4 "index.html"))
             (t-nav4 (float-time)))
        (with-current-buffer buf (ecef-open url4))
        (ecef-test-await
         (ecef-test-find-event ecef--evt-load-state t-nav4 vid
                              (lambda (d) (equal (plist-get d :state) "succeeded")))
         10)
        (setq ecef-permission-memory nil ecef-test--perm-prompts 0
              ecef-test--perm-quit nil ecef-test--perm-answer t
              ecef-test--perm-last-prompt nil)
        (switch-to-buffer "*scratch*")
        (redisplay t)
        (ecef-test-js vid "window.askMic(); 1" 0)
        (let ((res-bg (ecef-test-await
                       (let ((r (ecef-test-js vid "window.__res" 0)))
                         (and (stringp r) (not (equal r "pending")) r))
                       10)))
          (switch-to-buffer buf)
          (redisplay t)
          (ecef-test-report "perm-bg-tab-prompt-context"
                           (and (equal res-bg "granted")
                                (= ecef-test--perm-prompts 1)
                                (stringp ecef-test--perm-last-prompt)
                                (string-match-p (regexp-quote (buffer-name buf))
                                                ecef-test--perm-last-prompt)
                                (string-match-p (regexp-quote origin4)
                                                ecef-test--perm-last-prompt))
                           (format "res=%S prompts=%d prompt=%S buf=%S"
                                   res-bg ecef-test--perm-prompts
                                   ecef-test--perm-last-prompt (buffer-name buf))))

        ;; 9. ecef-clear-permissions (all) revokes host grant so reload + askMic prompts again
        (ecef-clear-permissions)
        (let ((t-rel4 (float-time)))
          (with-current-buffer buf (ecef-reload))
          (ecef-test-await
           (ecef-test-find-event ecef--evt-load-state t-rel4 vid
                                (lambda (d) (equal (plist-get d :state) "succeeded")))
           10)
          (setq ecef-test--perm-prompts 0
                ecef-test--perm-quit nil
                ecef-test--perm-answer nil)
          (let ((t-reask4 (float-time)))
            (ecef-test-js vid "window.askMic(); 1" 0)
            (let* ((ev (ecef-test-await
                        (ecef-test-find-event ecef--evt-ui-request t-reask4 vid
                                             (lambda (d) (equal (plist-get d :permission) "mic")))
                        10))
                   (res (ecef-test-await
                         (let ((r (ecef-test-js vid "window.__res" 0)))
                           (and (stringp r) (not (equal r "pending")) r))
                         10)))
              (ecef-test-report "perm-clear-revokes-host-all"
                               (and (not (null ev))
                                    (= ecef-test--perm-prompts 1)
                                    (member res '("err:NotAllowedError" "err:AbortError")))
                               (format "ev=%S res=%S prompts=%d" (nth 4 ev) res ecef-test--perm-prompts)))))))))
